//
// Vespertine: CoreAudio device control abstraction for multi-source arbitration.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import CoreAudio
import Foundation
import VespertineAudio

public struct OutputFormatSnapshot: Sendable, Equatable {
    public let deviceID: AudioDeviceID
    public let deviceUID: String
    public let deviceName: String
    public let nominalSampleRate: Double
    public let bitDepth: Int?
    public let isHoggedBySelf: Bool
    public let isVirtualOrAggregate: Bool
    public let isBluetooth: Bool
    public let isBuiltIn: Bool
    public let isDSDOrDoPActive: Bool

    public init(
        deviceID: AudioDeviceID,
        deviceUID: String,
        deviceName: String = "",
        nominalSampleRate: Double,
        bitDepth: Int?,
        isHoggedBySelf: Bool,
        isVirtualOrAggregate: Bool,
        isBluetooth: Bool = false,
        isBuiltIn: Bool = false,
        isDSDOrDoPActive: Bool
    ) {
        self.deviceID = deviceID
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.nominalSampleRate = nominalSampleRate
        self.bitDepth = bitDepth
        self.isHoggedBySelf = isHoggedBySelf
        self.isVirtualOrAggregate = isVirtualOrAggregate
        self.isBluetooth = isBluetooth
        self.isBuiltIn = isBuiltIn
        self.isDSDOrDoPActive = isDSDOrDoPActive
    }
}

public protocol AudioDeviceControlling: Sendable {
    func currentTargetDevice() async -> OutputFormatSnapshot?
    func supportedSampleRates(for deviceID: AudioDeviceID) async -> [Double]
    func releaseHogModeIfHeld(on deviceID: AudioDeviceID) async throws -> Bool
    func resetPhysicalFormatToStandardPCM(on deviceID: AudioDeviceID, preferredBitDepth: Int?) async throws
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID, preferredBitDepth: Int?) async throws
    func isDeviceHoggedByAnotherProcess(_ deviceID: AudioDeviceID) async -> Bool
}

/// Production adapter bridging `AudioDeviceControlling` directly to VespertineAudio's existing
/// `DeviceControl` / HAL layer without duplicating CoreAudio device logic.
public final class CoreAudioDeviceController: AudioDeviceControlling, @unchecked Sendable {
    private let halQueue = DispatchQueue(label: "org.szeremeta.vespertine.arbitration.hal", qos: .utility)
    private let activeSessionProvider: @Sendable () -> (deviceID: AudioObjectID, isDoP: Bool)?

    public init(activeSessionProvider: @escaping @Sendable () -> (deviceID: AudioObjectID, isDoP: Bool)?) {
        self.activeSessionProvider = activeSessionProvider
    }

    public func currentTargetDevice() async -> OutputFormatSnapshot? {
        await withCheckedContinuation { continuation in
            halQueue.async { [activeSessionProvider] in
                let session = activeSessionProvider()
                let deviceID = session?.deviceID ?? DeviceControl.systemOutputDevice()
                guard let deviceID, deviceID != kAudioObjectUnknown else {
                    continuation.resume(returning: nil)
                    return
                }
                let uid = DeviceControl.deviceUID(for: deviceID) ?? "\(deviceID)"
                let name = DeviceControl.deviceName(for: deviceID) ?? "Unknown Output"
                let rate = DeviceControl.currentNominalSampleRate(for: deviceID)
                let bitDepth = DeviceControl.currentPhysicalBitDepth(for: deviceID)
                let hoggedBySelf = DeviceControl.hogOwner(deviceID) == getpid()
                let isVirtualOrAggregate = DeviceControl.isVirtualOrAggregate(deviceID)
                let isBluetooth = DeviceControl.isBluetooth(deviceID)
                let isBuiltIn = DeviceControl.isBuiltIn(deviceID)
                let isDoP = (session?.deviceID == deviceID) ? (session?.isDoP ?? false) : false

                continuation.resume(returning: OutputFormatSnapshot(
                    deviceID: deviceID,
                    deviceUID: uid,
                    deviceName: name,
                    nominalSampleRate: rate,
                    bitDepth: bitDepth,
                    isHoggedBySelf: hoggedBySelf,
                    isVirtualOrAggregate: isVirtualOrAggregate,
                    isBluetooth: isBluetooth,
                    isBuiltIn: isBuiltIn,
                    isDSDOrDoPActive: isDoP
                ))
            }
        }
    }

    public func supportedSampleRates(for deviceID: AudioDeviceID) async -> [Double] {
        await withCheckedContinuation { continuation in
            halQueue.async {
                continuation.resume(returning: DeviceControl.nominalSampleRates(for: deviceID))
            }
        }
    }

    public func releaseHogModeIfHeld(on deviceID: AudioDeviceID) async throws -> Bool {
        await withCheckedContinuation { continuation in
            halQueue.async {
                let released = DeviceControl.releaseHogAndVerify(deviceID)
                continuation.resume(returning: released)
            }
        }
    }

    public func resetPhysicalFormatToStandardPCM(on deviceID: AudioDeviceID, preferredBitDepth: Int?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            halQueue.async {
                do {
                    try DeviceControl.resetPhysicalFormatToStandardPCM(on: deviceID, preferredBitDepth: preferredBitDepth)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID, preferredBitDepth: Int?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            halQueue.async {
                do {
                    try DeviceControl.setSharedOutputFormat(sampleRate: rate, preferredBitDepth: preferredBitDepth, on: deviceID)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func isDeviceHoggedByAnotherProcess(_ deviceID: AudioDeviceID) async -> Bool {
        await withCheckedContinuation { continuation in
            halQueue.async {
                continuation.resume(returning: DeviceControl.isHoggedByAnotherProcess(deviceID))
            }
        }
    }
}
