import SwiftUI
import AppKit

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @State private var draft = StudioSettings()
    @State private var isSaving = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                PageHeader(
                    title: "Settings",
                    subtitle: "Choose a Hogwarts Legacy destination and configure the output and builder defaults.")
                ConnectedDevicesCard(state: state)
                card
            }
            .frame(maxWidth: 896)
            .padding(.horizontal, Theme.Space.lg)
            .padding(.top, Theme.Space.lg)
            .padding(.bottom, Theme.Space.xl)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            draft = StudioSettings.load(from: state.defaults)
        }
        // A pull completing in AppState persists the destination there; mirror it into the
        // draft so this (possibly recreated) view can never Save a stale repo path over it.
        .onChange(of: state.settings.repositoryFolder) { _, newValue in
            if draft.repositoryFolder != newValue { draft.repositoryFolder = newValue }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            repoField
            folderField(label: "Default Mac app output folder",
                        text: $draft.outputFolder, placeholder: "")

            gpuSection

            VStack(alignment: .leading, spacing: Theme.Space.md) {
                SettingToggle(isOn: $draft.cacheChunks,
                              text: "Cache extracted .nup chunks and shader intermediates for faster rebuilds")
                SettingToggle(isOn: $draft.metalAcceleration,
                              text: "Enable Metal GPU acceleration during shader compilation (pipeline always compiles shaders via Metal)")
                SettingToggle(isOn: $draft.bundleIPA,
                              text: "Bundle iOS builds into a .ipa in the output folder instead of installing on the selected device")
            }

            HStack(spacing: Theme.Space.md) {
                Button("Save settings") { save() }
                    .buttonStyle(PrimaryPillButtonStyle())
                    .disabled(isSaving || state.isPullingRepo)
                Text(state.settingsNotice)
                    .font(Theme.Typo.monoSm)
                    .foregroundColor(Theme.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, Theme.Space.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    /// SchoolOfMagic repository path, with Select (folder picker) and Pull from GitHub
    /// (clone/pull https://github.com/onlyknt/School-Of-Magic into the path, or the
    /// app-default checkout when the path is empty).
    private var repoField: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("SchoolOfMagic repository (SDK) path")
                .font(Theme.Typo.labelSm)
                .foregroundColor(Theme.onSurfaceVariant)
            HStack(spacing: Theme.Space.sm) {
                TextField("", text: $draft.repositoryFolder)
                    .textFieldStyle(.plain)
                    .font(Theme.Typo.monoMd)
                    .foregroundColor(Theme.onSurface)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.sm)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.base).fill(Theme.surfaceLow))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.base)
                        .strokeBorder(Theme.outlineVariant, lineWidth: 1))
                    .disabled(state.isPullingRepo)
                Button("Select") { browse($draft.repositoryFolder) }
                    .buttonStyle(SecondaryPillButtonStyle())
                    .disabled(state.isPullingRepo)
                Button(state.isPullingRepo ? "Pulling…" : "Pull from GitHub") { pullRepo() }
                    .buttonStyle(SecondaryPillButtonStyle())
                    .disabled(state.isPullingRepo)
            }
            if let status = state.repoPullStatus {
                Text(status)
                    .font(Theme.Typo.monoSm)
                    .foregroundColor(Theme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { state.cancelRepositoryPull() }
    }

    private func pullRepo() {
        let typed = draft.repositoryFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        // An emptied field means the app-default checkout, explicitly — not the saved path.
        let destination: URL = typed.isEmpty ? RepoPuller.defaultDestination
            : URL(fileURLWithPath: (typed as NSString).expandingTildeInPath, isDirectory: true)
        Task {
            await state.pullRepository(destination: destination)
            draft.repositoryFolder = state.settings.repositoryFolder
        }
    }

    /// MTL4 pipeline-archive GPU selection. Passed to the pipeline as `--gpu`: Profile passes
    /// nothing (the game's profile decides — `pso_gpu`/`pso_mtl4`, else g18p on iOS; this
    /// Mac's GPU on mac-app), Custom builds the archive for exactly the ticked GPU families
    /// so an IPA/app works on those devices, None builds none (device compiles on first
    /// start). Each custom GPU costs about 650 MB of app and minutes of build time.
    private var gpuSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("MTL4 pipeline archive — GPU families")
                .font(Theme.Typo.labelSm)
                .foregroundColor(Theme.onSurfaceVariant)
            HStack(spacing: Theme.Space.sm) {
                ForEach(GPUArchiveMode.allCases, id: \.self) { mode in
                    Button(modeLabel(mode)) { draft.gpuArchiveMode = mode }
                        .buttonStyle(SecondaryPillButtonStyle())
                        .opacity(draft.gpuArchiveMode == mode ? 1 : 0.55)
                        .accessibilityAddTraits(draft.gpuArchiveMode == mode ? [.isSelected, .isButton] : .isButton)
                }
            }
            if draft.gpuArchiveMode == .custom {
                chips
            }
        }
    }

    private func modeLabel(_ mode: GPUArchiveMode) -> String {
        switch mode {
        case .auto: return "Profile"
        case .custom: return "Select"
        case .none: return "No archive"
        }
    }

    private var chips: some View {
        // Flow layout by hand: fixed-width wrapping rows of toggle chips.
        let columns = [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: Theme.Space.sm, alignment: .leading)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.sm) {
            ForEach(gpuFamilyCatalogue, id: \.token) { family in
                let isOn = draft.gpuFamilies.contains(family.token)
                Button {
                    if isOn {
                        // Keep at least one family ticked: an empty Custom selection would
                        // silently mean Auto this session and g18p after relaunch.
                        guard draft.gpuFamilies.count > 1 else { return }
                        draft.gpuFamilies.removeAll { $0 == family.token }
                    } else {
                        draft.gpuFamilies.append(family.token)
                    }
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(isOn ? Theme.primary : Theme.onSurfaceVariant)
                        Text(family.label)
                            .font(Theme.Typo.monoSm)
                            .foregroundColor(Theme.onSurface)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, Theme.Space.sm)
                    .padding(.vertical, Theme.Space.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.base)
                        .fill(isOn ? Theme.primary.opacity(0.12) : Theme.surfaceLow))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.base)
                        .strokeBorder(isOn ? Theme.primary : Theme.outlineVariant, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(family.label)
                .accessibilityValue(isOn ? "Included in MTL4 archive" : "Not included")
                .accessibilityAddTraits(isOn ? [.isSelected, .isButton] : .isButton)
            }
        }
    }

    @ViewBuilder
    private func folderField(label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label)
                .font(Theme.Typo.labelSm)
                .foregroundColor(Theme.onSurfaceVariant)
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(Theme.Typo.monoMd)
                .foregroundColor(Theme.onSurface)
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.base).fill(Theme.surfaceLow))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.base)
                    .strokeBorder(Theme.outlineVariant, lineWidth: 1))
            Button("Select") { browse(text) }
                .buttonStyle(SecondaryPillButtonStyle())
                .padding(.top, Theme.Space.xs)
        }
    }

    private func browse(_ target: Binding<String>) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { target.wrappedValue = url.path }
    }

    private func save() {
        isSaving = true
        Task {
            state.saveSettings(draft)
            isSaving = false
        }
    }
}

struct SettingToggle: View {
    @Binding var isOn: Bool
    let text: String

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Button { withAnimation(.easeOut(duration: 0.12)) { isOn.toggle() } } label: {
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? Theme.primary : Theme.surfaceHigh)
                    Circle()
                        .fill(isOn ? Theme.onPrimary : Theme.onSurfaceVariant)
                        .frame(width: 20, height: 20)
                        .padding(2)
                }
                .frame(width: 44, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(text)
            .accessibilityValue(isOn ? "On" : "Off")

            Text(text)
                .font(Theme.Typo.bodyMd)
                .foregroundColor(Theme.onSurface)
                .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { isOn.toggle() } }
        }
    }
}
