//
// Vespertine: zero-polling event radar combining DistributedNotificationCenter,
// CoreAudioProcessWatcher, and NSWorkspace notifications into a single AsyncStream<ArbiterEvent>.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import AppKit
import Foundation
import os

public protocol ExternalProcessQuerying: Sendable {
    func activeTrackedOutputSources() async -> [ExternalAudioSource]
}

extension CoreAudioProcessWatcher: ExternalProcessQuerying {}

/// Zero-polling event radar. Emits `ArbiterEvent` values from:
/// 1. `DistributedNotificationCenter` (`com.apple.Music.playerInfo`, `com.spotify.client.PlaybackStateChanged`)
/// 2. `CoreAudioProcessWatcher` (`kAudioHardwarePropertyProcessObjectList` + hardware listeners)
/// 3. `NSWorkspace` (`didTerminateApplicationNotification`, `willSleepNotification`, `didWakeNotification`)
public final class AudioEventMonitor: @unchecked Sendable {
    private static let appleMusicNotification = Notification.Name("com.apple.Music.playerInfo")
    private static let spotifyNotification = Notification.Name("com.spotify.client.PlaybackStateChanged")

    private struct ObserverToken: @unchecked Sendable {
        let raw: NSObjectProtocol
    }

    private struct State: Sendable {
        var continuation: AsyncStream<ArbiterEvent>.Continuation?
        var distributedObservers: [ObserverToken] = []
        var workspaceObservers: [ObserverToken] = []
        var isRunning: Bool = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let forwarder = OSAllocatedUnfairLock<(@Sendable (ArbiterEvent) -> Void)?>(initialState: nil)
    public let processWatcher: CoreAudioProcessWatcher

    public init(config: ArbitrationConfig) {
        let box = self.forwarder
        self.processWatcher = CoreAudioProcessWatcher(config: config) { event in
            let handler = box.withLock { $0 }
            handler?(event)
        }
        self.forwarder.withLock { handler in
            handler = { [weak self] event in
                self?.yield(event)
            }
        }
    }

    deinit {
        stop()
    }

    public func updateConfig(_ config: ArbitrationConfig) {
        processWatcher.updateConfig(config)
    }

    public func resetAfterWake() {
        processWatcher.resetAndResync()
    }

    public func start() -> AsyncStream<ArbiterEvent> {
        stop()

        let stream = AsyncStream<ArbiterEvent>(bufferingPolicy: .bufferingNewest(128)) { continuation in
            state.withLock { s in
                s.continuation = continuation
                s.isRunning = true
            }
        }

        let distributed = DistributedNotificationCenter.default()
        let musicObs = ObserverToken(raw: distributed.addObserver(forName: Self.appleMusicNotification, object: nil, queue: nil) { [weak self] note in
            self?.handlePlayerBroadcast(note: note, bundleID: "com.apple.Music", appName: "Apple Music")
        })
        let spotifyObs = ObserverToken(raw: distributed.addObserver(forName: Self.spotifyNotification, object: nil, queue: nil) { [weak self] note in
            self?.handlePlayerBroadcast(note: note, bundleID: "com.spotify.client", appName: "Spotify")
        })

        let workspace = NSWorkspace.shared.notificationCenter
        let termObs = ObserverToken(raw: workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier else { return }
            self?.yield(.externalAppTerminated(bundleID: bundleID))
        })
        let sleepObs = ObserverToken(raw: workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.yield(.systemWillSleep)
        })
        let wakeObs = ObserverToken(raw: workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.processWatcher.resetAndResync()
            self?.yield(.systemDidWake)
        })

        state.withLock { s in
            s.distributedObservers = [musicObs, spotifyObs]
            s.workspaceObservers = [termObs, sleepObs, wakeObs]
        }

        processWatcher.start()
        return stream
    }

    public func stop() {
        processWatcher.stop()

        let (distributed, workspace, continuation) = state.withLock { s -> ([ObserverToken], [ObserverToken], AsyncStream<ArbiterEvent>.Continuation?) in
            let result = (s.distributedObservers, s.workspaceObservers, s.continuation)
            s.distributedObservers.removeAll()
            s.workspaceObservers.removeAll()
            s.continuation = nil
            s.isRunning = false
            return result
        }

        let dnc = DistributedNotificationCenter.default()
        for obs in distributed { dnc.removeObserver(obs.raw) }
        let ws = NSWorkspace.shared.notificationCenter
        for obs in workspace { ws.removeObserver(obs.raw) }
        continuation?.finish()
    }

    private func yield(_ event: ArbiterEvent) {
        let continuation = state.withLock { $0.continuation }
        continuation?.yield(event)
    }

    private func handlePlayerBroadcast(note: Notification, bundleID: String, appName: String) {
        guard let rawState = note.userInfo?["Player State"] as? String else { return }
        switch rawState {
        case "Playing":
            yield(.externalPlaybackIntent(bundleID: bundleID, appName: appName))
        case "Paused", "Stopped":
            yield(.externalPlaybackStopped(bundleID: bundleID))
        default:
            break
        }
    }
}
