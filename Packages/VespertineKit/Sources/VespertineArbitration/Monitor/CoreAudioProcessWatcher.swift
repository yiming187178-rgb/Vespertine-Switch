//
// Vespertine: zero-polling macOS 14.2+ CoreAudio ProcessObjectList and hardware device watcher.
// Only attaches `kAudioProcessPropertyIsRunningOutput` listeners to whitelisted or passthrough apps,
// isolating system alerts and messaging notifications at the source.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import AppKit
import CoreAudio
import Foundation
import os

/// Watches CoreAudio process objects (macOS 14.2+) and output device properties via HAL callbacks.
/// Strictly zero-polling: no timers. All mutable state is confined to the serial `queue`.
public final class CoreAudioProcessWatcher: @unchecked Sendable {
    private static let logger = Logger(subsystem: "org.szeremeta.vespertine.player", category: "arbitration-watcher")

    private struct WatchedProcess {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String
        let appName: String?
        let listener: AudioObjectPropertyListenerBlock
        var isRunningOutput: Bool
    }

    private let queue = DispatchQueue(label: "org.szeremeta.vespertine.arbitration.process-watcher", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let emit: @Sendable (ArbiterEvent) -> Void

    // Queue-confined state (accessed exclusively on `queue`).
    private var config: ArbitrationConfig
    private var watchedProcesses: [AudioObjectID: WatchedProcess] = [:]
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var watchedDeviceID: AudioObjectID?
    private var deviceRateListener: AudioObjectPropertyListenerBlock?
    private var deviceHogListener: AudioObjectPropertyListenerBlock?
    private var isStarted: Bool = false

    public init(config: ArbitrationConfig, onEvent: @escaping @Sendable (ArbiterEvent) -> Void) {
        self.config = config
        self.emit = onEvent
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync {
                stopOnQueue()
            }
        }
    }

    public func updateConfig(_ config: ArbitrationConfig) {
        queue.async { [weak self] in
            guard let self else { return }
            self.config = config
            if self.isStarted {
                self.reconcileProcessListOnQueue()
            }
        }
    }

    /// Resets process listener caches and re-syncs device watchers (called after sleep/wake).
    public func resetAndResync() {
        queue.async { [weak self] in
            guard let self else { return }
            self.removeAllProcessListenersOnQueue()
            self.reconcileProcessListOnQueue()
            self.attachDefaultDeviceWatchersOnQueue()
        }
    }

    /// Returns currently outputting external processes that match the whitelist or passthrough list.
    public func activeTrackedOutputSources() async -> [ExternalAudioSource] {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                let currentConfig = self.config
                let me = getpid()
                let processes = Self.readProcessObjectList()
                var active: [ExternalAudioSource] = []

                for obj in processes {
                    guard let pid = Self.readPID(obj), pid != me,
                          let bundleID = Self.readBundleID(obj),
                          currentConfig.isTracked(bundleID),
                          Self.readIsRunningOutput(obj) else { continue }
                    let name = Self.displayName(for: pid, bundleID: bundleID)
                    active.append(ExternalAudioSource(bundleID: bundleID, displayName: name, pid: pid))
                }
                continuation.resume(returning: active)
            }
        }
    }

    // MARK: - Queue-confined implementation

    private func startOnQueue() {
        guard !isStarted else { return }
        isStarted = true

        // 1. Watch kAudioHardwarePropertyProcessObjectList
        var procListAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let procBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.reconcileProcessListOnQueue()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &procListAddr, queue, procBlock) == noErr {
            processListListener = procBlock
        }

        // 2. Watch kAudioHardwarePropertyDefaultOutputDevice
        var defDevAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultDeviceChangedOnQueue()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defDevAddr, queue, defBlock) == noErr {
            defaultDeviceListener = defBlock
        }

        reconcileProcessListOnQueue()
        attachDefaultDeviceWatchersOnQueue()
    }

    private func stopOnQueue() {
        guard isStarted else { return }
        isStarted = false

        if let procBlock = processListListener {
            processListListener = nil
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, procBlock)
        }

        if let defBlock = defaultDeviceListener {
            defaultDeviceListener = nil
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, defBlock)
        }

        removeAllProcessListenersOnQueue()
        detachDeviceWatchersOnQueue()
    }

    private func reconcileProcessListOnQueue() {
        let me = getpid()
        let currentObjects = Set(Self.readProcessObjectList())

        // Remove stale or no-longer-tracked process listeners.
        var toRemove: [WatchedProcess] = []
        for (objID, watched) in watchedProcesses {
            if !currentObjects.contains(objID) || !config.isTracked(watched.bundleID) {
                toRemove.append(watched)
                watchedProcesses.removeValue(forKey: objID)
            }
        }

        for watched in toRemove {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(watched.objectID, &addr, queue, watched.listener)
            if watched.isRunningOutput {
                emit(.externalPlaybackStopped(bundleID: watched.bundleID))
            }
        }

        // Attach listeners ONLY for newly appearing processes in whitelist / passthrough list.
        for objID in currentObjects {
            if watchedProcesses[objID] != nil { continue }

            guard let pid = Self.readPID(objID), pid != me,
                  let bundleID = Self.readBundleID(objID),
                  config.isTracked(bundleID) else { continue }

            let appName = Self.displayName(for: pid, bundleID: bundleID)
            let isRunning = Self.readIsRunningOutput(objID)

            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.handleProcessOutputStateChangedOnQueue(objectID: objID)
            }
            if AudioObjectAddPropertyListenerBlock(objID, &addr, queue, listener) == noErr {
                watchedProcesses[objID] = WatchedProcess(
                    objectID: objID,
                    pid: pid,
                    bundleID: bundleID,
                    appName: appName,
                    listener: listener,
                    isRunningOutput: isRunning
                )
                if isRunning {
                    emit(.externalPlaybackIntent(bundleID: bundleID, appName: appName))
                }
            }
        }
    }

    private func handleProcessOutputStateChangedOnQueue(objectID: AudioObjectID) {
        guard var watched = watchedProcesses[objectID] else { return }
        let nowRunning = Self.readIsRunningOutput(objectID)
        guard watched.isRunningOutput != nowRunning else { return }
        watched.isRunningOutput = nowRunning
        watchedProcesses[objectID] = watched
        if nowRunning {
            emit(.externalPlaybackIntent(bundleID: watched.bundleID, appName: watched.appName))
        } else {
            emit(.externalPlaybackStopped(bundleID: watched.bundleID))
        }
    }

    private func removeAllProcessListenersOnQueue() {
        let all = Array(watchedProcesses.values)
        watchedProcesses.removeAll()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for watched in all {
            AudioObjectRemovePropertyListenerBlock(watched.objectID, &addr, queue, watched.listener)
        }
    }

    private func handleDefaultDeviceChangedOnQueue() {
        let newDevice = Self.readDefaultOutputDevice()
        attachDefaultDeviceWatchersOnQueue()
        emit(.defaultDeviceChanged(deviceID: newDevice))
    }

    private func attachDefaultDeviceWatchersOnQueue() {
        detachDeviceWatchersOnQueue()
        guard let deviceID = Self.readDefaultOutputDevice() else { return }

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let rateBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let rate = Self.readNominalSampleRate(deviceID)
            self.emit(.deviceFormatChanged(deviceID: deviceID, nominalSampleRate: rate))
        }
        let rateAdded = AudioObjectAddPropertyListenerBlock(deviceID, &rateAddr, queue, rateBlock) == noErr

        var hogAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let hogBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let owner = Self.readHogOwner(deviceID)
            self.emit(.deviceHogOwnerChanged(deviceID: deviceID, ownerPID: owner))
        }
        let hogAdded = AudioObjectAddPropertyListenerBlock(deviceID, &hogAddr, queue, hogBlock) == noErr

        watchedDeviceID = deviceID
        deviceRateListener = rateAdded ? rateBlock : nil
        deviceHogListener = hogAdded ? hogBlock : nil
    }

    private func detachDeviceWatchersOnQueue() {
        guard let deviceID = watchedDeviceID else { return }
        let rateBlock = deviceRateListener
        let hogBlock = deviceHogListener
        watchedDeviceID = nil
        deviceRateListener = nil
        deviceHogListener = nil

        if let rateBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, queue, rateBlock)
        }
        if let hogBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyHogMode,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(deviceID, &addr, queue, hogBlock)
        }
    }

    // MARK: - Minimal CoreAudio property readers for process objects

    private static func readProcessObjectList() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.stride
        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBytes { raw in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, raw.baseAddress!)
        }
        return status == noErr ? ids : []
    }

    private static func readPID(_ objectID: AudioObjectID) -> pid_t? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &pid) == noErr, pid > 0 else { return nil }
        return pid
    }

    private static func readBundleID(_ objectID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        let str = value.takeRetainedValue() as String
        return str.isEmpty ? nil : str
    }

    private static func readIsRunningOutput(_ objectID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    private static func readDefaultOutputDevice() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    private static func readNominalSampleRate(_ deviceID: AudioObjectID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else { return 0 }
        return rate
    }

    private static func readHogOwner(_ deviceID: AudioObjectID) -> pid_t {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var owner: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &owner) == noErr else { return -1 }
        return owner
    }

    private static func displayName(for pid: pid_t, bundleID: String) -> String {
        if let app = NSRunningApplication(processIdentifier: pid), let name = app.localizedName, !name.isEmpty {
            return name
        }
        return Self.fallbackAppName(for: bundleID)
    }

    public static func fallbackAppName(for bundleID: String) -> String {
        switch bundleID {
        case "com.apple.Music": return "Apple Music"
        case "com.spotify.client": return "Spotify"
        case "com.netease.163music": return "NetEase Music"
        case "com.google.Chrome": return "Google Chrome"
        case "com.apple.Safari": return "Safari"
        case "company.thebrowser.Browser": return "Arc"
        case "com.qobuz.QobuzDesktop": return "Qobuz"
        case "com.tidal.desktop": return "TIDAL"
        case "com.roon.Roon": return "Roon"
        case "com.audirvana.Audirvana-Studio": return "Audirvana Studio"
        default: return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        }
    }
}
