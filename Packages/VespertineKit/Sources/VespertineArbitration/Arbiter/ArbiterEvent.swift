//
// Vespertine: unified internal event stream for the CoreAudio arbitration actor.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import CoreAudio
import Foundation

public enum ArbiterEvent: Sendable, Equatable {
    case localPlaybackWillStart
    case localPlaybackPausedOrStopped
    case externalPlaybackIntent(bundleID: String, appName: String?)
    case externalPlaybackStopped(bundleID: String)
    case externalAppTerminated(bundleID: String)
    case snifferDetectedSampleRate(rate: Double, bitDepth: Int?)
    case snifferRedactionDetected
    case defaultDeviceChanged(deviceID: AudioObjectID?)
    case deviceFormatChanged(deviceID: AudioObjectID, nominalSampleRate: Double)
    case deviceHogOwnerChanged(deviceID: AudioObjectID, ownerPID: pid_t)
    case systemWillSleep
    case systemDidWake
    case configUpdated(ArbitrationConfig)
}
