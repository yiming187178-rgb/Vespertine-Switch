//
// Vespertine: end-to-end state-machine unit tests for AudioArbiter.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import CoreAudio
import Foundation
import Testing
@testable import VespertineArbitration

// MARK: - Test Doubles

actor MockDeviceController: AudioDeviceControlling {
    var snapshot: OutputFormatSnapshot?
    var supportedRates: [Double] = [44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    var hoggedByOther: Bool = false

    private(set) var releaseHogCalls: Int = 0
    private(set) var resetPCMCalls: Int = 0
    private(set) var appliedRates: [(rate: Double, bitDepth: Int?)] = []

    init(snapshot: OutputFormatSnapshot?) {
        self.snapshot = snapshot
    }

    func setSnapshot(_ s: OutputFormatSnapshot?) { snapshot = s }
    func setHoggedByOther(_ value: Bool) { hoggedByOther = value }

    func currentTargetDevice() async -> OutputFormatSnapshot? { snapshot }

    func supportedSampleRates(for deviceID: AudioDeviceID) async -> [Double] { supportedRates }

    func releaseHogModeIfHeld(on deviceID: AudioDeviceID) async throws -> Bool {
        releaseHogCalls += 1
        if let s = snapshot {
            snapshot = OutputFormatSnapshot(
                deviceID: s.deviceID,
                deviceUID: s.deviceUID,
                deviceName: s.deviceName,
                nominalSampleRate: s.nominalSampleRate,
                bitDepth: s.bitDepth,
                isHoggedBySelf: false,
                isVirtualOrAggregate: s.isVirtualOrAggregate,
                isBluetooth: s.isBluetooth,
                isDSDOrDoPActive: s.isDSDOrDoPActive
            )
        }
        return true
    }

    func resetPhysicalFormatToStandardPCM(on deviceID: AudioDeviceID, preferredBitDepth: Int?) async throws {
        resetPCMCalls += 1
        if let s = snapshot {
            snapshot = OutputFormatSnapshot(
                deviceID: s.deviceID,
                deviceUID: s.deviceUID,
                deviceName: s.deviceName,
                nominalSampleRate: s.nominalSampleRate,
                bitDepth: preferredBitDepth ?? s.bitDepth,
                isHoggedBySelf: s.isHoggedBySelf,
                isVirtualOrAggregate: s.isVirtualOrAggregate,
                isBluetooth: s.isBluetooth,
                isDSDOrDoPActive: false
            )
        }
    }

    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID, preferredBitDepth: Int?) async throws {
        appliedRates.append((rate, preferredBitDepth))
        if let s = snapshot {
            snapshot = OutputFormatSnapshot(
                deviceID: s.deviceID,
                deviceUID: s.deviceUID,
                deviceName: s.deviceName,
                nominalSampleRate: rate,
                bitDepth: preferredBitDepth ?? s.bitDepth,
                isHoggedBySelf: s.isHoggedBySelf,
                isVirtualOrAggregate: s.isVirtualOrAggregate,
                isBluetooth: s.isBluetooth,
                isDSDOrDoPActive: s.isDSDOrDoPActive
            )
        }
    }

    func isDeviceHoggedByAnotherProcess(_ deviceID: AudioDeviceID) async -> Bool { hoggedByOther }
}

actor MockLocalPlayback: LocalPlaybackControlling {
    var locallyPlaying: Bool = false
    var macSoundOutputActive: Bool = false

    private(set) var pauseAndSuspendCalls: Int = 0
    private(set) var visualizerSuspendedStates: [Bool] = []
    private(set) var publishedStatuses: [ExternalSessionStatus?] = []

    var isLocallyPlaying: Bool { locallyPlaying }
    var isMacSoundOutputActive: Bool { macSoundOutputActive }

    func setLocallyPlaying(_ value: Bool) { locallyPlaying = value }
    func setMacSoundOutputActive(_ value: Bool) { macSoundOutputActive = value }

    func pauseLocalPlaybackAndSuspendEngine() async {
        pauseAndSuspendCalls += 1
        locallyPlaying = false
    }

    func setVisualizerSuspended(_ suspended: Bool) async {
        visualizerSuspendedStates.append(suspended)
    }

    func publishExternalSessionStatus(_ status: ExternalSessionStatus?) async {
        publishedStatuses.append(status)
    }
}

actor MockSniffer: LogSniffing {
    private(set) var isRunning: Bool = false
    private(set) var startCalls: Int = 0
    private(set) var stopCalls: Int = 0
    private(set) var lastScope: SniffingScope?

    var runningPID: Int32? { isRunning ? 4242 : nil }

    func start(scope: SniffingScope, onEvent: @escaping @Sendable (ArbiterEvent) -> Void) async {
        isRunning = true
        startCalls += 1
        lastScope = scope
    }

    func stop() async {
        if isRunning { isRunning = false }
        stopCalls += 1
    }

    nonisolated func terminateSynchronously() {}
}

actor MockProcessQuery: ExternalProcessQuerying {
    var sources: [ExternalAudioSource] = []
    func setSources(_ s: [ExternalAudioSource]) { sources = s }
    func activeTrackedOutputSources() async -> [ExternalAudioSource] { sources }
}

actor MockExternalController: ExternalAppControlling {
    private(set) var pausedBundleIDs: [String] = []
    func pauseExternalAppIfSupported(bundleID: String) async {
        pausedBundleIDs.append(bundleID)
    }
}

// MARK: - Tests

@Suite("AudioArbiter")
struct AudioArbiterTests {
    private func fastConfig() -> ArbitrationConfig {
        ArbitrationConfig(
            isEnabled: true,
            localPauseReleaseDelayMs: 20,
            postReleaseSettleDelayMs: 10,
            snifferIdleTimeoutSec: 0,
            autoPauseExternalOnLocalPlay: true
        )
    }

    private func usbDACSnapshot(rate: Double = 192_000, hoggedBySelf: Bool = true, isDoP: Bool = false) -> OutputFormatSnapshot {
        OutputFormatSnapshot(
            deviceID: 101,
            deviceUID: "USB-DAC-1",
            deviceName: "FiiO K11",
            nominalSampleRate: rate,
            bitDepth: 24,
            isHoggedBySelf: hoggedBySelf,
            isVirtualOrAggregate: false,
            isBluetooth: false,
            isDSDOrDoPActive: isDoP
        )
    }

    @Test("Local 192kHz exclusive -> Apple Music 96kHz takeover pauses local, releases hog, starts sniffer, switches DAC")
    func localExclusiveToAppleMusicTakeover() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 192_000, hoggedBySelf: true, isDoP: false))
        let local = MockLocalPlayback()
        await local.setLocallyPlaying(true)
        let sniffer = MockSniffer()
        let query = MockProcessQuery()
        let external = MockExternalController()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query,
            externalController: external
        )
        await arbiter.setSnifferEventSink { _ in }

        await arbiter.handle(.localPlaybackWillStart)
        #expect(await arbiter.state == .localExclusive)

        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.apple.Music", appName: "Apple Music"))

        #expect(await local.pauseAndSuspendCalls == 1)
        #expect(await device.releaseHogCalls == 1)
        #expect(await device.resetPCMCalls == 0)
        #expect(await sniffer.isRunning == true)
        #expect(await arbiter.state == .externalSniffing(bundleID: "com.apple.Music", lastAppliedRate: nil))

        await arbiter.handle(.snifferDetectedSampleRate(rate: 96_000, bitDepth: 24))
        let applied = await device.appliedRates
        #expect(applied.count == 1)
        #expect(applied.first?.rate == 96_000)
        #expect(await arbiter.state == .externalSniffing(bundleID: "com.apple.Music", lastAppliedRate: 96_000))

        // Same-rate dedup: second 96 kHz / 24-bit detection must not re-write HAL.
        await arbiter.handle(.snifferDetectedSampleRate(rate: 96_000, bitDepth: 24))
        #expect(await device.appliedRates.count == 1)
    }

    @Test("Local DoP -> Apple Music resets physical format to standard PCM")
    func localDoPResetsPhysicalFormat() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 176_400, hoggedBySelf: true, isDoP: true))
        let local = MockLocalPlayback()
        await local.setLocallyPlaying(true)
        let sniffer = MockSniffer()
        let query = MockProcessQuery()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query
        )
        await arbiter.setSnifferEventSink { _ in }

        await arbiter.handle(.localPlaybackWillStart)
        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.apple.Music", appName: "Apple Music"))

        #expect(await device.releaseHogCalls == 1)
        #expect(await device.resetPCMCalls == 1)
    }

    @Test("Untracked app (e.g. WeChat notification) is completely ignored during local exclusive playback")
    func untrackedAppIgnored() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 96_000, hoggedBySelf: true))
        let local = MockLocalPlayback()
        await local.setLocallyPlaying(true)
        let sniffer = MockSniffer()
        let query = MockProcessQuery()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query
        )

        await arbiter.handle(.localPlaybackWillStart)
        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.tencent.xinWeChat", appName: "WeChat"))

        #expect(await arbiter.state == .localExclusive)
        #expect(await local.pauseAndSuspendCalls == 0)
        #expect(await device.releaseHogCalls == 0)
        #expect(await sniffer.isRunning == false)
    }

    @Test("Apple Music playing -> Local playback starts: stops sniffer immediately and auto-pauses Apple Music")
    func appleMusicToLocalStart() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 96_000, hoggedBySelf: false))
        let local = MockLocalPlayback()
        let sniffer = MockSniffer()
        let query = MockProcessQuery()
        let external = MockExternalController()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query,
            externalController: external
        )
        await arbiter.setSnifferEventSink { _ in }

        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.apple.Music", appName: "Apple Music"))
        #expect(await sniffer.isRunning == true)

        await arbiter.handle(.localPlaybackWillStart)
        #expect(await arbiter.state == .localExclusive)
        #expect(await sniffer.isRunning == false)

        // Allow async external pause task to complete.
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await external.pausedBundleIDs == ["com.apple.Music"])
    }

    @Test("Exclusive passthrough app (Qobuz) yields immediately without sniffing or touching CoreAudio")
    func passthroughAppYieldsCleanly() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 96_000, hoggedBySelf: false))
        let local = MockLocalPlayback()
        let sniffer = MockSniffer()
        let query = MockProcessQuery()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query
        )

        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.qobuz.QobuzDesktop", appName: "Qobuz"))

        #expect(await arbiter.state == .externalFixedOrPassthrough(bundleID: "com.qobuz.QobuzDesktop", passthrough: true))
        #expect(await sniffer.isRunning == false)
        #expect(await device.appliedRates.isEmpty)
    }

    @Test("Mac Sound Output active triggers bypass without taking over DAC")
    func macSoundOutputBypass() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 48_000, hoggedBySelf: false))
        let local = MockLocalPlayback()
        await local.setMacSoundOutputActive(true)
        let sniffer = MockSniffer()
        let query = MockProcessQuery()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query
        )

        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.apple.Music", appName: "Apple Music"))

        #expect(await arbiter.state == .idle)
        #expect(await sniffer.isRunning == false)
        #expect(await arbiter.diagnostics.bypassReason == "Mac Sound Output active")
    }

    @Test("System sleep terminates sniffer and transitions to idle")
    func systemSleepStopsSniffer() async {
        let device = MockDeviceController(snapshot: usbDACSnapshot(rate: 96_000, hoggedBySelf: false))
        let local = MockLocalPlayback()
        let sniffer = MockSniffer()
        let query = MockProcessQuery()

        let arbiter = AudioArbiter(
            config: fastConfig(),
            deviceController: device,
            localPlayback: local,
            sniffer: sniffer,
            processQuery: query
        )
        await arbiter.setSnifferEventSink { _ in }

        await arbiter.handle(.externalPlaybackIntent(bundleID: "com.apple.Music", appName: "Apple Music"))
        #expect(await sniffer.isRunning == true)

        await arbiter.handle(.systemWillSleep)
        #expect(await sniffer.isRunning == false)
        #expect(await arbiter.state == .idle)
    }
}
