//
// Vespertine: local playback & UI status abstraction for multi-source arbitration.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

public struct ExternalSessionStatus: Sendable, Equatable {
    public let bundleID: String
    public let appName: String
    public let sampleRate: Double?
    public let bitDepth: Int?
    public let isPassthrough: Bool
    public let isBypassed: Bool
    public let bypassReason: String?

    public init(
        bundleID: String,
        appName: String,
        sampleRate: Double? = nil,
        bitDepth: Int? = nil,
        isPassthrough: Bool = false,
        isBypassed: Bool = false,
        bypassReason: String? = nil
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.isPassthrough = isPassthrough
        self.isBypassed = isBypassed
        self.bypassReason = bypassReason
    }

    /// Compact display string for Menu Bar / Signal Path, e.g. "Apple Music · DAC 96 kHz / 24-bit".
    public var formattedSummary: String {
        if isBypassed {
            if let bypassReason, !bypassReason.isEmpty {
                return "\(appName) · \(bypassReason)"
            }
            return "\(appName) · Bypassed"
        }
        if isPassthrough {
            return "\(appName) · Exclusive Passthrough"
        }
        guard let sampleRate, sampleRate > 0 else {
            return appName
        }
        let khz = Self.formatKHz(sampleRate)
        if let bitDepth, bitDepth > 0 {
            return "\(appName) · DAC \(khz) kHz / \(bitDepth)-bit"
        }
        return "\(appName) · DAC \(khz) kHz"
    }

    /// Short format string for Menu Bar label, e.g. "96 kHz" or "96/24".
    public var shortRateLabel: String? {
        guard !isPassthrough, !isBypassed, let sampleRate, sampleRate > 0 else { return nil }
        let khz = Self.formatKHz(sampleRate)
        if let bitDepth, bitDepth > 0 {
            return "\(khz) kHz/\(bitDepth)b"
        }
        return "\(khz) kHz"
    }

    public static func formatKHz(_ rateHz: Double) -> String {
        let khz = rateHz / 1000.0
        if abs(khz - khz.rounded()) < 0.01 {
            return String(Int(khz.rounded()))
        }
        return String(format: "%.1f", khz)
    }
}

public protocol LocalPlaybackControlling: Sendable {
    var isLocallyPlaying: Bool { get async }
    var isMacSoundOutputActive: Bool { get async }
    func pauseLocalPlaybackAndSuspendEngine() async
    func setVisualizerSuspended(_ suspended: Bool) async
    func publishExternalSessionStatus(_ status: ExternalSessionStatus?) async
}
