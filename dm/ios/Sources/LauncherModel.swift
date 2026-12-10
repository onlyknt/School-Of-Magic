import Combine
import Foundation

enum ConsoleMode: String, CaseIterable, Identifiable {
    case handheld, docked
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var dmEnvValue: String {
        switch self {
        case .handheld: return "0"
        case .docked: return "1"
        }
    }

    init?(dmEnvValue: String) {
        switch dmEnvValue {
        case "0": self = .handheld
        case "1": self = .docked
        default: return nil
        }
    }
}

enum UpscalingMode: String, CaseIterable, Identifiable {
    case dlss, metalFX
    var id: String { rawValue }
    var title: String { self == .dlss ? "DLSS" : "MetalFX" }

    var dmEnvValue: String {
        switch self {
        case .dlss: return "off"
        case .metalFX: return "metalfx"
        }
    }

    init?(dmEnvValue: String) {
        switch dmEnvValue.lowercased() {
        case "off", "dlss": self = .dlss
        case "metalfx": self = .metalFX
        default: return nil
        }
    }
}

enum FrameRate: Int, CaseIterable, Identifiable {
    case thirty = 30, sixty = 60
    var id: Int { rawValue }
    var title: String { String(rawValue) }
    var dmEnvValue: String { String(rawValue) }

    init?(dmEnvValue: String) {
        guard let value = Int(dmEnvValue), let rate = FrameRate(rawValue: value) else {
            return nil
        }
        self = rate
    }
}

@MainActor
final class LauncherPresentationModel: ObservableObject {
    enum Tab: String {
        case play
        case settings
    }

    enum DmEnv {
        static let opMode = "DM_OPMODE"
        static let presentUpscale = "DM_PRESENT_UPSCALE"
        static let fpsTarget = "DM_FPS_TARGET"
        static let touchHaptics = "DM_TOUCH_HAPTICS"
        static let rumble = "DM_RUMBLE"
        static let nick = "DM_NICK"
        static let saveSync = "DM_SAVE_SYNC"
        static let saveSyncChoice = "DM_SAVE_SYNC_CHOICE"
    }

    private enum Keys {
        static let tab = "launcher.tab"
        static let playerName = "launcher.playerName"
        static let cloudFolderName = "launcher.cloudFolderName"
        static let cloudFolderPath = "launcher.cloudFolderPath"
        static func env(_ name: String) -> String { "launcher." + name }
    }

    private let defaults: UserDefaults
    private let fixedKeys: Set<String>
    private let ignoreSaved: Bool
    private var launchTask: Task<Void, Never>?
    var onPlay: (() -> Void)?

    @Published var tab: Tab {
        didSet { defaults.set(tab.rawValue, forKey: Keys.tab) }
    }

    @Published var playerName: String {
        didSet { defaults.set(playerName, forKey: Keys.playerName) }
    }

    @Published var consoleMode: ConsoleMode {
        didSet {
            if !ignoreSaved && !fixedKeys.contains(DmEnv.opMode) {
                defaults.set(consoleMode.dmEnvValue, forKey: Keys.env(DmEnv.opMode))
            }
        }
    }

    @Published var upscaling: UpscalingMode {
        didSet {
            if !ignoreSaved && !fixedKeys.contains(DmEnv.presentUpscale) {
                defaults.set(upscaling.dmEnvValue, forKey: Keys.env(DmEnv.presentUpscale))
            }
        }
    }

    @Published var frameRate: FrameRate {
        didSet {
            if !ignoreSaved && !fixedKeys.contains(DmEnv.fpsTarget) {
                defaults.set(frameRate.dmEnvValue, forKey: Keys.env(DmEnv.fpsTarget))
            }
        }
    }

    @Published var haptics: Bool {
        didSet {
            if !ignoreSaved {
                let flag = haptics ? "1" : "0"
                if !fixedKeys.contains(DmEnv.touchHaptics) {
                    defaults.set(flag, forKey: Keys.env(DmEnv.touchHaptics))
                }
                if !fixedKeys.contains(DmEnv.rumble) {
                    defaults.set(flag, forKey: Keys.env(DmEnv.rumble))
                }
            }
        }
    }

    @Published private(set) var cloudFolderPath: String? {
        didSet { defaults.set(cloudFolderPath, forKey: Keys.cloudFolderPath) }
    }

    @Published private(set) var cloudsSaveTitle: String {
        didSet { defaults.set(cloudsSaveTitle, forKey: Keys.cloudFolderName) }
    }

    @Published private(set) var isLaunching = false
    @Published var saveSyncReport: DmSaveSyncReport?
    @Published var saveSyncPrompt: DmSaveSyncReport.Step?

    init(defaults: UserDefaults = .standard, onPlay: (() -> Void)? = nil) {
        self.defaults = defaults
        self.onPlay = onPlay

        let env = ProcessInfo.processInfo.environment
        let launchKeys = Set((env["DM_ENV_LAUNCH_KEYS"] ?? "").split(separator: " ").map(String.init))
        let fileKeys = Set((env["DM_ENV_FILE_KEYS"] ?? "").split(separator: " ").map(String.init))
        self.fixedKeys = launchKeys.union(fileKeys)
        self.ignoreSaved = env["DM_SAVED_CHOICES"] == "0"

        if let rawTab = defaults.string(forKey: Keys.tab), let savedTab = Tab(rawValue: rawTab) {
            self.tab = savedTab
        } else {
            self.tab = .settings
        }

        let slot = DmLauncherBridge.effectiveAccountSlot(defaults: defaults)
        if let nick = DmLauncherBridge.accountNickname(slot: slot) {
            self.playerName = nick
        } else {
            let savedName = defaults.string(forKey: Keys.playerName)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            self.playerName = (savedName?.isEmpty == false) ? savedName! : "Player"
        }

        if fixedKeys.contains(DmEnv.opMode), let v = env[DmEnv.opMode], let mode = ConsoleMode(dmEnvValue: v) {
            self.consoleMode = mode
        } else if !ignoreSaved, let saved = defaults.string(forKey: Keys.env(DmEnv.opMode)), let mode = ConsoleMode(dmEnvValue: saved) {
            self.consoleMode = mode
        } else {
            self.consoleMode = .handheld
        }

        if fixedKeys.contains(DmEnv.presentUpscale), let v = env[DmEnv.presentUpscale], let up = UpscalingMode(dmEnvValue: v) {
            self.upscaling = up
        } else if !ignoreSaved, let saved = defaults.string(forKey: Keys.env(DmEnv.presentUpscale)), let up = UpscalingMode(dmEnvValue: saved) {
            self.upscaling = up
        } else {
            self.upscaling = .dlss
        }

        if fixedKeys.contains(DmEnv.fpsTarget), let v = env[DmEnv.fpsTarget], let fps = FrameRate(dmEnvValue: v) {
            self.frameRate = fps
        } else if !ignoreSaved, let saved = defaults.string(forKey: Keys.env(DmEnv.fpsTarget)), let fps = FrameRate(dmEnvValue: saved) {
            self.frameRate = fps
        } else {
            self.frameRate = .thirty
        }

        if fixedKeys.contains(DmEnv.touchHaptics), let v = env[DmEnv.touchHaptics] {
            self.haptics = v != "0"
        } else if !ignoreSaved, let saved = defaults.string(forKey: Keys.env(DmEnv.touchHaptics)) {
            self.haptics = saved != "0"
        } else {
            self.haptics = true
        }

        var stale = false
        if let hostPath = DmLauncherBridge.cloudSavesPath(stale: &stale), !hostPath.isEmpty {
            self.cloudFolderPath = hostPath
            self.cloudsSaveTitle = Self.displayTitle(forCloudPath: hostPath)
        } else {
            let savedPath = defaults.string(forKey: Keys.cloudFolderPath)
            self.cloudFolderPath = savedPath
            if let savedPath, !savedPath.isEmpty {
                self.cloudsSaveTitle = defaults.string(forKey: Keys.cloudFolderName) ?? Self.displayTitle(forCloudPath: savedPath)
            } else {
                self.cloudsSaveTitle = "Choose Folder..."
            }
        }
    }

    deinit {
        launchTask?.cancel()
    }

    private static func displayTitle(forCloudPath path: String) -> String {
        if path.contains("Mobile Documents") {
            return "iCloud Synced"
        }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "iCloud Synced" : name
    }

    func updatePlayerName(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "Player" : String(trimmed.prefix(24))
        playerName = resolved
        let slot = DmLauncherBridge.effectiveAccountSlot(defaults: defaults)
        DmLauncherBridge.setAccountNickname(slot: slot, name: resolved)
    }

    func selectCloudFolder(url: URL) {
        guard DmLauncherBridge.storeCloudSaves(url: url) else { return }
        cloudFolderPath = url.path
        cloudsSaveTitle = Self.displayTitle(forCloudPath: url.path)
    }

    func clearCloudFolder() {
        DmLauncherBridge.clearCloudSaves()
        cloudFolderPath = nil
        cloudsSaveTitle = "Choose Folder..."
    }

    func applyToEnvironment(persist: Bool = true) {
        func set(_ key: String, _ value: String) {
            guard !fixedKeys.contains(key) else { return }
            if persist && !ignoreSaved {
                defaults.set(value, forKey: Keys.env(key))
            }
            setenv(key, value, 1)
        }

        set(DmEnv.opMode, consoleMode.dmEnvValue)
        set(DmEnv.presentUpscale, upscaling.dmEnvValue)
        set(DmEnv.fpsTarget, frameRate.dmEnvValue)
        let hapticsFlag = haptics ? "1" : "0"
        set(DmEnv.touchHaptics, hapticsFlag)
        set(DmEnv.rumble, hapticsFlag)
        set(DmEnv.nick, playerName)

        if let cloudFolderPath, !cloudFolderPath.isEmpty, !fixedKeys.contains(DmEnv.saveSync) {
            setenv(DmEnv.saveSync, cloudFolderPath, 1)
        }
    }

    func launch() {
        guard !isLaunching else { return }
        isLaunching = true
        applyToEnvironment(persist: true)
        DmLauncherBridge.applyCloudSavesEnv()

        let envFolder = getenv(DmEnv.saveSync).map { String(cString: $0) }
        if let envFolder, DmSaveSyncReport.syncEnabled(envFolder) {
            let defaultsRef = defaults
            launchTask?.cancel()
            launchTask = Task { @MainActor [weak self] in
                let report = await Task.detached(priority: .userInitiated) {
                    DmLauncherBridge.compareCloudSave(folder: envFolder, defaults: defaultsRef)
                }.value
                guard let self, !Task.isCancelled else { return }
                switch DmSaveSyncReport.step(report) {
                case .play(let choice):
                    self.completeLaunch(saveSyncChoice: choice)
                case let step:
                    self.isLaunching = false
                    self.saveSyncReport = report
                    self.saveSyncPrompt = step
                }
            }
            return
        }

        completeLaunch(saveSyncChoice: nil)
    }

    func resolveSaveSyncPrompt(choice: String?) {
        saveSyncPrompt = nil
        isLaunching = true
        completeLaunch(saveSyncChoice: choice)
    }

    private func completeLaunch(saveSyncChoice: String?) {
        DmLauncherBridge.applyAccountToEnv(defaults: defaults)
        if let saveSyncChoice {
            setenv(DmEnv.saveSyncChoice, saveSyncChoice, 1)
        }
        if let onPlay {
            isLaunching = false
            onPlay()
        } else {
            launchTask?.cancel()
            launchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                self?.isLaunching = false
            }
        }
    }
}
