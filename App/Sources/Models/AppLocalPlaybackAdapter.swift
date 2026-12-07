//
// Vespertine: bridges LocalPlaybackControlling in VespertineArbitration to AppModel,
// PlayerController, VisualizerModel, and SystemOutputModel.
// SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation
import VespertineArbitration

final class AppLocalPlaybackAdapter: LocalPlaybackControlling, @unchecked Sendable {
    private weak var model: AppModel?

    init(model: AppModel) {
        self.model = model
    }

    var isLocallyPlaying: Bool {
        get async {
            await MainActor.run { [weak model] in
                guard let model else { return false }
                // Only local CoreAudio playback (not network UPnP/AirPlay renderers) competes for the local DAC.
                return model.player.renderer == nil && model.player.isPlaying
            }
        }
    }

    var isMacSoundOutputActive: Bool {
        get async {
            await MainActor.run { [weak model] in
                guard let model, let groups = model.speakerGroups?.groups else { return false }
                return model.settings.speakerGroupsFeature
                    && model.systemOutput.anyPublished(among: groups)
            }
        }
    }

    func pauseLocalPlaybackAndSuspendEngine() async {
        let player = await MainActor.run { [weak model] in model?.player }
        guard let player else { return }
        await player.pauseAndReleaseForExternal()
    }

    func setVisualizerSuspended(_ suspended: Bool) async {
        await MainActor.run { [weak model] in
            model?.visualizer.setArbitrationSuspended(suspended)
        }
    }

    func publishExternalSessionStatus(_ status: ExternalSessionStatus?) async {
        await MainActor.run { [weak model] in
            model?.updateExternalSessionStatus(status)
        }
    }
}
