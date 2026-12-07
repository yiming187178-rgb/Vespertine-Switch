//
// Vespertine: unit tests for macOS 15+ `<private>` log redaction detection.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import Testing
@testable import VespertineArbitration

@Suite("RedactionDetector")
struct RedactionDetectorTests {
    @Test("Alerts once after repeated <private> lines within 5s window")
    func alertsAfterThresholdWithinWindow() {
        var detector = RedactionDetector(windowSeconds: 5.0, threshold: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let redacted = "2026-12-07 18:00:01 Df Music[123:456] [com.apple.music:playback] format = <private>"

        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0) == false)
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(1.0)) == false)
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(2.0)) == true)
        #expect(detector.hasAlerted == true)
        // One-shot: subsequent lines do not re-trigger.
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(2.5)) == false)
    }

    @Test("Valid parsed format resets rolling window and prevents false alert")
    func validFormatResetsWindow() {
        var detector = RedactionDetector(windowSeconds: 5.0, threshold: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let redacted = "2026-12-07 18:00:01 Df coreaudiod[123:456] [com.apple.coreaudio:hal] <private>"
        let valid = ParsedAudioFormat(sampleRate: 96_000, bitDepth: 24, priority: 5)

        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0) == false)
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(1.0)) == false)
        #expect(detector.observe(line: "valid", parsedFormat: valid, at: t0.addingTimeInterval(1.5)) == false)
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(2.0)) == false)
        #expect(detector.hasAlerted == false)
    }

    @Test("Expired redacted lines outside window do not trigger alert")
    func expiredLinesDoNotTrigger() {
        var detector = RedactionDetector(windowSeconds: 5.0, threshold: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let redacted = "2026-12-07 18:00:01 Df Music[123:456] [com.apple.Music:pb] <private>"

        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0) == false)
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(1.0)) == false)
        // Jump 10 seconds later; previous two expire.
        #expect(detector.observe(line: redacted, parsedFormat: nil, at: t0.addingTimeInterval(10.0)) == false)
        #expect(detector.hasAlerted == false)
    }
}
