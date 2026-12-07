//
// Vespertine: unit tests for integer-multiple priority DAC sample-rate matching.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Testing
@testable import VespertineArbitration

@Suite("SampleRateMatcher")
struct SampleRateMatcherTests {
    @Test("Exact match wins")
    func exactMatch() {
        let supported: [Double] = [44_100, 48_000, 88_200, 96_000, 192_000]
        #expect(SampleRateMatcher.bestSupportedRate(for: 96_000, supported: supported) == 96_000)
    }

    @Test("Prefers smallest integer multiple when exact rate unsupported")
    func integerMultiplePriority() {
        // DAC lacks 44.1k, supports 48k, 88.2k, 96k, 176.4k -> 44.1k must pick 88.2k (2x), not 48k!
        let supported: [Double] = [48_000, 88_200, 96_000, 176_400]
        #expect(SampleRateMatcher.bestSupportedRate(for: 44_100, supported: supported) == 88_200)
    }

    @Test("Falls back to closest higher rate when no integer multiple exists")
    func closestHigherFallback() {
        // 176.4 kHz on DAC supporting only 44.1 / 48 / 96 / 192 -> picks 192 kHz.
        let supported: [Double] = [44_100, 48_000, 96_000, 192_000]
        #expect(SampleRateMatcher.bestSupportedRate(for: 176_400, supported: supported) == 192_000)
    }

    @Test("Prefers largest integer divisor when target exceeds DAC max (e.g. 96 kHz Mac 3.5mm jack)")
    func integerDivisorDownsampleFallback() {
        let macBuiltIn: [Double] = [44_100, 48_000, 88_200, 96_000]
        #expect(SampleRateMatcher.bestSupportedRate(for: 176_400, supported: macBuiltIn) == 88_200)
        #expect(SampleRateMatcher.bestSupportedRate(for: 192_000, supported: macBuiltIn) == 96_000)
        #expect(SampleRateMatcher.bestSupportedRate(for: 352_800, supported: macBuiltIn) == 88_200)
        #expect(SampleRateMatcher.bestSupportedRate(for: 384_000, supported: macBuiltIn) == 96_000)
    }
}
