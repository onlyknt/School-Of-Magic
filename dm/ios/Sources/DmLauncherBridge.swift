import Foundation

#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

#if DM_IOS_HOST && canImport(UIKit)
@_silgen_name("dm_cloud_saves_path")
private func c_cloud_saves_path(_ stale: UnsafeMutablePointer<ObjCBool>?) -> NSString?
@_silgen_name("dm_store_cloud_saves")
private func c_store_cloud_saves(_ url: NSURL) -> Bool
@_silgen_name("dm_clear_cloud_saves")
private func c_clear_cloud_saves()
@_silgen_name("dm_cloud_saves_env")
private func c_cloud_saves_env()
@_silgen_name("dm_save_title")
private func c_save_title() -> UnsafePointer<CChar>?
@_silgen_name("save_sync_report_user")
private func c_save_sync_report_user(
    _ save: UnsafePointer<CChar>?,
    _ title: UnsafePointer<CChar>?,
    _ cloud: UnsafePointer<CChar>?,
    _ user: Int32,
    _ waitMs: Int32,
    _ out: UnsafeMutablePointer<CChar>?,
    _ cap: Int
) -> Int32
@_silgen_name("dm_account_users_reload")
private func c_account_users_reload() -> UInt32
@_silgen_name("dm_account_nickname")
private func c_account_nickname(_ user: Int32, _ out: UnsafeMutablePointer<CChar>?, _ cap: Int)
@_silgen_name("dm_account_set_nickname")
private func c_account_set_nickname(_ user: Int32, _ nick: UnsafePointer<CChar>?) -> Int32
@_silgen_name("dm_account_parse_user_env")
private func c_account_parse_user_env(_ value: UnsafePointer<CChar>?) -> Int32
@_silgen_name("dm_account_save_dir")
private func c_account_save_dir(
    _ out: UnsafeMutablePointer<CChar>?,
    _ cap: Int,
    _ save: UnsafePointer<CChar>?,
    _ user: Int32
) -> Int32
#endif

/// Host bridge connecting MobileGameLauncher to DM's C/ObjC runtime when compiled
/// inside the DM iOS app (`-DDM_IOS_HOST`), with clean standalone fallbacks for
/// macOS and standalone iOS builds.
enum DmLauncherBridge {

    static func cloudSavesPath(stale: inout Bool) -> String? {
        #if DM_IOS_HOST && canImport(UIKit)
        var objCStale: ObjCBool = false
        let path = c_cloud_saves_path(&objCStale) as String?
        stale = objCStale.boolValue
        return path
        #else
        stale = false
        return nil
        #endif
    }

    @discardableResult
    static func storeCloudSaves(url: URL) -> Bool {
        #if DM_IOS_HOST && canImport(UIKit)
        return c_store_cloud_saves(url as NSURL)
        #else
        setenv("DM_SAVE_SYNC", url.path, 1)
        return true
        #endif
    }

    static func clearCloudSaves() {
        #if DM_IOS_HOST && canImport(UIKit)
        c_clear_cloud_saves()
        #else
        unsetenv("DM_SAVE_SYNC")
        #endif
    }

    static func applyCloudSavesEnv() {
        #if DM_IOS_HOST && canImport(UIKit)
        c_cloud_saves_env()
        #endif
    }

    static func effectiveAccountSlot(defaults: UserDefaults = .standard) -> Int {
        #if DM_IOS_HOST && canImport(UIKit)
        let mask = c_account_users_reload()
        guard mask != 0 else { return 0 }
        if let env = getenv("DM_USER") {
            let slot = Int(c_account_parse_user_env(env))
            return (slot >= 0 && (mask & (1 << slot)) != 0) ? slot : 0
        }
        if let saved = defaults.string(forKey: "account.user") {
            let slot = Int(saved.withCString { c_account_parse_user_env($0) })
            return (slot >= 0 && (mask & (1 << slot)) != 0) ? slot : 0
        }
        return 0
        #else
        return 0
        #endif
    }

    static func accountNickname(slot: Int) -> String? {
        #if DM_IOS_HOST && canImport(UIKit)
        var buf = [CChar](repeating: 0, count: 64)
        c_account_nickname(Int32(slot), &buf, buf.count)
        let name = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
        #else
        return nil
        #endif
    }

    static func setAccountNickname(slot: Int, name: String) {
        #if DM_IOS_HOST && canImport(UIKit)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _ = c_account_set_nickname(Int32(slot), nil)
        } else {
            _ = trimmed.withCString { c_account_set_nickname(Int32(slot), $0) }
        }
        #endif
    }

    static func applyAccountToEnv(defaults: UserDefaults = .standard) {
        #if DM_IOS_HOST && canImport(UIKit)
        let slot = effectiveAccountSlot(defaults: defaults)
        if getenv("DM_USER") == nil && slot > 0 {
            setenv("DM_USER", "\(slot + 1)", 0)
        }
        #endif
    }

    /// The game's GameUserSettings.ini in its save folder, when the host has told us where that
    /// folder is (DM_SAVE, the account's slot applied); nil in the standalone launcher.
    static func devGameUserSettingsURL() -> URL? {
        #if DM_IOS_HOST && canImport(UIKit)
        guard let saveEnv = getenv("DM_SAVE") else { return nil }
        let slot = effectiveAccountSlot()
        var saveBuf = [CChar](repeating: 0, count: 1024)
        guard c_account_save_dir(&saveBuf, saveBuf.count, saveEnv, Int32(slot)) == 0 else { return nil }
        let dir = String(cString: saveBuf)
        guard !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: dir).appendingPathComponent("GameUserSettings.ini")
        #else
        guard let save = getenv("DM_SAVE").map({ String(cString: $0) }), !save.isEmpty else { return nil }
        return URL(fileURLWithPath: save).appendingPathComponent("GameUserSettings.ini")
        #endif
    }

    /// Dev tab writes: replace each key's value in the game's GameUserSettings.ini text (the
    /// `sg.` digits and the PhoenixGameSettings toggles). The Switch save carries a 4-byte
    /// little-endian length header ahead of the text; it is recomputed when present, and a file
    /// without the expected header is edited as plain text. Keys not found are left alone.
    static func applyingDevSettings(_ replacements: [(String, String)], to text: String) -> String {
        var text = text
        for (key, value) in replacements {
            let needle = key + "="
            guard let keyRange = text.range(of: needle) else { continue }
            let end = text[keyRange.upperBound...].firstIndex(where: { $0 == "," || $0 == "\n" || $0 == "\r" || $0 == ")" }) ?? text.endIndex
            if end == keyRange.upperBound { continue }
            text.replaceSubrange(keyRange.upperBound..<end, with: value)
        }
        return text
    }

    static func applyDevGameSettings(_ replacements: [(String, String)]) {
        guard let url = devGameUserSettingsURL(),
              let data = try? Data(contentsOf: url),
              data.count > 4 else { return }
        let header = data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let hasHeader = Int(header) == data.count - 4
        let body = hasHeader ? Data(data.dropFirst(4)) : data
        guard var text = String(data: body, encoding: .utf8) else { return }
        text = applyingDevSettings(replacements, to: text)
        var out = Data()
        if hasHeader {
            var length = UInt32(text.utf8.count)
            out.append(Data(bytes: &length, count: MemoryLayout<UInt32>.size))
        }
        out.append(Data(text.utf8))
        try? out.write(to: url, options: .atomic)
    }

    /// One line to the host log: the iOS app redirects stderr to Documents/log.txt (main.m),
    /// so this is where the Dev tab's chosen settings land alongside the host's override lines.
    static func logLine(_ line: String) {
        fputs(line + "\n", stderr)
    }

    static func compareCloudSave(folder: String, defaults: UserDefaults = .standard) -> DmSaveSyncReport? {
        #if DM_IOS_HOST && canImport(UIKit)
        guard !folder.isEmpty, folder != "0" else { return nil }
        let slot = effectiveAccountSlot(defaults: defaults)
        guard let saveEnv = getenv("DM_SAVE") else { return nil }
        var saveBuf = [CChar](repeating: 0, count: 1024)
        guard c_account_save_dir(&saveBuf, saveBuf.count, saveEnv, Int32(slot)) == 0 else { return nil }
        let save = String(cString: saveBuf)
        var reportBuf = [CChar](repeating: 0, count: 1024)
        let rc = save.withCString { savePtr in
            folder.withCString { cloudPtr in
                c_save_sync_report_user(savePtr, c_save_title(), cloudPtr, Int32(slot), DmSaveSyncReport.waitMs, &reportBuf, reportBuf.count)
            }
        }
        guard rc == 0 else { return nil }
        return DmSaveSyncReport(line: String(cString: reportBuf))
        #else
        return nil
        #endif
    }
}

struct DmSaveSyncReport: Equatable {
    static let waitMs: Int32 = 60_000

    static func syncEnabled(_ folder: String?) -> Bool {
        guard let folder, !folder.isEmpty, folder != "0" else { return false }
        return true
    }

    var sync = false
    var conflict = false
    var cloud = 0
    var localHash = ""
    var cloudHash = ""
    var cloudDevice = ""
    var localSaved = Date(timeIntervalSince1970: 0)
    var cloudSaved = Date(timeIntervalSince1970: 0)
    var localSize: Int64 = 0
    var cloudSize: Int64 = 0

    init?(line: String) {
        var f: [String: String] = [:]
        for pair in line.split(whereSeparator: { $0.isWhitespace }) {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { f[String(kv[0])] = String(kv[1]) }
        }
        guard let s = f["sync"], let c = f["conflict"], let cl = f["cloud"].flatMap({ Int($0) }) else {
            return nil
        }
        func text(_ k: String) -> String { f[k] == "-" ? "" : (f[k] ?? "") }
        func date(_ k: String) -> Date { Date(timeIntervalSince1970: Double(f[k] ?? "0") ?? 0) }
        sync = s == "1"
        conflict = c == "1"
        cloud = cl
        localHash = text("local")
        cloudHash = text("chash")
        cloudDevice = text("cdevice")
        localSaved = date("saved")
        cloudSaved = date("csaved")
        localSize = Int64(f["size"] ?? "0") ?? 0
        cloudSize = Int64(f["csize"] ?? "0") ?? 0
    }

    enum Step: Equatable {
        case play(String?)
        case choose
        case unreadable
        case missing
    }

    static func step(_ r: DmSaveSyncReport?) -> Step {
        guard let r, r.sync else { return .play(nil) }
        if r.cloud < 0 { return .unreadable }
        if r.conflict { return r.cloud == 0 ? .missing : .choose }
        return .play("ask")
    }

    var localChoice: String { "local:" + (cloudHash.isEmpty ? "none" : cloudHash) }
    var cloudChoice: String { "cloud:" + cloudHash }

    private static func when(_ d: Date) -> String {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .short
        f.timeStyle = .short
        return f.string(from: d)
    }

    private static func size(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    var cloudDeviceKind: String {
        if cloudDevice.hasPrefix("iPhone") { return "iPhone" }
        if cloudDevice.hasPrefix("iPad") { return "iPad" }
        if cloudDevice.contains("Mac") { return "Mac" }
        return cloudDevice.isEmpty ? "another device" : cloudDevice
    }

    func localLabel(here: String) -> String { "This \(here)'s: \(Self.when(localSaved)), \(Self.size(localSize))" }
    var cloudLabel: String { "The \(cloudDeviceKind)'s in iCloud: \(Self.when(cloudSaved)), \(Self.size(cloudSize))" }
    static let chooseTitle = "Which save do you want to play?"
    func chooseMessage(here: String) -> String {
        "Both this \(here)'s save and the one in iCloud changed since they were last the same. The newer one is not always the one with more progress: a new game saved a minute later is newer. The one you don't pick is kept in the save's backups folder."
    }
    static let missingTitle = "No cloud save found"
    func missingMessage(here: String) -> String {
        "This \(here) synced a save here before, but iCloud shows none now: not listed yet (often after choosing the folder again), or removed. Sending replaces any save iCloud has not shown yet."
    }
    func sendLabel(here: String) -> String { "Send This \(here)'s Save" }
    static let unreadableTitle = "The cloud save didn't come"
    func unreadableMessage(here: String) -> String {
        "iCloud didn't deliver this game's save in \(Self.waitMs / 1000) seconds. If you play this \(here)'s save now, it is not sent to iCloud until it has been compared with the cloud's at a later start."
    }
}

#if DM_IOS_HOST && canImport(UIKit)
@_cdecl("dm_show_launcher")
@MainActor
public func dmShowLauncher(_ viewController: UnsafeMutableRawPointer, _ done: @escaping @convention(c) () -> Void) -> Bool {
    LauncherFonts.register()

    let dir = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) }
        ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
    if let url = dir?.appendingPathComponent("launcher.json"),
       let data = try? Data(contentsOf: url),
       let file = try? JSONDecoder().decode(SettingsFile.self, from: data),
       !file.settings.isEmpty {
        let legacyModel = LauncherModel(file.settings)
        legacyModel.apply(persist: false)
        gameMenuModel = legacyModel
    }

    let model = LauncherPresentationModel()
    if ProcessInfo.processInfo.environment["DM_LAUNCHER"] == "0" {
        fputs("launcher: off (DM_LAUNCHER=0)\n", stderr)
        model.applyToEnvironment(persist: false)
        DmLauncherBridge.applyAccountToEnv()
        DmLauncherBridge.applyCloudSavesEnv()
        return false
    }

    let parent = Unmanaged<UIViewController>.fromOpaque(viewController).takeUnretainedValue()
    weak var weakHost: UIViewController?
    model.onPlay = {
        guard let h = weakHost else { return }
        h.dismiss(animated: false) {
            done()
        }
    }

    let host = DmHostingController(rootView: LauncherScreen(model: model).preferredColorScheme(.dark))
    host.modalPresentationStyle = .fullScreen
    weakHost = host
    parent.present(host, animated: false)
    return true
}
#endif
