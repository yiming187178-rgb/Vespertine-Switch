//
// Vespertine: state machine states and live diagnostics for multi-source arbitration.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

public enum ArbiterState: Sendable, Equatable {
    /// Deep sleep: no Hog Mode lock, no `log stream` child process, near-zero CPU.
    case idle
    /// Vespertine owns local / NAS / UPnP playback; `log stream` must remain terminated.
    case localExclusive
    /// Atomic handover barrier: pausing local engine, releasing Hog Mode, resetting PCM, settling.
    case releasingToExternal(targetBundleID: String)
    /// External source managed with on-demand log sniffing (e.g. Apple Music).
    case externalSniffing(bundleID: String, lastAppliedRate: Double?)
    /// External source managed without log sniffing (either exclusive passthrough or baseline rate).
    case externalFixedOrPassthrough(bundleID: String, passthrough: Bool)

    public var isLocalExclusive: Bool {
        if case .localExclusive = self { return true }
        return false
    }

    public var activeExternalBundleID: String? {
        switch self {
        case .idle, .localExclusive:
            return nil
        case .releasingToExternal(let id):
            return id
        case .externalSniffing(let id, _):
            return id
        case .externalFixedOrPassthrough(let id, _):
            return id
        }
    }
}

public struct ExternalAudioSource: Sendable, Equatable {
    public let bundleID: String
    public let displayName: String
    public let pid: pid_t?

    public init(bundleID: String, displayName: String, pid: pid_t? = nil) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.pid = pid
    }
}

public struct ArbiterDiagnostics: Sendable, Equatable {
    public var state: ArbiterState
    public var activeAppName: String?
    public var currentSampleRate: Double?
    public var currentBitDepth: Int?
    public var snifferPID: Int32?
    public var redactionDetected: Bool
    public var bypassReason: String?

    public init(
        state: ArbiterState = .idle,
        activeAppName: String? = nil,
        currentSampleRate: Double? = nil,
        currentBitDepth: Int? = nil,
        snifferPID: Int32? = nil,
        redactionDetected: Bool = false,
        bypassReason: String? = nil
    ) {
        self.state = state
        self.activeAppName = activeAppName
        self.currentSampleRate = currentSampleRate
        self.currentBitDepth = currentBitDepth
        self.snifferPID = snifferPID
        self.redactionDetected = redactionDetected
        self.bypassReason = bypassReason
    }

    public var stateSummary: String {
        if let bypassReason, !bypassReason.isEmpty {
            return "Bypassed (\(bypassReason))"
        }
        switch state {
        case .idle:
            return "Idle"
        case .localExclusive:
            return "Local Exclusive"
        case .releasingToExternal(let bundleID):
            let name = activeAppName ?? bundleID
            return "Handing off to \(name)…"
        case .externalSniffing(let bundleID, let rate):
            let name = activeAppName ?? bundleID
            if let rate, rate > 0 {
                return "\(name) · \(ExternalSessionStatus.formatKHz(rate)) kHz"
            }
            return "\(name) · Sniffing"
        case .externalFixedOrPassthrough(let bundleID, let passthrough):
            let name = activeAppName ?? bundleID
            if passthrough {
                return "\(name) · Passthrough"
            }
            if let rate = currentSampleRate, rate > 0 {
                return "\(name) · \(ExternalSessionStatus.formatKHz(rate)) kHz"
            }
            return name
        }
    }
}
