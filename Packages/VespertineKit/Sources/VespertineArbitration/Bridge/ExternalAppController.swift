//
// Vespertine: optional AppleScript external player pause controller (Apple Music / Spotify).
// Silently degrades if Automation permission is denied so core arbitration is never blocked.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import AppKit
import Foundation
import os

public protocol ExternalAppControlling: Sendable {
    func pauseExternalAppIfSupported(bundleID: String) async
}

public struct AppleScriptExternalAppController: ExternalAppControlling {
    private static let logger = Logger(subsystem: "org.szeremeta.vespertine.player", category: "arbitration-applescript")

    public init() {}

    public func pauseExternalAppIfSupported(bundleID: String) async {
        let script: String
        switch bundleID {
        case "com.apple.Music":
            script = #"tell application id "com.apple.Music" to if player state is playing then pause"#
        case "com.spotify.client":
            script = #"tell application id "com.spotify.client" to if player state is playing then pause"#
        default:
            return
        }

        // Only send AppleEvents if the target app is actually running (avoid launching it).
        let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        guard isRunning else { return }

        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.qualityOfService = .utility
            do {
                try process.run()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    Self.logger.debug("External pause for \(bundleID, privacy: .public) exited with status \(process.terminationStatus) (automation may be denied; degrading silently)")
                }
            } catch {
                Self.logger.debug("External pause for \(bundleID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }.value
    }
}
