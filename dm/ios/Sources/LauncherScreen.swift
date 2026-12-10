import SwiftUI
import UniformTypeIdentifiers

// Native SwiftUI transcription of Design/reference.html.
struct LauncherScreen: View {
    @StateObject private var model: LauncherPresentationModel

    init(model: LauncherPresentationModel? = nil) {
        _model = StateObject(wrappedValue: model ?? LauncherPresentationModel())
    }

    var body: some View {
        GeometryReader { proxy in
            let scale = min(
                proxy.size.width / LauncherTheme.designSize.width,
                proxy.size.height / LauncherTheme.designSize.height
            )

            LauncherSurface(model: model)
                .frame(width: LauncherTheme.designSize.width,
                       height: LauncherTheme.designSize.height)
                .scaleEffect(scale, anchor: .center)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .background(LauncherTheme.background)
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
    }
}

private struct LauncherSurface: View {
    @ObservedObject var model: LauncherPresentationModel
    @State private var isEditingProfile = false
    @State private var draftPlayerName = ""
    @State private var isShowingFolderPicker = false

    var body: some View {
        ZStack(alignment: .top) {
            LauncherTheme.surface

            LinearGradient(colors: [LauncherTheme.primary.opacity(0.10), .clear],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 112)
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                LauncherHeader(
                    model: model,
                    onEditProfile: beginEditingProfile
                )
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 4)

                Group {
                    switch model.tab {
                    case .play:
                        PlayPanel(model: model)
                    case .settings:
                        SettingsPanel(
                            model: model,
                            onEditProfile: beginEditingProfile,
                            onChooseCloudFolder: { isShowingFolderPicker = true }
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .animation(.easeOut(duration: 0.12), value: model.tab)
            }

            if isEditingProfile {
                ProfileEditorOverlay(
                    draftName: $draftPlayerName,
                    onCancel: { isEditingProfile = false },
                    onSave: {
                        model.updatePlayerName(draftPlayerName)
                        isEditingProfile = false
                    }
                )
                .transition(.opacity)
            }
        }
        .frame(width: LauncherTheme.designSize.width,
               height: LauncherTheme.designSize.height)
        .clipShape(RoundedRectangle(cornerRadius: LauncherTheme.radiusXL, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: LauncherTheme.radiusXL, style: .continuous)
                .stroke(LauncherTheme.outlineVariant, lineWidth: 1)
        }
        .animation(.easeOut(duration: 0.15), value: isEditingProfile)
        .fileImporter(
            isPresented: $isShowingFolderPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let folderURL = urls.first {
                model.selectCloudFolder(url: folderURL)
            }
        }
        .confirmationDialog(
            DmSaveSyncReport.chooseTitle,
            isPresented: isAskingSaveSync(.choose),
            titleVisibility: .visible,
            presenting: model.saveSyncReport
        ) { r in
            Button(r.localLabel(here: "iPhone")) { model.resolveSaveSyncPrompt(choice: r.localChoice) }
            Button(r.cloudLabel) { model.resolveSaveSyncPrompt(choice: r.cloudChoice) }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text(r.chooseMessage(here: "iPhone"))
        }
        .confirmationDialog(
            DmSaveSyncReport.unreadableTitle,
            isPresented: isAskingSaveSync(.unreadable),
            titleVisibility: .visible,
            presenting: model.saveSyncReport
        ) { _ in
            Button("Play This iPhone's Save") { model.resolveSaveSyncPrompt(choice: "offline") }
            Button("Try Again") { model.launch() }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text(r.unreadableMessage(here: "iPhone"))
        }
        .confirmationDialog(
            DmSaveSyncReport.missingTitle,
            isPresented: isAskingSaveSync(.missing),
            titleVisibility: .visible,
            presenting: model.saveSyncReport
        ) { r in
            Button("Try Again") { model.launch() }
            Button("Play Without Sending") { model.resolveSaveSyncPrompt(choice: "offline") }
            Button(r.sendLabel(here: "iPhone"), role: .destructive) { model.resolveSaveSyncPrompt(choice: r.localChoice) }
            Button("Cancel", role: .cancel) {}
        } message: { r in
            Text(r.missingMessage(here: "iPhone"))
        }
    }

    private func isAskingSaveSync(_ step: DmSaveSyncReport.Step) -> Binding<Bool> {
        Binding(
            get: { model.saveSyncPrompt == step },
            set: { if !$0 && model.saveSyncPrompt == step { model.saveSyncPrompt = nil } }
        )
    }

    private func beginEditingProfile() {
        draftPlayerName = model.playerName
        isEditingProfile = true
    }
}

private struct LauncherHeader: View {
    @ObservedObject var model: LauncherPresentationModel
    let onEditProfile: () -> Void

    var body: some View {
        ZStack {
            NavigationTabs(model: model)
                .frame(maxWidth: .infinity)

            Button(action: onEditProfile) {
                HStack(spacing: 4) {
                    LauncherSymbol("person", size: 15)
                    Text(model.playerName)
                        .font(LauncherTheme.label)
                        .tracking(0.6)
                }
                .foregroundStyle(LauncherTheme.onSurface)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(LauncherTheme.surfaceContainerHigh,
                            in: Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .stroke(LauncherTheme.outlineVariant.opacity(0.60), lineWidth: 1)
                }
            }
            .buttonStyle(PressableButtonStyle())
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityLabel("Player: \(model.playerName)")
            .accessibilityHint("Double tap to edit player name")
            .accessibilityIdentifier("launcher.profile-pill")
        }
        .frame(height: 44)
    }
}

private struct NavigationTabs: View {
    @ObservedObject var model: LauncherPresentationModel

    var body: some View {
        HStack(spacing: 4) {
            tabButton("Play", tab: .play)
            tabButton("Settings", tab: .settings)
        }
        .padding(4)
        .background(LauncherTheme.surfaceContainer,
                    in: RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous)
                .stroke(LauncherTheme.outlineVariant.opacity(0.50), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Launcher sections")
    }

    private func tabButton(_ title: String, tab: LauncherPresentationModel.Tab) -> some View {
        let selected = model.tab == tab
        return Button {
            withAnimation(.easeOut(duration: 0.12)) {
                model.tab = tab
            }
        } label: {
            Text(title)
                .font(LauncherTheme.title)
                .foregroundStyle(selected ? LauncherTheme.primary : LauncherTheme.onSurfaceVariant)
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .background(selected ? LauncherTheme.primary.opacity(0.15) : .clear,
                            in: RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous)
                        .stroke(selected ? LauncherTheme.primary.opacity(0.40) : .clear,
                                lineWidth: 1)
                }
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("launcher.tab.\(title.lowercased())")
    }
}

private struct PlayPanel: View {
    @ObservedObject var model: LauncherPresentationModel

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Image("HogwartsLegacy")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 80, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: LauncherTheme.radiusXL, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: LauncherTheme.radiusXL, style: .continuous)
                            .stroke(LauncherTheme.outlineVariant, lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 5)
                    .accessibilityLabel("Hogwarts Legacy game icon")

                Text(Self.gameTitle)
                    .font(LauncherTheme.display)
                    .tracking(-0.25)
                    .foregroundStyle(LauncherTheme.onSurface)
            }

            VStack(spacing: 8) {
                Button(action: model.launch) {
                    HStack(spacing: 8) {
                        if model.isLaunching {
                            ProgressView()
                                .controlSize(.small)
                                .tint(LauncherTheme.onPrimary)
                                .frame(width: 22, height: 22)
                        } else {
                            LauncherSymbol("play_arrow", size: 22, color: LauncherTheme.onPrimary, filled: true)
                        }

                        Text(model.isLaunching ? "Launching..." : "Play")
                            .font(LauncherTheme.playLabel)
                    }
                    .foregroundStyle(LauncherTheme.onPrimary)
                    .frame(width: 240)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(
                        LinearGradient(colors: [LauncherTheme.primary, LauncherTheme.secondary],
                                       startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 10, y: 5)
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(model.isLaunching)
                .accessibilityIdentifier("launcher.play")

                Text("Version \(Self.gameVersion)")
                    .font(LauncherTheme.version)
                    .monospacedDigit()
                    .foregroundStyle(LauncherTheme.onSurfaceVariant)
            }
        }
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("launcher.panel.play")
    }

    private static var gameTitle: String {
        let name = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty, name != "Mobile Game Launcher", name != "MobileGameLauncher" {
            return name
        }
        return "Hogwarts Legacy"
    }

    private static var gameVersion: String {
        let ver = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (ver?.isEmpty == false) ? ver! : "1.0"
    }
}

private struct SettingsPanel: View {
    @ObservedObject var model: LauncherPresentationModel
    let onEditProfile: () -> Void
    let onChooseCloudFolder: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            SettingsCard {
                SettingRow(icon: "person", title: "Profile") {
                    Button(action: onEditProfile) {
                        Text(model.playerName)
                            .font(LauncherTheme.label)
                            .tracking(0.6)
                            .foregroundStyle(LauncherTheme.primary)
                    }
                    .buttonStyle(CloudFolderButtonStyle())
                    .accessibilityIdentifier("launcher.profile-row")
                }

                SettingDivider()

                SettingRow(icon: "cloud", title: "Cloud saves") {
                    HStack(spacing: 8) {
                        Button(action: onChooseCloudFolder) {
                            Text(model.cloudsSaveTitle)
                                .font(LauncherTheme.label)
                                .tracking(0.6)
                                .foregroundStyle(LauncherTheme.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(CloudFolderButtonStyle())
                        .accessibilityIdentifier("launcher.cloud-saves")

                        if model.cloudFolderPath != nil {
                            Button(action: model.clearCloudFolder) {
                                LauncherSymbol("close", size: 14, color: LauncherTheme.onSurfaceVariant)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear cloud saves folder")
                            .accessibilityIdentifier("launcher.cloud-saves.clear")
                        }
                    }
                }
            }

            SettingsCard {
                SettingRow(icon: "console_mode", title: "Console") {
                    SegmentedControl(
                        values: ConsoleMode.allCases,
                        selection: $model.consoleMode,
                        accessibilityLabel: "Console mode"
                    ) { $0.title }
                }

                SettingDivider()

                SettingRow(icon: "auto_awesome", title: "Upscaling") {
                    SegmentedControl(
                        values: UpscalingMode.allCases,
                        selection: $model.upscaling,
                        accessibilityLabel: "Upscaling"
                    ) { $0.title }
                }

                SettingDivider()

                SettingRow(icon: "speed", title: "Frame rate") {
                    SegmentedControl(
                        values: FrameRate.allCases,
                        selection: $model.frameRate,
                        accessibilityLabel: "Frame rate"
                    ) { $0.title }
                }

                SettingDivider()

                SettingRow(icon: "vibration", title: "Haptics") {
                    GoldSwitch(isOn: $model.haptics)
                }
            }
        }
        .frame(maxWidth: 448)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("launcher.panel.settings")
    }
}

private struct ProfileEditorOverlay: View {
    @Binding var draftName: String
    let onCancel: () -> Void
    let onSave: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture(perform: onCancel)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    LauncherSymbol("person", size: 18)
                    Text("Edit Profile")
                        .font(LauncherTheme.title)
                        .foregroundStyle(LauncherTheme.onSurface)
                }

                TextField("Player name", text: $draftName)
                    .font(LauncherTheme.body)
                    .foregroundStyle(LauncherTheme.onSurface)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(LauncherTheme.surfaceContainer,
                                in: RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous)
                            .stroke(LauncherTheme.primary.opacity(0.50), lineWidth: 1)
                    }
                    .focused($isFocused)
                    .onSubmit(onSave)
                    .accessibilityIdentifier("launcher.profile-editor.field")

                HStack(spacing: 8) {
                    Spacer(minLength: 0)

                    Button("Cancel", action: onCancel)
                        .font(LauncherTheme.label)
                        .foregroundStyle(LauncherTheme.onSurfaceVariant)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityIdentifier("launcher.profile-editor.cancel")

                    Button("Save", action: onSave)
                        .font(LauncherTheme.label)
                        .foregroundStyle(LauncherTheme.onPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(LauncherTheme.primary,
                                    in: RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous))
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityIdentifier("launcher.profile-editor.save")
                }
            }
            .padding(16)
            .frame(width: 280)
            .background(LauncherTheme.surfaceContainerLow,
                        in: RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous)
                    .stroke(LauncherTheme.outlineVariant, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.40), radius: 20, y: 8)
            .onAppear {
                isFocused = true
            }
        }
        .accessibilityIdentifier("launcher.profile-editor")
    }
}

private struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(LauncherTheme.surfaceContainerLow,
                    in: RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: LauncherTheme.radiusMD, style: .continuous)
                .stroke(LauncherTheme.outlineVariant, lineWidth: 1)
        }
    }
}

private struct SettingRow<Control: View>: View {
    let icon: String
    let title: String
    @ViewBuilder let control: Control

    init(icon: String, title: String, @ViewBuilder control: () -> Control) {
        self.icon = icon
        self.title = title
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                LauncherSymbol(icon, size: 18)
                    .frame(width: 20, height: 20)
                Text(title)
                    .font(LauncherTheme.title)
            }
            .foregroundStyle(LauncherTheme.onSurface)

            Spacer(minLength: 0)

            control
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct SettingDivider: View {
    var body: some View {
        LauncherTheme.outlineVariant.opacity(0.50)
            .frame(height: 1)
    }
}

private struct SegmentedControl<Value: Identifiable & Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let accessibilityLabel: String
    let title: (Value) -> String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(values) { value in
                let selected = value == selection
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        selection = value
                    }
                } label: {
                    Text(title(value))
                        .font(LauncherTheme.label)
                        .tracking(0.6)
                        .monospacedDigit()
                        .foregroundStyle(selected ? LauncherTheme.onPrimary : LauncherTheme.onSurfaceVariant)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(selected ? LauncherTheme.primary : .clear,
                                    in: RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous))
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("launcher.\(accessibilityLabel.replacingOccurrences(of: " ", with: "-").lowercased()).\(title(value).lowercased())")
            }
        }
        .padding(4)
        .background(LauncherTheme.surfaceContainer,
                    in: RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: LauncherTheme.radiusSM, style: .continuous)
                .stroke(LauncherTheme.outlineVariant.opacity(0.60), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct GoldSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.12)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(isOn ? LauncherTheme.primary : LauncherTheme.surfaceContainerHighest)
                Circle()
                    .fill(isOn ? LauncherTheme.onPrimary : LauncherTheme.onSurface)
                    .frame(width: 20, height: 20)
                    .shadow(color: .black.opacity(0.20), radius: 2, y: 1)
                    .padding(.horizontal, 2)
            }
            .frame(width: 44, height: 24)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Haptics")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("launcher.haptics")
    }
}

// Material Symbols are bundled locally, so these glyphs render identically on
// iPhone, iPad and Mac without an SF-Symbol substitution or network lookup.
private struct LauncherSymbol: View {
    let name: String
    let size: CGFloat
    var color: Color = LauncherTheme.primary
    var filled = false

    init(_ name: String, size: CGFloat, color: Color = LauncherTheme.primary, filled: Bool = false) {
        self.name = name
        self.size = size
        self.color = color
        self.filled = filled
    }

    var body: some View {
        switch name {
        case "console_mode":
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(color, lineWidth: 1.8)
                .frame(width: 18, height: 11)
        default:
            MaterialSymbolView(name: name, size: size, color: color, filled: filled)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

private struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct CloudFolderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .underline(configuration.isPressed, color: LauncherTheme.primary)
    }
}

#if DEBUG
#Preview("Settings", traits: .landscapeLeft) {
    LauncherScreen()
}

#Preview("Play", traits: .landscapeLeft) {
    LauncherScreenPreview(tab: .play)
}

private struct LauncherScreenPreview: View {
    @StateObject private var model: LauncherPresentationModel

    init(tab: LauncherPresentationModel.Tab) {
        let model = LauncherPresentationModel()
        model.tab = tab
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        GeometryReader { proxy in
            let scale = min(
                proxy.size.width / LauncherTheme.designSize.width,
                proxy.size.height / LauncherTheme.designSize.height
            )
            LauncherSurface(model: model)
                .frame(width: LauncherTheme.designSize.width,
                       height: LauncherTheme.designSize.height)
                .scaleEffect(scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LauncherTheme.background)
        }
    }
}
#endif
