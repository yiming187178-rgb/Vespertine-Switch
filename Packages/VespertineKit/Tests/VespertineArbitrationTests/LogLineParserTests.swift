//
// Vespertine: unit tests for two-stage log line parsing (Apple Music, CoreAudio, CoreMedia).
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import Testing
@testable import VespertineArbitration

@Suite("LogLineParser")
struct LogLineParserTests {
    @Test("Parses Apple Music audioCapabilities lossless 96 kHz / 24-bit")
    func parsesAppleMusicAudioCapabilitiesLossless() {
        let line = "2026-12-07 18:00:01.123 Df Music[1234:5678] [com.apple.Music:Playback] audioCapabilities: asbdSampleRate = 96 kHz, sdBitDepth = 24 bit, channels = 2"
        let parsed = LogLineParser.parse(line)
        #expect(parsed?.sampleRate == 96_000)
        #expect(parsed?.bitDepth == 24)
    }

    @Test("Parses Apple Music audioCapabilities 44.1 kHz / 16-bit")
    func parsesAppleMusicAudioCapabilities441() {
        let line = "2026-12-07 18:00:01.456 Df Music[1234:5678] [com.apple.Music:Playback] audioCapabilities: asbdSampleRate = 44.1 kHz, sdBitDepth = 16 bit"
        let parsed = LogLineParser.parse(line)
        #expect(parsed?.sampleRate == 44_100)
        #expect(parsed?.bitDepth == 16)
    }

    @Test("Parses Apple Music lossy sdBitRate fallback as 16-bit")
    func parsesAppleMusicLossyBitRate() {
        let line = "2026-12-07 18:00:02.001 Df Music[1234:5678] [com.apple.Music:Playback] audioCapabilities: asbdSampleRate = 48 kHz, sdBitRate = 256000"
        let parsed = LogLineParser.parse(line)
        #expect(parsed?.sampleRate == 48_000)
        #expect(parsed?.bitDepth == 16)
    }

    @Test("Parses CoreAudio ACAppleLosslessDecoder 192 kHz / 24-bit")
    func parsesALACDecoderLine() {
        let line = "2026-12-07 18:00:03.222 Db Music[1234:5678] [com.apple.coreaudio:audiocodec] ACAppleLosslessDecoder.cpp:250 Input format: 2 ch, 192000 Hz, 'alac' (0x00000000) from 24-bit source, 4096 frames/packet"
        let parsed = LogLineParser.parse(line)
        #expect(parsed?.sampleRate == 192_000)
        #expect(parsed?.bitDepth == 24)
        #expect(parsed?.priority == 5)
    }

    @Test("Parses CoreMedia Creating AudioQueue sampleRate")
    func parsesCreatingAudioQueue() {
        let line = "2026-12-07 18:00:04.111 Df Music[1234:5678] [com.apple.coremedia:aq] Creating AudioQueue sampleRate:88200"
        let parsed = LogLineParser.parse(line)
        #expect(parsed?.sampleRate == 88_200)
    }

    @Test("Parses generic CoreAudio mSampleRate field")
    func parsesGenericMSampleRate() {
        let line = "2026-12-07 18:00:05.000 Db coreaudiod[112:999] [com.apple.coreaudio:hal] IOStream format mSampleRate = 176400.0, 24-bit"
        let parsed = LogLineParser.parse(line)
        #expect(parsed?.sampleRate == 176_400)
        #expect(parsed?.bitDepth == 24)
    }

    @Test("Rejects non-standard sample rates and unrelated noise lines")
    func rejectsNoiseAndInvalidRates() {
        #expect(LogLineParser.parse("2026-12-07 18:00:06.000 Df Music[1234:5678] UI updated album artwork") == nil)
        #expect(LogLineParser.parse("2026-12-07 18:00:06.001 Df coreaudiod[112:999] sampleRate: 12345") == nil)
        #expect(LogLineParser.mightContainAudioFormat("random unrelated log entry") == false)
    }
}
