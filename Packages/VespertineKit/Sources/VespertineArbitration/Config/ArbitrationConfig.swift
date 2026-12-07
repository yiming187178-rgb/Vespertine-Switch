//
// Vespertine: multi-source CoreAudio arbitration configuration and sample-rate matching.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

public enum SniffingScope: String, Codable, Sendable, CaseIterable, Equatable, Identifiable {
    /// Only sniff Apple Music logs (Music / AMPLibraryAgent / coreaudiod). Lowest overhead and highest precision.
    case appleMusicOnly
    /// Sniff all whitelisted non-passthrough shared apps (browsers, Spotify, NetEase Music, etc.).
    case allWhitelisted

    public var id: String { rawValue }
}

public struct ArbitrationConfig: Codable, Sendable, Equatable {
    public static let appleMusicBundleID = "com.apple.Music"

    public static let defaultTakeoverWhitelist: Set<String> = [
        "com.apple.Music",
        "com.spotify.client",
        "com.netease.163music",
        "com.google.Chrome",
        "com.apple.Safari",
        "company.thebrowser.Browser",
    ]

    public static let defaultExclusivePassthroughList: Set<String> = [
        "com.qobuz.QobuzDesktop",
        "com.tidal.desktop",
        "com.roon.Roon",
        "com.audirvana.Audirvana-Studio",
    ]

    public var isEnabled: Bool
    /// External apps allowed to trigger handover when Vespertine is playing exclusively.
    public var takeoverWhitelist: Set<String>
    /// External players with their own exclusive mode: yield immediately and never touch CoreAudio rate.
    public var exclusivePassthroughList: Set<String>
    /// Whether to run on-demand log sniffing only for Apple Music or for all whitelisted non-passthrough apps.
    public var sniffingScope: SniffingScope
    /// Fallback baseline sample rate (Hz) for non-sniffed external apps or when no rate log is available.
    public var fallbackBaselineSampleRate: Double
    /// Preferred bit depth (`nil` keeps the device/log-detected optimal depth).
    public var preferredBitDepth: Int?
    /// Debounce delay (ms) after local pause before releasing Hog Mode, avoiding track-change clicks.
    public var localPauseReleaseDelayMs: Int
    /// Settle window (ms) after releasing Hog Mode so `coreaudiod` rebuilds shared I/O cleanly.
    public var postReleaseSettleDelayMs: Int
    /// Idle timeout (seconds) after external playback stops before terminating `/usr/bin/log stream`.
    public var snifferIdleTimeoutSec: Int
    /// Whether starting local playback automatically pauses running Apple Music / Spotify.
    public var autoPauseExternalOnLocalPlay: Bool

    public init(
        isEnabled: Bool = true,
        takeoverWhitelist: Set<String> = ArbitrationConfig.defaultTakeoverWhitelist,
        exclusivePassthroughList: Set<String> = ArbitrationConfig.defaultExclusivePassthroughList,
        sniffingScope: SniffingScope = .appleMusicOnly,
        fallbackBaselineSampleRate: Double = 48_000,
        preferredBitDepth: Int? = 24,
        localPauseReleaseDelayMs: Int = 1_500,
        postReleaseSettleDelayMs: Int = 200,
        snifferIdleTimeoutSec: Int = 5,
        autoPauseExternalOnLocalPlay: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.takeoverWhitelist = takeoverWhitelist
        self.exclusivePassthroughList = exclusivePassthroughList
        self.sniffingScope = sniffingScope
        self.fallbackBaselineSampleRate = fallbackBaselineSampleRate
        self.preferredBitDepth = preferredBitDepth
        self.localPauseReleaseDelayMs = localPauseReleaseDelayMs
        self.postReleaseSettleDelayMs = postReleaseSettleDelayMs
        self.snifferIdleTimeoutSec = snifferIdleTimeoutSec
        self.autoPauseExternalOnLocalPlay = autoPauseExternalOnLocalPlay
    }

    public func isPassthrough(_ bundleID: String) -> Bool {
        exclusivePassthroughList.contains(bundleID)
    }

    public func isWhitelisted(_ bundleID: String) -> Bool {
        takeoverWhitelist.contains(bundleID)
    }

    public func isTracked(_ bundleID: String) -> Bool {
        isWhitelisted(bundleID) || isPassthrough(bundleID)
    }

    public func shouldSniff(_ bundleID: String) -> Bool {
        guard !isPassthrough(bundleID) else { return false }
        switch sniffingScope {
        case .appleMusicOnly:
            return bundleID == Self.appleMusicBundleID && isWhitelisted(bundleID)
        case .allWhitelisted:
            return isWhitelisted(bundleID)
        }
    }
}

/// Maps a requested source sample rate to the best rate supported by a DAC.
/// Priority: exact match -> smallest integer-multiple upsampling -> closest higher supported rate -> highest supported rate.
public enum SampleRateMatcher {
    public static func bestSupportedRate(for targetRate: Double, supported: [Double]) -> Double? {
        let valid = supported.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !valid.isEmpty, targetRate.isFinite, targetRate > 0 else { return nil }

        // 1. Exact match (within 0.5 Hz tolerance).
        if let exact = valid.first(where: { abs($0 - targetRate) < 0.5 }) {
            return exact
        }

        // 2. Smallest integer multiple upsampling (e.g. 44.1k -> 88.2k -> 176.4k).
        let integerMultiples = valid.filter { rate in
            guard rate > targetRate else { return false }
            let ratio = rate / targetRate
            return abs(ratio - ratio.rounded()) < 0.001
        }
        if let smallestMultiple = integerMultiples.first {
            return smallestMultiple
        }

        // 3. Closest higher supported rate.
        if let closestHigher = valid.first(where: { $0 > targetRate }) {
            return closestHigher
        }

        // 4. Target exceeds DAC maximum (e.g. 176.4 kHz or 192 kHz on a 96 kHz Mac 3.5mm jack):
        // prefer the largest integer divisor in the same clock family (176.4k -> 88.2k, 192k -> 96k).
        let integerDivisors = valid.filter { rate in
            guard rate < targetRate else { return false }
            let ratio = targetRate / rate
            return abs(ratio - ratio.rounded()) < 0.001
        }
        if let largestDivisor = integerDivisors.last {
            return largestDivisor
        }

        // 5. Fallback to highest supported rate.
        return valid.last
    }
}
