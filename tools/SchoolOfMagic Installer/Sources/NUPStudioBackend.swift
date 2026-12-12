import Foundation

// MARK: - Real build backend
//
// Drives the parent repository's one-shot pipeline, scripts/build_ipa_from_nsp.py, for a .nup
// archive. That script already does the whole job the UI promises, in order:
//
//   survey the .nup  →  extract to RomFS (RomFS.img, ExeFS, the rewritten modules)  →  split the
//   shaders  →  build/translate the shader libraries  →  pack a self-contained .app
//   (dm/mac/pack_app.py)  →  write the .app to the output folder.
//
// We ask it for --progress json, so every stage/progress/stage_end event arrives as one JSON
// object per stdout line and maps straight onto BuildUpdate. The tools' own (very large) output
// goes to the build folder's logs/ as usual; stderr is treated as an error channel.
//
// The build folder (extract/, shader caches, logs/) persists between runs when "Cache extracted
// .nup chunks" is on, so a second build of the same game is much faster.

/// One JSON event line from build_ipa_from_nsp.py --progress json. The events share field names
/// (`name` is the stage name for stage events but the game name for the `game` event), so the
/// raw object is kept and fields are read by key at the point of use.
private struct PipelineEvent {
    let ev: String
    let raw: [String: Any]

    init?(line: String) {
        guard let d = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let ev = obj["ev"] as? String else { return nil }
        self.ev = ev
        self.raw = obj
    }

    func int(_ k: String) -> Int? { (raw[k] as? NSNumber)?.intValue }
    func double(_ k: String) -> Double? { (raw[k] as? NSNumber)?.doubleValue }
    func string(_ k: String) -> String? { raw[k] as? String }
    func bool(_ k: String) -> Bool? { (raw[k] as? NSNumber)?.boolValue }
}

/// The built app's identity: whatever the pipeline's internal project/product is called,
/// the app is presented as Hogwarts Legacy on every platform — home-screen/Dock name via
/// `--app-name`, icon via `--icon` (the bundled crest).
enum InstalledAppNaming {
    static let displayName = "Hogwarts Legacy"

    /// The bundled crest resource, when the app bundle carries it (nil in test/source runs).
    static func bundledIconURL() -> URL? {
        Bundle.main.url(forResource: "HogwartsLegacy-AppIcon", withExtension: "jpeg")
            ?? Bundle.main.url(forResource: "HogwartsLegacy-AppIcon", withExtension: "png")
    }

    /// Pipeline arguments that name/icon the built app, for iOS and Mac builds alike. The
    /// name always applies; the icon applies when a crest file is available (otherwise the
    /// pipeline falls back to the game's own icon).
    static func pipelineArguments(iconURL: URL?) -> [String] {
        var args = ["--app-name", displayName]
        if let iconURL { args.append(contentsOf: ["--icon", iconURL.path]) }
        return args
    }
}

enum BackendError: LocalizedError {
    case repositoryNotFound(String)
    case incompleteRepository(String)
    case pythonNotFound(String)
    case notANup(String)
    case launched(String)
    case failed(String)
    case selectedDeviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .repositoryNotFound(let p):
            return "The SchoolOfMagic repository was not found. Looked for scripts/build_ipa_from_nsp.py under \(p). Move this app beside your SchoolOfMagic clone, set its path in Settings, or set SCHOOL_OF_MAGIC_REPO."
        case .incompleteRepository(let p):
            return "The repository at \(p) has the build pipeline but no shader build script (dm/gfx/tools/dmsh_build.py). Choose a full SchoolOfMagic clone in Settings."
        case .pythonNotFound(let p):
            return "The project Python (with capstone, lz4, fontTools, zbic) was not found at \(p). Build the toolchain venv first."
        case .notANup(let p):
            return "Not a NUP container (no 'NUP' signature): \(p)"
        case .launched(let why):
            return "Could not start the pipeline: \(why)"
        case .failed(let why):
            return why
        case .selectedDeviceUnavailable(let why):
            return why
        }
    }
}

actor NUPStudioBackend: StudioBackend {
    /// Locations the backend needs, resolved lazily from the running app / repository layout.
    private let locator: Locator
    private var active: [UUID: Process] = [:]
    /// Builds stay registered here until their terminal update has been emitted; startBuild
    /// suspends on its continuation until resolveBuild resumes it (the StudioBackend
    /// contract: returning from startBuild means the build succeeded). A process that
    /// finishes before its continuation is registered lands in finishedResults instead.
    private var continuations: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var finishedResults: [UUID: Result<Void, Error>] = [:]
    /// xcodebuild/devicectl processes of the iOS install phase, so cancelBuild can stop them.
    private var installProcesses: [UUID: Process] = [:]

    init(locator: Locator = .init()) {
        self.locator = locator
    }

    // MARK: StudioBackend

    func startBuild(_ request: BuildRequest, onEvent: @escaping @Sendable (BuildUpdate) -> Void) async throws {
        let pkg = request.package
        guard pkg.pathExtension.lowercased() == "nup" else { throw BackendError.notANup(pkg.path) }
        guard isNupContainer(pkg) else { throw BackendError.notANup(pkg.path) }

        let layout: Locator.Layout
        do {
            layout = try locator.resolve(repositoryOverride: request.repositoryPath)
        } catch {
            throw error
        }

        // A selected device means an iOS build. With "Bundle iOS builds into a .ipa" on, the
        // pipeline packs an unsigned .ipa (RomFS + shader library) into the output folder and
        // nothing is installed, so the device does not need to be connected or verified.
        let buildIOSDevice = request.deviceID != nil
        let bundleIPA = buildIOSDevice && request.bundleIPA
        let connectedDevice: ConnectedDevice?
        if !bundleIPA, let deviceID = request.deviceID {
            do {
                guard let device = try DeviceDiscovery.readDevices().first(where: { $0.id == deviceID }) else {
                    throw BackendError.selectedDeviceUnavailable(
                        "The selected iPhone or iPad is no longer available. Reconnect and unlock it, then choose it again in Settings > Connected devices."
                    )
                }
                connectedDevice = device
            } catch let error as BackendError {
                throw error
            } catch {
                throw BackendError.selectedDeviceUnavailable(
                    "Could not verify the selected installation device: \(error.localizedDescription)"
                )
            }
        } else {
            connectedDevice = nil
        }
        let outputDir = request.outputDirectory
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let appName = pkg.deletingPathExtension().lastPathComponent
        let outApp = outputDir.appendingPathComponent(appName + ".app", isDirectory: true)

        // Persistent build folder: keep the extraction and shader caches for fast rebuilds when
        // caching is on, otherwise use a scratch folder that is thrown away afterwards.
        // (--prepare-xcode requires --keep-extracted.)
        let keepExtracted = request.cacheChunks || (buildIOSDevice && !bundleIPA)
        let workDir: URL
        if keepExtracted {
            workDir = layout.cacheRoot.appendingPathComponent(appName + "_build", isDirectory: true)
        } else {
            workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("NUPStudio-\(request.id.uuidString)", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let logsDir = workDir.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let pipelineLog = logsDir.appendingPathComponent("nupleo_studio.log")

        // ---- The command line ------------------------------------------------
        var args: [String] = [
            layout.script.path,
            pkg.path,
            "--platform", buildIOSDevice ? "ios" : "mac-app",
        ]
        if bundleIPA {
            // Standalone IPA mode: the pipeline packs RomFS + the iOS shader library into the
            // .ipa itself. It is unsigned by design (a sideloading tool re-signs it), and
            // devicectl only installs .app bundles, so there is no install/launch step.
            let outIPA = outputDir.appendingPathComponent(appName + ".ipa")
            args.append(contentsOf: ["-o", outIPA.path])
            onEvent(BuildUpdate(buildID: request.id, message: "Bundled IPA build: saving \(outIPA.lastPathComponent) to the output folder (unsigned; sign and install it with your sideloading tool)."))
        } else if buildIOSDevice {
            args.append("--prepare-xcode")
            if let dev = connectedDevice {
                onEvent(BuildUpdate(buildID: request.id, message: "Installation destination: \(dev.name) · \(dev.transport.rawValue)"))
            }
        } else {
            args.append(contentsOf: ["-o", outApp.path])
        }
        args.append(contentsOf: [
            "--work-dir", workDir.path,
            "--progress", "json",
            keepExtracted ? "--keep-extracted" : "--no-keep-extracted"
        ])
        let iconURL = InstalledAppNaming.bundledIconURL()
        let namingArgs = InstalledAppNaming.pipelineArguments(iconURL: iconURL)
        args.append(contentsOf: namingArgs)
        onEvent(BuildUpdate(buildID: request.id, message: iconURL == nil
            ? "Installed app: \(InstalledAppNaming.displayName) (bundled crest icon not found; the pipeline uses the game's own icon)"
            : "Installed app: \(InstalledAppNaming.displayName) with the Hogwarts crest icon"))
        if let gpuList = request.gpuList {
            // Settings → GPU families: build the MTL4 pipeline archive for exactly these
            // GPU architectures ("none" = no archive, built on first start). Unset (Auto)
            // passes no flag and the pipeline falls back to the game's profile / this Mac.
            args.append(contentsOf: ["--gpu", gpuList])
            onEvent(BuildUpdate(buildID: request.id, message: "MTL4 pipeline archive GPUs: \(gpuList) (Settings → GPU families)"))
        }
        onEvent(BuildUpdate(buildID: request.id, message: "SchoolOfMagic repository: \(layout.repo.path) — shader build from this repo (\(layout.shaderBuildScript.path))"))
        if !request.metalAcceleration {
            // Metal acceleration is on by default in the pipeline (it uses this Mac's Metal
            // compiler). Off is not a pipeline switch, so it is reported, not enforced.
            onEvent(BuildUpdate(buildID: request.id, message: "Note: Metal compilation stays on; the pipeline translates every shader."))
        }

        let process = Process()
        process.executableURL = layout.python
        process.arguments = args
        process.currentDirectoryURL = layout.repo
        var env = ProcessInfo.processInfo.environment
        // Put the venv first on PATH so any tool the pipeline shells out to uses it.
        env["PATH"] = (layout.python.deletingLastPathComponent().path) + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["PYTHONUNBUFFERED"] = "1"
        // The pipeline and its shader tools resolve their own repository from the script
        // path; exporting the selected repo keeps nested tool invocations on the same clone.
        env["SCHOOL_OF_MAGIC_REPO"] = layout.repo.path
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        // Everything (json events + a copy of stderr) is also tee'd to the pipeline log.
        FileManager.default.createFile(atPath: pipelineLog.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: pipelineLog)

        try launch(process, request: request, onEvent: onEvent, out: outPipe, err: errPipe, logHandle: logHandle,
                   scratchDir: keepExtracted ? nil : workDir,
                   iosDevice: bundleIPA ? nil : connectedDevice,
                   iosWorkDir: buildIOSDevice ? workDir : nil,
                   bundleIPA: bundleIPA)
        // Stay in progress until the termination handler (and, for iOS, the install chain)
        // emits the terminal update and resolves this build — returning early here used to
        // mark every build Complete instantly and drop all later events.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if let result = finishedResults.removeValue(forKey: request.id) {
                continuation.resume(with: result)
            } else {
                continuations[request.id] = continuation
            }
        }
    }

    /// Terminal bookkeeping for a build: unregister its processes and resume startBuild
    /// (or record the result if the process finished before startBuild suspended).
    private func terminalFinish(_ id: UUID, result: Result<Void, Error>) {
        active[id] = nil
        installProcesses[id] = nil
        if let continuation = continuations.removeValue(forKey: id) {
            continuation.resume(with: result)
        } else {
            finishedResults[id] = result
        }
    }

    func cancelBuild(id: UUID) async throws {
        // The iOS sign/install/launch phase runs after the pipeline process has exited;
        // its tracked process is what Cancel can still stop there.
        if let proc = installProcesses[id], proc.isRunning {
            proc.terminate()
            kill(proc.processIdentifier, SIGTERM)
        }
        guard let process = active[id] else { return }
        if process.isRunning {
            // Signal the pipeline's whole process group so its child tools stop too.
            let pid = process.processIdentifier
            kill(-pid, SIGTERM)
            kill(pid, SIGTERM)
            // Give it a moment, then force.
            for _ in 0..<15 where process.isRunning {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if process.isRunning {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
        }
    }

    func saveSettings(_ settings: StudioSettings) async throws {
        // Persistence is handled by AppState/UserDefaults; nothing to do here.
    }

    // MARK: - Process plumbing

    /// Mutable build state shared by the stdout reader and the termination handler. All access is
    /// serialized through `lock`, so the closures can be `@Sendable` without captured `var`s.
    private final class BuildState: @unchecked Sendable {
        let lock = NSLock()
        var steps: [BuildStep] = []
        var totalStages = 0
        var currentStageIndex = 0
        var finishedOut: String?
        var stderrTail = ""
        var lastRed: String?
        /// A scratch build folder to delete when the build ends (caching off); nil keeps it.
        var scratchDir: URL?

        func appendStderr(_ s: String) {
            lock.lock(); defer { lock.unlock() }
            stderrTail += s
            if stderrTail.count > 8000 { stderrTail = String(stderrTail.suffix(8000)) }
        }

        func snapshotStderr() -> String { lock.lock(); defer { lock.unlock() }; return stderrTail }
    }

    private func launch(
        _ process: Process,
        request: BuildRequest,
        onEvent: @escaping @Sendable (BuildUpdate) -> Void,
        out: Pipe,
        err: Pipe,
        logHandle: FileHandle?,
        scratchDir: URL?,
        iosDevice: ConnectedDevice?,
        iosWorkDir: URL?,
        bundleIPA: Bool
    ) throws {
        do {
            try process.run()
        } catch {
            throw BackendError.launched(error.localizedDescription)
        }
        active[request.id] = process

        let state = BuildState()
        state.scratchDir = scratchDir
        let emit: @Sendable (BuildUpdate) -> Void = onEvent

        // ---- stdout: NDJSON events ------------------------------------------
        out.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            logHandle?.write(data)
            guard let text = String(data: data, encoding: .utf8) else { return }
            for raw in text.split(separator: "\n") {
                let line = String(raw).trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("{"), let ev = PipelineEvent(line: line) else { continue }
                var update = BuildUpdate(buildID: request.id)

                state.lock.lock()
                defer { state.lock.unlock() }

                switch ev.ev {
                case "game":
                    if let outPath = ev.string("out") { state.finishedOut = outPath }
                    let parts = [ev.string("name"), ev.string("version").map { "v\($0)" }].compactMap { $0 }
                    if !parts.isEmpty { update.subtitle = parts.joined(separator: " · ") }
                    if let tid = ev.string("title_id") { update.message = "Game \(tid)" }

                case "stage":
                    let k = ev.int("k") ?? 0, n = ev.int("n") ?? 0
                    if n > 0 { state.totalStages = n }
                    state.currentStageIndex = k
                    if let name = ev.string("name") {
                        let step = ev.string("step") ?? ""
                        if let i = state.steps.firstIndex(where: { $0.state == .active }) { state.steps[i].state = .done }
                        state.steps.append(BuildStep(title: name, detail: step.isEmpty ? "…" : step, state: .active))
                        update.steps = state.steps
                        update.badge = "\(k)/\(max(n, 1))"
                        update.title = "Building \(request.package.deletingPathExtension().lastPathComponent).app"
                        update.message = "▶ [\(k)/\(max(n, 1))] \(name)"
                        if state.totalStages > 0 {
                            update.progress = Double(max(0, k - 1)) / Double(state.totalStages)
                        }
                    }

                case "step":
                    if let step = ev.string("step"), let i = state.steps.lastIndex(where: { $0.state == .active }) {
                        state.steps[i].detail = step
                        update.steps = state.steps
                        update.message = "· \(step)"
                    }

                case "progress":
                    let frac = ev.double("frac")
                    if let f = frac, state.totalStages > 0 {
                        update.progress = (Double(state.currentStageIndex - 1) + min(max(f, 0), 0.99)) / Double(state.totalStages)
                    }
                    if let i = state.steps.lastIndex(where: { $0.state == .active }) {
                        var d = state.steps[i].detail
                        if let step = ev.string("step") { d = step }
                        if let f = frac, f > 0 { d = String(format: "%@ %2.0f%%", ev.string("step") ?? state.steps[i].title, min(f * 100, 99)) }
                        state.steps[i].detail = d
                        update.steps = state.steps
                    }

                case "stage_end":
                    if let i = state.steps.lastIndex(where: { $0.state == .active }) {
                        state.steps[i].state = .done
                        if let s = ev.string("summary"), !s.isEmpty { state.steps[i].detail = s }
                        update.steps = state.steps
                    }
                    if state.totalStages > 0 {
                        update.progress = Double(state.currentStageIndex) / Double(state.totalStages)
                    }
                    let nm = ev.string("name") ?? "stage"
                    if ev.bool("ok") == false {
                        update.message = "✗ \(nm) failed"
                    } else if ev.bool("warn") == true {
                        update.message = "⚠ \(nm) finished without output"
                    } else {
                        update.message = "✓ \(nm)"
                    }

                case "say":
                    if let m = ev.string("msg") {
                        update.message = m
                        if m.contains("[RED]") { state.lastRed = m }
                    }

                default:
                    break
                }
                emit(update)
            }
        }

        // ---- stderr: keep it for the failure message and the log --------------
        err.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            logHandle?.write(data)
            state.appendStderr(String(data: data, encoding: .utf8) ?? "")
        }

        // ---- Completion ------------------------------------------------------
        process.terminationHandler = { proc in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            // Drain whatever is left in both pipes.
            if let restData = try? out.fileHandleForReading.readToEnd() {
                logHandle?.write(restData)
            }
            if let e = try? err.fileHandleForReading.readToEnd(), !e.isEmpty {
                logHandle?.write(e)
                state.appendStderr(String(data: e, encoding: .utf8) ?? "")
            }
            try? logHandle?.close()
            state.lock.lock(); let scratch = state.scratchDir; state.lock.unlock()
            if let scratch { try? FileManager.default.removeItem(at: scratch) }

            var fin = BuildUpdate(buildID: request.id)
            var terminalError: Error?
            if proc.terminationReason != .exit || proc.terminationStatus != 0 {
                state.lock.lock()
                let red = state.lastRed
                let tail = state.stderrTail
                state.lock.unlock()
                let cleaned = red.map { $0.replacingOccurrences(of: "[RED] ", with: "") }
                let last = cleaned
                    ?? tail.split(separator: "\n").last.map(String.init)
                    ?? "exit \(proc.terminationStatus)"
                fin.title = "Build failed"
                fin.subtitle = last
                fin.badge = "Failed"
                fin.message = "[RED] \(last)"
                fin.status = .failed
                terminalError = BackendError.failed(last)
            } else if let device = iosDevice, let workDir = iosWorkDir {
                Task {
                    await self.buildAndInstallOnDevice(
                        requestID: request.id,
                        device: device,
                        workDir: workDir,
                        onEvent: emit
                    )
                }
                return
            } else {
                fin.progress = 1
                fin.badge = "Complete"
                state.lock.lock(); let final = state.finishedOut; state.lock.unlock()
                if let final {
                    fin.title = "Built \((final as NSString).lastPathComponent)"
                    fin.subtitle = final
                    fin.message = bundleIPA ? "✓ IPA written to \(final) (unsigned; sign and install it with your sideloading tool)" : "✓ App written to \(final)"
                } else {
                    fin.message = "✓ Build finished"
                }
                fin.status = .finished
            }
            emit(fin)
            // The iOS install chain resolves the build at its own terminal update (it
            // returns above); every other exit resolves here.
            if let terminalError {
                Task { await self.terminalFinish(request.id, result: .failure(terminalError)) }
            } else {
                Task { await self.terminalFinish(request.id, result: .success(())) }
            }
        }
    }

    private func buildAndInstallOnDevice(
        requestID: UUID,
        device: ConnectedDevice,
        workDir: URL,
        onEvent: @escaping @Sendable (BuildUpdate) -> Void
    ) async {
        let xcodeproj = workDir.appendingPathComponent("xcode/DmIOS.xcodeproj")
        let schemesDir = xcodeproj.appendingPathComponent("xcshareddata/xcschemes")
        let schemeFile = (try? FileManager.default.contentsOfDirectory(atPath: schemesDir.path))?
            .first(where: { $0.hasSuffix(".xcscheme") })
        let scheme = schemeFile.map { String($0.dropLast(".xcscheme".count)) } ?? "DmIOS"

        onEvent(BuildUpdate(
            buildID: requestID,
            title: "Signing for \(device.name)",
            badge: "Xcode",
            progress: 0.90,
            message: "▶ Building & signing \(scheme) for \(device.name)…"
        ))

        do {
        let buildRes = await runTracked(requestID,
            "/usr/bin/xcodebuild",
            args: [
                "-project", xcodeproj.path,
                "-scheme", scheme,
                "-configuration", "Release",
                "-destination", "id=\(device.id)",
                "-derivedDataPath", workDir.appendingPathComponent("xcode-derived-data").path,
                "-allowProvisioningUpdates",
                "build"
            ]
        )
        guard buildRes.code == 0 else {
            let errLine = buildRes.output.split(separator: "\n").last.map(String.init) ?? "xcodebuild failed"
            onEvent(BuildUpdate(
                buildID: requestID,
                title: "Signing failed",
                subtitle: errLine,
                badge: "Failed",
                message: "[RED] \(errLine)",
                status: .failed
            ))
            throw BackendError.failed(errLine)
        }

        let appURL = workDir.appendingPathComponent("xcode-derived-data/Build/Products/Release-iphoneos/DmIOS.app")
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            onEvent(BuildUpdate(
                buildID: requestID,
                title: "App not found",
                subtitle: appURL.path,
                badge: "Failed",
                message: "[RED] Built app missing at \(appURL.path)",
                status: .failed
            ))
            throw BackendError.failed("Built app missing at \(appURL.path)")
        }

        onEvent(BuildUpdate(
            buildID: requestID,
            title: "Installing on \(device.name)",
            badge: "Install",
            progress: 0.95,
            message: "▶ Installing Hogwarts Legacy on \(device.name)…"
        ))

        let installRes = await runTracked(requestID,
            "/usr/bin/xcrun",
            args: ["devicectl", "device", "install", "app", "--device", device.id, appURL.path]
        )
        guard installRes.code == 0 else {
            let errLine = installRes.output.split(separator: "\n").last.map(String.init) ?? "devicectl install failed"
            onEvent(BuildUpdate(
                buildID: requestID,
                title: "Install failed",
                subtitle: errLine,
                badge: "Failed",
                message: "[RED] \(errLine)",
                status: .failed
            ))
            throw BackendError.failed(errLine)
        }

        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let bundleID = NSDictionary(contentsOf: plistURL)?["CFBundleIdentifier"] as? String else {
            onEvent(BuildUpdate(
                buildID: requestID,
                title: "Launch failed on \(device.name)",
                subtitle: "The installed app has no readable bundle identifier.",
                badge: "Installed, launch failed",
                message: "[RED] Installed the app, but could not read CFBundleIdentifier to launch it.",
                status: .failed
            ))
            throw BackendError.failed("Installed the app, but could not read CFBundleIdentifier to launch it.")
        }
        onEvent(BuildUpdate(
            buildID: requestID,
            title: "Launching on \(device.name)",
            badge: "Launch",
            progress: 0.98,
            message: "▶ Launching \(bundleID) on \(device.name)…"
        ))
        let launchRes = await runTracked(requestID,
            "/usr/bin/xcrun",
            args: ["devicectl", "device", "process", "launch", "--device", device.id, bundleID]
        )
        guard launchRes.code == 0 else {
            let errLine = launchRes.output.split(separator: "\n").last.map(String.init) ?? "devicectl launch failed"
            onEvent(BuildUpdate(
                buildID: requestID,
                title: "Launch failed on \(device.name)",
                subtitle: errLine,
                badge: "Installed, launch failed",
                message: "[RED] \(errLine)",
                status: .failed
            ))
            throw BackendError.failed(errLine)
        }

        onEvent(BuildUpdate(
            buildID: requestID,
            title: "Installed & launched on \(device.name)",
            subtitle: bundleID,
            badge: "Complete",
            progress: 1.0,
            message: "✓ Installed & launched on \(device.name)",
            status: .finished
        ))
        terminalFinish(requestID, result: .success(()))
        } catch {
            terminalFinish(requestID, result: .failure(error))
        }
    }

    /// Runs an install-phase tool off the actor (so cancelBuild can interleave), with the
    /// process registered under the build id for the duration so Cancel can terminate it.
    private func runTracked(_ id: UUID, _ exe: String, args: [String]) async -> (code: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        installProcesses[id] = proc
        defer { installProcesses[id] = nil }
        do {
            try proc.run()
        } catch {
            return (1, error.localizedDescription)
        }
        let data = await Task.detached(priority: .utility) {
            let d = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            proc.waitUntilExit()
            return d
        }.value
        return (proc.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - Helpers

    /// A .nup starts with the 3 bytes "NUP" (pack_nup.is_nup).
    private func isNupContainer(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        return (try? fh.read(upToCount: 3)) == Data([0x4E, 0x55, 0x50])   // "NUP"
    }
}

// MARK: - Repository pull from GitHub

enum RepoPullError: LocalizedError {
    case notACheckout(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .notACheckout(let p):
            return "\(p) isn't a SchoolOfMagic checkout. Pick an empty folder or your existing clone."
        case .failed(let why):
            return why
        }
    }
}

/// Clones (first time) or fast-forward pulls (after that) the SchoolOfMagic repository from
/// GitHub, so Settings needs no manual clone. The `git` executable and timeout are injectable
/// for tests. A pull only ever touches a folder that already is a usable SchoolOfMagic build
/// repo with a SchoolOfMagic remote — anything else is refused before git mutates it.
final class RepoPuller: @unchecked Sendable {
    var gitExecutable: String
    var remoteURL: String
    /// Hard cap per git invocation (a real clone is slow; this only bounds a wedged one):
    /// SIGTERM at the cap, SIGKILL 10 s later. `cancel()` terminates immediately.
    var timeoutSeconds: TimeInterval
    private let lock = NSLock()
    private var currentProcess: Process?

    init(gitExecutable: String = "/usr/bin/git",
         remoteURL: String = "https://github.com/onlyknt/School-Of-Magic",
         timeoutSeconds: TimeInterval = 600) {
        self.gitExecutable = gitExecutable
        self.remoteURL = remoteURL
        self.timeoutSeconds = timeoutSeconds
    }

    /// Where the repo goes when Settings has no SDK path: alongside the build caches.
    static var defaultDestination: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/School Of Magic/SchoolOfMagic", isDirectory: true)
    }

    /// Terminate the in-flight git, if any. The blocking call unwinds with an error and the
    /// UI flag clears in pullRepository's defer.
    func cancel() {
        lock.lock(); let proc = currentProcess; lock.unlock()
        guard let proc, proc.isRunning else { return }
        proc.terminate()
        kill(proc.processIdentifier, SIGTERM)
    }

    /// Pull `dest` when it is an existing SchoolOfMagic checkout, otherwise clone into it
    /// (the folder may not exist yet, or exist empty). Returns a one-line outcome for the UI.
    func pullOrClone(into dest: URL) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.appendingPathComponent(".git").path) {
            guard Locator.isBuildRepo(dest) else { throw RepoPullError.notACheckout(dest.path) }
            let remote = ((try? runGit(["-C", dest.path, "remote", "get-url", "origin"])) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard remote.contains("schoolofmagic") || remote.contains("school-of-magic") else {
                throw RepoPullError.notACheckout(dest.path)
            }
            _ = try runGit(["-C", dest.path, "pull", "--ff-only"])
            return "Pulled latest from GitHub"
        }
        if fm.fileExists(atPath: dest.path) {
            let contents = (try? fm.contentsOfDirectory(atPath: dest.path)) ?? []
            if !contents.isEmpty { throw RepoPullError.notACheckout(dest.path) }
        }
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try runGit(["clone", remoteURL, dest.path])
        guard Locator.isBuildRepo(dest) else {
            throw RepoPullError.failed("Downloaded repository at \(dest.path) is not a usable SchoolOfMagic checkout (missing scripts/build_ipa_from_nsp.py or dm/gfx/tools/dmsh_build.py).")
        }
        return "Downloaded from GitHub"
    }

    private func runGit(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitExecutable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"   // never block on a credential prompt
        process.environment = env
        do {
            try process.run()
        } catch {
            throw RepoPullError.failed("Could not start git: \(error.localizedDescription)")
        }
        lock.lock(); currentProcess = process; lock.unlock()
        defer { lock.lock(); if currentProcess === process { currentProcess = nil }; lock.unlock() }
        let timedOutLock = NSLock()
        var timedOut = false
        let terminate = DispatchWorkItem {
            timedOutLock.lock(); timedOut = process.isRunning; timedOutLock.unlock()
            if process.isRunning { process.terminate() }
        }
        let killItem = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        let queue = DispatchQueue.global(qos: .utility)
        queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: terminate)
        queue.asyncAfter(deadline: .now() + timeoutSeconds + 10, execute: killItem)
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        terminate.cancel(); killItem.cancel()
        timedOutLock.lock(); let didTimeout = timedOut; timedOutLock.unlock()
        if didTimeout {
            throw RepoPullError.failed("git timed out after \(Int(timeoutSeconds))s (\(arguments.first ?? "git")). Check your connection and try Pull again.")
        }
        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            let last = output.split(separator: "\n").map(String.init).last(where: { !$0.isEmpty })
            throw RepoPullError.failed(last ?? "git \(arguments.first ?? "") failed")
        }
        return output
    }
}

// MARK: - Repository / toolchain locator

/// Finds the SchoolOfMagic repository and the project's Python venv. Order: the Settings SDK
/// path, then SCHOOL_OF_MAGIC_REPO, then upward from the running app and the current
/// directory, so the .app can be built and run beside the repo with no machine-specific
/// paths baked in. The pipeline script — and with it the shader build script
/// (dm/gfx/tools/dmsh_build.py), pso_offline.py and the game profile — always come from the
/// repo selected here, never from a second checkout.
struct Locator {
    struct Layout {
        let repo: URL            // the selected SchoolOfMagic clone
        let script: URL          // scripts/build_ipa_from_nsp.py
        let shaderBuildScript: URL // dm/gfx/tools/dmsh_build.py (in the selected repo)
        let python: URL          // <repo>/../toolchains/nxnative-venv/bin/python3
        let cacheRoot: URL       // ~/Library/Application Support/School Of Magic
    }

    /// Whether a directory is a usable SchoolOfMagic build repo: it carries both the pipeline
    /// entry script and the shader build script. Requiring both stops a stub/partial checkout
    /// (e.g. a README-only folder) from being picked over a full clone.
    static func isBuildRepo(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("scripts/build_ipa_from_nsp.py").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("dm/gfx/tools/dmsh_build.py").path)
    }

    /// Resolve the layout, throwing a clear error listing what was searched.
    /// `repositoryOverride` is the Settings SDK path; empty/nil falls back to auto-detection.
    func resolve(repositoryOverride: String? = nil) throws -> Layout {
        let repo = findRepo(override: repositoryOverride)
        let script = repo.appendingPathComponent("scripts/build_ipa_from_nsp.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw BackendError.repositoryNotFound(repo.path)
        }
        let shaderBuildScript = repo.appendingPathComponent("dm/gfx/tools/dmsh_build.py")
        guard FileManager.default.fileExists(atPath: shaderBuildScript.path) else {
            throw BackendError.incompleteRepository(repo.path)
        }
        let python = try findPython(near: repo)
        let cacheRoot = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/School Of Magic", isDirectory: true)
        return Layout(repo: repo, script: script, shaderBuildScript: shaderBuildScript,
                      python: python, cacheRoot: cacheRoot)
    }

    private func findRepo(override: String?) -> URL {
        let fm = FileManager.default
        func expanded(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                .standardizedFileURL
        }
        var candidates: [URL] = []
        // 0) The Settings SDK path is authoritative when set: use it as-is (resolve() then
        // reports precisely what is missing), never silently fall back to another clone.
        if let override, !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return expanded(override)
        }
        if let env = ProcessInfo.processInfo.environment["SCHOOL_OF_MAGIC_REPO"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append(expanded(env))
        }
        // 1) Next to / around the app bundle that is running.
        if let exe = Bundle.main.executableURL {
            var d = exe
            for _ in 0..<8 { d = d.deletingLastPathComponent(); candidates.append(d) }
        }
        // 2) The current directory and its parents.
        var cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        for _ in 0..<6 { candidates.append(cwd); cwd = cwd.deletingLastPathComponent() }

        for c in candidates {
            // Beside/inside the candidate: the SchoolOfMagic clones. Private is checked
            // first: it is the working repo these installers are built against, and a
            // stale Public beside it must not shadow it (both must be full build repos).
            for name in ["SchoolOfMagic-Private", "SchoolOfMagic-Public", "SchoolOfMagic"] {
                let sub = c.appendingPathComponent(name)
                if Locator.isBuildRepo(sub) {
                    return sub
                }
            }
            // Direct hit: the candidate itself is the selected repo.
            if Locator.isBuildRepo(c) {
                return c
            }
        }
        // Nothing matched: report the first place that was searched so the error is actionable
        // without embedding any machine-specific path in the app.
        return candidates.first ?? URL(fileURLWithPath: fm.currentDirectoryPath)
    }

    private func findPython(near repo: URL) throws -> URL {
        let fm = FileManager.default
        // <repo>/../toolchains/nxnative-venv/bin/python3 (the project venv with capstone,
        // lz4, fontTools, zbic), then fallbacks. No silent /usr/bin/python3: a Python
        // without those modules fails the pipeline late with a raw traceback, so name the
        // expected venv instead.
        let expected = repo.deletingLastPathComponent()
            .appendingPathComponent("toolchains/nxnative-venv/bin/python3").standardizedFileURL
        let candidates: [URL] = [
            expected,
            repo.appendingPathComponent("../toolchains/nxnative-venv/bin/python3"),
            URL(fileURLWithPath: "/opt/homebrew/bin/python3"),
            URL(fileURLWithPath: "/usr/bin/python3"),
        ]
        for c in candidates {
            let p = c.standardizedFileURL
            if fm.isExecutableFile(atPath: p.path) { return p }
        }
        throw BackendError.pythonNotFound(expected.path)
    }
}
