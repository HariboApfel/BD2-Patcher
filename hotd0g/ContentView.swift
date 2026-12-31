//
//  ContentView.swift
//  BD2 Patcher
//
//  An on-device, data-only patcher for the iOS App Store version of
//  Brown Dust II. Built on hotd0g's sandbox escape:
//  https://github.com/lostfnm/hotd0g
//
//  Copyright (C) 2026 HariboApfel
//  Copyright (C) 2026 Simon Münch (lostfnm)
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/>.
//

import SwiftUI
import Foundation
import CryptoKit
import CoreFoundation
import UIKit
import SQLite3

// MARK: - Bridging helpers

private func asDict(_ v: Any?) -> [AnyHashable: Any] {
    return (v as? [AnyHashable: Any]) ?? [:]
}

private func asStringDict(_ v: Any?) -> [String: Any] {
    let d = asDict(v)
    var out = [String: Any]()
    for (k, v) in d { out[String(describing: k)] = v }
    return out
}

private func asEntries(_ v: Any?) -> [[String: Any]] {
    guard let arr = v as? [Any] else { return [] }
    return arr.map { asStringDict($0) }
}

private func int64(_ v: Any?) -> Int64 {
    if let n = v as? NSNumber { return n.int64Value }
    if let s = v as? String { return Int64(s) ?? 0 }
    return 0
}

private func boolValue(_ v: Any?) -> Bool {
    if let b = v as? Bool { return b }
    if let n = v as? NSNumber { return n.boolValue }
    return false
}

@inline(__always) private func ms(_ v: Any?) -> String {
    if let s = v as? String { return s }
    return String(describing: v ?? "")
}

private let autoProbeLock = NSLock()
private var autoProbeStarted = false
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Runner

final class Runner: ObservableObject {
    @Published var output = ""
    @Published var running = false

    private let lock = NSLock()
    private var fullLog = ""
    private let fm = FileManager.default
    private var watchBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    private var docs: URL {
        return fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func attachLogger() {
        hd_set_logger { [weak self] line in
            self?.append(line ?? "")
        }
    }

    func append(_ line: String) {
        lock.lock()
        fullLog += line + "\n"
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.output += line + "\n"
        }
    }

    private func currentLog() -> String {
        lock.lock()
        defer { lock.unlock() }
        return fullLog
    }

    private func resetLog() {
        lock.lock()
        fullLog = ""
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.output = "" }
    }

    private func stamp() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df.string(from: Date())
    }

    private func makeReportDir(_ label: String) -> URL? {
        let dir = docs.appendingPathComponent("reports", isDirectory: true)
            .appendingPathComponent("\(label)-\(stamp())", isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            append("[harness] could not create report dir: \(error)")
            return nil
        }
    }

    private func writeAppFile(_ dir: URL, _ name: String, _ text: String) {
        do {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        } catch {
            append("[harness] could not write \(name): \(error)")
        }
    }

    func runReadOnlyProbe(preferredContainer: String? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.output = ""
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performReadOnlyProbe(preferredContainer: preferredContainer)
            DispatchQueue.main.async { self?.running = false }
        }
    }

    func runPreferenceSet(preferredContainer: String, key: String, value: Int,
                          killCfprefsd: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.output = ""
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performPreferenceSet(preferredContainer: preferredContainer, key: key,
                                       value: value, killCfprefsd: killCfprefsd)
            DispatchQueue.main.async { self?.running = false }
        }
    }

    func runDBFilesWatch(preferredContainer: String, duration: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.output = ""
            self.watchBackgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "BD2DBFilesWatch") { [weak self] in
                    guard let self = self else { return }
                    UIApplication.shared.endBackgroundTask(self.watchBackgroundTask)
                    self.watchBackgroundTask = .invalid
                }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performDBFilesWatch(preferredContainer: preferredContainer, duration: duration)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.watchBackgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.watchBackgroundTask)
                    self.watchBackgroundTask = .invalid
                }
                self.running = false
            }
        }
    }

    func runCommonPatch(preferredContainer: String, patchFile: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.output = ""
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performCommonPatch(preferredContainer: preferredContainer, patchFile: patchFile)
            DispatchQueue.main.async { self?.running = false }
        }
    }

    func runOnDeviceCommonPatch(preferredContainer: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.output = ""
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performOnDeviceCommonPatchV2(preferredContainer: preferredContainer)
            DispatchQueue.main.async { self?.running = false }
        }
    }

    func runRestoreCommon(preferredContainer: String, backupFile: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.running = true
            self.output = ""
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performRestoreCommon(preferredContainer: preferredContainer,
                                       backupFile: backupFile)
            DispatchQueue.main.async { self?.running = false }
        }
    }

    // MARK: - Read-only probe

    private func performReadOnlyProbe(preferredContainer: String?) {
        resetLog()
        append("[probe] BD2 Patcher read-only probe starting \(Date())")
        append("[probe] app uid=\(getuid()) euid=\(geteuid()) pid=\(getpid())")
        append("[probe] home=\(NSHomeDirectory())")

        guard let outDir = makeReportDir("probe") else { return }
        append("[probe] report dir: \(outDir.path)")

        var report: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "appHome": NSHomeDirectory(),
        ]

        let identity = asStringDict(hd_identity())
        report["identity"] = identity
        append("[identity] \(identity)")

        let conn = asStringDict(hd_connect())
        report["connect"] = conn
        append("[connect] ok=\(boolValue(conn["ok"])) control=\(ms(conn["control"])) protocolReal=\(ms(conn["protocolReal"])) \(ms(conn["error"]))")
        guard boolValue(conn["ok"]) else {
            finish(report, outDir, extra: nil)
            return
        }

        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        let grantSummary: [String: Any] = [
            "ok": grant["ok"] ?? false,
            "state": grant["state"] ?? "",
            "resolved": grant["url"] ?? "",
            "tokenClass": grant["tokenClass"] ?? "",
            "tokenBytes": grant["tokenBytes"] ?? 0,
            "afterOpenError": grant["afterOpenError"] ?? -1,
            "urlMatches": grant["urlMatches"] ?? false,
            "error": grant["error"] ?? "",
        ]
        report["containersGrant"] = grantSummary
        append("[grant] containers ok=\(ms(grantSummary["ok"])) state=\(ms(grantSummary["state"])) resolved=\(ms(grantSummary["resolved"])) token=\(ms(grantSummary["tokenClass"]))/\(ms(grantSummary["tokenBytes"]))B afterOpenErrno=\(ms(grantSummary["afterOpenError"]))")
        guard boolValue(grant["ok"]) else {
            append("[grant] FAILED: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }

        // Enumerate every Data container. Metadata is read without modifying anything.
        let rootList = asStringDict(hd_list(containersRoot))
        let entries = asEntries(rootList["entries"])
        append("[containers] list ok=\(boolValue(rootList["ok"])) entries=\(entries.count) errno=\(ms(rootList["errnoValue"]))")

        var containerTable = "uuid\tbundleID\tpath\n"
        var bd2Containers: [[String: Any]] = []
        var containerErrors = 0

        for e in entries {
            guard boolValue(e["isDir"]) else { continue }
            let path = ms(e["path"])
            let name = ms(e["name"])
            let mdPath = path + "/.com.apple.mobile_container_manager.metadata.plist"
            let mdRead = asStringDict(hd_read(mdPath, 0, 1 << 20))
            var bundleID = ""
            if boolValue(mdRead["ok"]), let data = mdRead["data"] as? Data {
                if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                   let d = plist as? [String: Any] {
                    bundleID = ms(d["MCMMetadataIdentifier"])
                }
            }
            if bundleID.isEmpty { containerErrors += 1 }
            containerTable += "\(name)\t\(bundleID)\t\(path)\n"
            if bundleID == "com.neowizgames.game.browndust2ios" {
                bd2Containers.append(["uuid": name, "path": path, "bundleID": bundleID])
            }
        }

        // iOS 27 denies reads of the container-manager metadata plist through
        // this token. Fall back to a direct fingerprint of the app's Data tree:
        // the BD2 preferences plist and/or its GameData file list.
        if bd2Containers.isEmpty {
            for e in entries where boolValue(e["isDir"]) {
                let path = ms(e["path"])
                let name = ms(e["name"])
                let prefStatus = asStringDict(hd_status(
                    path + "/Library/Preferences/com.neowizgames.game.browndust2ios.plist"))
                let listStatus = asStringDict(hd_status(
                    path + "/Documents/Data/t/.gamedata_filelist"))
                let hasPref = boolValue(prefStatus["exists"])
                let hasList = boolValue(listStatus["exists"])
                if hasPref || hasList {
                    bd2Containers.append([
                        "uuid": name, "path": path,
                        "bundleID": "com.neowizgames.game.browndust2ios",
                        "discovery": "preferences-or-gamedata-fingerprint",
                        "prefsExists": hasPref, "gameDataListExists": hasList,
                    ])
                    append("[containers] fingerprint match: \(name) prefs=\(hasPref) gamedata=\(hasList)")
                }
            }
        }

        report["containers"] = ["count": entries.count, "metadataMisses": containerErrors,
                                "bd2": bd2Containers]
        writeAppFile(outDir, "containers.tsv", containerTable)
        append("[containers] metadata misses=\(containerErrors); BD2 Data containers=\(bd2Containers.count)")
        for c in bd2Containers {
            append("[containers] BD2: \(ms(c["uuid"])) \(ms(c["path"]))")
        }

        // The Data containers on iOS 27 no longer expose MCMMetadataIdentifier
        // through this token (313/313 metadata reads failed in the first probe).
        // Allow an explicit container UUID from installation_proxy instead.
        let explicitPath: String? = preferredContainer.map {
            containersRoot + "/" + $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        var bd2Path = explicitPath

        if let p = bd2Path {
            let st = asStringDict(hd_status(p))
            append("[containers] explicit target \(p) exists=\(boolValue(st["exists"])) isDir=\(boolValue(st["isDir"])) readable=\(boolValue(st["readable"])) writable=\(boolValue(st["writable"]))")
            if boolValue(st["exists"]) {
                report["bd2ContainerPath"] = p
                report["bd2ContainerSource"] = explicitPath == p ? "explicit-uuid" : "metadata"
                let mdPath = p + "/.com.apple.mobile_container_manager.metadata.plist"
                let mdStatus = asStringDict(hd_status(mdPath))
                let mdRead = asStringDict(hd_read(mdPath, 0, 1 << 20))
                append("[metadata] target plist exists=\(boolValue(mdStatus["exists"])) size=\(ms(mdStatus["size"])) readOK=\(boolValue(mdRead["ok"])) errno=\(ms(mdRead["errnoValue"]))")
                probeBD2Container(at: p, report: &report, outDir: outDir)
                finish(report, outDir, extra: nil)
                return
            }
        }

        guard let target = bd2Containers.first,
              let scannedPath = target["path"] as? String else {
            append("[containers] no com.neowizgames.game.browndust2ios Data container found while listing \(containersRoot)")
            append("[containers] first rows:\n\(containerTable.prefix(6000))")
            append("[containers] hint: pass --container <UUID from installation_proxy>")
            finish(report, outDir, extra: nil)
            return
        }

        report["bd2ContainerPath"] = scannedPath
        report["bd2ContainerSource"] = "metadata"
        probeBD2Container(at: scannedPath, report: &report, outDir: outDir)
        finish(report, outDir, extra: nil)
    }

    // MARK: - Preference write

    private func cfPrefValue(_ key: String) -> String {
        let domain = "com.neowizgames.game.browndust2ios" as CFString
        guard let v = CFPreferencesCopyAppValue(key as CFString, domain) else { return "nil" }
        return "\(v) [\(type(of: v))]"
    }

    private func performPreferenceSet(preferredContainer: String, key: String, value: Int,
                                      killCfprefsd: Bool) {
        resetLog()
        append("[prefs-write] starting \(Date()) key=\(key) value=\(value)")
        guard let outDir = makeReportDir("write-prefs") else { return }
        append("[prefs-write] report dir: \(outDir.path)")
        var report: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "key": key, "value": value, "killCfprefsd": killCfprefsd,
        ]

        let conn = asStringDict(hd_connect())
        let okConn = boolValue(conn["ok"])
        report["connectOK"] = okConn
        append("[prefs-write] connect ok=\(okConn) \(ms(conn["error"]))")
        guard okConn else { finish(report, outDir, extra: nil); return }

        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        let grantOK = boolValue(grant["ok"])
        report["grantOK"] = grantOK
        append("[prefs-write] grant ok=\(grantOK) token=\(ms(grant["tokenClass"]))")
        guard grantOK else {
            append("[prefs-write] grant failed: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }

        let bd2Path = containersRoot + "/" +
            preferredContainer.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefPath = bd2Path + "/Library/Preferences/com.neowizgames.game.browndust2ios.plist"
        report["bd2ContainerPath"] = bd2Path
        report["preferencesPath"] = prefPath
        append("[prefs-write] target \(prefPath)")

        let st = asStringDict(hd_status(bd2Path))
        guard boolValue(st["exists"]) else {
            append("[prefs-write] target container not found")
            finish(report, outDir, extra: nil)
            return
        }

        let rr = asStringDict(hd_read(prefPath, 0, 16 << 20))
        guard boolValue(rr["ok"]), let original = rr["data"] as? Data else {
            append("[prefs-write] cannot read plist errno=\(ms(rr["errnoValue"]))")
            report["readErrno"] = rr["errnoValue"] ?? -1
            finish(report, outDir, extra: nil)
            return
        }
        report["originalBytes"] = original.count
        report["originalSHA256"] = sha256Hex(original)

        // App-owned backup copies for rollback.
        let backups = docs.appendingPathComponent("backups/prefix-patch-\(stamp())", isDirectory: true)
        try? fm.createDirectory(at: backups, withIntermediateDirectories: true)
        try? original.write(to: backups.appendingPathComponent("before.plist"), options: .atomic)
        report["backupDir"] = backups.path
        append("[prefs-write] backup: \(backups.path)")

        var fmt = PropertyListSerialization.PropertyListFormat.binary
        var parsed: Any
        do {
            parsed = try PropertyListSerialization.propertyList(from: original,
                                                                options: [], format: &fmt)
        } catch {
            append("[prefs-write] plist parse failed: \(error)")
            report["error"] = "plist parse failed"
            finish(report, outDir, extra: nil)
            return
        }
        guard var dict = parsed as? [String: Any] else {
            append("[prefs-write] plist root is not a dictionary")
            report["error"] = "not a dictionary"
            finish(report, outDir, extra: nil)
            return
        }
        report["oldValuePresent"] = dict[key] != nil
        if let old = dict[key] { report["oldValue"] = String(describing: old) }
        dict[key] = NSNumber(value: value)
        let newData: Data
        do {
            newData = try PropertyListSerialization.data(fromPropertyList: dict, format: fmt, options: 0)
        } catch {
            append("[prefs-write] plist serialize failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        try? newData.write(to: backups.appendingPathComponent("after.plist"), options: .atomic)

        let attrs = try? fm.attributesOfItem(atPath: prefPath)
        let oldMode = attrs?[.posixPermissions] as? NSNumber
        do {
            try newData.write(to: URL(fileURLWithPath: prefPath), options: .atomic)
            if let oldMode = oldMode {
                try? fm.setAttributes([.posixPermissions: oldMode], ofItemAtPath: prefPath)
            }
        } catch {
            append("[prefs-write] WRITE FAILED: \(error)")
            report["error"] = String(describing: error)
            finish(report, outDir, extra: nil)
            return
        }
        report["newSHA256"] = sha256Hex(newData)
        append("[prefs-write] wrote \(newData.count) bytes")

        let check = asStringDict(hd_read(prefPath, 0, 16 << 20))
        if boolValue(check["ok"]), let d = check["data"] as? Data {
            report["readbackSHA256"] = sha256Hex(d)
            if let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil),
               let pd = pl as? [String: Any] {
                report["readbackValue"] = String(describing: pd[key] ?? "MISSING")
                append("[prefs-write] readback \(key) = \(pd[key] ?? "MISSING")")
            }
        } else {
            append("[prefs-write] readback failed errno=\(ms(check["errnoValue"]))")
        }

        // Read through the preferences daemon before and after signaling it. This
        // tells us whether cfprefsd already noticed the on-disk change.
        append("[prefs-write] CFPreferences via cfprefsd before signal: \(cfPrefValue(key))")
        report["cfprefsdBeforeSignal"] = cfPrefValue(key)
        if killCfprefsd {
            let kr = asStringDict(hd_signal_process_named("cfprefsd", SIGTERM))
            append("[prefs-write] signal cfprefsd found=\(kr["found"] ?? "?") killed=\(kr["killed"] ?? "?") errors=\(kr["errors"] ?? "?")")
            report["cfprefsdSignal"] = ["found": kr["found"] ?? [], "killed": kr["killed"] ?? [],
                                         "errors": kr["errors"] ?? []]
            usleep(1_200_000)
            let after = cfPrefValue(key)
            append("[prefs-write] CFPreferences via cfprefsd after signal: \(after)")
            report["cfprefsdAfterSignal"] = after
        }
        finish(report, outDir, extra: nil)
    }

    // MARK: - DBFiles watch

    private func performDBFilesWatch(preferredContainer: String, duration: Double) {
        resetLog()
        append("[watch] starting DBFiles watch for \(duration)s")
        guard let outDir = makeReportDir("watch-dbfiles") else { return }
        var report: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "duration": duration,
        ]
        let conn = asStringDict(hd_connect())
        guard boolValue(conn["ok"]) else {
            append("[watch] connect failed")
            finish(report, outDir, extra: nil)
            return
        }
        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        guard boolValue(grant["ok"]) else {
            append("[watch] grant failed: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }
        let bd2Path = containersRoot + "/" +
            preferredContainer.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let dbDir = bd2Path + "/Documents/DBFiles"
        report["dbFilesPath"] = dbDir
        let deadline = Date().addingTimeInterval(duration)
        var pollCount = 0
        var captured: [[String: Any]] = []
        var alreadyPeeked = Set<String>()
        append("[watch] polling \(dbDir)")

        while Date() < deadline {
            pollCount += 1
            let listing = asStringDict(hd_list(dbDir))
            let entries = asEntries(listing["entries"])
            if !entries.isEmpty {
                append("[watch] poll \(pollCount): \(entries.count) entries")
                for e in entries where !boolValue(e["isDir"]) {
                    let name = ms(e["name"])
                    if alreadyPeeked.contains(name) { continue }
                    alreadyPeeked.insert(name)
                    let p = dbDir + "/" + name
                    let size = int64(e["size"])
                    let read = asStringDict(hd_read(p, 0, 65536))
                    var peek: [String: Any] = ["name": name, "size": size]
                    if boolValue(read["ok"]), let d = read["data"] as? Data {
                        peek["bytesRead"] = d.count
                        peek["headHex"] = d.prefix(32).map { String(format: "%02x", $0) }.joined()
                        peek["isSQLiteText"] = d.starts(with: Data("SQLite format 3\0".utf8))
                        try? d.write(to: outDir.appendingPathComponent("peek-\(name).bin"),
                                     options: .atomic)
                        append("[watch] file \(name) size=\(size) head=\(ms(peek["headHex"])) sqlite=\(ms(peek["isSQLiteText"]))")
                    } else {
                        peek["readErrno"] = read["errnoValue"] ?? -1
                    }
                    captured.append(peek)
                }
            }
            // Keep this loop tight: a decrypted SQLite temp file may be
            // unlinked almost immediately after SQLite opens it.
            usleep(1_000)
        }
        report["pollCount"] = pollCount
        report["captured"] = captured
        append("[watch] done polls=\(pollCount) files=\(captured.count)")
        finish(report, outDir, extra: nil)
    }

    // MARK: - ResourceVersionPolicyTable patch

    private func fileSHA256(_ path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var h = SHA256()
        do {
            while let chunk = try fh.read(upToCount: 4 << 20), !chunk.isEmpty {
                h.update(data: chunk)
            }
        } catch { return nil }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func performCommonPatch(preferredContainer: String, patchFile: String) {
        resetLog()
        append("[common-patch] starting")
        guard let outDir = makeReportDir("common-patch") else { return }
        var report: [String: Any] = ["timestamp": ISO8601DateFormatter().string(from: Date())]

        let conn = asStringDict(hd_connect())
        guard boolValue(conn["ok"]) else {
            append("[common-patch] connect failed")
            finish(report, outDir, extra: nil)
            return
        }
        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        guard boolValue(grant["ok"]) else {
            append("[common-patch] grant failed: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }
        let bd2Path = containersRoot + "/" +
            preferredContainer.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // SHA1("common_v1") — the main database containing ResourceVersionPolicyTable.
        let targetPath = bd2Path + "/Documents/Data/t/" +
            "9F251C63BC72551C681EE75D328FA090D56E444B"
        let patchPath = docs.appendingPathComponent(patchFile).path
        let expectedBefore = "123bd99a5cf214c87862fa063e823be860f88931f5902c0852f38fd1a236a83b"
        let expectedAfter = "243ee349ae6ce986bca31337d386e78d4eda21383205070861ab6f1c1f7cc944"
        let pageOffsets = [0, 401408] // page 1 (header) and page 99 (schema/data)

        let st = asStringDict(hd_status(targetPath))
        guard boolValue(st["exists"]) else {
            append("[common-patch] target missing: \(targetPath)")
            finish(report, outDir, extra: nil)
            return
        }
        guard let patch = try? Data(contentsOf: URL(fileURLWithPath: patchPath)),
              patch.count == 8192 else {
            append("[common-patch] patch payload missing or wrong size: \(patchPath)")
            finish(report, outDir, extra: nil)
            return
        }
        let before = fileSHA256(targetPath)
        report["beforeSHA256"] = before ?? ""
        report["expectedBeforeSHA256"] = expectedBefore
        append("[common-patch] target \(targetPath) beforeSHA=\(before ?? "nil")")
        guard before == expectedBefore else {
            append("[common-patch] ABORT: on-device common DB does not match current downloaded build")
            finish(report, outDir, extra: nil)
            return
        }

        let backupDir = docs.appendingPathComponent("backups/common-\(stamp())", isDirectory: true)
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let backupPath = backupDir.appendingPathComponent("common-original.enc").path
        do {
            try fm.copyItem(atPath: targetPath, toPath: backupPath)
        } catch {
            append("[common-patch] backup failed: \(error)")
            report["error"] = "backup failed"
            finish(report, outDir, extra: nil)
            return
        }
        report["backupPath"] = backupPath
        append("[common-patch] backup \(backupPath)")

        do {
            let fh = try FileHandle(forUpdating: URL(fileURLWithPath: targetPath))
            defer { try? fh.close() }
            for (i, off) in pageOffsets.enumerated() {
                let page = patch.subdata(in: (i * 4096)..<((i + 1) * 4096))
                try fh.seek(toOffset: UInt64(off))
                try fh.write(contentsOf: page)
            }
            try fh.synchronize()
        } catch {
            append("[common-patch] write failed: \(error); restoring backup")
            try? fm.removeItem(atPath: targetPath)
            try? fm.copyItem(atPath: backupPath, toPath: targetPath)
            report["error"] = String(describing: error)
            finish(report, outDir, extra: nil)
            return
        }

        let after = fileSHA256(targetPath)
        report["afterSHA256"] = after ?? ""
        report["expectedAfterSHA256"] = expectedAfter
        append("[common-patch] afterSHA=\(after ?? "nil")")
        if after != expectedAfter {
            append("[common-patch] SHA mismatch — restoring original from backup")
            try? fm.removeItem(atPath: targetPath)
            try? fm.copyItem(atPath: backupPath, toPath: targetPath)
            report["restored"] = true
        } else {
            append("[common-patch] SUCCESS: ResourceVersionPolicyTable.appstore patched to V3/R18")
            report["success"] = true
        }
        finish(report, outDir, extra: nil)
    }

    // MARK: - Fully on-device ResourceVersionPolicyTable patch

    private func performOnDeviceCommonPatch(preferredContainer: String) {
        resetLog()
        append("[ondevice] starting fully on-device common DB patch")
        guard let outDir = makeReportDir("ondevice-common") else { return }
        var report: [String: Any] = ["timestamp": ISO8601DateFormatter().string(from: Date())]

        let conn = asStringDict(hd_connect())
        guard boolValue(conn["ok"]) else { finish(report, outDir, extra: nil); return }
        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        guard boolValue(grant["ok"]) else {
            append("[ondevice] grant failed: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }
        let bd2Path = containersRoot + "/" +
            preferredContainer.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetPath = bd2Path + "/Documents/Data/t/" +
            "9F251C63BC72551C681EE75D328FA090D56E444B"
        report["targetPath"] = targetPath

        let beforeSHA = fileSHA256(targetPath)
        report["beforeSHA256"] = beforeSHA ?? ""
        append("[ondevice] beforeSHA=\(beforeSHA ?? "nil")")
        guard beforeSHA != nil else {
            append("[ondevice] target missing or unreadable")
            finish(report, outDir, extra: nil)
            return
        }

        // Back up the encrypted database to app-owned storage.
        let backupDir = docs.appendingPathComponent("backups/ondevice-common-\(stamp())",
                                                     isDirectory: true)
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let backupPath = backupDir.appendingPathComponent("common-original.enc").path
        do {
            try fm.copyItem(atPath: targetPath, toPath: backupPath)
        } catch {
            append("[ondevice] backup failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        report["backupPath"] = backupPath
        append("[ondevice] backup: \(backupPath)")

        guard let keyData = hd_bd2_derive_key() as Data? else {
            append("[ondevice] key derivation failed")
            finish(report, outDir, extra: nil)
            return
        }
        let decURL = docs.appendingPathComponent("ondevice-common-decrypted.sqlite")
        try? fm.removeItem(at: decURL)
        fm.createFile(atPath: decURL.path, contents: nil)
        do {
            let src = try FileHandle(forReadingFrom: URL(fileURLWithPath: targetPath))
            defer { try? src.close() }
            let dst = try FileHandle(forWritingTo: decURL)
            defer { try? dst.close() }
            var pageCount = 0
            while let chunk = try src.read(upToCount: 4096), !chunk.isEmpty {
                guard chunk.count == 4096,
                      let dec = hd_bd2_aes_page(chunk, keyData, false) as Data? else {
                    append("[ondevice] decrypt failed at page \(pageCount)")
                    finish(report, outDir, extra: nil)
                    return
                }
                try dst.write(contentsOf: dec)
                pageCount += 1
            }
            try dst.synchronize()
            report["pageCount"] = pageCount
            append("[ondevice] decrypted \(pageCount) pages")
        } catch {
            append("[ondevice] decrypt I/O failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }

        if let fh = try? FileHandle(forReadingFrom: decURL),
           let first = try? fh.read(upToCount: 16),
           first == Data("SQLite format 3\0".utf8) {
            append("[ondevice] decrypted SQLite header verified")
        } else {
            append("[ondevice] decrypted header is NOT SQLite — aborting")
            finish(report, outDir, extra: nil)
            return
        }

        // Modify the AppStore row through SQLite itself, then re-encrypt the DB.
        var db: OpaquePointer?
        guard sqlite3_open_v2(decURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db = db else {
            append("[ondevice] sqlite3 open failed")
            finish(report, outDir, extra: nil)
            return
        }
        defer { sqlite3_close(db) }
        var errmsg: UnsafeMutablePointer<CChar>?
        let update = "UPDATE ResourceVersionPolicyTable SET ProtoBuf = x'0801180120022801' WHERE id = 1;"
        if sqlite3_exec(db, update, nil, nil, &errmsg) != SQLITE_OK {
            append("[ondevice] SQLite UPDATE failed: \(errmsg.map { String(cString: $0) } ?? "unknown")")
            sqlite3_free(errmsg)
            finish(report, outDir, extra: nil)
            return
        }
        report["sqliteChanges"] = Int(sqlite3_changes(db))
        append("[ondevice] sqlite changes=\(sqlite3_changes(db))")
        var check: OpaquePointer?
        var integrity = ""
        if sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &check, nil) == SQLITE_OK {
            if sqlite3_step(check) == SQLITE_ROW, let c = sqlite3_column_text(check, 0) {
                integrity = String(cString: c)
            }
            sqlite3_finalize(check)
        }
        report["integrity"] = integrity
        append("[ondevice] integrity_check=\(integrity)")

        // Re-encrypt every 4 KiB page and swap the file atomically.
        let newURL = URL(fileURLWithPath: targetPath + ".new")
        try? fm.removeItem(at: newURL)
        fm.createFile(atPath: newURL.path, contents: nil)
        var newSHA = ""
        do {
            let src = try FileHandle(forReadingFrom: decURL)
            defer { try? src.close() }
            let dst = try FileHandle(forWritingTo: newURL)
            defer { try? dst.close() }
            while let chunk = try src.read(upToCount: 4096), !chunk.isEmpty {
                guard chunk.count == 4096,
                      let enc = hd_bd2_aes_page(chunk, keyData, true) as Data? else {
                    append("[ondevice] encrypt failed")
                    finish(report, outDir, extra: nil)
                    return
                }
                try dst.write(contentsOf: enc)
            }
            try dst.synchronize()
            newSHA = fileSHA256(newURL.path) ?? ""
        } catch {
            append("[ondevice] re-encrypt I/O failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        report["afterSHA256"] = newSHA
        report["knownExpectedAfterSHA256"] = "243ee349ae6ce986bca31337d386e78d4eda21383205070861ab6f1c1f7cc944"
        report["matchesKnownV3Hash"] = (newSHA == "243ee349ae6ce986bca31337d386e78d4eda21383205070861ab6f1c1f7cc944")
        append("[ondevice] new encrypted SHA=\(newSHA) matchesKnown=\(newSHA == "243ee349ae6ce986bca31337d386e78d4eda21383205070861ab6f1c1f7cc944")")

        do {
            try fm.removeItem(atPath: targetPath)
            try fm.moveItem(atPath: newURL.path, toPath: targetPath)
        } catch {
            append("[ondevice] swap failed: \(error); restoring backup")
            try? fm.removeItem(atPath: targetPath)
            try? fm.copyItem(atPath: backupPath, toPath: targetPath)
            finish(report, outDir, extra: nil)
            return
        }
        let after = fileSHA256(targetPath)
        report["afterInstalledSHA256"] = after ?? ""
        if after == newSHA, !newSHA.isEmpty {
            report["success"] = true
            append("[ondevice] SUCCESS — patched DB installed")
        } else {
            append("[ondevice] installed hash mismatch; restoring backup")
            try? fm.removeItem(atPath: targetPath)
            try? fm.copyItem(atPath: backupPath, toPath: targetPath)
        }
        try? fm.removeItem(at: decURL)
        finish(report, outDir, extra: nil)
    }

    // MARK: - Version-independent on-device patcher

    private func sha1UpperHex(_ text: String) -> String {
        return Insecure.SHA1.hash(data: Data(text.utf8))
            .map { String(format: "%02X", $0) }.joined()
    }

    private func protobufVarint(_ bytes: [UInt8], _ index: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count && shift < 64 {
            let byte = UInt64(bytes[index])
            index += 1
            result |= (byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return result }
            shift += 7
        }
        return nil
    }

    // Parse a ResourceVersionPolicyTable protobuf just enough to find
    // marketType and replace resourceVersion/voiceVersion. Unknown fields
    // are copied byte-for-byte so a later game update can add fields safely.
    private func parsePolicyBlob(_ blob: Data, fallbackMarket: Int = 1) -> (
        marketType: Int, resourceVersion: Int, voiceVersion: Int, patched: Data
    )? {
        let b = [UInt8](blob)
        var index = 0
        var out = Data()
        var marketType = 0
        var resourceVersion = 0
        var voiceVersion = 0
        while index < b.count {
            let start = index
            guard let tag = protobufVarint(b, &index), tag != 0 else { return nil }
            let field = Int(tag >> 3)
            let wire = Int(tag & 7)
            switch wire {
            case 0:
                guard let value = protobufVarint(b, &index) else { return nil }
                if field == 3 { marketType = Int(value) }
                if field == 4 { resourceVersion = Int(value) }
                if field == 5 { voiceVersion = Int(value) }
                if field != 4 && field != 5 {
                    out.append(contentsOf: b[start..<index])
                }
            case 1:
                guard index + 8 <= b.count else { return nil }
                index += 8
                out.append(contentsOf: b[start..<index])
            case 2:
                guard let n = protobufVarint(b, &index), let len = Int(exactly: n),
                      index + len <= b.count else { return nil }
                index += len
                out.append(contentsOf: b[start..<index])
            case 5:
                guard index + 4 <= b.count else { return nil }
                index += 4
                out.append(contentsOf: b[start..<index])
            default:
                return nil
            }
        }
        if marketType == 0 && fallbackMarket > 0 && fallbackMarket < 128 {
            out.append(contentsOf: [0x18, UInt8(fallbackMarket)])
        }
        out.append(contentsOf: [0x20, 0x02, 0x28, 0x01]) // field 4 = 2 (V3), field 5 = 1 (R18)
        return (marketType, resourceVersion, voiceVersion, out)
    }

    // The encryption is per SQLite page. Detect its size from the first
    // decrypted page rather than assuming a fixed 4096 bytes forever.
    private func detectBD2PageSize(path: String, key: Data) -> Int? {
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? fh.close() }
        guard let sample = try? fh.read(upToCount: 65536) else { return nil }
        for size in [4096, 8192, 16384, 32768, 65536, 2048, 1024] {
            if sample.count < size { continue }
            let candidate = sample.subdata(in: 0..<size)
            guard let dec = hd_bd2_aes_page(candidate, key, false) as Data? else { continue }
            if dec.starts(with: Data("SQLite format 3\0".utf8)) { return size }
        }
        return nil
    }

    private func discoverBD2Container(preferredContainer: String?, containersRoot: String) -> (uuid: String, path: String)? {
        func hasBD2Markers(_ path: String) -> Bool {
            return fm.fileExists(atPath: path + "/Documents/Data/t/.gamedata_filelist") ||
                fm.fileExists(atPath: path + "/Library/Preferences/com.neowizgames.game.browndust2ios.plist")
        }
        if let raw = preferredContainer {
            let uuid = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let p = containersRoot + "/" + uuid
            if hasBD2Markers(p) {
                append("[discover] explicit container OK: \(uuid)")
                return (uuid, p)
            }
            append("[discover] explicit container is not a BD2 Data container: \(uuid)")
        }
        let entries = asEntries(asStringDict(hd_list(containersRoot))["entries"])
        append("[discover] scanning \(entries.count) Data containers for BD2 markers")
        for e in entries where boolValue(e["isDir"]) {
            let p = ms(e["path"])
            if hasBD2Markers(p) {
                append("[discover] found BD2 container \(ms(e["name"]))")
                return (ms(e["name"]), p)
            }
        }
        return nil
    }

    private func findCommonDatabasePath(bd2Path: String) -> (path: String, suffix: Int)? {
        let dir = bd2Path + "/Documents/Data/t"
        let listing = asEntries(asStringDict(hd_list(dir))["entries"])
        var names = Set(listing.filter { !boolValue($0["isDir"]) }.map { ms($0["name"]) })
        if names.isEmpty,
           let text = try? String(contentsOfFile: dir + "/.gamedata_filelist", encoding: .utf8) {
            names = Set(text.split(whereSeparator: \.isNewline).map(String.init))
        }
        // The current code name is "common_v1"; look for common_v0…common_v999
        // by the same SHA1 filename derivation in case the DB suffix changes.
        for n in 0...999 {
            let name = sha1UpperHex("common_v\(n)")
            if names.contains(name) {
                append("[discover] common DB candidate: common_v\(n) → \(name)")
                return (dir + "/" + name, n)
            }
        }
        return nil
    }

    private func performOnDeviceCommonPatchV2(preferredContainer: String?) {
        resetLog()
        append("[BD2 Patcher] starting")
        guard let outDir = makeReportDir("bd2patcher") else { return }
        var report: [String: Any] = ["timestamp": ISO8601DateFormatter().string(from: Date())]

        let conn = asStringDict(hd_connect())
        guard boolValue(conn["ok"]) else {
            append("[BD2 Patcher] hotd0g connect failed")
            finish(report, outDir, extra: nil)
            return
        }
        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        guard boolValue(grant["ok"]) else {
            append("[BD2 Patcher] grant failed: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }
        guard let found = discoverBD2Container(preferredContainer: preferredContainer,
                                               containersRoot: containersRoot) else {
            append("[BD2 Patcher] could not find BD2's Data container")
            report["error"] = "BD2 Data container not found"
            finish(report, outDir, extra: nil)
            return
        }
        UserDefaults.standard.set(found.uuid, forKey: "bd2ContainerUUID")
        report["bd2ContainerUUID"] = found.uuid
        append("[BD2 Patcher] BD2 container: \(found.uuid)")
        guard let common = findCommonDatabasePath(bd2Path: found.path) else {
            append("[BD2 Patcher] common Database not found after update?")
            report["error"] = "common_v* database not found"
            finish(report, outDir, extra: nil)
            return
        }
        let targetPath = common.path
        report["targetPath"] = targetPath
        report["dbSuffixVersion"] = common.suffix
        append("[BD2 Patcher] target: \(targetPath)")

        let beforeSHA = fileSHA256(targetPath)
        report["beforeSHA256"] = beforeSHA ?? ""
        guard beforeSHA != nil else {
            append("[BD2 Patcher] target missing or unreadable")
            finish(report, outDir, extra: nil)
            return
        }
        guard let keyData = hd_bd2_derive_key() as Data? else {
            append("[BD2 Patcher] key derivation failed")
            finish(report, outDir, extra: nil)
            return
        }
        guard let pageSize = detectBD2PageSize(path: targetPath, key: keyData) else {
            append("[BD2 Patcher] could not detect SQLite page size")
            finish(report, outDir, extra: nil)
            return
        }
        report["pageSize"] = pageSize
        append("[BD2 Patcher] page size \(pageSize)")

        let decURL = docs.appendingPathComponent("bd2patcher-decrypted.sqlite")
        try? fm.removeItem(at: decURL)
        guard fm.createFile(atPath: decURL.path, contents: nil) else {
            append("[BD2 Patcher] could not create temp SQLite file")
            finish(report, outDir, extra: nil)
            return
        }
        do {
            let src = try FileHandle(forReadingFrom: URL(fileURLWithPath: targetPath))
            defer { try? src.close() }
            let dst = try FileHandle(forWritingTo: decURL)
            defer { try? dst.close() }
            var pageCount = 0
            while let chunk = try src.read(upToCount: pageSize), !chunk.isEmpty {
                guard chunk.count == pageSize,
                      let dec = hd_bd2_aes_page(chunk, keyData, false) as Data? else {
                    append("[BD2 Patcher] decrypt failed at page \(pageCount)")
                    finish(report, outDir, extra: nil)
                    return
                }
                try dst.write(contentsOf: dec)
                pageCount += 1
            }
            try dst.synchronize()
            report["pageCount"] = pageCount
            append("[BD2 Patcher] decrypted \(pageCount) pages")
        } catch {
            append("[BD2 Patcher] decrypt I/O failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        if let fh = try? FileHandle(forReadingFrom: decURL),
           let first = try? fh.read(upToCount: 16),
           first == Data("SQLite format 3\0".utf8) {
            append("[BD2 Patcher] SQLite header verified")
        } else {
            append("[BD2 Patcher] decrypted data is not SQLite")
            finish(report, outDir, extra: nil)
            return
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(decURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db = db else {
            append("[BD2 Patcher] sqlite3 open failed")
            finish(report, outDir, extra: nil)
            return
        }
        defer { sqlite3_close(db) }

        var selectStmt: OpaquePointer?
        let selectSQL = "SELECT id, ProtoBuf FROM ResourceVersionPolicyTable ORDER BY id;"
        guard sqlite3_prepare_v2(db, selectSQL, -1, &selectStmt, nil) == SQLITE_OK,
              let selectStmt = selectStmt else {
            append("[BD2 Patcher] SELECT failed: \(String(cString: sqlite3_errmsg(db)))")
            finish(report, outDir, extra: nil)
            return
        }
        var rowsToPatch: [(id: Int64, oldMarket: Int, oldResource: Int, oldVoice: Int, patched: Data)] = []
        while sqlite3_step(selectStmt) == SQLITE_ROW {
            let rowID = sqlite3_column_int64(selectStmt, 0)
            let n = Int(sqlite3_column_bytes(selectStmt, 1))
            guard n > 0, let ptr = sqlite3_column_blob(selectStmt, 1) else { continue }
            let blob = Data(bytes: ptr, count: n)
            guard let parsed = parsePolicyBlob(blob, fallbackMarket: Int(rowID)) else { continue }
            rowsToPatch.append(
                (
                    id: rowID, oldMarket: parsed.marketType,
                    oldResource: parsed.resourceVersion,
                    oldVoice: parsed.voiceVersion, patched: parsed.patched
                ))
        }
        sqlite3_finalize(selectStmt)

        guard !rowsToPatch.isEmpty else {
            append("[BD2 Patcher] ResourceVersionPolicyTable is empty")
            report["error"] = "Policy table is empty"
            finish(report, outDir, extra: nil)
            return
        }

        let needPatch = rowsToPatch.filter { !($0.oldResource == 2 && $0.oldVoice == 1 && $0.oldMarket > 0) }
        if needPatch.isEmpty {
            report["alreadyPatched"] = true
            report["success"] = true
            append("[BD2 Patcher] already V3/R18 — nothing to write")
            try? fm.removeItem(at: decURL)
            finish(report, outDir, extra: nil)
            return
        }

        // Back up the original encrypted database before changing it.
        let backupDir = docs.appendingPathComponent("backups/bd2patcher-\(stamp())",
                                                     isDirectory: true)
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let backupPath = backupDir.appendingPathComponent("common-original.enc").path
        do {
            try fm.copyItem(atPath: targetPath, toPath: backupPath)
        } catch {
            append("[BD2 Patcher] backup failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        report["backupPath"] = backupPath
        append("[BD2 Patcher] backup: \(backupPath)")

        var changes = 0
        for item in needPatch {
            var updateStmt: OpaquePointer?
            guard
                sqlite3_prepare_v2(
                    db,
                    "UPDATE ResourceVersionPolicyTable SET ProtoBuf=? WHERE id=?;", -1, &updateStmt, nil) == SQLITE_OK,
                let updateStmt = updateStmt
            else {
                append("[BD2 Patcher] UPDATE prepare failed")
                finish(report, outDir, extra: nil)
                return
            }
            let newBlob = item.patched
            newBlob.withUnsafeBytes { buf in
                sqlite3_bind_blob(updateStmt, 1, buf.baseAddress, Int32(newBlob.count), sqliteTransient)
            }
            sqlite3_bind_int64(updateStmt, 2, item.id)
            let stepResult = sqlite3_step(updateStmt)
            changes += Int(sqlite3_changes(db))
            sqlite3_finalize(updateStmt)
            guard stepResult == SQLITE_DONE else {
                append("[BD2 Patcher] UPDATE failed on id=\(item.id): \(String(cString: sqlite3_errmsg(db)))")
                finish(report, outDir, extra: nil)
                return
            }
        }
        report["sqliteChanges"] = changes
        append("[BD2 Patcher] SQLite update changes=\(changes)")

        // Read all rows back and verify every row has V3/R18 and valid marketType.
        var verifyStmt: OpaquePointer?
        var verified = false
        if sqlite3_prepare_v2(
            db, "SELECT id, ProtoBuf FROM ResourceVersionPolicyTable;",
            -1, &verifyStmt, nil) == SQLITE_OK, let verifyStmt = verifyStmt
        {
            var allValid = true
            var checkedCount = 0
            while sqlite3_step(verifyStmt) == SQLITE_ROW {
                let rID = sqlite3_column_int64(verifyStmt, 0)
                let n = Int(sqlite3_column_bytes(verifyStmt, 1))
                if n > 0, let p = sqlite3_column_blob(verifyStmt, 1),
                    let parsed = parsePolicyBlob(Data(bytes: p, count: n), fallbackMarket: Int(rID))
                {
                    checkedCount += 1
                    if !(parsed.resourceVersion == 2 && parsed.voiceVersion == 1 && parsed.marketType > 0) {
                        allValid = false
                    }
                }
            }
            verified = checkedCount > 0 && allValid
            sqlite3_finalize(verifyStmt)
        }
        report["verifiedV3R18"] = verified
        append("[BD2 Patcher] readback verified=\(verified)")
        guard verified else {
            append("[BD2 Patcher] readback did not verify — aborting before encryption")
            finish(report, outDir, extra: nil)
            return
        }

        var check: OpaquePointer?
        var integrity = ""
        if sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &check, nil) == SQLITE_OK {
            if sqlite3_step(check) == SQLITE_ROW, let c = sqlite3_column_text(check, 0) {
                integrity = String(cString: c)
            }
            sqlite3_finalize(check)
        }
        report["integrity"] = integrity
        append("[BD2 Patcher] integrity_check=\(integrity)")
        guard integrity == "ok" else {
            append("[BD2 Patcher] integrity check failed — aborting")
            finish(report, outDir, extra: nil)
            return
        }

        // Re-encrypt every page and install with a same-volume rename.
        let newURL = URL(fileURLWithPath: targetPath + ".new")
        try? fm.removeItem(at: newURL)
        guard fm.createFile(atPath: newURL.path, contents: nil) else {
            append("[BD2 Patcher] could not create replacement DB")
            finish(report, outDir, extra: nil)
            return
        }
        var newSHA = ""
        do {
            let src = try FileHandle(forReadingFrom: decURL)
            defer { try? src.close() }
            let dst = try FileHandle(forWritingTo: newURL)
            defer { try? dst.close() }
            while let chunk = try src.read(upToCount: pageSize), !chunk.isEmpty {
                guard chunk.count == pageSize,
                      let enc = hd_bd2_aes_page(chunk, keyData, true) as Data? else {
                    append("[BD2 Patcher] encrypt failed")
                    finish(report, outDir, extra: nil)
                    return
                }
                try dst.write(contentsOf: enc)
            }
            try dst.synchronize()
            newSHA = fileSHA256(newURL.path) ?? ""
        } catch {
            append("[BD2 Patcher] re-encrypt I/O failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        report["afterSHA256"] = newSHA
        append("[BD2 Patcher] new encrypted SHA=\(newSHA)")
        do {
            try fm.removeItem(atPath: targetPath)
            try fm.moveItem(atPath: newURL.path, toPath: targetPath)
        } catch {
            append("[BD2 Patcher] swap failed: \(error); restoring backup")
            try? fm.removeItem(atPath: targetPath)
            try? fm.copyItem(atPath: backupPath, toPath: targetPath)
            finish(report, outDir, extra: nil)
            return
        }
        let after = fileSHA256(targetPath)
        report["afterInstalledSHA256"] = after ?? ""
        if after == newSHA, !newSHA.isEmpty {
            report["success"] = true
            append("[BD2 Patcher] SUCCESS — V3/R18 policy installed")
        } else {
            append("[BD2 Patcher] installed hash mismatch; restoring backup")
            try? fm.removeItem(atPath: targetPath)
            try? fm.copyItem(atPath: backupPath, toPath: targetPath)
        }
        try? fm.removeItem(at: decURL)
        finish(report, outDir, extra: nil)
    }

    private func performRestoreCommon(preferredContainer: String, backupFile: String) {
        resetLog()
        guard let outDir = makeReportDir("restore-common") else { return }
        var report: [String: Any] = ["timestamp": ISO8601DateFormatter().string(from: Date())]
        let conn = asStringDict(hd_connect())
        guard boolValue(conn["ok"]) else { finish(report, outDir, extra: nil); return }
        let containersRoot = "/private/var/mobile/Containers/Data/Application"
        let grant = asStringDict(hd_photos_grant(containersRoot))
        guard boolValue(grant["ok"]) else {
            append("[restore-common] grant failed: \(ms(grant["error"]))")
            finish(report, outDir, extra: nil)
            return
        }
        let bd2Path = containersRoot + "/" +
            preferredContainer.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetPath = bd2Path + "/Documents/Data/t/" +
            "9F251C63BC72551C681EE75D328FA090D56E444B"
        let srcPath = docs.appendingPathComponent(backupFile).path
        guard let srcSHA = fileSHA256(srcPath) else {
            append("[restore-common] backup missing: \(srcPath)")
            finish(report, outDir, extra: nil)
            return
        }
        report["backupFile"] = srcPath
        report["backupSHA256"] = srcSHA
        append("[restore-common] backup \(srcPath) SHA=\(srcSHA)")
        do {
            try fm.removeItem(atPath: targetPath)
            try fm.copyItem(atPath: srcPath, toPath: targetPath)
        } catch {
            append("[restore-common] restore failed: \(error)")
            finish(report, outDir, extra: nil)
            return
        }
        report["restoredSHA256"] = fileSHA256(targetPath) ?? ""
        report["success"] = (report["restoredSHA256"] as? String) == srcSHA
        append("[restore-common] restored SHA=\(report["restoredSHA256"] ?? "nil")")
        finish(report, outDir, extra: nil)
    }

    // MARK: - BD2 container inspection

    private func probeBD2Container(at bd2Path: String, report: inout [String: Any], outDir: URL) {
        append("[bd2] inspecting \(bd2Path)")

        // Show the immediate shape of the container to make path discovery obvious.
        for rel in ["", "/Documents", "/Library", "/Library/Application Support",
                    "/Library/Preferences", "/Documents/com.unity.addressables"] {
            let p = bd2Path + rel
            let r = asStringDict(hd_list(p))
            let es = asEntries(r["entries"])
            append("[list] \(rel.isEmpty ? "/" : rel): ok=\(boolValue(r["ok"])) entries=\(es.count)")
            for e in es.prefix(40) {
                append("    \(boolValue(e["isDir"]) ? "d" : (boolValue(e["isLink"]) ? "l" : "-")) \(ms(e["name"])) \(ms(e["size"]))")
            }
            if es.count > 40 { append("    ... \(es.count - 40) more") }
        }

        // Bounded breadth-first scan. We skip descending into the huge Addressables
        // UnityCache (11k+ bundle dirs) but still record the directory itself.
        var tree = [String]()
        var queue: [(String, Int)] = [(bd2Path, 0)]
        var visited = 0, dirs = 0, files = 0
        var skippedUnityCache = 0, errors = 0, truncated = false
        var interesting: [String] = []
        var gamedataDirs: [String] = []
        let maxDepth = 6
        let maxEntries = 120_000
        let keywords = ["resourceversion", "gamedata", "censorcloud", "preferences"]
        var fileCandidates: [String] = []

        while !queue.isEmpty {
            let (path, depth) = queue.removeFirst()
            let r = asStringDict(hd_list(path))
            if !boolValue(r["ok"]) {
                errors += 1
                if errors <= 20 { append("[scan] list failed \(path) errno=\(ms(r["errnoValue"]))") }
                continue
            }
            for e in asEntries(r["entries"]) {
                visited += 1
                if visited > maxEntries { truncated = true; break }
                let name = ms(e["name"])
                let isDir = boolValue(e["isDir"])
                let isLink = boolValue(e["isLink"])
                let epath = ms(e["path"])
                let rel: String = epath.hasPrefix(bd2Path)
                    ? String(epath.dropFirst(bd2Path.count).drop(while: { $0 == "/" }))
                    : epath
                let size = int64(e["size"])

                if isDir { dirs += 1 } else { files += 1 }
                tree.append("\(isDir ? "D" : (isLink ? "L" : "F"))\t\(size)\t\(rel)")

                let lower = rel.lowercased()
                if keywords.contains(where: { lower.contains($0) }) {
                    interesting.append("\(isDir ? "D" : "F") \(size) \(rel)")
                }
                if isDir && (lower.contains("gamedata") || lower.contains("resourceversion")) {
                    gamedataDirs.append(epath)
                }
                if !isDir && size <= 8 * 1024 * 1024 {
                    let lowerName = name.lowercased()
                    if lowerName.hasSuffix(".json") || lowerName.hasSuffix(".bytes") ||
                        lowerName.hasSuffix(".asset") || lowerName.hasSuffix(".dat") ||
                        lowerName.hasSuffix(".bin") || lowerName.hasSuffix(".gz") ||
                        lowerName.hasSuffix(".zip") {
                        fileCandidates.append(epath)
                    }
                }

                if isDir && !isLink && depth < maxDepth {
                    if name == "UnityCache" {
                        skippedUnityCache += 1
                    } else {
                        queue.append((epath, depth + 1))
                    }
                }
            }
            if truncated { break }
        }

        append("[scan] visited=\(visited) dirs=\(dirs) files=\(files) skippedUnityCache=\(skippedUnityCache) errors=\(errors) truncated=\(truncated)")
        append("[scan] interesting paths (\(interesting.count)):")
        for l in interesting.prefix(200) { append("   \(l)") }
        if interesting.count > 200 { append("   ... \(interesting.count - 200) more in tree.txt") }

        let treeText = tree.sorted().joined(separator: "\n") + "\n"
        writeAppFile(outDir, "tree.tsv", treeText)
        let candidatesText = fileCandidates.sorted().joined(separator: "\n") + "\n"
        writeAppFile(outDir, "content-candidates.txt", candidatesText)

        var scanSummary: [String: Any] = [
            "visited": visited, "dirs": dirs, "files": files,
            "skippedUnityCache": skippedUnityCache, "errors": errors,
            "truncated": truncated, "interestingCount": interesting.count,
            "candidateFileCount": fileCandidates.count,
        ]
        scanSummary["interesting"] = interesting
        report["scan"] = scanSummary

        var prefSummary: [String: Any] = [:]

        let prefsDir = bd2Path + "/Library/Preferences"
        let prefsList = asEntries(asStringDict(hd_list(prefsDir))["entries"])
        append("[prefs] files in Library/Preferences: \(prefsList.count)")
        for e in prefsList {
            append("    \(ms(e["name"])) size=\(ms(e["size"]))")
        }

        let prefPath = prefsDir + "/com.neowizgames.game.browndust2ios.plist"
        append("[prefs] checking \(prefPath)")
        let ps = asStringDict(hd_status(prefPath))
        prefSummary["path"] = prefPath
        prefSummary["exists"] = ps["exists"] ?? false
        prefSummary["size"] = ps["size"] ?? 0
        if boolValue(ps["exists"]) {
            let rr = asStringDict(hd_read(prefPath, 0, 16 << 20))
            if boolValue(rr["ok"]), let data = rr["data"] as? Data {
                try? data.write(to: outDir.appendingPathComponent("preferences-original.plist"))
                prefSummary["sha256"] = sha256Hex(data)
                append("[prefs] read \(data.count) bytes sha256=\(sha256Hex(data))")
                if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                   let d = plist as? [String: Any] {
                    prefSummary["keyCount"] = d.count
                    prefSummary["keys"] = d.keys.sorted()
                    append("[prefs] keys (\(d.count)): \(d.keys.sorted().joined(separator: ", "))")
                    if let v = d["censorship_skip_flag_key"] {
                        prefSummary["censorship_skip_flag_key_present"] = true
                        prefSummary["censorship_skip_flag_key_type"] = String(describing: type(of: v))
                        prefSummary["censorship_skip_flag_key_value"] = v
                        append("[prefs] censorship_skip_flag_key = \(v) type=\(type(of: v))")
                    } else {
                        prefSummary["censorship_skip_flag_key_present"] = false
                        append("[prefs] censorship_skip_flag_key is ABSENT")
                    }
                } else {
                    append("[prefs] plist parse failed (not a property list?)")
                    prefSummary["parseOK"] = false
                }
            } else {
                append("[prefs] read failed errno=\(ms(rr["errnoValue"]))")
            }
        } else {
            append("[prefs] preferences plist does not exist at expected path (errno=\(ms(ps["errnoValue"])))")
        }
        report["preferences"] = prefSummary

        // Export selected files into this app's Documents for offline inspection.
        // Nothing is written to the BD2 container.
        var exportPaths = [".gamedata_filelist", "Documents/Data/t/.gamedata_filelist",
                           "Documents/Data/8ED5EF57D728FF5049FF5C80FE27F46AB3C16DE7"]
        if let extra = argumentValue("--export") {
            exportPaths.append(contentsOf: extra.split(separator: ",").map { String($0) })
        }
        var exported: [[String: Any]] = []
        for rel in exportPaths where !rel.isEmpty {
            if let row = exportOne(relativePath: rel, bd2Path: bd2Path, outDir: outDir) {
                exported.append(row)
                if rel.hasSuffix(".gamedata_filelist") {
                    let p = bd2Path + "/" + rel
                    let rr = asStringDict(hd_read(p, 0, 1 << 20))
                    if boolValue(rr["ok"]), let d = rr["data"] as? Data,
                       let s = String(data: d, encoding: .utf8) {
                        append("[filelist] \(rel) content:\n\(s)")
                    }
                }
            }
        }
        report["exports"] = exported

        // Summarize the Unity/Addressables cache shape without enumerating its
        // thousands of hash-named bundle directories.
        let uc = bd2Path + "/Library/UnityCache"
        let ucl = asStringDict(hd_list(uc))
        let uce = asEntries(ucl["entries"])
        append("[unitycache] top entries=\(uce.count) ok=\(boolValue(ucl["ok"]))")
        for e in uce.prefix(20) { append("   \(boolValue(e["isDir"]) ? "d" : "f") \(ms(e["name"]))") }
        var unitySummary: [String: Any] = ["topLevel": uce.map { ms($0["name"]) }]
        let ucs = uc + "/Shared"
        let ucsl = asStringDict(hd_list(ucs))
        if boolValue(ucsl["ok"]) {
            let ucse = asEntries(ucsl["entries"])
            append("[unitycache] Shared entries=\(ucse.count)")
            report["unityCache"] = ["topLevel": unitySummary["topLevel"] ?? [],
                                     "sharedCount": ucse.count]
        } else {
            report["unityCache"] = unitySummary
        }

        // Check for the group container too. It is a sibling of Data/Application;
        // grant it via the same PhotosFileProvider traversal before listing.
        let groupRoot = "/private/var/mobile/Containers/Shared/AppGroup"
        let gGrant = asStringDict(hd_photos_grant(groupRoot))
        append("[groups] grant ok=\(ms(gGrant["ok"])) state=\(ms(gGrant["state"]))")
        if boolValue(gGrant["ok"]) {
            let ge = asEntries(asStringDict(hd_list(groupRoot))["entries"])
            var rows: [[String: Any]] = []
            for e in ge where boolValue(e["isDir"]) {
                let p = ms(e["path"])
                let md = asStringDict(hd_read(p + "/.com.apple.mobile_container_manager.metadata.plist", 0, 1 << 20))
                var id = ""
                if boolValue(md["ok"]), let data = md["data"] as? Data,
                   let pl = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                   let d = pl as? [String: Any] { id = ms(d["MCMMetadataIdentifier"]) }
                rows.append(["uuid": ms(e["name"]), "bundleID": id, "path": p])
            }
            report["groups"] = rows.filter { ms($0["bundleID"]).contains("neowiz") || ms($0["bundleID"]).contains("browndust") }
            append("[groups] all groups=\(rows.count); matching=\(asEntries(report["groups"]).count)")
            for r in asEntries(report["groups"]) { append("   \(ms(r["bundleID"])) \(ms(r["path"]))") }
        }
    }

    private func argumentValue(_ flag: String) -> String? {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: flag), i + 1 < args.count {
            return args[i + 1]
        }
        return nil
    }

    private func exportOne(relativePath: String, bd2Path: String, outDir: URL) -> [String: Any]? {
        let rel = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let p = bd2Path + "/" + rel
        let st = asStringDict(hd_status(p))
        guard boolValue(st["exists"]), !boolValue(st["isDir"]) else { return nil }
        let size = int64(st["size"])
        let limit: Int64 = 64 << 20
        var row: [String: Any] = ["path": rel, "size": size]
        guard size <= limit else {
            append("[export] skip \(rel): \(size) bytes exceeds \(limit) limit")
            row["skipped"] = "too-large"
            return row
        }
        var data = Data()
        var off: UInt64 = 0
        let chunkSize: UInt64 = 4 << 20
        while off < UInt64(size) {
            let r = asStringDict(hd_read(p, off, chunkSize))
            guard boolValue(r["ok"]), let chunk = r["data"] as? Data, !chunk.isEmpty else {
                append("[export] read failed \(rel) at \(off) errno=\(ms(r["errnoValue"]))")
                row["readError"] = true
                return row
            }
            data.append(chunk)
            off += UInt64(chunk.count)
        }
        let dest = docs.appendingPathComponent("exports").appendingPathComponent(rel)
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
            row["bytesWritten"] = data.count
            row["sha256"] = sha256Hex(data)
            row["exportPath"] = dest.path
            append("[export] \(rel) bytes=\(data.count) sha256=\(sha256Hex(data))")
        } catch {
            append("[export] write failed \(rel): \(error)")
            row["writeError"] = String(describing: error)
        }
        return row
    }

    private func sha256Hex(_ data: Data) -> String {
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func finish(_ report: [String: Any], _ outDir: URL, extra: String?) {
        // Writing app-owned files only. The BD2 Data container was never written.
        if JSONSerialization.isValidJSONObject(report),
           let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            do { try data.write(to: outDir.appendingPathComponent("report.json"), options: .atomic) }
            catch { append("[harness] report.json write failed: \(error)") }
        } else {
            append("[harness] report is not JSON-serializable; writing description")
            writeAppFile(outDir, "report.txt", String(describing: report))
        }
        writeAppFile(outDir, "probe.log", currentLog())
        if let extra = extra { writeAppFile(outDir, "extra.txt", extra) }

        // Also write a stable "latest" copy path in Documents for easy host retrieval.
        let latest = docs.appendingPathComponent("latest-probe-path.txt")
        try? outDir.path.write(to: latest, atomically: true, encoding: .utf8)
        append("[probe] finished. report dir: \(outDir.path)")
        writeAppFile(outDir, "probe.log", currentLog())
    }
}

// MARK: - UI

struct ContentView: View {
    @StateObject private var runner = Runner()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Patch Brown Dust II on this device.")
                    .font(.headline)
                Text("Quit BD2 first. BD2 Patcher finds the game's Data container, changes ResourceVersionPolicyTable to V3 / R18, and re-encrypts the database on-device. The original encrypted database is backed up in this app before any write.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    runner.runOnDeviceCommonPatch(preferredContainer: nil)
                } label: {
                    Label(runner.running ? "Patching…" : "Patch BD2",
                          systemImage: "wrench.and.screwdriver.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(runner.running)
                if runner.running == false {
                    Text("If it is already at V3 / R18, no database write is needed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Working…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    Text(runner.output)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding()
            .navigationTitle("BD2 Patcher")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear {
            runner.attachLogger()
            let args = CommandLine.arguments
            if args.contains("--probe") || args.contains("--set-pref") ||
                args.contains("--watch-dbfiles") || args.contains("--apply-common-patch") ||
                args.contains("--patch-common-ondevice") || args.contains("--restore-common") {
                var preferred: String? = nil
                if let i = args.firstIndex(of: "--container"), i + 1 < args.count {
                    preferred = args[i + 1]
                }
                if preferred == nil {
                    preferred = UserDefaults.standard.string(forKey: "bd2ContainerUUID")
                }
                if let preferred = preferred {
                    UserDefaults.standard.set(preferred, forKey: "bd2ContainerUUID")
                }
                autoProbeLock.lock()
                let shouldStart = !autoProbeStarted
                autoProbeStarted = true
                autoProbeLock.unlock()
                if shouldStart {
                    if args.contains("--restore-common"), let preferred = preferred {
                        var backupFile = "backups/common-20261218-202911/common-original.enc"
                        if let i = args.firstIndex(of: "--restore-file"), i + 1 < args.count {
                            backupFile = args[i + 1]
                        }
                        runner.runRestoreCommon(preferredContainer: preferred,
                                                backupFile: backupFile)
                    } else if args.contains("--patch-common-ondevice") {
                        runner.runOnDeviceCommonPatch(preferredContainer: preferred)
                    } else if args.contains("--apply-common-patch"), let preferred = preferred {
                        var patchFile = "common-patch.bin"
                        if let i = args.firstIndex(of: "--patch-file"), i + 1 < args.count {
                            patchFile = args[i + 1]
                        }
                        runner.runCommonPatch(preferredContainer: preferred,
                                              patchFile: patchFile)
                    } else if args.contains("--watch-dbfiles"), let preferred = preferred {
                        var duration = 25.0
                        if let i = args.firstIndex(of: "--watch-duration"), i + 1 < args.count,
                           let d = Double(args[i + 1]) { duration = d }
                        runner.runDBFilesWatch(preferredContainer: preferred, duration: duration)
                    } else if args.contains("--set-pref"), let preferred = preferred {
                        var key = "censorship_skip_flag_key"
                        if let i = args.firstIndex(of: "--pref-key"), i + 1 < args.count {
                            key = args[i + 1]
                        }
                        var value = 1
                        if let i = args.firstIndex(of: "--pref-value"), i + 1 < args.count,
                           let v = Int(args[i + 1]) { value = v }
                        runner.runPreferenceSet(preferredContainer: preferred, key: key,
                                                value: value,
                                                killCfprefsd: args.contains("--kill-cfprefsd"))
                    } else {
                        runner.runReadOnlyProbe(preferredContainer: preferred)
                    }
                }
            }
        }
    }
}
