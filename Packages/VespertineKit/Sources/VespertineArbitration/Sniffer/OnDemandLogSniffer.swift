//
// Vespertine: on-demand `/usr/bin/log stream` child-process sniffer with `.utility` QoS,
// 150ms debounce, and strict zombie-free SIGTERM -> SIGKILL termination.
//
// Process-based `log stream` approach informed by LosslessSwitcher (GPL-3.0, Vincent Neo)
// and community Issue #195, redesigned here for on-demand cold start/stop with zero polling.
//
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Darwin
import Foundation
import os

public protocol LogSniffing: Sendable {
    var runningPID: Int32? { get async }
    func start(scope: SniffingScope, onEvent: @escaping @Sendable (ArbiterEvent) -> Void) async
    func stop() async
    func terminateSynchronously()
}

/// Manages an on-demand `/usr/bin/log stream` subprocess.
/// Never runs while idle, during local exclusive playback, or during passthrough playback.
public actor OnDemandLogSniffer: LogSniffing {
    private static let logger = Logger(subsystem: "org.szeremeta.vespertine.player", category: "arbitration-sniffer")

    private struct ProcessBox: @unchecked Sendable {
        var process: Process?
        var readHandle: FileHandle?
    }

    /// Thread-safe handle so `terminateSynchronously()` can clean up from `applicationWillTerminate` without awaiting.
    private nonisolated let liveBox = OSAllocatedUnfairLock<ProcessBox>(initialState: ProcessBox())

    private var activeScope: SniffingScope?
    private var readerTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var pendingFormat: ParsedAudioFormat?
    private var redactionDetector = RedactionDetector()
    private let debounceMs: Int

    public init(debounceMs: Int = 150) {
        self.debounceMs = debounceMs
    }

    deinit {
        terminateSynchronously()
    }

    public var runningPID: Int32? {
        liveBox.withLock { box in
            guard let process = box.process, process.isRunning else { return nil }
            return process.processIdentifier
        }
    }

    public static func predicate(for scope: SniffingScope) -> String {
        switch scope {
        case .appleMusicOnly:
            return #"(process == "Music" OR process == "AMPLibraryAgent" OR process == "coreaudiod") AND (subsystem == "com.apple.music" OR subsystem == "com.apple.Music" OR subsystem == "com.apple.coremedia" OR subsystem == "com.apple.coreaudio") AND (eventMessage CONTAINS "sampleRate" OR eventMessage CONTAINS "SampleRate" OR eventMessage CONTAINS "mSampleRate" OR eventMessage CONTAINS "Creating AudioQueue" OR eventMessage CONTAINS "audioCapabilities" OR eventMessage CONTAINS "ACAppleLosslessDecoder" OR eventMessage CONTAINS "format")"#
        case .allWhitelisted:
            return #"(subsystem == "com.apple.music" OR subsystem == "com.apple.Music" OR subsystem == "com.apple.coremedia" OR subsystem == "com.apple.coreaudio" OR process == "coreaudiod") AND (eventMessage CONTAINS "sampleRate" OR eventMessage CONTAINS "SampleRate" OR eventMessage CONTAINS "mSampleRate" OR eventMessage CONTAINS "Creating AudioQueue" OR eventMessage CONTAINS "audioCapabilities" OR eventMessage CONTAINS "ACAppleLosslessDecoder" OR eventMessage CONTAINS "format")"#
        }
    }

    public func start(scope: SniffingScope, onEvent: @escaping @Sendable (ArbiterEvent) -> Void) async {
        // Reuse existing running sniffer if already started with the same scope.
        if activeScope == scope, runningPID != nil {
            return
        }
        await stop()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = [
            "stream",
            "--style", "compact",
            "--level", "debug",
            "--predicate", Self.predicate(for: scope),
        ]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        // Discard stderr directly to /dev/null so an unread stderr pipe can never fill its 64 KB buffer and deadlock `log stream`.
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility

        do {
            try process.run()
        } catch {
            Self.logger.error("Failed to launch /usr/bin/log stream: \(error.localizedDescription, privacy: .public)")
            try? stdoutPipe.fileHandleForReading.close()
            return
        }

        let readHandle = stdoutPipe.fileHandleForReading
        liveBox.withLock { box in
            box.process = process
            box.readHandle = readHandle
        }
        activeScope = scope
        redactionDetector.reset()

        Self.logger.debug("Started on-demand log sniffer (pid \(process.processIdentifier), scope \(scope.rawValue, privacy: .public))")

        readerTask = Task.detached(priority: .utility) { [weak self] in
            do {
                for try await line in readHandle.bytes.lines {
                    if Task.isCancelled { break }
                    await self?.handleLine(line, onEvent: onEvent)
                }
            } catch {
                // Pipe closed during normal stop() or process termination.
            }
        }
    }

    public func stop() async {
        debounceTask?.cancel()
        debounceTask = nil
        pendingFormat = nil
        readerTask?.cancel()
        readerTask = nil
        activeScope = nil
        terminateSynchronously()
    }

    /// Synchronously closes the pipe and terminates `/usr/bin/log stream` (SIGTERM, 300ms grace, then SIGKILL).
    /// Safe to invoke from `applicationWillTerminate` or `QuitSequence`.
    public nonisolated func terminateSynchronously() {
        let (process, handle) = liveBox.withLock { box -> (Process?, FileHandle?) in
            let pair = (box.process, box.readHandle)
            box.process = nil
            box.readHandle = nil
            return pair
        }

        if let handle {
            try? handle.close()
        }

        guard let process else { return }
        if process.isRunning {
            let pid = process.processIdentifier
            process.terminate() // SIGTERM
            let deadline = Date().addingTimeInterval(0.3)
            while process.isRunning && Date() < deadline {
                usleep(10_000)
            }
            if process.isRunning, pid > 0 {
                kill(pid, SIGKILL)
                process.waitUntilExit()
            }
        }
    }

    private func handleLine(_ line: String, onEvent: @escaping @Sendable (ArbiterEvent) -> Void) {
        guard activeScope != nil else { return }
        let parsed = LogLineParser.parse(line)
        if redactionDetector.observe(line: line, parsedFormat: parsed) {
            onEvent(.snifferRedactionDetected)
        }
        guard let parsed else { return }

        // Coalesce burst of decoder + AudioQueue lines within `debounceMs` window.
        if let existing = pendingFormat, existing.priority > parsed.priority, abs(existing.sampleRate - parsed.sampleRate) < 0.5 {
            // Keep higher-priority bitDepth if rate matches.
            if parsed.bitDepth == nil { return }
        }
        pendingFormat = parsed

        debounceTask?.cancel()
        let delayMs = debounceMs
        debounceTask = Task(priority: .utility) { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }
            await self?.flushPendingFormat(onEvent: onEvent)
        }
    }

    private func flushPendingFormat(onEvent: @escaping @Sendable (ArbiterEvent) -> Void) {
        guard activeScope != nil, let format = pendingFormat else { return }
        pendingFormat = nil
        onEvent(.snifferDetectedSampleRate(rate: format.sampleRate, bitDepth: format.bitDepth))
    }
}
