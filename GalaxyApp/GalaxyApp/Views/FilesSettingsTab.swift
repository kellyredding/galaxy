import Galactic
import SwiftUI

/// Settings for the Files surface: how much of a file a search result shows,
/// and which folders a search skips.
///
/// **Both cards come from the package.** The list of skipped folders is shared
/// by every app on the Mac through one file under `~/.galactic`; the lines of
/// context are this app's.
///
/// They will not match the cards on the neighbouring tabs. This app declares its
/// own `SettingsCard` and `SettingsRow`, which shadow the package's for its own
/// call sites — but these two views build their cards inside the package, where
/// the shadowing does not reach.
struct FilesSettingsTab: View {
    @ObservedObject var settingsManager: SettingsManager

    var body: some View {
        VStack(spacing: 16) {
            FilesSettingsView(
                searchContextLines: $settingsManager.settings
                    .fileSearchContextLines
            )
            SkippedFoldersSettingsView()
        }
        .padding(16)
    }
}
