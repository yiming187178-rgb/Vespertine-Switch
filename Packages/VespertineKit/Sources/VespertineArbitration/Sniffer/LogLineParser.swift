//
// Vespertine: two-stage low-overhead log line parser for Apple Music / CoreAudio / CoreMedia sample rates.
//
// Portions of the Apple Music (`audioCapabilities:`), CoreAudio (`ACAppleLosslessDecoder.cpp`),
// and CoreMedia (`Creating AudioQueue`) log parsing patterns are adapted from LosslessSwitcher:
// Copyright (c) 2022 Vincent Neo (https://github.com/vincentneo/LosslessSwitcher), licensed under GPL-3.0.
// Generic CoreAudio/CoreMedia sample-rate extraction ideas informed by LosslessSwitcher Issue #195.
//
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

public struct ParsedAudioFormat: Sendable, Equatable {
    public let sampleRate: Double
    public let bitDepth: Int?
    public let priority: Int

    public init(sampleRate: Double, bitDepth: Int?, priority: Int) {
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.priority = priority
    }
}

/// Two-stage parser designed to run on `.utility` QoS:
/// 1. Fast substring pre-filter (rejects >95% of unrelated lines without invoking regex).
/// 2. Pre-compiled Swift Regex extraction with strict validation against standard PCM audio rates.
public enum LogLineParser {
    /// Standard PCM sample rates accepted from log sniffing (44.1 kHz to 768 kHz).
    public static let validSampleRates: Set<Int> = [
        44_100, 48_000,
        88_200, 96_000,
        176_400, 192_000,
        352_800, 384_000,
        705_600, 768_000,
    ]

    public static let validBitDepths: Set<Int> = [16, 24, 32]

    // Pre-compiled Swift Regexes (thread-safe & Sendable in Swift 6).
    private nonisolated(unsafe) static let asbdKHzRegex = #/asbdSampleRate\s*=\s*([0-9]+(?:\.[0-9]+)?)\s*kHz/#
    private nonisolated(unsafe) static let sdBitDepthRegex = #/sdBitDepth\s*=\s*([0-9]+)\s*bit/#
    private nonisolated(unsafe) static let alacRateRegex = #/ch,\s*([0-9]+(?:\.[0-9]+)?)\s*Hz/#
    private nonisolated(unsafe) static let alacBitDepthRegex = #/from\s+([0-9]+)-bit\s+source/#
    private nonisolated(unsafe) static let audioQueueRateRegex = #/sampleRate\s*[:=]\s*([0-9]+(?:\.[0-9]+)?)/#
    private nonisolated(unsafe) static let genericRateRegex = #/(?:mSampleRate|sampleRate|SampleRate)\s*[:=]\s*([0-9]+(?:\.[0-9]+)?)/#
    private nonisolated(unsafe) static let genericHzRegex = #/\b([0-9]{5,6}(?:\.[0-9]+)?)\s*Hz\b/#
    private nonisolated(unsafe) static let genericBitDepthRegex = #/\b(16|24|32)(?:\s*-?\s*bit)\b/#

    /// Fast stage-1 pre-filter: returns false immediately if the line contains none of the target tokens.
    @inline(__always)
    public static func mightContainAudioFormat(_ line: String) -> Bool {
        line.contains("sampleRate")
            || line.contains("SampleRate")
            || line.contains("mSampleRate")
            || line.contains("audioCapabilities:")
            || line.contains("ACAppleLosslessDecoder.cpp")
            || line.contains("Creating AudioQueue")
            || line.contains(" Hz")
    }

    /// Parses a single `log stream` line into a validated `ParsedAudioFormat`, or returns `nil`.
    public static func parse(_ line: String) -> ParsedAudioFormat? {
        guard mightContainAudioFormat(line) else { return nil }

        // 1. CoreAudio ALAC decoder (highest accuracy for Apple Music Lossless: both Hz and bit depth).
        if line.contains("ACAppleLosslessDecoder.cpp") && line.contains("Input format:") {
            if let rateMatch = line.firstMatch(of: alacRateRegex),
               let rawRate = Double(rateMatch.output.1),
               let validatedRate = normalizeSampleRate(rawRate) {
                let bitDepth = line.firstMatch(of: alacBitDepthRegex)
                    .flatMap { Int($0.output.1) }
                    .flatMap { validBitDepths.contains($0) ? $0 : nil }
                return ParsedAudioFormat(sampleRate: validatedRate, bitDepth: bitDepth, priority: 5)
            }
        }

        // 2. Apple Music `audioCapabilities:` (kHz + sdBitDepth or sdBitRate).
        if line.contains("audioCapabilities:") {
            if let rateMatch = line.firstMatch(of: asbdKHzRegex),
               let khz = Double(rateMatch.output.1),
               let validatedRate = normalizeSampleRate(khz * 1000.0) {
                let bitDepth: Int?
                if let depthMatch = line.firstMatch(of: sdBitDepthRegex),
                   let parsed = Int(depthMatch.output.1),
                   validBitDepths.contains(parsed) {
                    bitDepth = parsed
                } else if line.contains("sdBitRate") {
                    bitDepth = 16
                } else {
                    bitDepth = nil
                }
                return ParsedAudioFormat(sampleRate: validatedRate, bitDepth: bitDepth, priority: 4)
            }
        }

        // 3. CoreMedia `Creating AudioQueue` (`sampleRate:<Hz>`).
        if line.contains("Creating AudioQueue") {
            if let rateMatch = line.firstMatch(of: audioQueueRateRegex),
               let rawRate = Double(rateMatch.output.1),
               let validatedRate = normalizeSampleRate(rawRate) {
                let bitDepth = extractGenericBitDepth(from: line)
                return ParsedAudioFormat(sampleRate: validatedRate, bitDepth: bitDepth, priority: 3)
            }
        }

        // 4. Generic CoreAudio/CoreMedia `mSampleRate` / `sampleRate` / `SampleRate` fields.
        if let rateMatch = line.firstMatch(of: genericRateRegex),
           let rawRate = Double(rateMatch.output.1),
           let validatedRate = normalizeSampleRate(rawRate) {
            return ParsedAudioFormat(sampleRate: validatedRate, bitDepth: extractGenericBitDepth(from: line), priority: 2)
        }

        // 5. Fallback explicit `<rate> Hz` on audio format lines.
        if line.contains("format") || line.contains("Format") || line.contains("Audio"),
           let rateMatch = line.firstMatch(of: genericHzRegex),
           let rawRate = Double(rateMatch.output.1),
           let validatedRate = normalizeSampleRate(rawRate) {
            return ParsedAudioFormat(sampleRate: validatedRate, bitDepth: extractGenericBitDepth(from: line), priority: 1)
        }

        return nil
    }

    private static func extractGenericBitDepth(from line: String) -> Int? {
        guard let match = line.firstMatch(of: genericBitDepthRegex),
              let bits = Int(match.output.1),
              validBitDepths.contains(bits) else { return nil }
        return bits
    }

    /// Validates that a parsed rate is a standard PCM sample rate (or kHz shorthand if < 1000).
    public static func normalizeSampleRate(_ raw: Double) -> Double? {
        guard raw.isFinite, raw > 0 else { return nil }
        let hz = raw < 1000 ? raw * 1000.0 : raw
        let rounded = Int(hz.rounded())
        guard validSampleRates.contains(rounded) else { return nil }
        return Double(rounded)
    }
}
