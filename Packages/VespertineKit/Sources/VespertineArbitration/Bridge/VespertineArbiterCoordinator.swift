//
// Vespertine: lifecycle coordinator wiring AudioEventMonitor, OnDemandLogSniffer, and AudioArbiter.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import os

public final class VespertineArbiterCoordinator: @unchecked Sendable {
    private let monitor: AudioEventMonitor
    private let sniffer: OnDemandLogSniffer
    public let arbiter: AudioArbiter

    private let taskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    public init(
        config: ArbitrationConfig,
        deviceController: any AudioDeviceControlling,
        localPlayback: any LocalPlaybackControlling,
        externalController: any ExternalAppControlling = AppleScriptExternalAppController(),
        onDiagnosticsChanged: (@Sendable (ArbiterDiagnostics) -> Void)? = nil
    ) {
        let monitor = AudioEventMonitor(config: config)
        let sniffer = OnDemandLogSniffer()
        self.monitor = monitor
        self.sniffer = sniffer
        self.arbiter = AudioArbiter(
            config: config,
            deviceController: deviceController,
            localPlayback: localPlayback,
            sniffer: sniffer,
            processQuery: monitor.processWatcher,
            externalController: externalController,
            onDiagnosticsChanged: onDiagnosticsChanged
        )
    }

    deinit {
        terminateSynchronously()
    }

    public func start() {
        let stream = monitor.start()
        let arbiter = self.arbiter

        let task = Task(priority: .utility) {
            await arbiter.setSnifferEventSink { event in
                Task(priority: .utility) {
                    await arbiter.handle(event)
                }
            }
            for await event in stream {
                if Task.isCancelled { break }
                await arbiter.handle(event)
            }
        }

        let previous = taskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = task
            return old
        }
        previous?.cancel()
    }

    public func stop() async {
        let task = taskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nil
            return old
        }
        task?.cancel()
        monitor.stop()
        await arbiter.shutdown()
    }

    /// Synchronous shutdown hook for `NSApplication.willTerminateNotification` / `QuitSequence`.
    /// Guarantees no orphaned `/usr/bin/log stream` child process survives app exit.
    public func terminateSynchronously() {
        let task = taskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nil
            return old
        }
        task?.cancel()
        monitor.stop()
        sniffer.terminateSynchronously()
    }

    public func updateConfig(_ config: ArbitrationConfig) {
        monitor.updateConfig(config)
        let arbiter = self.arbiter
        Task(priority: .utility) {
            await arbiter.handle(.configUpdated(config))
        }
    }

    public func notifyLocalPlaybackWillStart() {
        let arbiter = self.arbiter
        Task(priority: .utility) {
            await arbiter.handle(.localPlaybackWillStart)
        }
    }

    public func notifyLocalPlaybackPausedOrStopped() {
        let arbiter = self.arbiter
        Task(priority: .utility) {
            await arbiter.handle(.localPlaybackPausedOrStopped)
        }
    }
}
