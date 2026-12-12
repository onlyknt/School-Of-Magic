import Foundation

/// A physical iPhone or iPad reported by Xcode's device tools.
struct ConnectedDevice: Identifiable, Equatable, Sendable {
    enum Transport: String, Equatable, Sendable {
        case usb = "USB"
        case network = "Network"
        case other = "Other"

        init(rawValue: String?) {
            switch rawValue {
            case "wired": self = .usb
            case "localNetwork": self = .network
            default: self = .other
            }
        }
    }

    let id: String
    let name: String
    let deviceType: String
    let model: String
    let osVersion: String
    let transport: Transport

    var subtitle: String {
        let description = model.isEmpty ? deviceType : model
        return [description, osVersion.isEmpty ? nil : "iOS \(osVersion)", transport.rawValue]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    var iconName: String {
        deviceType == "iPad" ? "ipad" : "iphone"
    }
}

enum DeviceDiscoveryError: LocalizedError {
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let message): return message
        }
    }
}

/// Reads real Xcode device results without using private frameworks. This may block while
/// devicectl queries CoreDevice; callers must invoke it away from the main thread.
struct DeviceDiscovery: Sendable {
    var listDevices: @Sendable () throws -> [ConnectedDevice]

    init(listDevices: @escaping @Sendable () throws -> [ConnectedDevice]) {
        self.listDevices = listDevices
    }

    init() {
        self.listDevices = { try DeviceDiscovery.readDevices() }
    }

    nonisolated static func readDevices() throws -> [ConnectedDevice] {
        let jsonURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nupstudio-devices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: jsonURL) }
        let result = try DeviceDiscovery.run(
            executable: "/usr/bin/xcrun",
            arguments: ["devicectl", "list", "devices", "--json-output", jsonURL.path]
        )
        guard result.code == 0 else {
            throw DeviceDiscoveryError.commandFailed(result.errorSummary)
        }
        guard let data = try? Data(contentsOf: jsonURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let devices = result["devices"] as? [[String: Any]] else {
            throw DeviceDiscoveryError.commandFailed("Xcode returned an unreadable device list.")
        }
        return devices.compactMap(parseDevice).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private static func parseDevice(_ device: [String: Any]) -> ConnectedDevice? {
        // Xcode's `properties` dictionary replaces the legacy top-level dictionaries. Accept
        // both so Settings continues to work on older supported Xcode installations.
        let properties = object(device["properties"]) ?? [:]
        let hardware = object(properties["hardware"]) ?? object(device["hardwareProperties"])
        let connection = object(properties["connection"]) ?? object(device["connectionProperties"])
        let state = object(properties["state"]) ?? object(device["deviceProperties"])
        let reality = nonempty(hardware?["reality"]) ?? "physical"
        let pairing = nonempty(connection?["pairingState"]) ?? "paired"
        guard nonempty(hardware?["platform"]) == "iOS",
              reality == "physical",
              pairing == "paired",
              let id = nonempty(device["identifier"]) else { return nil }

        let deviceProperties = object(device["deviceProperties"])
        let software = object(properties["software"])
        return ConnectedDevice(
            id: id,
            name: nonempty(state?["name"]) ?? "iOS Device",
            deviceType: nonempty(hardware?["deviceType"]) ?? "iOS Device",
            model: nonempty(hardware?["marketingName"]) ?? "",
            osVersion: version(software?["osVersionNumber"])
                ?? nonempty(deviceProperties?["osVersionNumber"]) ?? "",
            transport: ConnectedDevice.Transport(rawValue: connection?["transportType"] as? String)
        )
    }

    private static func object(_ value: Any?) -> [String: Any]? {
        value as? [String: Any] ?? (value as? NSDictionary) as? [String: Any]
    }

    private static func nonempty(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func version(_ value: Any?) -> String? {
        if let dictionary = object(value) { return nonempty(dictionary["stringValue"]) }
        return nonempty(value)
    }

    private struct CommandResult {
        let code: Int32
        let output: String

        var errorSummary: String {
            output.split(separator: "\n").map(String.init).last(where: { !$0.isEmpty })
                ?? "devicectl could not list devices. Make sure Xcode is installed."
        }
    }

    /// Runs a tool to completion, but never forever: `devicectl list devices` can hang while
    /// CoreDevice is wedged, and a hung query used to leave Settings "detecting devices"
    /// indefinitely. After `timeout` seconds the process is terminated and the call fails.
    private static func run(executable: String, arguments: [String], timeout: TimeInterval = 30) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw DeviceDiscoveryError.commandFailed(
                "Could not start Xcode device discovery: \(error.localizedDescription)"
            )
        }
        let timedOutLock = NSLock()
        var timedOut = false
        let watchdog = DispatchWorkItem {
            timedOutLock.lock()
            timedOut = process.isRunning
            timedOutLock.unlock()
            if process.isRunning { process.terminate() }
        }
        // A wedged devicectl (or a descendant holding the pipe) can ignore SIGTERM; escalate
        // to SIGKILL so readToEnd() always reaches EOF and this call always returns.
        let killItem = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        let queue = DispatchQueue.global(qos: .utility)
        queue.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        queue.asyncAfter(deadline: .now() + timeout + 10, execute: killItem)
        let data = try? pipe.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        watchdog.cancel()
        killItem.cancel()
        timedOutLock.lock()
        let didTimeout = timedOut
        timedOutLock.unlock()
        var output = String(data: data ?? Data(), encoding: .utf8) ?? ""
        if didTimeout {
            output += "\nDevice discovery timed out after \(Int(timeout))s (devicectl did not answer). Try Refresh again."
            return CommandResult(code: -1, output: output)
        }
        return CommandResult(
            code: process.terminationStatus,
            output: output
        )
    }
}
