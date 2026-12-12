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

/// One Dev tab scalability level. Low…Cinematic are the Phoenix levels (`EPhoenixScalabilityLevel`):
/// the raw value is the digit written to `sg.<Group>Quality` in the game's GameUserSettings.ini
/// ([ScalabilityGroups]), where the stock Switch profile stores 0 (Low) for every group. Minimum
/// sits below Low at half of Low's values: the ini has no digit for it (it writes Low's 0), so its halved values ride
/// the host's per-CVar overrides instead (see applyToEnvironment).
enum ScalabilityLevel: Int, CaseIterable, Identifiable {
    case minimum = -1
    case low, medium, high, epic, cinematic
    var id: Int { rawValue }
    /// Segmented-control label; the full name is the accessibility value.
    var title: String {
        switch self {
        case .minimum: return "Min"
        case .low: return "Low"
        case .medium: return "Med"
        case .high: return "High"
        case .epic: return "Epic"
        case .cinematic: return "Cine"
        }
    }
    var fullTitle: String {
        switch self {
        case .minimum: return "Minimum"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .epic: return "Epic"
        case .cinematic: return "Cinematic"
        }
    }
    var sgValue: String { String(max(rawValue, 0)) }

    /// The levels the Dev tab's segmented controls offer. Epic is left out: on this profile it
    /// carries the same values as Cinematic, and the stored case remains only so previously saved
    /// Epic choices load (they are read back as Cinematic).
    static let selectableCases: [ScalabilityLevel] = [.minimum, .low, .medium, .high, .cinematic]
}

/// Which Dev tab preset is active. A18 is the locked custom profile: while it is active the manual
/// group and toggle controls are greyed out; any manual change under another preset (or Custom)
/// makes the tab Custom. Default is the stock Switch profile (every group Low, stock toggles).
enum DevPreset: String, CaseIterable {
    case custom, a18, low, medium, high, cinematic

    var title: String {
        switch self {
        case .custom: return "Custom"
        case .a18: return "A18"
        case .low: return "Default"
        case .medium: return "Med"
        case .high: return "High"
        case .cinematic: return "Cine"
        }
    }
}

/// Device-RAM class for the host's memory budgets (the Dev tab's Memory row): 8 GB keeps the tuned
/// stock eviction bands and the profile's app pool/mapping; 12 GB raises the eviction bands for
/// ~12 GB devices (~8 GB free); 16 GB uncaps (console-native 9 GiB app pool, no proactive eviction -
/// the whole Switch 2 memory footprint fits). Host-side sizing, not a game setting: it never unlocks
/// A18, no preset touches it, and Reset returns it to 8 GB.
enum DevMemMode: String, CaseIterable, Identifiable {
    case gb8 = "8", gb12 = "12", gb16 = "16"

    var id: String { rawValue }
    var title: String { "\(rawValue) GB" }

    /// DM_ALIAS_SIZE matching the mode's app pool (pool + the profile's 384 MiB mapping slack);
    /// nil at 8 GB keeps the profile's mapping untouched.
    var aliasSizeEnv: String? {
        switch self {
        case .gb8: return nil
        case .gb12: return "0x198000000"   // 6 GiB pool in a 6.375 GiB alias region
        case .gb16: return "0x258000000"   // 9 GiB pool in a 9.375 GiB alias region
        }
    }
}

/// A Phoenix scalability group: one row of the Dev tab, applied by the game from its own
/// DefaultScalability.ini tables when the matching `sg.` digit is raised.
enum ScalabilityGroup: String, CaseIterable, Identifiable {
    case viewDistance = "ViewDistanceQuality"
    case antiAliasing = "AntiAliasingQuality"
    case shadow = "ShadowQuality"
    case postProcess = "PostProcessQuality"
    case texture = "TextureQuality"
    case effects = "EffectsQuality"
    case foliage = "FoliageQuality"
    case shading = "ShadingQuality"
    case volumetrics = "VolumetricsQuality"
    case sky = "SkyQuality"
    case population = "PopulationQuality"
    case raytracing = "RaytracingQuality"

    var id: String { rawValue }
    var sgName: String { "sg." + rawValue }

    var title: String {
        switch self {
        case .viewDistance: return "View distance"
        case .antiAliasing: return "Anti-aliasing"
        case .shadow: return "Shadow"
        case .postProcess: return "Post process"
        case .texture: return "Texture"
        case .effects: return "Effects"
        case .foliage: return "Foliage"
        case .shading: return "Shading"
        case .volumetrics: return "Volumetrics"
        case .sky: return "Sky"
        case .population: return "Population"
        case .raytracing: return "Ray tracing"
        }
    }

    var icon: String {
        switch self {
        case .viewDistance: return "visibility"
        case .antiAliasing: return "blur_on"
        case .shadow: return "dark_mode"
        case .postProcess: return "tune"
        case .texture: return "texture"
        case .effects: return "auto_awesome"
        case .foliage: return "forest"
        case .shading: return "palette"
        case .volumetrics: return "foggy"
        case .sky: return "wb_sunny"
        case .population: return "group"
        case .raytracing: return "diamond"
        }
    }
}

@MainActor
final class LauncherPresentationModel: ObservableObject {
    enum Tab: String {
        case play
        case settings
        case dev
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
        static func sg(_ group: ScalabilityGroup) -> String { "launcher.sg." + group.rawValue }
        static func devToggle(_ name: String) -> String { "launcher.dev." + name }
        static let devPreset = "launcher.devPreset"
        static let devMemMode = "launcher.devMemMode"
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

    // Dev tab: every Phoenix scalability group at the stock Switch level (Low), plus the
    // post-effect / tracing / frame toggles the game's GameUserSettings.ini carries. Defaults are
    // the values in a stock save, so an untouched Dev tab leaves the game exactly as shipped.
    @Published var scalability: [ScalabilityGroup: ScalabilityLevel] = [:]

    @Published var depthOfField: Bool = true {
        didSet { persistToggle(depthOfField, "depthOfField") }
    }
    @Published var chromaticAberration: Bool = true {
        didSet { persistToggle(chromaticAberration, "chromaticAberration") }
    }
    @Published var filmGrain: Bool = true {
        didSet { persistToggle(filmGrain, "filmGrain") }
    }
    @Published var motionBlur: Bool = true {
        didSet { persistToggle(motionBlur, "motionBlur") }
    }
    @Published var cineCameraShake: Bool = true {
        didSet { persistToggle(cineCameraShake, "cineCameraShake") }
    }
    @Published var raytracingShadows: Bool = false {
        didSet { persistToggle(raytracingShadows, "raytracingShadows") }
    }
    @Published var raytracingReflections: Bool = false {
        didSet { persistToggle(raytracingReflections, "raytracingReflections") }
    }
    @Published var raytracingAO: Bool = false {
        didSet { persistToggle(raytracingAO, "raytracingAO") }
    }
    @Published var vsync: Bool = true {
        didSet { persistToggle(vsync, "vsync") }
    }
    @Published var dynamicResolution: Bool = false {
        didSet { persistToggle(dynamicResolution, "dynamicResolution") }
    }
    @Published var frameRateUncapped: Bool = false {
        didSet { persistToggle(frameRateUncapped, "frameRateUncapped") }
    }

    /// The Dev tab preset last applied (persisted). While it is A18 the manual controls below the
    /// preset row are greyed out and disabled in the UI.
    @Published var devPreset: DevPreset = .custom {
        didSet { if !ignoreSaved { defaults.set(devPreset.rawValue, forKey: Keys.devPreset) } }
    }
    var a18Locked: Bool { devPreset == .a18 }

    /// The Dev tab Memory row (persisted): the host memory-budget class. Independent of the preset
    /// lock - A18 greys out the game-setting controls, not the device sizing.
    @Published var devMemMode: DevMemMode = .gb8 {
        didSet { if !ignoreSaved { defaults.set(devMemMode.rawValue, forKey: Keys.devMemMode) } }
    }
    private var applyingPreset = false

    private func persistToggle(_ value: Bool, _ name: String) {
        if !ignoreSaved { defaults.set(value, forKey: Keys.devToggle(name)) }
        noteManualDevChange()
    }

    /// A manual edit outside a preset application makes the tab Custom (and unlocks A18's grey-out).
    private func noteManualDevChange() {
        if !applyingPreset && devPreset != .custom { devPreset = .custom }
    }

    private func applyingDevPreset(_ body: () -> Void) {
        let was = applyingPreset
        applyingPreset = true
        body()
        applyingPreset = was
    }

    func setScalability(_ level: ScalabilityLevel, group: ScalabilityGroup) {
        scalability[group] = level
        if !ignoreSaved {
            defaults.set(level.rawValue, forKey: Keys.sg(group))
        }
        noteManualDevChange()
    }

    func resetDevSettings() {
        applyingDevPreset {
            for group in ScalabilityGroup.allCases {
                setScalability(.low, group: group)
            }
            depthOfField = true
            chromaticAberration = true
            filmGrain = true
            motionBlur = true
            cineCameraShake = true
            raytracingShadows = false
            raytracingReflections = false
            raytracingAO = false
            vsync = true
            dynamicResolution = false
            frameRateUncapped = false
            devMemMode = .gb8
        }
        devPreset = .low
    }

    /// Uniform presets (Med/High/Cine buttons): every group at one level, toggles untouched, and
    /// the manual controls stay enabled (only A18 locks).
    func applyScalabilityPreset(_ level: ScalabilityLevel) {
        let preset: DevPreset
        switch level {
        case .low: preset = .low
        case .medium: preset = .medium
        case .high: preset = .high
        case .cinematic: preset = .cinematic
        case .minimum, .epic: preset = .custom
        }
        applyingDevPreset {
            for group in ScalabilityGroup.allCases {
                setScalability(level, group: group)
            }
        }
        devPreset = preset
    }

    /// The A18 profile for iPhone 16 Pro Max: cut draw calls, streaming RAM and shadow/cloud GPU
    /// cost at Minimum below Low, keep the texture and shader-permutation groups at the safe stock
    /// Low, strip the post effects, and pace at 30 fps with dynamic resolution as the safety valve.
    /// Shading goes to Minimum only when the Switch Handheld material tier (0/Low) is cooked in the
    /// RomFS - confirmed on device - so it exports DM_UE_MATERIAL_QUALITY=0 (see applyToEnvironment);
    /// without that confirmation Shading stays Low.
    func applyA18ProPreset(handheldMaterialTierCooked: Bool = true) {
        applyingDevPreset {
            setScalability(.minimum, group: .viewDistance)
            setScalability(.minimum, group: .population)
            setScalability(.minimum, group: .foliage)
            setScalability(.minimum, group: .shadow)
            setScalability(.minimum, group: .sky)
            setScalability(.minimum, group: .effects)
            setScalability(.low, group: .texture)
            setScalability(.low, group: .antiAliasing)
            setScalability(.low, group: .postProcess)
            setScalability(.low, group: .volumetrics)
            setScalability(.low, group: .raytracing)
            setScalability(handheldMaterialTierCooked ? .minimum : .low, group: .shading)

            depthOfField = false
            motionBlur = false
            chromaticAberration = false
            filmGrain = false
            cineCameraShake = false
            raytracingShadows = false
            raytracingReflections = false
            raytracingAO = false
            vsync = true
            dynamicResolution = true
            frameRateUncapped = false
        }
        devPreset = .a18
    }

    /// What the Dev tab chose, for log.txt (written on every apply): every group and toggle at
    /// its chosen level, with the reminder that the stock Switch defaults are Low/0.
    var devSettingsSummary: String {
        let groups = ScalabilityGroup.allCases
            .map { "\($0.title)=\((scalability[$0] ?? .low).fullTitle)" }
            .joined(separator: ", ")
        func onOff(_ value: Bool) -> String { value ? "On" : "Off" }
        let toggles = [
            ("Depth of field", onOff(depthOfField)),
            ("Chromatic aberration", onOff(chromaticAberration)),
            ("Film grain", onOff(filmGrain)),
            ("Motion blur", onOff(motionBlur)),
            ("Cine camera shake", onOff(cineCameraShake)),
            ("Ray-traced shadows", onOff(raytracingShadows)),
            ("Ray-traced reflections", onOff(raytracingReflections)),
            ("Ray-traced AO", onOff(raytracingAO)),
            ("VSync", onOff(vsync)),
            ("Dynamic resolution", onOff(dynamicResolution)),
            ("Uncapped frame rate", onOff(frameRateUncapped)),
        ].map { "\($0.0)=\($0.1)" }.joined(separator: ", ")
        let preset = devPreset == .a18 ? "A18 (locked)" : devPreset.title
        return "[dev] Dev tab settings: \(groups)\n"
            + "[dev] Toggles: \(toggles)\n"
            + "[dev] Preset: \(preset)\n"
            + "[dev] Memory: \(devMemMode.title)\n"
            + "[dev] Switch defaults are Low/0 for every group (stock Switch profile)."
    }

    /// The GameUserSettings.ini key/value pairs the Dev tab writes on Play: each group's `sg.`
    /// digit, then the toggles under their PhoenixGameSettings names (the camera post effects
    /// live inside its CameraSettings struct, the rest are top-level keys).
    var devGameSettings: [(String, String)] {
        var pairs: [(String, String)] = ScalabilityGroup.allCases.map {
            ($0.sgName, (scalability[$0] ?? .low).sgValue)
        }
        func yn(_ value: Bool) -> String { value ? "True" : "False" }
        pairs += [
            ("bDepthOfField", yn(depthOfField)),
            ("bChromaticAberration", yn(chromaticAberration)),
            ("bFilmGrain", yn(filmGrain)),
            ("bMotionBlur", yn(motionBlur)),
            ("bCineCameraShake", yn(cineCameraShake)),
            ("bEnableRaytracingShadows", yn(raytracingShadows)),
            ("bEnableRaytracingReflections", yn(raytracingReflections)),
            ("bEnableRaytracingAO", yn(raytracingAO)),
            ("bUseVSync", yn(vsync)),
            ("bUseDynamicResolution", yn(dynamicResolution)),
            ("bFrameRateUncapped", yn(frameRateUncapped)),
        ]
        return pairs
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

        if !ignoreSaved, let savedPreset = defaults.string(forKey: Keys.devPreset), let preset = DevPreset(rawValue: savedPreset) {
            self.devPreset = preset
        } else {
            self.devPreset = .custom
        }

        if !ignoreSaved, let savedMem = defaults.string(forKey: Keys.devMemMode), let memMode = DevMemMode(rawValue: savedMem) {
            self.devMemMode = memMode
        } else {
            self.devMemMode = .gb8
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

        var savedScalability: [ScalabilityGroup: ScalabilityLevel] = [:]
        for group in ScalabilityGroup.allCases {
            if !ignoreSaved,
               let saved = defaults.object(forKey: Keys.sg(group)) as? Int,
               let level = ScalabilityLevel(rawValue: saved) {
                // Epic is no longer offered in the UI (it matches Cinematic here), so a saved Epic reads back as Cine.
                savedScalability[group] = level == .epic ? .cinematic : level
            } else {
                savedScalability[group] = .low
            }
        }
        self.scalability = savedScalability

        let toggleDefaults = defaults
        let toggleIgnoreSaved = ignoreSaved
        func savedToggle(_ name: String, fallback: Bool) -> Bool {
            if !toggleIgnoreSaved, let saved = toggleDefaults.object(forKey: Keys.devToggle(name)) as? Bool {
                return saved
            }
            return fallback
        }
        self.depthOfField = savedToggle("depthOfField", fallback: true)
        self.chromaticAberration = savedToggle("chromaticAberration", fallback: true)
        self.filmGrain = savedToggle("filmGrain", fallback: true)
        self.motionBlur = savedToggle("motionBlur", fallback: true)
        self.cineCameraShake = savedToggle("cineCameraShake", fallback: true)
        self.raytracingShadows = savedToggle("raytracingShadows", fallback: false)
        self.raytracingReflections = savedToggle("raytracingReflections", fallback: false)
        self.raytracingAO = savedToggle("raytracingAO", fallback: false)
        self.vsync = savedToggle("vsync", fallback: true)
        self.dynamicResolution = savedToggle("dynamicResolution", fallback: false)
        self.frameRateUncapped = savedToggle("frameRateUncapped", fallback: false)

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

        // Dev tab, host channel: a raised group also exports the host's existing per-CVar
        // overrides at that level's value from the game's DefaultScalability.ini (only when it
        // differs from Low, and never over a key an env file fixes). At Low nothing is exported,
        // so the game's Switch profile values stand untouched.
        func setDevEnv(_ key: String, _ value: String?) {
            guard !fixedKeys.contains(key) else { return }
            if let value {
                setenv(key, value, 1)
            } else {
                unsetenv(key)
            }
        }
        // Tables are [Minimum, Low, Medium, High, Epic, Cinematic]: the game's
        // DefaultScalability.ini values per group, with Minimum at half of Low's value
        // (1 becomes 0.5, 0.4 becomes 0.2, 10 walkers become 5). Low itself exports
        // nothing (the game's own values stand), and a level whose value equals Low's
        // exports nothing either.
        func devEnv(_ group: ScalabilityGroup, _ table: [String]) -> String? {
            let level = scalability[group] ?? .low
            guard level != .low else { return nil }
            let value = table[level.rawValue + 1]
            return value == table[1] ? nil : value
        }
        // AA/bloom quality are NOT exported: they select shader variants the Switch cook may not
        // contain, and forcing them at runtime makes materials fall back to grey checkerboard.
        // Those groups still apply through the ini sg. digits above, which the game applies at
        // boot before compiling. Material quality is the exception, and it is non-linear: UE4's
        // EMaterialQualityLevel is 0=Low, 1=High, 2=Medium, 3=Epic, and the Switch 2 cook holds
        // only 0 (Handheld, probe-confirmed on device with full color) and 2 (stock). So Shading
        // exports DM_UE_MATERIAL_QUALITY=0 only at Minimum, omits it at Low and above (stock 2
        // stands), and never emits 1 or 3 - the host clamps those to 2 as well (hle_uecvar.c).
        // Shadow quality and cloud quality are kept: on device they tune without the fallback
        // (shadow quality differs only at Minimum, the game holding 5 at every level, halved to 2).
        setDevEnv("DM_UE_VIEW_DISTANCE_SCALE", devEnv(.viewDistance, ["0.5", "1", "1", "1", "2", "10"]))
        setDevEnv("DM_UE_SHADOW_DISTANCE_SCALE", devEnv(.shadow, ["0.35", "0.7", "0.85", "1", "1", "1"]))
        setDevEnv("DM_UE_SHADOW_MAX_RESOLUTION", devEnv(.shadow, ["256", "512", "1024", "2048", "2048", "4096"]))
        setDevEnv("DM_UE_SHADOW_QUALITY", (scalability[.shadow] ?? .low) == .minimum ? "2" : nil)
        setDevEnv("DM_UE_CLOUD_QUALITY", devEnv(.sky, ["1", "2", "3", "5", "5", "5"]))
        setDevEnv("DM_UE_TEXTURE_POOL", devEnv(.texture, ["600", "1200", "1800", "3000", "5000", "7000"]))
        setDevEnv("DM_UE_EMITTER_SPAWN_SCALE", devEnv(.effects, ["0.125", "0.25", "0.5", "1", "1", "1"]))
        setDevEnv("DM_UE_MATERIAL_QUALITY", (scalability[.shading] ?? .low) == .minimum ? "0" : nil)
        // Memory mode (host budgets, not game settings): 8 GB exports nothing (stock bands + profile
        // mapping); 12/16 GB raise the app pool and alias region to match (see DevMemMode).
        setDevEnv("DM_NVN_MEM_MODE", devMemMode == .gb8 ? nil : devMemMode.rawValue)
        setDevEnv("DM_ALIAS_SIZE", devMemMode.aliasSizeEnv)
        // The host clamps foliage density to 1, so Cinematic exports the Epic density.
        setDevEnv("DM_UE_FOLIAGE_DENSITY_SCALE", devEnv(.foliage, ["0.25", "0.5", "0.5", "1", "1", "1"]))
        setDevEnv("DM_UE_FOLIAGE_LOD_DISTANCE_SCALE", devEnv(.foliage, ["0.375", "0.75", "0.75", "1", "1.5", "2"]))
        setDevEnv("DM_UE_POPULATION_DENSITY_SCALE", devEnv(.population, ["0.2", "0.4", "0.5", "0.75", "1", "1"]))
        setDevEnv("DM_UE_STATION_WALKERS", devEnv(.population, ["5", "10", "20", "40", "40", "40"]))
        setDevEnv("DM_UE_STATION_WALKER_DISTANCE", devEnv(.population, ["15", "30", "40", "50", "50", "50"]))
        setDevEnv("DM_UE_SEAT_FILLER_T3_SCALE", devEnv(.population, ["0.25", "0.5", "0.75", "1", "1", "1"]))
        setDevEnv("DM_UE_SEAT_FILLER_T4_SCALE", devEnv(.population, ["0.2", "0.4", "0.75", "1", "1", "1"]))

        // The A18 preset sits between Minimum (0.5x) and Low (1.0x) on five CVars, instead of
        // inheriting Minimum's flat halving: shadow quality/distance/resolution are dialled back
        // up to calm distant shadow shimmer and the fade-boundary pop (512 keeps the CSM atlas
        // power-of-two), and foliage LOD / view distance sit mid-way to soften pop-in without
        // returning to stock draw counts. Everything else keeps its Minimum value (foliage
        // density 0.25, population 0.2, emitter 0.125, clouds 1, material quality 0 above).
        // Keys an env file fixes still win over these (setDevEnv honours fixedKeys), which is the
        // zero-rebuild dial-in path. Manual Minimum (preset != .a18) keeps the halved table.
        if devPreset == .a18 {
            setDevEnv("DM_UE_SHADOW_QUALITY", "3")
            setDevEnv("DM_UE_SHADOW_DISTANCE_SCALE", "0.50")
            setDevEnv("DM_UE_SHADOW_MAX_RESOLUTION", "512")
            setDevEnv("DM_UE_FOLIAGE_LOD_DISTANCE_SCALE", "0.55")
            setDevEnv("DM_UE_VIEW_DISTANCE_SCALE", "0.65")
        }

        // Dev tab, game-file channel: write the choices into the game's own
        // GameUserSettings.ini ([ScalabilityGroups] digits and the PhoenixGameSettings
        // toggles), which the game applies itself at boot. No save found: no-op.
        DmLauncherBridge.applyDevGameSettings(devGameSettings)

        // And say in log.txt what was chosen (the host's own override lines follow at first present).
        DmLauncherBridge.logLine(devSettingsSummary)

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
