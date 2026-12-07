//
// Vespertine: single-process serial Swift actor state machine for CoreAudio DAC arbitration.
// Eliminates dual-process CoreAudio races between Vespertine exclusive playback and external sources.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import CoreAudio
import Foundation
import os

public actor AudioArbiter {
    private static let logger = Logger(subsystem: "org.szeremeta.vespertine.player", category: "arbitration")

    public private(set) var state: ArbiterState = .idle
    public private(set) var config: ArbitrationConfig
    public private(set) var diagnostics: ArbiterDiagnostics = ArbiterDiagnostics()

    private let deviceController: any AudioDeviceControlling
    private let localPlayback: any LocalPlaybackControlling
    private let sniffer: any LogSniffing
    private let processQuery: any ExternalProcessQuerying
    private let externalController: any ExternalAppControlling
    private let onDiagnosticsChanged: (@Sendable (ArbiterDiagnostics) -> Void)?

    private var activeAppNames: [String: String] = [:]
    private var localPauseReleaseTask: Task<Void, Never>?
    private var snifferIdleTask: Task<Void, Never>?
    private var snifferEventHandler: (@Sendable (ArbiterEvent) -> Void)?

    public init(
        config: ArbitrationConfig = ArbitrationConfig(),
        deviceController: any AudioDeviceControlling,
        localPlayback: any LocalPlaybackControlling,
        sniffer: any LogSniffing,
        processQuery: any ExternalProcessQuerying,
        externalController: any ExternalAppControlling = AppleScriptExternalAppController(),
        onDiagnosticsChanged: (@Sendable (ArbiterDiagnostics) -> Void)? = nil
    ) {
        self.config = config
        self.deviceController = deviceController
        self.localPlayback = localPlayback
        self.sniffer = sniffer
        self.processQuery = processQuery
        self.externalController = externalController
        self.onDiagnosticsChanged = onDiagnosticsChanged
    }

    public func setSnifferEventSink(_ sink: @escaping @Sendable (ArbiterEvent) -> Void) {
        self.snifferEventHandler = sink
    }

    /// Processes a single event serially inside the actor.
    public func handle(_ event: ArbiterEvent) async {
        switch event {
        case .configUpdated(let newConfig):
            await handleConfigUpdated(newConfig)
            return

        case .systemWillSleep:
            await handleSystemWillSleep()
            return

        case .systemDidWake:
            await handleSystemDidWake()
            return

        case .defaultDeviceChanged:
            await handleDefaultDeviceChanged()
            return

        case .localPlaybackWillStart:
            await handleLocalPlaybackWillStart()
            return

        case .localPlaybackPausedOrStopped:
            await handleLocalPlaybackPausedOrStopped()
            return

        default:
            break
        }

        guard config.isEnabled else { return }

        switch event {
        case .externalPlaybackIntent(let bundleID, let appName):
            await handleExternalPlaybackIntent(bundleID: bundleID, appName: appName)

        case .externalPlaybackStopped(let bundleID):
            await handleExternalPlaybackStopped(bundleID: bundleID)

        case .externalAppTerminated(let bundleID):
            await handleExternalAppTerminated(bundleID: bundleID)

        case .snifferDetectedSampleRate(let rate, let bitDepth):
            await handleSnifferDetectedSampleRate(rate: rate, bitDepth: bitDepth)

        case .snifferRedactionDetected:
            diagnostics.redactionDetected = true
            await emitDiagnostics()

        case .deviceFormatChanged(_, let nominalRate):
            await handleDeviceFormatChanged(nominalRate: nominalRate)

        case .deviceHogOwnerChanged(_, let ownerPID):
            await handleDeviceHogOwnerChanged(ownerPID: ownerPID)

        case .configUpdated, .systemWillSleep, .systemDidWake, .defaultDeviceChanged,
             .localPlaybackWillStart, .localPlaybackPausedOrStopped:
            break
        }
    }

    /// Gracefully shuts down timers and sniffer.
    public func shutdown() async {
        cancelTimers()
        await sniffer.stop()
        state = .idle
        diagnostics = ArbiterDiagnostics(state: .idle)
        await localPlayback.publishExternalSessionStatus(nil)
        await emitDiagnostics()
    }

    // MARK: - Event handlers

    private func handleConfigUpdated(_ newConfig: ArbitrationConfig) async {
        let wasEnabled = config.isEnabled
        config = newConfig

        if !newConfig.isEnabled {
            cancelTimers()
            await sniffer.stop()
            if !state.isLocalExclusive {
                state = .idle
                await localPlayback.publishExternalSessionStatus(nil)
            }
            diagnostics.bypassReason = nil
            await emitDiagnostics()
            return
        }

        if !wasEnabled && newConfig.isEnabled {
            if await localPlayback.isLocallyPlaying {
                state = .localExclusive
                await emitDiagnostics()
            } else {
                await reconcileExternalFromActiveProcesses()
            }
            return
        }

        // If currently in an external state, re-evaluate sniffing vs passthrough vs untracked.
        if let bundleID = state.activeExternalBundleID {
            if !newConfig.isTracked(bundleID) {
                await sniffer.stop()
                state = .idle
                await localPlayback.publishExternalSessionStatus(nil)
                await emitDiagnostics()
            } else {
                await enterExternalState(for: bundleID, appName: activeAppNames[bundleID])
            }
        }
    }

    private func handleLocalPlaybackWillStart() async {
        cancelTimers()
        let previousExternalBundleID = state.activeExternalBundleID

        // Immediately tear down log sniffer; local playback never runs log stream.
        await sniffer.stop()
        await localPlayback.setVisualizerSuspended(false)
        await localPlayback.publishExternalSessionStatus(nil)

        state = .localExclusive
        diagnostics.bypassReason = nil
        diagnostics.activeAppName = nil
        await emitDiagnostics()

        // Optionally auto-pause external player (Apple Music / Spotify) asynchronously.
        if config.isEnabled, config.autoPauseExternalOnLocalPlay, let extID = previousExternalBundleID {
            let controller = externalController
            Task(priority: .utility) {
                await controller.pauseExternalAppIfSupported(bundleID: extID)
            }
        }
    }

    private func handleLocalPlaybackPausedOrStopped() async {
        guard state == .localExclusive else { return }
        // Do not keep extending the debounce window if a pause release timer is already scheduled.
        guard localPauseReleaseTask == nil else { return }

        let delayMs = max(0, config.localPauseReleaseDelayMs)
        localPauseReleaseTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }
            await self?.finishLocalPauseRelease()
        }
    }

    private func finishLocalPauseRelease() async {
        localPauseReleaseTask = nil
        guard state == .localExclusive else { return }

        // Double-check local playback did not resume during the debounce window.
        if await localPlayback.isLocallyPlaying {
            return
        }

        await localPlayback.setVisualizerSuspended(true)

        if let snapshot = await deviceController.currentTargetDevice() {
            if snapshot.isHoggedBySelf {
                _ = try? await deviceController.releaseHogModeIfHeld(on: snapshot.deviceID)
            }
            if snapshot.isDSDOrDoPActive {
                try? await deviceController.resetPhysicalFormatToStandardPCM(
                    on: snapshot.deviceID,
                    preferredBitDepth: config.preferredBitDepth
                )
            }
        }

        guard config.isEnabled else {
            state = .idle
            await emitDiagnostics()
            return
        }

        await reconcileExternalFromActiveProcesses()
    }

    private func handleExternalPlaybackIntent(bundleID: String, appName: String?) async {
        guard config.isTracked(bundleID) else { return }
        if let appName, !appName.isEmpty {
            activeAppNames[bundleID] = appName
        }
        let resolvedName = activeAppNames[bundleID] ?? CoreAudioProcessWatcher.fallbackAppName(for: bundleID)

        // Check Mac Sound Output / virtual / aggregate / Bluetooth bypass conditions.
        if let bypassReason = await checkBypassReason() {
            snifferIdleTask?.cancel()
            snifferIdleTask = nil
            await sniffer.stop()
            if !state.isLocalExclusive { state = .idle }
            diagnostics.bypassReason = bypassReason
            await localPlayback.publishExternalSessionStatus(ExternalSessionStatus(
                bundleID: bundleID,
                appName: resolvedName,
                isBypassed: true,
                bypassReason: bypassReason
            ))
            await emitDiagnostics()
            return
        }
        diagnostics.bypassReason = nil

        // Cancel any pending idle teardown.
        snifferIdleTask?.cancel()
        snifferIdleTask = nil

        switch state {
        case .releasingToExternal:
            // Atomic handover already in progress; ignore re-entrant intents.
            return

        case .localExclusive:
            // Atomic handover barrier: cancel local pause debounce -> pause local -> release hog -> reset PCM -> settle.
            localPauseReleaseTask?.cancel()
            localPauseReleaseTask = nil

            state = .releasingToExternal(targetBundleID: bundleID)
            diagnostics.activeAppName = resolvedName
            await emitDiagnostics()

            await localPlayback.setVisualizerSuspended(true)
            let preSnapshot = await deviceController.currentTargetDevice()
            await localPlayback.pauseLocalPlaybackAndSuspendEngine()

            let resolvedSnapshot: OutputFormatSnapshot?
            if let preSnapshot {
                resolvedSnapshot = preSnapshot
            } else {
                resolvedSnapshot = await deviceController.currentTargetDevice()
            }
            if let snapshot = resolvedSnapshot {
                if snapshot.isHoggedBySelf {
                    _ = try? await deviceController.releaseHogModeIfHeld(on: snapshot.deviceID)
                }
                if snapshot.isDSDOrDoPActive {
                    try? await deviceController.resetPhysicalFormatToStandardPCM(
                        on: snapshot.deviceID,
                        preferredBitDepth: config.preferredBitDepth
                    )
                }
            }

            let settleMs = max(0, config.postReleaseSettleDelayMs)
            if settleMs > 0 {
                try? await Task.sleep(for: .milliseconds(settleMs))
            }

            // Guard: if local playback restarted while we were settling, abort external transition.
            guard case .releasingToExternal(let target) = state, target == bundleID else { return }
            await enterExternalState(for: bundleID, appName: resolvedName)

        case .idle, .externalSniffing, .externalFixedOrPassthrough:
            // If local playback is actually active (e.g. state lagged), do not override without handover.
            if await localPlayback.isLocallyPlaying {
                state = .localExclusive
                await handleExternalPlaybackIntent(bundleID: bundleID, appName: resolvedName)
                return
            }
            await enterExternalState(for: bundleID, appName: resolvedName)
        }
    }

    private func enterExternalState(for bundleID: String, appName: String?) async {
        let resolvedName = appName ?? activeAppNames[bundleID] ?? CoreAudioProcessWatcher.fallbackAppName(for: bundleID)
        diagnostics.activeAppName = resolvedName

        if config.isPassthrough(bundleID) {
            await sniffer.stop()
            state = .externalFixedOrPassthrough(bundleID: bundleID, passthrough: true)
            await localPlayback.publishExternalSessionStatus(ExternalSessionStatus(
                bundleID: bundleID,
                appName: resolvedName,
                isPassthrough: true
            ))
            await emitDiagnostics()
            return
        }

        if config.shouldSniff(bundleID) {
            let previousRate: Double?
            if case .externalSniffing(let existingID, let rate) = state, existingID == bundleID {
                previousRate = rate
            } else {
                previousRate = nil
            }
            state = .externalSniffing(bundleID: bundleID, lastAppliedRate: previousRate)
            if let sink = snifferEventHandler {
                await sniffer.start(scope: config.sniffingScope, onEvent: sink)
            }
            let currentSnapshot = await deviceController.currentTargetDevice()
            let displayedRate = previousRate ?? currentSnapshot?.nominalSampleRate
            await localPlayback.publishExternalSessionStatus(ExternalSessionStatus(
                bundleID: bundleID,
                appName: resolvedName,
                sampleRate: displayedRate,
                bitDepth: currentSnapshot?.bitDepth
            ))
            await emitDiagnostics()
            return
        }

        // Non-sniffed whitelisted app: stop sniffer and apply fallback baseline sample rate once.
        await sniffer.stop()
        state = .externalFixedOrPassthrough(bundleID: bundleID, passthrough: false)
        await applySampleRateIfNeeded(targetRate: config.fallbackBaselineSampleRate, bitDepth: config.preferredBitDepth, bundleID: bundleID, appName: resolvedName)
        await emitDiagnostics()
    }

    private func handleSnifferDetectedSampleRate(rate: Double, bitDepth: Int?) async {
        guard case .externalSniffing(let bundleID, _) = state else { return }

        // In .allWhitelisted mode, ensure no passthrough app is simultaneously active.
        if config.sniffingScope == .allWhitelisted {
            let active = await processQuery.activeTrackedOutputSources()
            if active.contains(where: { config.isPassthrough($0.bundleID) }) {
                return
            }
        }

        let resolvedName = activeAppNames[bundleID] ?? CoreAudioProcessWatcher.fallbackAppName(for: bundleID)
        let effectiveBitDepth = bitDepth ?? config.preferredBitDepth
        if let appliedRate = await applySampleRateIfNeeded(targetRate: rate, bitDepth: effectiveBitDepth, bundleID: bundleID, appName: resolvedName) {
            state = .externalSniffing(bundleID: bundleID, lastAppliedRate: appliedRate)
        }
        await emitDiagnostics()
    }

    @discardableResult
    private func applySampleRateIfNeeded(
        targetRate: Double,
        bitDepth: Int?,
        bundleID: String,
        appName: String
    ) async -> Double? {
        guard let snapshot = await deviceController.currentTargetDevice() else { return nil }
        if snapshot.isVirtualOrAggregate || snapshot.isBluetooth { return nil }

        // Never touch CoreAudio if another process holds Hog Mode.
        if await deviceController.isDeviceHoggedByAnotherProcess(snapshot.deviceID) {
            return nil
        }

        let supported = await deviceController.supportedSampleRates(for: snapshot.deviceID)
        guard let matchedRate = SampleRateMatcher.bestSupportedRate(for: targetRate, supported: supported) else {
            return nil
        }

        let needsRateChange = abs(snapshot.nominalSampleRate - matchedRate) >= 0.5
        // Built-in outputs (Mac 3.5mm headphone jack / speakers) only expose 32-bit float streams;
        // comparing bitDepth (e.g. 32 vs 24) would defeat same-rate deduplication on every log line.
        let effectiveBitDepth = snapshot.isBuiltIn ? nil : bitDepth
        let needsBitDepthChange: Bool
        if let preferred = effectiveBitDepth, let currentDepth = snapshot.bitDepth {
            needsBitDepthChange = currentDepth != preferred
        } else {
            needsBitDepthChange = false
        }

        if needsRateChange || needsBitDepthChange {
            do {
                try await deviceController.setNominalSampleRate(matchedRate, on: snapshot.deviceID, preferredBitDepth: effectiveBitDepth)
            } catch {
                Self.logger.error("Failed to switch sample rate to \(matchedRate) Hz: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }

        let updatedDepth = effectiveBitDepth ?? snapshot.bitDepth
        diagnostics.currentSampleRate = matchedRate
        diagnostics.currentBitDepth = updatedDepth
        await localPlayback.publishExternalSessionStatus(ExternalSessionStatus(
            bundleID: bundleID,
            appName: appName,
            sampleRate: matchedRate,
            bitDepth: updatedDepth
        ))
        return matchedRate
    }

    private func handleExternalPlaybackStopped(bundleID: String) async {
        guard state.activeExternalBundleID == bundleID else { return }

        snifferIdleTask?.cancel()
        let timeoutSec = max(0, config.snifferIdleTimeoutSec)
        snifferIdleTask = Task { [weak self] in
            if timeoutSec > 0 {
                try? await Task.sleep(for: .seconds(timeoutSec))
            }
            guard !Task.isCancelled else { return }
            await self?.finishExternalIdleTimeout(stoppedBundleID: bundleID)
        }
    }

    private func finishExternalIdleTimeout(stoppedBundleID: String) async {
        snifferIdleTask = nil
        guard state.activeExternalBundleID == stoppedBundleID else { return }

        let active = await processQuery.activeTrackedOutputSources()
        if let other = active.first(where: { $0.bundleID != stoppedBundleID }) {
            await enterExternalState(for: other.bundleID, appName: other.displayName)
            return
        }
        if active.contains(where: { $0.bundleID == stoppedBundleID }) {
            // Still actively producing audio.
            return
        }

        await sniffer.stop()
        state = .idle
        diagnostics.activeAppName = nil
        await localPlayback.publishExternalSessionStatus(nil)
        await emitDiagnostics()
    }

    private func handleExternalAppTerminated(bundleID: String) async {
        guard state.activeExternalBundleID == bundleID else { return }
        snifferIdleTask?.cancel()
        snifferIdleTask = nil
        await sniffer.stop()
        await reconcileExternalFromActiveProcesses(excluding: bundleID)
    }

    private func handleSystemWillSleep() async {
        cancelTimers()
        await sniffer.stop()
        if !state.isLocalExclusive {
            state = .idle
            diagnostics.activeAppName = nil
            await localPlayback.publishExternalSessionStatus(nil)
        }
        await emitDiagnostics()
    }

    private func handleSystemDidWake() async {
        if await localPlayback.isLocallyPlaying {
            state = .localExclusive
            await emitDiagnostics()
        } else if config.isEnabled {
            await reconcileExternalFromActiveProcesses()
        }
    }

    private func handleDefaultDeviceChanged() async {
        if case .releasingToExternal = state { return }
        if !state.isLocalExclusive {
            await sniffer.stop()
            state = .idle
            diagnostics.activeAppName = nil
            await localPlayback.publishExternalSessionStatus(nil)
            if config.isEnabled {
                await reconcileExternalFromActiveProcesses()
            } else {
                await emitDiagnostics()
            }
        }
    }

    private func handleDeviceFormatChanged(nominalRate: Double) async {
        guard nominalRate > 0 else { return }
        diagnostics.currentSampleRate = nominalRate
        if let bundleID = state.activeExternalBundleID {
            let name = activeAppNames[bundleID] ?? CoreAudioProcessWatcher.fallbackAppName(for: bundleID)
            let isPassthrough: Bool
            if case .externalFixedOrPassthrough(_, let pt) = state {
                isPassthrough = pt
            } else {
                isPassthrough = false
            }
            await localPlayback.publishExternalSessionStatus(ExternalSessionStatus(
                bundleID: bundleID,
                appName: name,
                sampleRate: nominalRate,
                bitDepth: diagnostics.currentBitDepth,
                isPassthrough: isPassthrough
            ))
        }
        await emitDiagnostics()
    }

    private func handleDeviceHogOwnerChanged(ownerPID: pid_t) async {
        // When a third-party exclusive passthrough player releases hog mode, re-evaluate active sources.
        if ownerPID == -1, case .externalFixedOrPassthrough(_, true) = state {
            await reconcileExternalFromActiveProcesses()
        }
    }

    // MARK: - Helpers

    private func reconcileExternalFromActiveProcesses(excluding excludedBundleID: String? = nil) async {
        let active = await processQuery.activeTrackedOutputSources()
            .filter { $0.bundleID != excludedBundleID }

        // Prefer exclusive passthrough apps if active so we immediately yield.
        if let passthrough = active.first(where: { config.isPassthrough($0.bundleID) }) {
            await enterExternalState(for: passthrough.bundleID, appName: passthrough.displayName)
            return
        }
        if let first = active.first {
            await enterExternalState(for: first.bundleID, appName: first.displayName)
            return
        }

        await sniffer.stop()
        state = .idle
        diagnostics.activeAppName = nil
        await localPlayback.publishExternalSessionStatus(nil)
        await emitDiagnostics()
    }

    private func checkBypassReason() async -> String? {
        if await localPlayback.isMacSoundOutputActive {
            return "Mac Sound Output active"
        }
        if let snapshot = await deviceController.currentTargetDevice() {
            if snapshot.isVirtualOrAggregate {
                return "Virtual or aggregate output"
            }
            if snapshot.isBluetooth {
                return "Bluetooth output"
            }
        }
        return nil
    }

    private func cancelTimers() {
        localPauseReleaseTask?.cancel()
        localPauseReleaseTask = nil
        snifferIdleTask?.cancel()
        snifferIdleTask = nil
    }

    private func emitDiagnostics() async {
        diagnostics.state = state
        diagnostics.snifferPID = await sniffer.runningPID
        onDiagnosticsChanged?(diagnostics)
    }
}
