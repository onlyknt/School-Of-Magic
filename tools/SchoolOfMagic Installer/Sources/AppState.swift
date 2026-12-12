import SwiftUI

enum AppTab: String, CaseIterable, Identifiable {
    case importNup = "Import"
    case activity = "Activity"
    case settings = "Settings"
    var id: String { rawValue }
}

/// Shared destination policy. The explicit Mac-only marker is distinct from no saved preference,
/// which permits a newly discovered single device to be selected automatically.
enum StudioSelectedDevice {
    static func resolve(devices: [ConnectedDevice], defaults: UserDefaults) -> String? {
        if defaults.object(forKey: StudioSettings.selectedDeviceIDKey) != nil {
            return StudioSettings.selectedDeviceID(from: defaults)
        }
        return devices.count == 1 ? devices.first?.id : nil
    }
}

/// Lock-protected flag shared with a detached blocking closure (device discovery), which
/// outlives its SwiftUI task: true while the underlying query is physically running, even
/// after cancellation cleared the UI-facing running flag.
private final class RunningFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.lock(); defer { lock.unlock() }; value = newValue }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Observable UI state and commands. Build mechanics belong in a StudioBackend implementation,
/// supplied at app startup; this object does not launch scripts or manipulate processes.
@MainActor
final class AppState: ObservableObject {
    @Published var tab: AppTab = .importNup

    // Import
    @Published var selectedNup: URL?
    @Published var importError: String?

    // Connected physical iPhones and iPads available for a Hogwarts Legacy build.
    @Published private(set) var selectedDeviceID: String?
    @Published var connectedDevices: [ConnectedDevice] = []
    @Published var isDeviceDiscoveryRunning = false
    @Published var deviceDiscoveryError: String?
    private var deviceRequestID = UUID()
    private var deviceDiscoveryTask: Task<[ConnectedDevice], Error>?
    private let discoveryRunningBox = RunningFlag()
    let deviceDiscovery: DeviceDiscovery

    // Repository pull from GitHub (Settings → Pull from GitHub).
    @Published var isPullingRepo = false
    @Published var repoPullStatus: String?
    private var repoPullTask: Task<String, Error>?
    let repoPuller: RepoPuller

    // Activity
    @Published var buildStatus: BuildStatus = .idle
    @Published var buildTitle = "No active build"
    @Published var buildSubtitle = "Waiting"
    @Published var buildBadge = "Waiting"
    @Published var buildProgress: Double = 0
    @Published var log: [String] = []
    @Published var steps: [BuildStep] = []
    @Published var settingsNotice = ""

    let backend: (any StudioBackend)?
    let defaults: UserDefaults
    @Published var settings: StudioSettings
    private var activeBuildID: UUID?
    private var settingsNoticeTask: Task<Void, Never>?

    init(backend: (any StudioBackend)? = nil, defaults: UserDefaults = .standard,
         deviceDiscovery: DeviceDiscovery = DeviceDiscovery(), repoPuller: RepoPuller = RepoPuller()) {
        self.backend = backend
        self.defaults = defaults
        self.deviceDiscovery = deviceDiscovery
        self.repoPuller = repoPuller
        self.settings = StudioSettings.load(from: defaults)
        self.selectedDeviceID = StudioSelectedDevice.resolve(devices: [], defaults: defaults)
        defaults.set(settings.outputFolder, forKey: "outputFolder")
    }

    // MARK: Commands invoked by views

    func selectNup(_ url: URL) {
        selectedNup = url
        importError = nil
        guard url.pathExtension.lowercased() == "nup" else {
            importError = "Choose a file with the .nup extension."
            return
        }
        guard !isBuilding else {
            importError = "Cancel the active build before importing another package."
            return
        }
        guard buildStatus != .running else { return }
        tab = .activity
    }

    func buildSelectedNup() {
        guard !isBuilding else { return }
        guard let url = selectedNup else {
            importError = "Choose a .nup archive first."
            return
        }

        // Snapshot the Settings selection at build start so a later refresh cannot retarget a build.
        let settings = settings
        let request = BuildRequest(
            id: UUID(),
            package: url,
            outputDirectory: settings.outputURL,
            cacheChunks: settings.cacheChunks,
            metalAcceleration: settings.metalAcceleration,
            repositoryPath: settings.repositoryURL?.path,
            gpuList: settings.gpuList,
            bundleIPA: settings.bundleIPA,
            deviceID: selectedDeviceID
        )
        activeBuildID = request.id
        buildStatus = .running
        buildTitle = "Building \(url.deletingPathExtension().lastPathComponent).app"
        buildSubtitle = url.path
        buildBadge = "Starting"
        buildProgress = 0
        log = ["Preparing \(url.lastPathComponent)"]
        steps = []
        importError = nil
        tab = .activity
        launchBuild(request)
    }

    func refreshConnectedDevices() async {
        // The UI flag clears instantly on cancel, but the blocking query may still be
        // physically running (bounded by its watchdog) — never stack a second one on it.
        guard !isDeviceDiscoveryRunning, !discoveryRunningBox.isRunning else { return }
        isDeviceDiscoveryRunning = true
        deviceDiscoveryError = nil
        let requestID = UUID()
        deviceRequestID = requestID
        let discovery = deviceDiscovery
        // The discovery itself blocks (devicectl), so it runs detached; cancellation of the
        // caller (the Settings view disappearing) is forwarded into it, and the devicectl
        // run has its own timeout (see DeviceDiscovery.run) so a hung query always ends.
        let box = discoveryRunningBox
        let task = Task.detached(priority: .userInitiated) {
            box.set(true)
            defer { box.set(false) }
            return try discovery.listDevices()
        }
        deviceDiscoveryTask = task
        // Every exit path clears the running flag for the current request — previously a
        // stale/cancelled return left isDeviceDiscoveryRunning set forever, so the spinner
        // never stopped and Refresh stayed disabled ("detector never stops detecting").
        defer {
            if deviceRequestID == requestID {
                isDeviceDiscoveryRunning = false
                deviceDiscoveryTask = nil
            }
        }
        do {
            let devices = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard deviceRequestID == requestID, !Task.isCancelled else { return }
            connectedDevices = devices
            let resolvedID = StudioSelectedDevice.resolve(devices: devices, defaults: defaults)
            if defaults.object(forKey: StudioSettings.selectedDeviceIDKey) == nil, resolvedID != nil {
                StudioSettings.saveSelectedDeviceID(resolvedID, to: defaults)
            }
            selectedDeviceID = resolvedID
        } catch is CancellationError {
            task.cancel()
        } catch {
            guard deviceRequestID == requestID else { return }
            connectedDevices = []
            deviceDiscoveryError = error.localizedDescription
        }
    }

    /// Stop an in-flight refresh now: invalidates its result, cancels the detached query,
    /// and clears the running flag immediately. Called when the Settings view disappears;
    /// the detached devicectl process is additionally bounded by its run timeout.
    func cancelDeviceDiscovery() {
        deviceRequestID = UUID()
        deviceDiscoveryTask?.cancel()
        deviceDiscoveryTask = nil
        isDeviceDiscoveryRunning = false
    }

    /// Clone the SchoolOfMagic repository from GitHub into `destination` (default: the
    /// Settings SDK path, else the app-default checkout), or fast-forward pull it when a
    /// checkout is already there. On success the destination becomes the saved SDK path.
    func pullRepository(destination: URL? = nil) async {
        guard !isPullingRepo else { return }
        let dest = destination ?? settings.repositoryURL ?? RepoPuller.defaultDestination
        isPullingRepo = true
        repoPullStatus = "Pulling from GitHub…"
        let puller = repoPuller
        let task = Task.detached(priority: .userInitiated) {
            try puller.pullOrClone(into: dest)
        }
        repoPullTask = task
        defer { repoPullTask = nil; isPullingRepo = false }
        do {
            let message = try await task.value
            var updated = settings
            updated.repositoryFolder = dest.path
            settings = updated
            defaults.set(dest.path, forKey: "repositoryFolder")
            repoPullStatus = message
        } catch {
            repoPullStatus = error.localizedDescription
        }
    }

    /// Stop an in-flight pull: cancelling the task alone cannot stop the blocking git, so
    /// terminate its process; pullRepository's defer then clears the pulling flag.
    func cancelRepositoryPull() {
        repoPullTask?.cancel()
        repoPuller.cancel()
    }

    func selectDevice(_ id: String?) {
        selectedDeviceID = id
        StudioSettings.saveSelectedDeviceID(id, to: defaults)
        deviceDiscoveryError = nil
    }

    private var cancellingBuildID: UUID?

    func cancelBuild() {
        guard buildStatus == .running, let id = activeBuildID else { return }
        activeBuildID = nil
        cancellingBuildID = id
        buildStatus = .cancelled
        buildTitle = "Build cancelled"
        buildBadge = "Stopped"
        buildSubtitle = "The build was cancelled before packaging completed."
        if let index = steps.firstIndex(where: { $0.state == .active }) {
            steps[index].state = .pending
        }
        log.append("Cancelled by user.")

        guard let backend else { return }
        Task {
            do {
                try await backend.cancelBuild(id: id)
            } catch {
                log.append("Backend cancellation error: \(error.localizedDescription)")
            }
        }
    }

    func importPackage(_ url: URL) {
        selectNup(url)
        buildSelectedNup()
    }

    func saveSettings(_ settings: StudioSettings) {
        settings.save(to: defaults)
        self.settings = settings
        settingsNoticeTask?.cancel()
        guard let backend else {
            showSettingsNotice("Settings saved")
            return
        }
        Task {
            do {
                try await backend.saveSettings(settings)
                showSettingsNotice("Settings saved")
            } catch {
                showSettingsNotice("Backend error: \(error.localizedDescription)")
            }
        }
    }

    private func showSettingsNotice(_ message: String) {
        settingsNotice = message
        settingsNoticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { settingsNotice = "" }
        }
    }

    var isBuilding: Bool { buildStatus == .running }

    var selectedNupLabel: String? {
        guard let url = selectedNup else { return nil }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue ?? 0
        return String(format: "Selected: %@ (%.2f MB)", url.lastPathComponent, bytes / 1_048_576)
    }

    // MARK: Updates received from StudioBackend

    /// Safe to call on behalf of callbacks arriving from background build-service threads.
    nonisolated func receive(_ update: BuildUpdate) {
        Task { @MainActor [weak self] in
            guard let self, let id = update.buildID,
                  self.activeBuildID == id, self.buildStatus == .running
            else { return }
            self.apply(update)
        }
    }

    private func apply(_ update: BuildUpdate) {
        if let title = update.title { buildTitle = title }
        if let subtitle = update.subtitle { buildSubtitle = subtitle }
        if let badge = update.badge { buildBadge = badge }
        if let progress = update.progress { buildProgress = min(max(progress, 0), 1) }
        if let message = update.message { log.append(message) }
        if let steps = update.steps, !steps.isEmpty { self.steps = steps }
        if let status = update.status {
            buildStatus = status
            if status != .running { activeBuildID = nil }
        }
    }

    private func launchBuild(_ request: BuildRequest) {
        guard let backend else {
            apply(BuildUpdate(
                title: "Waiting",
                subtitle: "Waiting",
                badge: "Waiting",
                message: "Archive retained at: \(request.package.path)",
                status: .idle,
                steps: [
                    BuildStep(title: "Validate .nup archive", detail: "Pass package URL to your validator"),
                    BuildStep(title: "Prepare game & shaders", detail: "Send BuildRequest to the existing build pipeline"),
                    BuildStep(title: "Package Mac app", detail: "Report the final app URL through BuildUpdate")
                ]
            ))
            return
        }

        Task {
            let access = request.package.startAccessingSecurityScopedResource()
            defer { if access { request.package.stopAccessingSecurityScopedResource() } }
            do {
                try await backend.startBuild(request) { update in
                    self.receive(update)
                }
                guard activeBuildID == request.id, buildStatus == .running else { return }
                apply(BuildUpdate(buildID: request.id, badge: "Complete", progress: 1, status: .finished))
            } catch is CancellationError {
                if cancellingBuildID == request.id { cancellingBuildID = nil }
            } catch {
                if cancellingBuildID == request.id {
                    cancellingBuildID = nil
                    return
                }
                guard activeBuildID == request.id, buildStatus == .running else { return }
                apply(BuildUpdate(
                    buildID: request.id,
                    title: "Build failed",
                    subtitle: error.localizedDescription,
                    badge: "Failed",
                    message: error.localizedDescription,
                    status: .failed
                ))
            }
        }
    }
}
