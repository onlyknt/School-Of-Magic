import SwiftUI

@main
struct AppStateTestRunner {
    @MainActor static func main() async {
        do {
            try await runTests()
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }
}

@MainActor
private final class TestBackend: StudioBackend {
    var requests: [BuildRequest] = []
    var cancelled: [UUID] = []
    var settings: [StudioSettings] = []
    var failCancellation = false
    var failNextBuild = false
    private var resume: CheckedContinuation<Void, Never>?
    private var suspendedBuilds = [1, 2, 3, 4, 5]

    func startBuild(_ request: BuildRequest, onEvent: @escaping @Sendable (BuildUpdate) -> Void) async throws {
        requests.append(request)
        if failNextBuild {
            failNextBuild = false
            throw NSError(domain: "TestBackend", code: 3, userInfo: [NSLocalizedDescriptionKey: "compiler failed"])
        }
        if let first = suspendedBuilds.first, requests.count == first {
            suspendedBuilds.removeFirst()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                resume = continuation
            }
        }
    }

    func cancelBuild(id: UUID) async throws {
        cancelled.append(id)
        if failCancellation {
            throw NSError(domain: "TestBackend", code: 4, userInfo: [NSLocalizedDescriptionKey: "already exited"])
        }
        resume?.resume()
        resume = nil
    }

    func saveSettings(_ settings: StudioSettings) async throws {
        self.settings.append(settings)
    }

    func finish(_ index: Int) {
        suspendedBuilds.removeAll { $0 == index }
        resume?.resume()
        resume = nil
    }
}

/// Models the real backend contract: startBuild stays in progress (emitting events) and
/// only returns — success — when the build actually finishes.
@MainActor
private final class DelayedBackend: StudioBackend {
    func startBuild(_ request: BuildRequest, onEvent: @escaping @Sendable (BuildUpdate) -> Void) async throws {
        try await Task.sleep(for: .milliseconds(150))
        onEvent(BuildUpdate(buildID: request.id, progress: 0.5, message: "halfway"))
        // A real backend keeps running after emitting; without this pause the finish
        // applied on return can legitimately beat the receive hop and drop the event.
        try await Task.sleep(for: .milliseconds(100))
    }
    func cancelBuild(id: UUID) async throws {}
    func saveSettings(_ settings: StudioSettings) async throws {}
}

@MainActor
func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: "AppStateTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

@MainActor
func runTests() async throws {
    let package = FileManager.default.temporaryDirectory.appendingPathComponent("test.nup")
    try "package".write(to: package, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: package) }

    let unconfigured = AppState()
    try require(unconfigured.buildSubtitle == "Waiting" && unconfigured.buildBadge == "Waiting",
                "Idle activity must simply say Waiting")
    unconfigured.importPackage(package)
    try require(unconfigured.buildStatus == .idle, "Unconfigured import must not simulate a running or successful build")
    try require(unconfigured.selectedNup == package, "Selected URL is not retained")
    try require(unconfigured.steps.count == 3, "Integration guide is missing")

    let suite = "NUPStudio.StateTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw NSError(domain: "AppStateTests", code: 2) }
    defer { defaults.removePersistentDomain(forName: suite) }
    var settings = StudioSettings(outputFolder: "~/TestOutput", repositoryFolder: "~/TestRepo", cacheChunks: false, metalAcceleration: true)
    settings.save(to: defaults)
    try require(StudioSettings.load(from: defaults) == settings, "Settings did not round-trip")
    try require(settings.repositoryURL?.lastPathComponent == "TestRepo", "Explicit repository path was not expanded")
    try require(StudioSettings().repositoryURL == nil, "Empty repository path must mean auto-detect")
    try require(!StudioSettings().bundleIPA, "Bundled-IPA must default off (signed install stays the default)")
    settings.bundleIPA = true
    settings.save(to: defaults)
    try require(StudioSettings.load(from: defaults).bundleIPA, "Bundled-IPA setting did not round-trip")
    settings.bundleIPA = false
    settings = StudioSettings(outputFolder: "~/TestOutput", repositoryFolder: "~/TestRepo", cacheChunks: false, metalAcceleration: false)
    settings.save(to: defaults)
    try require(!StudioSettings.load(from: defaults).cacheChunks, "False booleans are misread as defaults")

    // GPU-family selection: Auto passes no --gpu, Custom joins the ticked catalogue tokens,
    // None is the pipeline's "none". Unknown tokens saved by hand are filtered on load.
    try require(StudioSettings().gpuArchiveMode == .auto && StudioSettings().gpuList == nil,
                "GPU archive must default to Auto (no --gpu flag)")
    var gpuSettings = StudioSettings(outputFolder: "~/TestOutput", repositoryFolder: "~/TestRepo",
                                     gpuArchiveMode: .custom, gpuFamilies: ["g17p", "g18p"])
    gpuSettings.save(to: defaults)
    try require(StudioSettings.load(from: defaults) == gpuSettings, "GPU settings did not round-trip")
    try require(gpuSettings.gpuList == "g17p,g18p", "Custom GPU list must join ticked families")
    gpuSettings.gpuArchiveMode = .none
    gpuSettings.save(to: defaults)
    try require(StudioSettings.load(from: defaults).gpuList == "none", "GPU none mode did not round-trip")
    defaults.set(["g17p", "not-a-gpu", "../evil"], forKey: "gpuFamilies")
    try require(StudioSettings.load(from: defaults).gpuFamilies == ["g17p"],
                "Unknown GPU tokens must be filtered on load")
    gpuSettings.gpuArchiveMode = .custom
    gpuSettings.gpuFamilies = ["g17p", "g18p"]
    gpuSettings.save(to: defaults)
    // A legitimately saved empty selection round-trips as empty (not resurrected to g18p).
    var emptyGpuSettings = gpuSettings
    emptyGpuSettings.gpuFamilies = []
    emptyGpuSettings.save(to: defaults)
    try require(StudioSettings.load(from: defaults) == emptyGpuSettings,
                "Empty GPU selection must round-trip as empty")

    // A usable build repo carries both the pipeline script and the shader build script
    // (the selected repo supplies both); a partial checkout must not be auto-detected.
    let fakeRepo = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-fake-repo-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: fakeRepo) }
    try FileManager.default.createDirectory(at: fakeRepo.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: fakeRepo.appendingPathComponent("dm/gfx/tools"), withIntermediateDirectories: true)
    try "".write(to: fakeRepo.appendingPathComponent("scripts/build_ipa_from_nsp.py"), atomically: true, encoding: .utf8)
    try require(!Locator.isBuildRepo(fakeRepo), "Repo without the shader build script must not qualify")
    try "".write(to: fakeRepo.appendingPathComponent("dm/gfx/tools/dmsh_build.py"), atomically: true, encoding: .utf8)
    try require(Locator.isBuildRepo(fakeRepo), "Full repo (pipeline + shader build) must qualify")

    // GPU catalogue labels name chips, not devices (g19p is the A20 Pro).
    try require(gpuFamilyCatalogue.first(where: { $0.token == "g19p" })?.label.contains("A20 Pro") == true,
                "g19p must be labelled with its chip name (A20 Pro)")
    try require(gpuFamilyCatalogue.allSatisfy { !$0.label.contains("iPhone") },
                "GPU labels must name chips, not iPhone models")

    // GitHub pull: a fake `git` stands in for the network. First run clones the skeleton
    // repo, a second run (with .git present) takes the pull path; AppState persists the
    // destination as the SDK path.
    let fakeGit = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-fake-git-\(UUID().uuidString)")
    let fakeGitScript = """
        #!/bin/sh
        if [ "$1" = "clone" ]; then
          mkdir -p "$3/scripts" "$3/dm/gfx/tools" "$3/.git"
          : > "$3/scripts/build_ipa_from_nsp.py"
          : > "$3/dm/gfx/tools/dmsh_build.py"
          echo cloned
        elif [ "$3" = "remote" ]; then
          echo "https://github.com/onlyknt/School-Of-Magic"
        elif [ "$1" = "-C" ]; then
          echo pulled
        fi
        """
    try fakeGitScript.write(to: fakeGit, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeGit.path)
    defer { try? FileManager.default.removeItem(at: fakeGit) }
    let puller = RepoPuller(gitExecutable: fakeGit.path)
    let pullDest = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-pull-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: pullDest) }
    let cloneMessage = try puller.pullOrClone(into: pullDest)
    try require(cloneMessage == "Downloaded from GitHub" && Locator.isBuildRepo(pullDest),
                "First pull must clone a usable SchoolOfMagic repo")
    let pullMessage = try puller.pullOrClone(into: pullDest)
    try require(pullMessage == "Pulled latest from GitHub", "Second pull must fast-forward the checkout")
    let pullState = AppState(defaults: defaults, repoPuller: puller)
    let pullDest2 = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-pull2-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: pullDest2) }
    await pullState.pullRepository(destination: pullDest2)
    try require(Locator.isBuildRepo(pullDest2)
                && pullState.settings.repositoryFolder == pullDest2.path
                && !pullState.isPullingRepo,
                "pullRepository must clone and persist the SDK path")

    // A .git folder that is not a SchoolOfMagic build repo must be refused before any pull.
    let wrongRepo = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-wrong-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: wrongRepo) }
    try FileManager.default.createDirectory(at: wrongRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    do {
        _ = try puller.pullOrClone(into: wrongRepo)
        try require(false, "Pull into a non-SchoolOfMagic .git folder must be refused")
    } catch {
        try require(error.localizedDescription.contains("isn't a SchoolOfMagic checkout"),
                    "Wrong-checkout refusal missing: \(error.localizedDescription)")
    }

    // A wedged git is terminated by the watchdog instead of hanging the pull forever.
    let slowGit = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-slow-git-\(UUID().uuidString)")
    try "#!/bin/sh\nsleep 30\n".write(to: slowGit, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowGit.path)
    defer { try? FileManager.default.removeItem(at: slowGit) }
    let slowPuller = RepoPuller(gitExecutable: slowGit.path, timeoutSeconds: 1)
    let slowDest = FileManager.default.temporaryDirectory
        .appendingPathComponent("som-slow-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: slowDest) }
    do {
        _ = try slowPuller.pullOrClone(into: slowDest)
        try require(false, "Wedged git must time out, not hang")
    } catch {
        try require(error.localizedDescription.contains("timed out"),
                    "Wedged git must report a timeout: \(error.localizedDescription)")
    }
    defaults.set("~/TestRepo", forKey: "repositoryFolder")   // restore for the request checks below

    // Installed-app naming: every build (iOS and Mac alike) gets --app-name Hogwarts
    // Legacy, plus --icon when a crest bundle resource is present.
    let fakeIcon = URL(fileURLWithPath: "/tmp/HogwartsLegacy-AppIcon.jpeg")
    try require(InstalledAppNaming.pipelineArguments(iconURL: fakeIcon)
                == ["--app-name", "Hogwarts Legacy", "--icon", "/tmp/HogwartsLegacy-AppIcon.jpeg"],
                "Builds must name/icon the app Hogwarts Legacy with the crest")
    try require(InstalledAppNaming.pipelineArguments(iconURL: nil)
                == ["--app-name", "Hogwarts Legacy"],
                "Builds must name the app even without a bundled icon")

    let device = ConnectedDevice(id: "test-device-id", name: "Test iPhone", deviceType: "iPhone",
                                 model: "iPhone 17 Pro", osVersion: "26.7", transport: .usb)
    StudioSettings.saveSelectedDeviceID(device.id, to: defaults)
    try require(StudioSelectedDevice.resolve(devices: [], defaults: defaults) == device.id,
                "Saved device was lost while temporarily disconnected")
    // save(nil) is an explicit Mac-only choice (empty sentinel), distinct from never-chosen.
    StudioSettings.saveSelectedDeviceID(nil, to: defaults)
    try require(StudioSettings.selectedDeviceID(from: defaults) == nil,
                "Mac-only choice was not recorded as no device")
    try require(StudioSelectedDevice.resolve(devices: [device], defaults: defaults) == nil,
                "Mac-only choice was replaced after rediscovering one device")
    // With no saved preference at all, a single device is auto-selected (resolve is pure;
    // AppState.refreshConnectedDevices is what persists the auto-selection).
    defaults.removeObject(forKey: StudioSettings.selectedDeviceIDKey)
    try require(StudioSelectedDevice.resolve(devices: [device], defaults: defaults) == device.id,
                "One available device was not selected automatically")
    try require(StudioSettings.selectedDeviceID(from: defaults) == nil,
                "resolve must not persist; refresh owns persistence")
    try require(StudioSelectedDevice.resolve(devices: [device, device], defaults: defaults) == nil,
                "Multiple devices must not fall back to the first device")
    defaults.removeObject(forKey: StudioSettings.selectedDeviceIDKey)

    let discovery = DeviceDiscovery { [device] }
    let discoveryState = AppState(defaults: defaults, deviceDiscovery: discovery)
    await discoveryState.refreshConnectedDevices()
    try require(discoveryState.connectedDevices == [device] && !discoveryState.isDeviceDiscoveryRunning,
                "Device discovery did not update Settings")
    try require(discoveryState.deviceDiscoveryError == nil, "Valid discovery returned an error")
    discoveryState.selectDevice(device.id)
    try require(discoveryState.selectedDeviceID == device.id, "Selecting a device did not publish the changed selection")
    await discoveryState.refreshConnectedDevices()
    try require(discoveryState.selectedDeviceID == device.id, "Refresh discarded the selected device")
    discoveryState.selectDevice(nil)
    try require(discoveryState.selectedDeviceID == nil, "Mac-only choice did not publish the changed selection")
    await discoveryState.refreshConnectedDevices()
    try require(discoveryState.selectedDeviceID == nil, "Mac-only choice was replaced on Settings refresh")
    try require(StudioSettings.selectedDeviceID(from: defaults) == nil, "Mac-only choice was not saved")

    let failedDiscovery = DeviceDiscovery {
        throw DeviceDiscoveryError.commandFailed("Device list unavailable")
    }
    let failureState = AppState(defaults: defaults, deviceDiscovery: failedDiscovery)
    failureState.connectedDevices = [device]
    await failureState.refreshConnectedDevices()
    try require(failureState.deviceDiscoveryError == "Device list unavailable",
                "Discovery failure was not presented")
    try require(failureState.connectedDevices.isEmpty, "A failed refresh presented stale devices as connected")
    StudioSettings.saveSelectedDeviceID(device.id, to: defaults)

    // Regression: a hung/slow discovery that is cancelled (Settings view disappears) must
    // stop reporting "running" at once — it used to leave isDeviceDiscoveryRunning set
    // forever, so the detector spinner never stopped and Refresh stayed disabled. The
    // detached query itself outlives the cancel (bounded by the devicectl run timeout in
    // production; here by sleep), but its late result must be discarded.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func increment() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
    let slowCalls = Counter()
    let slowDiscovery = DeviceDiscovery {
        slowCalls.increment()
        Thread.sleep(forTimeInterval: 60)
        return [device]
    }
    let slowState = AppState(defaults: defaults, deviceDiscovery: slowDiscovery)
    let refreshTask = Task { await slowState.refreshConnectedDevices() }
    for _ in 0..<10_000 where !slowState.isDeviceDiscoveryRunning { await Task.yield() }
    try require(slowState.isDeviceDiscoveryRunning, "Slow discovery should report running while in flight")
    slowState.cancelDeviceDiscovery()
    try require(!slowState.isDeviceDiscoveryRunning, "Cancelled discovery kept detecting (running flag stuck)")
    // The cancelled query is still physically running; a new refresh must not stack another.
    await slowState.refreshConnectedDevices()
    try await Task.sleep(for: .milliseconds(100))
    try require(slowCalls.value == 1, "Refresh stacked a second query on a still-running cancelled one")
    refreshTask.cancel()
    try require(slowState.connectedDevices.isEmpty, "Cancelled discovery must not publish devices")

    let backend = TestBackend()
    let state = AppState(backend: backend, defaults: defaults)
    state.importPackage(package)
    var requests = backend.requests
    for _ in 0..<20 where requests.isEmpty {
        await Task.yield()
        requests = backend.requests
    }
    try require(requests.count == 1, "Import did not start one backend build")
    try require(requests[0].package == package, "Wrong package request")
    try require(requests[0].deviceID == device.id, "Selected Settings device was not included in the request")
    let id = requests[0].id

    state.receive(BuildUpdate(buildID: UUID(), progress: 0.8, message: "stale", status: .finished))
    await Task.yield()
    try require(!state.log.contains("stale"), "Wrong-build event was not rejected")
    state.receive(BuildUpdate(buildID: id, progress: 4, message: "compiled", steps: [BuildStep(title: "Compile", detail: "Metal", state: .active)]))
    await Task.yield()
    try require(state.buildProgress == 1, "Progress must be clamped")
    try require(state.log.contains("compiled"), "Backend log not routed")
    try require(state.steps.first?.state == .active, "Backend steps not routed")
    state.cancelBuild()
    for _ in 0..<20 where backend.cancelled.isEmpty { await Task.yield() }
    state.receive(BuildUpdate(buildID: id, message: "late", status: .finished))
    await Task.yield()
    try require(state.buildStatus == .cancelled, "Late event changed cancelled state")
    await Task.yield()
    try require(state.buildStatus == .cancelled, "Cancelled backend changed terminal state on return")
    try require(!state.log.contains("late"), "Late event reached log")
    let cancelled = backend.cancelled
    try require(cancelled == [id], "Cancellation did not reach backend")

    state.importPackage(package)
    for _ in 0..<20 where backend.requests.count < 2 { await Task.yield() }
    requests = backend.requests
    try require(requests.count == 2, "Cancelled build cannot be restarted")
    requests = backend.requests
    try require(requests[0].outputDirectory.lastPathComponent == "TestOutput", "Saved settings not included in build request: \(requests[0].outputDirectory.path)")
    try require(requests[0].repositoryPath?.hasSuffix("/TestRepo") == true, "Saved SDK path not included in build request")
    try require(!requests[0].bundleIPA, "Bundled-IPA leaked into a request that never enabled it")
    backend.finish(2)
    await Task.yield()
    try require(state.buildStatus == .finished, "Second build did not finish")

    settings.bundleIPA = true
    settings.gpuArchiveMode = .custom
    settings.gpuFamilies = ["g17p", "g18p"]
    state.saveSettings(settings)
    await Task.yield()
    let backendSettings = backend.settings
    try require(backendSettings == [settings], "Backend settings not routed")

    state.importPackage(package)
    for _ in 0..<20 where backend.requests.count < 3 { await Task.yield() }
    try require(backend.requests[2].bundleIPA, "Saved Bundled-IPA setting not included in build request")
    try require(backend.requests[2].gpuList == "g17p,g18p", "Saved GPU families not included in build request")
    backend.finish(3)
    for _ in 0..<20 where state.buildStatus != .finished { await Task.yield() }
    try require(state.buildStatus == .finished, "Successful backend completion was not routed: \(state.buildStatus) \(state.buildTitle) requests=\(backend.requests.count)")
    backend.failCancellation = true
    state.importPackage(package)
    for _ in 0..<20 where backend.requests.count < 4 { await Task.yield() }
    state.cancelBuild()
    backend.finish(4)
    for _ in 0..<20 where !state.log.contains(where: { $0.contains("already exited") }) { await Task.yield() }
    await Task.yield()
    try require(state.buildStatus == .cancelled, "Failed cancellation became a false success")
    try require(state.log.contains(where: { $0.contains("already exited") }), "Cancellation error not presented")

    backend.failNextBuild = true
    state.importPackage(package)
    for _ in 0..<20 where state.buildStatus != .failed { await Task.yield() }
    try require(state.buildStatus == .failed, "Backend error was not routed")
    try require(state.buildSubtitle == "compiler failed", "Error details not presented")
    // Build lifecycle: events emitted while startBuild is still running must be applied,
    // and the build must not be marked finished before the backend returns.
    let delayedState = AppState(backend: DelayedBackend(), defaults: defaults)
    delayedState.importPackage(package)
    try await Task.sleep(for: .milliseconds(50))
    try require(delayedState.buildStatus == .running,
                "Build was marked finished before the backend returned (lifecycle regression)")
    for _ in 0..<200 where delayedState.buildStatus != .finished {
        try? await Task.sleep(for: .milliseconds(10))
    }
    try require(delayedState.buildStatus == .finished && delayedState.log.contains("halfway"),
                "Events emitted while startBuild ran were dropped (status=\(delayedState.buildStatus) log=\(delayedState.log) title=\(delayedState.buildTitle))")

    print("PASS: imports, settings incl. GPU families, repo detection/pull, device discovery/cancellation and selection, callbacks, cancellation failure, stale events, completion, failure, persistence")
}
