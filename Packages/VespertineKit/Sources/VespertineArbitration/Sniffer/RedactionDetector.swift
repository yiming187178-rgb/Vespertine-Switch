//
// Vespertine: detects macOS 15+ `<private>` log redaction in Apple Music / CoreAudio log streams.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

/// Tracks `<private>` redacted log lines from relevant audio subsystems over a rolling window.
/// Fires once when repeated redacted lines arrive without any unredacted audio format lines,
/// signaling the UI to display a non-intrusive diagnostic hint.
public struct RedactionDetector: Sendable {
    public let windowSeconds: TimeInterval
    public let threshold: Int

    private var recentRedactedTimestamps: [Date] = []
    public private(set) var hasAlerted: Bool = false

    public init(windowSeconds: TimeInterval = 5.0, threshold: Int = 3) {
        self.windowSeconds = windowSeconds
        self.threshold = threshold
    }

    /// Inspects a raw log line and returns `true` on the transition where redaction is newly detected.
    @discardableResult
    public mutating func observe(line: String, parsedFormat: ParsedAudioFormat?, at now: Date = Date()) -> Bool {
        if parsedFormat != nil {
            // Unredacted format data is arriving normally; reset rolling window.
            recentRedactedTimestamps.removeAll()
            return false
        }

        guard !hasAlerted else { return false }
        guard Self.isRelevantRedactedLine(line) else { return false }

        let cutoff = now.addingTimeInterval(-windowSeconds)
        recentRedactedTimestamps.removeAll { $0 < cutoff }
        recentRedactedTimestamps.append(now)

        if recentRedactedTimestamps.count >= threshold {
            hasAlerted = true
            return true
        }
        return false
    }

    public mutating func reset() {
        recentRedactedTimestamps.removeAll()
        hasAlerted = false
    }

    public static func isRelevantRedactedLine(_ line: String) -> Bool {
        guard line.contains("<private>") else { return false }
        return line.contains("com.apple.music")
            || line.contains("com.apple.Music")
            || line.contains("com.apple.coreaudio")
            || line.contains("com.apple.coremedia")
            || line.contains("coreaudiod")
            || line.contains("Music")
    }
}
