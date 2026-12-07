//
// Vespertine: Settings › Playback › External Sources / Auto Switch section.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import VespertineArbitration

struct ExternalSourcesSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var newWhitelistBundleID = ""
    @State private var newPassthroughBundleID = ""

    private static let baselineRates: [(label: String, hz: Double)] = [
        ("44.1 kHz", 44_100),
        ("48 kHz", 48_000),
        ("96 kHz", 96_000),
    ]

    private static let presetWhitelistApps: [(name: String, bundleID: String)] = [
        ("Apple Music", "com.apple.Music"),
        ("Spotify", "com.spotify.client"),
        ("NetEase Music", "com.netease.163music"),
        ("Google Chrome", "com.google.Chrome"),
        ("Safari", "com.apple.Safari"),
        ("Arc", "company.thebrowser.Browser"),
    ]

    private static let presetPassthroughApps: [(name: String, bundleID: String)] = [
        ("Qobuz", "com.qobuz.QobuzDesktop"),
        ("TIDAL", "com.tidal.desktop"),
        ("Roon", "com.roon.Roon"),
        ("Audirvana Studio", "com.audirvana.Audirvana-Studio"),
    ]

    var body: some View {
        @Bindable var s = model.settings
        let diag = model.arbiterDiagnostics

        Section("External Sources / Auto Switch") {
            Toggle("Automatic multi-source DAC switching", isOn: $s.arbitrationConfig.isEnabled)
            Text("Hands off exclusive DAC access cleanly when a whitelisted external player starts, and switches the DAC sample rate on demand without background polling.")
                .font(.caption).foregroundStyle(.secondary)

            if s.arbitrationConfig.isEnabled {
                Picker("Log sniffing scope", selection: $s.arbitrationConfig.sniffingScope) {
                    Text("Apple Music only (Recommended)").tag(SniffingScope.appleMusicOnly)
                    Text("All whitelisted shared apps").tag(SniffingScope.allWhitelisted)
                }

                Picker("Fallback baseline sample rate", selection: $s.arbitrationConfig.fallbackBaselineSampleRate) {
                    ForEach(Self.baselineRates, id: \.hz) { rate in
                        Text(rate.label).tag(rate.hz)
                    }
                }

                Picker("Preferred bit depth", selection: $s.arbitrationConfig.preferredBitDepth) {
                    Text("Auto (device / log)").tag(Int?.none)
                    Text("16-bit").tag(Int?.some(16))
                    Text("24-bit").tag(Int?.some(24))
                    Text("32-bit").tag(Int?.some(32))
                }

                Toggle("Pause Apple Music / Spotify when local playback starts", isOn: $s.arbitrationConfig.autoPauseExternalOnLocalPlay)
                Text("Uses macOS Automation when permitted; if declined, DAC switching continues normally.")
                    .font(.caption).foregroundStyle(.secondary)

                DisclosureGroup("Takeover Whitelist (\(s.arbitrationConfig.takeoverWhitelist.count))") {
                    ForEach(Self.presetWhitelistApps, id: \.bundleID) { app in
                        Toggle(isOn: whitelistBinding(for: app.bundleID)) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name)
                                Text(app.bundleID).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(customBundleIDs(in: s.arbitrationConfig.takeoverWhitelist, presets: Self.presetWhitelistApps), id: \.self) { id in
                        HStack {
                            Text(id).font(.caption).monospaced()
                            Spacer()
                            Button("Remove") { s.arbitrationConfig.takeoverWhitelist.remove(id) }
                                .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("Add Bundle ID (e.g. org.videolan.vlc)", text: $newWhitelistBundleID)
                            .textFieldStyle(.roundedBorder)
                        Button("Add") {
                            let trimmed = newWhitelistBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            s.arbitrationConfig.takeoverWhitelist.insert(trimmed)
                            newWhitelistBundleID = ""
                        }
                        .disabled(newWhitelistBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                DisclosureGroup("Exclusive Passthrough List (\(s.arbitrationConfig.exclusivePassthroughList.count))") {
                    Text("Players with their own exclusive mode: Vespertine yields immediately and does not alter sample rate.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(Self.presetPassthroughApps, id: \.bundleID) { app in
                        Toggle(isOn: passthroughBinding(for: app.bundleID)) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name)
                                Text(app.bundleID).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(customBundleIDs(in: s.arbitrationConfig.exclusivePassthroughList, presets: Self.presetPassthroughApps), id: \.self) { id in
                        HStack {
                            Text(id).font(.caption).monospaced()
                            Spacer()
                            Button("Remove") { s.arbitrationConfig.exclusivePassthroughList.remove(id) }
                                .buttonStyle(.borderless)
                        }
                    }
                    HStack {
                        TextField("Add Bundle ID", text: $newPassthroughBundleID)
                            .textFieldStyle(.roundedBorder)
                        Button("Add") {
                            let trimmed = newPassthroughBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            s.arbitrationConfig.exclusivePassthroughList.insert(trimmed)
                            newPassthroughBundleID = ""
                        }
                        .disabled(newPassthroughBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                // Live diagnostics bar
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Arbiter status") {
                        Text(diag.stateSummary).font(.caption).monospaced().foregroundStyle(.secondary)
                    }
                    LabeledContent("Log sniffer") {
                        if let pid = diag.snifferPID {
                            Text("Running (PID \(pid))").font(.caption).monospaced().foregroundStyle(.secondary)
                        } else {
                            Text("Sleeping").font(.caption).monospaced().foregroundStyle(.secondary)
                        }
                    }
                    if diag.redactionDetected {
                        Label("macOS `<private>` log redaction detected. Install a logging profile to expose Apple Music sample-rate fields.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .onChange(of: s.arbitrationConfig) { model.syncArbitrationConfig() }
    }

    private func whitelistBinding(for bundleID: String) -> Binding<Bool> {
        Binding(
            get: { model.settings.arbitrationConfig.takeoverWhitelist.contains(bundleID) },
            set: { enabled in
                if enabled {
                    model.settings.arbitrationConfig.takeoverWhitelist.insert(bundleID)
                } else {
                    model.settings.arbitrationConfig.takeoverWhitelist.remove(bundleID)
                }
            }
        )
    }

    private func passthroughBinding(for bundleID: String) -> Binding<Bool> {
        Binding(
            get: { model.settings.arbitrationConfig.exclusivePassthroughList.contains(bundleID) },
            set: { enabled in
                if enabled {
                    model.settings.arbitrationConfig.exclusivePassthroughList.insert(bundleID)
                } else {
                    model.settings.arbitrationConfig.exclusivePassthroughList.remove(bundleID)
                }
            }
        )
    }

    private func customBundleIDs(in set: Set<String>, presets: [(name: String, bundleID: String)]) -> [String] {
        let presetIDs = Set(presets.map(\.bundleID))
        return set.subtracting(presetIDs).sorted()
    }
}
