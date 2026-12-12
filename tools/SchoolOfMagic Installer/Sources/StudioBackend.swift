import Foundation

/// Everything the build service needs. Paths are local file URLs, not security-scoped bookmarks.
/// Keep each build's security-scoped resource open until the service has finished using it.
struct BuildRequest: Equatable, Sendable {
    let id: UUID
    let package: URL
    let outputDirectory: URL
    let cacheChunks: Bool
    let metalAcceleration: Bool
    /// Optional explicit SchoolOfMagic repository location (Settings SDK path); nil means auto-detect.
    var repositoryPath: String?
    /// MTL4 pipeline-archive GPU selection from Settings: a comma-separated architecture list
    /// (e.g. "g17p,g18p"), "none" (no archive; the device builds bases on first start), or nil
    /// (auto: the game's profile / this Mac's GPU). Passed to the pipeline as --gpu.
    var gpuList: String? = nil
    /// iOS builds only: bundle the RomFS + shader library into an unsigned .ipa in the output
    /// folder instead of preparing an Xcode project and installing Hogwarts Legacy on the selected device.
    var bundleIPA: Bool
    /// The Settings selection. xcodebuild and devicectl use this same identifier.
    var deviceID: String?
}

struct BuildStep: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var detail: String
    var state: StepState

    init(id: UUID = UUID(), title: String, detail: String, state: StepState = .pending) {
        self.id = id
        self.title = title
        self.detail = detail
        self.state = state
    }
}

enum StepState: Equatable, Sendable {
    case pending, active, done
}

enum BuildStatus: Equatable, Sendable {
    case idle, running, cancelled, finished, failed
}

/// A backend can update only the fields that changed. Log messages are appended by AppState.
struct BuildUpdate: Equatable, Sendable {
    var buildID: UUID?
    var title: String?
    var subtitle: String?
    var badge: String?
    var progress: Double?
    var message: String?
    var status: BuildStatus?
    var steps: [BuildStep]?

    init(
        buildID: UUID? = nil,
        title: String? = nil,
        subtitle: String? = nil,
        badge: String? = nil,
        progress: Double? = nil,
        message: String? = nil,
        status: BuildStatus? = nil,
        steps: [BuildStep]? = nil
    ) {
        self.buildID = buildID
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.progress = progress
        self.message = message
        self.status = status
        self.steps = steps
    }
}

/// How the MTL4 pipeline archive's GPU architectures are chosen for a build.
enum GPUArchiveMode: String, CaseIterable, Sendable {
    /// No --gpu is passed: the pipeline uses the game's profile (`pso_gpu`/`pso_mtl4`, else
    /// `g18p`) for iOS builds and this Mac's GPU for Mac builds.
    case auto
    /// The GPU families ticked in Settings, passed as `--gpu g17p,g18p,...`.
    case custom
    /// `--gpu none`: no offline archive; the device/Mac builds pipeline bases on first start.
    case none
}

/// Apple GPU architectures the Settings GPU-family toggles offer, as `metal-tt -arch` names them
/// (without the `applegpu_` prefix the pipeline also accepts). Labels name the chip, not the
/// device (e.g. g17p = A18 Pro, g18p = A19 Pro, g19p = A20 Pro).
let gpuFamilyCatalogue: [(token: String, label: String)] = [
    ("g13g", "g13g · M1"), ("g13s", "g13s · M1 Pro/Max"),
    ("g14g", "g14g · M2"), ("g14s", "g14s · M2 Max"),
    ("g15g", "g15g · M3"),
    ("g16g", "g16g · A17 Pro"), ("g16s", "g16s · M4 Pro"), ("g16x", "g16x · M4 Max"),
    ("g17g", "g17g · A18 / M5"), ("g17p", "g17p · A18 Pro"), ("g17s", "g17s · M5 Pro"),
    ("g18g", "g18g · A19"), ("g18p", "g18p · A19 Pro"),
    ("g19p", "g19p · A20 Pro"),
]

struct StudioSettings: Equatable, Sendable {
    var outputFolder: String
    /// Empty means auto-detect the SchoolOfMagic repository (see Locator in NUPStudioBackend).
    var repositoryFolder: String
    var cacheChunks: Bool
    var metalAcceleration: Bool
    var bundleIPA: Bool
    var gpuArchiveMode: GPUArchiveMode = .auto
    /// GPU families ticked in Settings (short architecture names, e.g. "g17p"). Used only in
    /// `.custom` mode; the default ticks `g18p` so switching to Custom is meaningful at once.
    var gpuFamilies: [String] = ["g18p"]

    init(
        outputFolder: String = NSHomeDirectory() + "/Applications",
        repositoryFolder: String = "",
        cacheChunks: Bool = true,
        metalAcceleration: Bool = true,
        bundleIPA: Bool = false,
        gpuArchiveMode: GPUArchiveMode = .auto,
        gpuFamilies: [String] = ["g18p"]
    ) {
        self.outputFolder = outputFolder
        self.repositoryFolder = repositoryFolder
        self.cacheChunks = cacheChunks
        self.metalAcceleration = metalAcceleration
        self.bundleIPA = bundleIPA
        self.gpuArchiveMode = gpuArchiveMode
        self.gpuFamilies = gpuFamilies
    }

    /// The `--gpu` value for the pipeline, or nil to pass no flag (auto). Custom lists are
    /// comma-joined catalogue tokens, which the pipeline's `valid_gpu_list` always accepts.
    var gpuList: String? {
        switch gpuArchiveMode {
        case .auto: return nil
        case .none: return "none"
        case .custom:
            let known = Set(gpuFamilyCatalogue.map(\.token))
            let chosen = gpuFamilies.filter { known.contains($0) }
            return chosen.isEmpty ? nil : chosen.joined(separator: ",")
        }
    }

    var outputURL: URL {
        let trimmed = outputFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return URL(fileURLWithPath: NSHomeDirectory() + "/Applications", isDirectory: true)
        }
        return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
            .standardizedFileURL
    }

    /// The explicit SDK/repository path as a URL, or nil when auto-detection should be used.
    var repositoryURL: URL? {
        let trimmed = repositoryFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
            .standardizedFileURL
    }

    static func load(from defaults: UserDefaults) -> StudioSettings {
        func value(_ key: String, default defaultValue: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? defaultValue : defaults.bool(forKey: key)
        }
        let known = Set(gpuFamilyCatalogue.map(\.token))
        // Key absent → default ["g18p"]; a legitimately saved empty array stays empty so
        // settings round-trip exactly (Custom with nothing ticked is representable).
        let savedFamilies = (defaults.array(forKey: "gpuFamilies") as? [String] ?? ["g18p"])
            .filter { known.contains($0) }
        return StudioSettings(
            outputFolder: defaults.string(forKey: "outputFolder") ?? NSHomeDirectory() + "/Applications",
            repositoryFolder: defaults.string(forKey: "repositoryFolder") ?? "",
            cacheChunks: value("cacheChunks", default: true),
            metalAcceleration: value("metalAcceleration", default: true),
            bundleIPA: value("bundleIPA", default: false),
            gpuArchiveMode: defaults.string(forKey: "gpuArchiveMode")
                .flatMap(GPUArchiveMode.init(rawValue:)) ?? .auto,
            gpuFamilies: savedFamilies
        )
    }

    func save(to defaults: UserDefaults) {
        defaults.set(outputFolder, forKey: "outputFolder")
        defaults.set(repositoryFolder, forKey: "repositoryFolder")
        defaults.set(cacheChunks, forKey: "cacheChunks")
        defaults.set(metalAcceleration, forKey: "metalAcceleration")
        defaults.set(bundleIPA, forKey: "bundleIPA")
        defaults.set(gpuArchiveMode.rawValue, forKey: "gpuArchiveMode")
        defaults.set(gpuFamilies, forKey: "gpuFamilies")
        defaults.removeObject(forKey: "autoUpdateBuilders")
    }
}

extension StudioSettings {
    static let selectedDeviceIDKey = "selectedDeviceID"

    /// Refreshing Settings may discover a previously remembered device. Persist just this
    /// selection without overwriting unrelated settings that the user may still be editing.
    static func saveSelectedDeviceID(_ id: String?, to defaults: UserDefaults) {
        // nil is an explicit Mac-only choice, stored as an empty sentinel so it stays
        // distinct from "never chosen" (key absent), which is what allows auto-selection
        // of a single connected device. Setting nil directly would just remove the key.
        defaults.set(id ?? "", forKey: selectedDeviceIDKey)
    }

    static func selectedDeviceID(from defaults: UserDefaults) -> String? {
        guard let id = defaults.string(forKey: selectedDeviceIDKey), !id.isEmpty else { return nil }
        return id
    }
}

/// The only integration boundary needed by the UI. An actor is a good implementation choice
/// for a real build service: startBuild stays in progress for the lifetime of the build and
/// emits updates. Return from startBuild after successful completion; throw on failure.
/// A normal return is committed as finished only if no earlier update supplied a terminal status.
protocol StudioBackend {
    func startBuild(
        _ request: BuildRequest,
        onEvent: @escaping @Sendable (BuildUpdate) -> Void
    ) async throws
    func cancelBuild(id: UUID) async throws
    func saveSettings(_ settings: StudioSettings) async throws
}
