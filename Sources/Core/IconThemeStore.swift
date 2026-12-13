// SPDX-License-Identifier: GPL-3.0-only
//
//  IconThemeStore.swift
//  Custom app icons via WebClips (`ApplicationBundleIdentifier`) + automatic
//  in-place swap in SpringBoard's `IconState.plist` so the original app icon
//  moves to the App Library automatically on NeoSpring respring.
//

import Foundation
import UIKit
import Darwin
import Compression

enum IconThemeError: LocalizedError {
    case invalidInput(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .invalidInput(let s): return s
        case .io(let s): return L("Read/write failed: ") + s
        }
    }
}

struct HomeScreenApp: Identifiable, Hashable {
    let bundleID: String
    let displayName: String

    var id: String { bundleID }
}

struct ThemedIconRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let bundleID: String
    let webclipID: String
    let title: String
    let hideOriginal: Bool
    let createdAt: Date
}

final class IconThemeStore {
    static let shared = IconThemeStore()

    private let fm = FileManager.default
    private let libraryRoot = "/private/var/mobile/Library"
    private let webClipsDir = "/private/var/mobile/Library/WebClips"
    private let iconStatePath = "/private/var/mobile/Library/SpringBoard/IconState.plist"
    private let desiredIconStatePath = "/private/var/mobile/Library/SpringBoard/DesiredIconState.plist"

    private var baseDir: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Facet/IconTheme", isDirectory: true)
    }

    private var backupsDir: URL {
        baseDir.appendingPathComponent("Backups", isDirectory: true)
    }

    private var thumbnailsDir: URL {
        baseDir.appendingPathComponent("Thumbnails", isDirectory: true)
    }

    private var recordsURL: URL {
        baseDir.appendingPathComponent("records.json")
    }

    private var iconStateBackupURL: URL {
        backupsDir.appendingPathComponent("IconState.plist")
    }

    private var desiredIconStateBackupURL: URL {
        backupsDir.appendingPathComponent("DesiredIconState.plist")
    }

    var hasLayoutBackup: Bool {
        fm.fileExists(atPath: iconStateBackupURL.path)
    }

    // MARK: - Records & Thumbnails

    func loadRecords() -> [ThemedIconRecord] {
        (try? readRecords()) ?? []
    }

    /// A failed read must never turn into an empty list during a mutation.
    private func readRecords() throws -> [ThemedIconRecord] {
        guard let data = try StoredFile.readIfPresent(recordsURL) else {
            return []
        }
        let list = try JSONDecoder().decode([ThemedIconRecord].self, from: data)
        guard list.allSatisfy({ !$0.webclipID.isEmpty && !$0.webclipID.contains("/") }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return list.sorted { $0.createdAt > $1.createdAt }
    }

    private func saveRecords(_ records: [ThemedIconRecord]) throws {
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(records)
        try data.write(to: recordsURL, options: .atomic)
    }

    func thumbnailData(for record: ThemedIconRecord) -> Data? {
        let url = thumbnailsDir.appendingPathComponent("\(record.webclipID).png")
        return try? Data(contentsOf: url)
    }

    private func saveThumbnail(_ pngData: Data, webclipID: String) {
        try? fm.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)
        let url = thumbnailsDir.appendingPathComponent("\(webclipID).png")
        try? pngData.write(to: url, options: .atomic)
    }

    private func removeThumbnail(webclipID: String) {
        let url = thumbnailsDir.appendingPathComponent("\(webclipID).png")
        try? fm.removeItem(at: url)
    }

    // MARK: - Scan Home Screen Apps from IconState.plist

    func scanHomeScreenApps() throws -> [HomeScreenApp] {
        try Hotd0g.grant(libraryRoot)
        guard let data = fm.contents(atPath: iconStatePath),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any] else {
            throw IconThemeError.io("IconState.plist could not be read")
        }
        var found: [String] = []
        var seen = Set<String>()

        func collect(_ value: Any?) {
            if let str = value as? String {
                // Skip WebClip 32-hex IDs; keep standard reverse-DNS bundle IDs.
                if str.contains("."), seen.insert(str).inserted {
                    found.append(str)
                }
            } else if let arr = value as? [Any] {
                for item in arr { collect(item) }
            } else if let d = value as? [String: Any] {
                if let sub = d["iconLists"] { collect(sub) }
            }
        }

        collect(dict["buttonBar"])
        collect(dict["iconLists"])

        return found.map { id in
            HomeScreenApp(bundleID: id, displayName: Self.friendlyName(for: id))
        }
    }

    // MARK: - Apply Custom Icon

    func apply(bundleID: String, title: String, iconPNG: Data, hideOriginal: Bool,
               log: (String) -> Void) throws -> ThemedIconRecord {
        let cleanID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, cleanID.contains(".") else {
            throw IconThemeError.invalidInput(L("Enter a valid Bundle ID (for example com.tencent.xin)."))
        }
        guard !cleanTitle.isEmpty else {
            throw IconThemeError.invalidInput(L("Enter a display name for the icon."))
        }

        try Hotd0g.grant(libraryRoot)
        try backupIconStateIfNeeded(log)

        // Reuse existing webclip if this bundleID was already themed.
        var records = try readRecords()
        let existingIndex = records.firstIndex { $0.bundleID == cleanID }
        let webclipID = existingIndex.map { records[$0].webclipID }
            ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")

        // 1. Grant /private/var/mobile/Library/WebClips directly (if it exists) before mkdir
        try ensureDirectory(webClipsDir)
        do {
            try Hotd0g.grant(webClipsDir)
            log("granted \(webClipsDir)")
        } catch {
            log("direct WebClips grant failed (\(error.localizedDescription)), using Library lease")
        }
        let clipDir = "\(webClipsDir)/\(webclipID).webclip"
        do {
            try ensureDirectory(clipDir)
        } catch {
            var st = stat()
            if stat(webClipsDir, &st) == 0 {
                log(String(format: "WebClips stat: uid=%d gid=%d mode=%o flags=0x%x",
                           st.st_uid, st.st_gid, st.st_mode & 0o7777, st.st_flags))
            }
            throw error
        }

        // 2. Write icon.png
        let iconPath = "\(clipDir)/icon.png"
        try writeRawFile(iconPath, data: iconPNG)
        log("wrote \(webclipID).webclip/icon.png (\(iconPNG.count)B)")

        // 3. Write Info.plist with ApplicationBundleIdentifier (direct app launch, no Safari)
        let info: [String: Any] = [
            "ApplicationBundleIdentifier": cleanID,
            "Title": cleanTitle,
            "FullScreen": true,
            "ClassicMode": false,
            "IconIsPrecomposed": true,
            "IconIsScreenShotBased": false,
            "RemovalDisallowed": false,
            "URL": "https://facet.local",
        ]
        guard let infoData = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) else {
            throw IconThemeError.io("could not encode WebClip Info.plist")
        }
        try writeRawFile("\(clipDir)/Info.plist", data: infoData)
        log("wrote \(webclipID).webclip/Info.plist → \(cleanID)")

        // 4. Update IconState.plist (+ DesiredIconState.plist if present)
        if hideOriginal {
            let swapped = try swapInIconState(from: cleanID, to: webclipID, appendIfMissing: true, log: log)
            log(swapped ? "replaced \(cleanID) in place with \(webclipID)" : "added \(webclipID) to home screen")
        } else {
            _ = try appendToIconStateIfAbsent(webclipID, log: log)
            log("added \(webclipID) to home screen (kept original)")
        }

        let record = ThemedIconRecord(
            id: existingIndex.map { records[$0].id } ?? UUID(),
            bundleID: cleanID,
            webclipID: webclipID,
            title: cleanTitle,
            hideOriginal: hideOriginal,
            createdAt: Date()
        )
        if let idx = existingIndex {
            records[idx] = record
        } else {
            records.insert(record, at: 0)
        }
        try saveRecords(records)
        saveThumbnail(iconPNG, webclipID: webclipID)
        return record
    }

    // MARK: - Apply Theme (Batch)

    struct BatchItem: Sendable {
        let bundleID: String
        let title: String
        let iconPNG: Data
    }

    struct BatchResult: Sendable {
        var applied: [String] = []
        var failed: [Failure] = []

        struct Failure: Sendable {
            let bundleID: String
            let message: String
        }
    }

    /// Applies many icons in one go. Each item runs through the same path as a
    /// single apply; one failure is logged and skipped instead of aborting the rest.
    func applyBatch(_ items: [BatchItem], hideOriginal: Bool,
                    log: (String) -> Void) -> BatchResult {
        var result = BatchResult()
        for (index, item) in items.enumerated() {
            log("[\(index + 1)/\(items.count)] \(item.bundleID)")
            do {
                _ = try apply(bundleID: item.bundleID, title: item.title,
                              iconPNG: item.iconPNG, hideOriginal: hideOriginal, log: log)
                result.applied.append(item.bundleID)
            } catch {
                log("❌ \(item.bundleID): \(error.localizedDescription)")
                result.failed.append(.init(bundleID: item.bundleID, message: error.localizedDescription))
            }
        }
        return result
    }

    // MARK: - Restore Single / All

    func restore(_ record: ThemedIconRecord, log: (String) -> Void) throws {
        try Hotd0g.grant(libraryRoot)
        let clipDir = "\(webClipsDir)/\(record.webclipID).webclip"
        var records = try readRecords()
        guard records.contains(where: { $0.id == record.id && $0.webclipID == record.webclipID }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        if record.hideOriginal {
            _ = try swapInIconState(from: record.webclipID, to: record.bundleID, appendIfMissing: false, log: log)
            log("restored \(record.bundleID) in IconState.plist")
        } else {
            try removeFromIconState(record.webclipID, log: log)
            log("removed \(record.webclipID) from IconState.plist")
        }

        try removeWebClipDirectory(clipDir)
        log("removed \(record.webclipID).webclip")
        records.removeAll { $0.id == record.id }
        try saveRecords(records)
        removeThumbnail(webclipID: record.webclipID)
    }

    func restoreAll(log: (String) -> Void) throws {
        try Hotd0g.grant(libraryRoot)
        let records = try readRecords()
        // Validate both snapshots before deleting any clips or their recovery records.
        let primary = try Data(contentsOf: iconStateBackupURL)
        let desired = try StoredFile.readIfPresent(desiredIconStateBackupURL)
        _ = try StoredFile.dictionary(primary, at: iconStateBackupURL)
        if let desired {
            _ = try StoredFile.dictionary(desired, at: desiredIconStateBackupURL)
        }
        try writeRawFile(iconStatePath, data: primary)
        log("restored original IconState.plist")
        if let desired {
            try writeRawFile(desiredIconStatePath, data: desired)
            log("restored original DesiredIconState.plist")
        }

        for rec in records {
            try removeWebClipDirectory("\(webClipsDir)/\(rec.webclipID).webclip")
            removeThumbnail(webclipID: rec.webclipID)
        }
        log("removed \(records.count) WebClip(s)")
        try saveRecords([])
    }

    // MARK: - IconState.plist Helpers

    private func backupIconStateIfNeeded(_ log: (String) -> Void) throws {
        try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        for (path, data, _) in try layouts() {
            let url = path == iconStatePath ? iconStateBackupURL : desiredIconStateBackupURL
            if let saved = try StoredFile.readIfPresent(url) {
                _ = try StoredFile.dictionary(saved, at: url)
                continue
            }
            try data.write(to: url, options: .atomic)
            log("backed up \(url.lastPathComponent) (\(data.count)B)")
        }
    }

    /// Only the secondary layout may be absent. Decode both before any edits.
    private func layouts() throws -> [(String, Data, [String: Any])] {
        var result: [(String, Data, [String: Any])] = []
        for path in [iconStatePath, desiredIconStatePath] {
            let url = URL(fileURLWithPath: path)
            guard let data = try StoredFile.readIfPresent(url) else {
                if path == iconStatePath {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                continue
            }
            result.append((path, data, try StoredFile.dictionary(data, at: url)))
        }
        return result
    }

    private func swapInIconState(from oldID: String, to newID: String,
                                 appendIfMissing: Bool, log: (String) -> Void) throws -> Bool {
        var swappedPrimary = false
        for (path, _, layout) in try layouts() {
            var dict = layout

            var replaced = false
            if let bar = dict["buttonBar"] {
                dict["buttonBar"] = replaceValue(bar, from: oldID, to: newID, replaced: &replaced)
            }
            if let lists = dict["iconLists"] {
                dict["iconLists"] = replaceValue(lists, from: oldID, to: newID, replaced: &replaced)
            }

            if !replaced && appendIfMissing && !containsIdentifier(dict, id: newID) {
                var pages = (dict["iconLists"] as? [Any]) ?? []
                if var lastPage = pages.last as? [Any] {
                    lastPage.append(newID)
                    pages[pages.count - 1] = lastPage
                } else {
                    pages.append([newID])
                }
                dict["iconLists"] = pages
            }

            guard let encoded = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) else {
                throw IconThemeError.io("could not encode \((path as NSString).lastPathComponent)")
            }
            try writeRawFile(path, data: encoded)
            if path == iconStatePath { swappedPrimary = replaced }
        }
        return swappedPrimary
    }

    private func appendToIconStateIfAbsent(_ newID: String, log: (String) -> Void) throws -> Bool {
        for (path, _, layout) in try layouts() {
            var dict = layout
            if containsIdentifier(dict, id: newID) { continue }
            var pages = (dict["iconLists"] as? [Any]) ?? []
            if var lastPage = pages.last as? [Any] {
                lastPage.append(newID)
                pages[pages.count - 1] = lastPage
            } else {
                pages.append([newID])
            }
            dict["iconLists"] = pages
            guard let encoded = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0) else {
                throw IconThemeError.io("could not encode \((path as NSString).lastPathComponent)")
            }
            try writeRawFile(path, data: encoded)
        }
        return true
    }

    private func removeFromIconState(_ targetID: String, log: (String) -> Void) throws {
        for (path, _, layout) in try layouts() {
            var dict = layout
            if let bar = dict["buttonBar"] {
                dict["buttonBar"] = removeValue(bar, target: targetID)
            }
            if let lists = dict["iconLists"] {
                dict["iconLists"] = removeValue(lists, target: targetID)
            }
            let encoded = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
            try writeRawFile(path, data: encoded)
        }
    }

    private func replaceValue(_ value: Any, from oldID: String, to newID: String, replaced: inout Bool) -> Any {
        if let str = value as? String {
            if str == oldID {
                replaced = true
                return newID
            }
            return str
        }
        if let arr = value as? [Any] {
            return arr.map { replaceValue($0, from: oldID, to: newID, replaced: &replaced) }
        }
        if var d = value as? [String: Any], let sub = d["iconLists"] {
            d["iconLists"] = replaceValue(sub, from: oldID, to: newID, replaced: &replaced)
            return d
        }
        return value
    }

    private func removeValue(_ value: Any, target: String) -> Any {
        if let arr = value as? [Any] {
            return arr.compactMap { item -> Any? in
                if let str = item as? String, str == target { return nil }
                return removeValue(item, target: target)
            }
        }
        if var d = value as? [String: Any], let sub = d["iconLists"] {
            d["iconLists"] = removeValue(sub, target: target)
            return d
        }
        return value
    }

    private func containsIdentifier(_ value: Any, id: String) -> Bool {
        if let str = value as? String { return str == id }
        if let arr = value as? [Any] { return arr.contains { containsIdentifier($0, id: id) } }
        if let d = value as? [String: Any] {
            return d.values.contains { containsIdentifier($0, id: id) }
        }
        return false
    }

    // MARK: - Low-level File Helpers

    private func ensureDirectory(_ path: String) throws {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { return }
        if mkdir(path, 0o755) != 0, errno != EEXIST {
            throw IconThemeError.io("mkdir \(path): \(String(cString: strerror(errno)))")
        }
    }

    private func writeRawFile(_ path: String, data: Data) throws {
        let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw IconThemeError.io("\((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        var ok = true
        data.withUnsafeBytes { raw in
            var remaining = raw.count
            var base = raw.baseAddress
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n <= 0 { ok = false; break }
                remaining -= n
                base = base?.advanced(by: n)
            }
        }
        if !ok || fsync(fd) != 0 {
            throw IconThemeError.io("write \((path as NSString).lastPathComponent): \(String(cString: strerror(errno)))")
        }
    }

    private func removeWebClipDirectory(_ dir: String) throws {
        do {
            try fm.removeItem(atPath: dir)
        } catch CocoaError.fileNoSuchFile {
            // A prior attempt may have removed this clip before saving the records.
        }
    }

    // MARK: - Friendly App Name Lookup

    static func friendlyName(for bundleID: String) -> String {
        let known: [String: String] = [
            "com.tencent.xin": "WeChat · 微信",
            "com.tencent.mqq": "QQ",
            "com.alipay.iphoneclient": "Alipay · 支付宝",
            "com.ss.iphone.ugc.Aweme": "Douyin · 抖音",
            "com.zhiliaoapp.musically": "TikTok",
            "com.xingin.discover": "Xiaohongshu · 小红书",
            "tv.danmaku.bilianime": "Bilibili · 哔哩哔哩",
            "com.taobao.taobao4iphone": "Taobao · 淘宝",
            "com.360buy.jdmobile": "JD · 京东",
            "com.sina.weibo": "Weibo · 微博",
            "com.netease.cloudmusic": "NetEase Music · 网易云音乐",
            "com.tencent.QQMusic": "QQ Music · QQ音乐",
            "com.autonavi.amap": "Amap · 高德地图",
            "com.baidu.map": "Baidu Maps · 百度地图",
            "ph.telegra.Telegraph": "Telegram",
            "com.atebits.Tweetie2": "X",
            "com.burbn.instagram": "Instagram",
            "com.google.ios.youtube": "YouTube",
            "com.apple.Preferences": "Settings · 设置",
            "com.apple.mobilephone": "Phone · 电话",
            "com.apple.MobileSMS": "Messages · 信息",
            "com.apple.mobilesafari": "Safari",
            "com.apple.mobileslideshow": "Photos · 照片",
            "com.apple.camera": "Camera · 相机",
            "com.apple.Music": "Music · 音乐",
            "com.apple.AppStore": "App Store",
            "com.apple.Passbook": "Wallet · 钱包",
            "com.apple.mobilemail": "Mail · 邮件",
            "com.apple.mobilenotes": "Notes · 备忘录",
            "com.apple.mobilecal": "Calendar · 日历",
            "com.apple.mobiletimer": "Clock · 时钟",
            "com.apple.weather": "Weather · 天气",
            "com.apple.Maps": "Maps · 地图",
            "com.apple.DocumentsApp": "Files · 文件",
            "com.apple.shortcuts": "Shortcuts · 快捷指令",
            "com.apple.calculator": "Calculator · 计算器",
            "com.apple.Health": "Health · 健康",
            "com.apple.facetime": "FaceTime",
        ]
        if let name = known[bundleID] { return name }
        let last = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return last
    }
}

@MainActor
final class IconThemeModel: ObservableObject {
    @Published var records: [ThemedIconRecord] = []
    @Published var homeApps: [HomeScreenApp] = []
    @Published var busy = false
    @Published var busyTitle = ""
    @Published var log: [String] = []
    @Published var alertMessage: String?
    @Published var offerRespring = false

    var hasLayoutBackup: Bool { IconThemeStore.shared.hasLayoutBackup }

    init() {
        records = IconThemeStore.shared.loadRecords()
    }

    func refreshApps() async {
        let apps: [HomeScreenApp] = await Task.detached(priority: .userInitiated) {
            (try? IconThemeStore.shared.scanHomeScreenApps()) ?? []
        }.value
        homeApps = apps
        records = IconThemeStore.shared.loadRecords()
    }

    func apply(bundleID: String, title: String, iconPNG: Data, hideOriginal: Bool) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Applying custom icon…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<ThemedIconRecord, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let rec = try IconThemeStore.shared.apply(
                    bundleID: bundleID, title: title, iconPNG: iconPNG,
                    hideOriginal: hideOriginal, log: { collector.add($0) }
                )
                return .success(rec)
            } catch {
                collector.add("❌ \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("Custom icon applied. Refresh SpringBoard to see it on your Home Screen.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }

    func applyTheme(_ items: [IconThemeStore.BatchItem], hideOriginal: Bool) async {
        guard !busy, !items.isEmpty else { return }
        busy = true
        busyTitle = L("Applying icon theme…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result = await Task.detached(priority: .userInitiated) {
            IconThemeStore.shared.applyBatch(items, hideOriginal: hideOriginal,
                                             log: { collector.add($0) })
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        offerRespring = !result.applied.isEmpty
        if result.failed.isEmpty {
            alertMessage = String(format: L("Applied %d icons. Refresh SpringBoard to see them on your Home Screen."),
                                  result.applied.count)
        } else {
            let names = result.failed.map(\.bundleID).joined(separator: ", ")
            alertMessage = String(format: L("Applied %d icons, %d failed: %@"),
                                  result.applied.count, result.failed.count, names)
        }
    }

    func restore(_ record: ThemedIconRecord) async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                try IconThemeStore.shared.restore(record, log: { collector.add($0) })
                return .success(())
            } catch {
                collector.add("❌ \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("Original app icon restored. Refresh SpringBoard to apply.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }

    func restoreAll() async {
        guard !busy else { return }
        busy = true
        busyTitle = L("Restoring…")
        log = []
        let collector = LineCollector(tag: "icons")
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                try IconThemeStore.shared.restoreAll(log: { collector.add($0) })
                return .success(())
            } catch {
                collector.add("❌ \(error.localizedDescription)")
                return .failure(error)
            }
        }.value
        busy = false
        log = collector.snapshot
        records = IconThemeStore.shared.loadRecords()
        switch result {
        case .success:
            offerRespring = true
            alertMessage = L("All custom icons removed and original layout restored. Refresh SpringBoard to apply.")
        case .failure(let error):
            offerRespring = false
            alertMessage = L("Failed: ") + error.localizedDescription
        }
    }
}

// MARK: - Jailbreak theme packages (.deb, Anemone / SnowBoard layout)


/// Reads icons out of a jailbreak theme `.deb` without installing it:
/// `ar` archive → `data.tar[.gz|.xz|.lzma]` → `*.theme/IconBundles/<bundleID>-large.png`.
enum ThemePackage {
    struct Icon {
        let theme: String
        let stem: String
        let data: Data
    }

    enum PackageError: LocalizedError {
        case notDeb
        case noData
        case unsupported(String)
        case corrupt

        var errorDescription: String? {
            switch self {
            case .notDeb: return L("This file is not a .deb package.")
            case .noData: return L("The package has no data archive.")
            case .unsupported(let c): return String(format: L("Unsupported package compression: %@"), c)
            case .corrupt: return L("The package is damaged or incomplete.")
            }
        }
    }

    static func icons(fromDeb deb: Data) throws -> [Icon] {
        let tar = try dataTar(fromDeb: deb)
        var icons: [Icon] = []
        try walkTar(tar) { path, body in
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count >= 3 else { return }
            let file = parts[parts.count - 1]
            let folder = parts[parts.count - 2]
            let theme = parts[parts.count - 3]
            guard folder == "IconBundles", theme.hasSuffix(".theme"),
                  file.lowercased().hasSuffix(".png") else { return }
            let stem = String(file.dropLast(4))
            icons.append(Icon(theme: String(theme.dropLast(6)), stem: stem, data: body))
        }
        return icons
    }

    // MARK: ar

    private static func dataTar(fromDeb deb: Data) throws -> Data {
        let bytes = [UInt8](deb)
        let magic = Array("!<arch>\n".utf8)
        guard bytes.count > 8, Array(bytes[0..<8]) == magic else { throw PackageError.notDeb }
        var pos = 8
        while pos + 60 <= bytes.count {
            let name = String(decoding: bytes[pos..<pos + 16], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let sizeText = String(decoding: bytes[pos + 48..<pos + 58], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText), size >= 0 else { throw PackageError.corrupt }
            let start = pos + 60
            guard start + size <= bytes.count else { throw PackageError.corrupt }
            if name.hasPrefix("data.tar") {
                let body = Data(bytes[start..<start + size])
                switch name {
                case "data.tar": return body
                case "data.tar.gz": return try gunzip(body)
                case "data.tar.xz": return try decompress(body, algorithm: COMPRESSION_LZMA)
                default: throw PackageError.unsupported(String(name.dropFirst("data.tar.".count)))
                }
            }
            pos = start + size + (size % 2)
        }
        throw PackageError.noData
    }

    // MARK: gzip / Compression

    static func gunzip(_ gz: Data) throws -> Data {
        let b = [UInt8](gz)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { throw PackageError.corrupt }
        let flags = b[3]
        var p = 10
        if flags & 0x04 != 0 {                       // FEXTRA
            guard p + 2 <= b.count else { throw PackageError.corrupt }
            p += 2 + Int(b[p]) + Int(b[p + 1]) << 8
        }
        if flags & 0x08 != 0 { while p < b.count, b[p] != 0 { p += 1 }; p += 1 }   // FNAME
        if flags & 0x10 != 0 { while p < b.count, b[p] != 0 { p += 1 }; p += 1 }   // FCOMMENT
        if flags & 0x02 != 0 { p += 2 }                                            // FHCRC
        guard p < b.count - 8 else { throw PackageError.corrupt }
        // COMPRESSION_ZLIB is raw DEFLATE, which is exactly the gzip payload.
        return try decompress(Data(b[p..<(b.count - 8)]), algorithm: COMPRESSION_ZLIB)
    }

    static func decompress(_ input: Data, algorithm: compression_algorithm) throws -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
            throw PackageError.corrupt
        }
        defer { compression_stream_destroy(stream) }
        let chunk = 1 << 20
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        var output = Data()
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw PackageError.corrupt }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = raw.count
            let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, flags)
                output.append(buffer, count: chunk - stream.pointee.dst_size)
                if status == COMPRESSION_STATUS_END { return }
                if status != COMPRESSION_STATUS_OK { throw PackageError.corrupt }
            }
        }
        return output
    }

    // MARK: tar

    private static func walkTar(_ tar: Data, _ visit: (String, Data) throws -> Void) throws {
        let b = [UInt8](tar)
        var pos = 0
        var longName: String?
        func field(_ start: Int, _ length: Int) -> String {
            let slice = b[pos + start..<pos + start + length]
            let end = slice.firstIndex(of: 0) ?? slice.endIndex
            return String(decoding: b[slice.startIndex..<end], as: UTF8.self)
        }
        while pos + 512 <= b.count {
            if b[pos..<pos + 512].allSatisfy({ $0 == 0 }) { break }
            let sizeText = field(124, 12).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
            guard let size = Int(sizeText, radix: 8) else { throw PackageError.corrupt }
            let type = b[pos + 156]
            var name = field(0, 100)
            let prefix = field(345, 155)
            if field(257, 5) == "ustar", !prefix.isEmpty { name = prefix + "/" + name }
            let start = pos + 512
            guard start + size <= b.count else { throw PackageError.corrupt }
            let body = Data(b[start..<start + size])
            switch type {
            case UInt8(ascii: "L"):
                longName = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
            case UInt8(ascii: "0"), 0:
                try visit(longName ?? name, body)
                longName = nil
            default:
                longName = nil
            }
            pos = start + ((size + 511) / 512) * 512
        }
    }
}

// MARK: - Theme repos (Cydia / Sileo APT repos, themes only)

struct ThemeRepoPackage: Identifiable, Hashable {
    let repoURL: String
    let repoName: String
    let package: String
    let name: String
    let version: String
    let section: String
    let filename: String
    let summary: String
    let author: String
    let iconURL: URL?
    let paid: Bool

    var id: String { repoURL + "#" + package }

    var downloadURL: URL? {
        if filename.hasPrefix("http://") || filename.hasPrefix("https://") { return URL(string: filename) }
        var path = filename
        while path.hasPrefix("./") { path.removeFirst(2) }
        if path.hasPrefix("/") { path.removeFirst() }
        return URL(string: repoURL + "/" + path)
    }
}

enum ThemeRepoStore {
    private static let defaultsKey = "facet.themeRepos"

    static func loadRepoURLs() -> [String] {
        UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
    }

    static func saveRepoURLs(_ urls: [String]) {
        UserDefaults.standard.set(urls, forKey: defaultsKey)
    }

    /// Accepts "repo.example.com", "https://repo.example.com/", etc.
    static func normalize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(" ") else { return nil }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), url.host != nil else { return nil }
        return s
    }

    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url, timeoutInterval: 30)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let firmware = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        r.setValue("Sileo/2.5 CoreFoundation/1971 Darwin/23.0.0", forHTTPHeaderField: "User-Agent")
        r.setValue(firmware, forHTTPHeaderField: "X-Firmware")
        r.setValue(machine(), forHTTPHeaderField: "X-Machine")
        return r
    }

    private static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private static func fetch(_ url: URL) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(for: request(url)),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        return data
    }

    /// Theme packages from one repo (flat repos and the usual `dists/stable/main` layouts).
    static func themes(in repoURL: String) async throws -> [ThemeRepoPackage] {
        let dirs = ["", "/dists/stable/main/binary-iphoneos-arm64", "/dists/stable/main/binary-iphoneos-arm",
                    "/dists/iphoneos-arm64/main/binary-iphoneos-arm64"]
        var index: String?
        search: for dir in dirs {
            for (file, algo) in [("Packages.xz", "xz"), ("Packages.gz", "gz"), ("Packages", "")] {
                guard let url = URL(string: repoURL + dir + "/" + file),
                      let raw = await fetch(url) else { continue }
                let data: Data?
                switch algo {
                case "xz": data = try? ThemePackage.decompress(raw, algorithm: COMPRESSION_LZMA)
                case "gz": data = try? ThemePackage.gunzip(raw)
                default: data = raw
                }
                // Some servers answer every path with an HTML page; require a real index.
                if let data, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
                   text.contains("Package:") {
                    index = text
                    break search
                }
            }
        }
        guard let index else {
            throw IconThemeError.io(L("No package list found at this repo."))
        }
        let repoName = await name(of: repoURL)
        return parse(index, repoURL: repoURL, repoName: repoName)
    }

    private static func name(of repoURL: String) async -> String {
        for path in ["/Release", "/dists/stable/Release"] {
            if let url = URL(string: repoURL + path), let data = await fetch(url),
               let text = String(data: data, encoding: .utf8) {
                let fields = stanzaFields(text)
                if let n = fields["label"] ?? fields["origin"], !n.isEmpty { return n }
            }
        }
        return URL(string: repoURL)?.host ?? repoURL
    }

    static func parse(_ text: String, repoURL: String, repoName: String) -> [ThemeRepoPackage] {
        var latest: [String: ThemeRepoPackage] = [:]
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for stanza in normalized.components(separatedBy: "\n\n") {
            let f = stanzaFields(stanza)
            guard let package = f["package"], let filename = f["filename"],
                  let section = f["section"], section.lowercased().contains("theme") else { continue }
            let tags = (f["tag"] ?? "").lowercased()
            let item = ThemeRepoPackage(
                repoURL: repoURL,
                repoName: repoName,
                package: package,
                name: f["name"] ?? package,
                version: f["version"] ?? "",
                section: section,
                filename: filename,
                summary: (f["description"] ?? "").components(separatedBy: "\n").first ?? "",
                author: (f["author"] ?? f["maintainer"] ?? "")
                    .components(separatedBy: "<").first?
                    .trimmingCharacters(in: .whitespaces) ?? "",
                iconURL: f["icon"].flatMap { URL(string: $0) }.flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil },
                paid: tags.contains("cydia::commercial")
            )
            if let old = latest[package],
               old.version.compare(item.version, options: .numeric) != .orderedAscending { continue }
            latest[package] = item
        }
        return latest.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// "Key: value" lines with indented continuation lines; keys lowercased.
    private static func stanzaFields(_ stanza: String) -> [String: String] {
        var fields: [String: String] = [:]
        var lastKey: String?
        for line in stanza.components(separatedBy: "\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let k = lastKey { fields[k, default: ""] += "\n" + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[key] = value
            lastKey = key
        }
        return fields
    }

    static func download(_ package: ThemeRepoPackage) async throws -> Data {
        guard let url = package.downloadURL else { throw IconThemeError.io(L("Invalid download link.")) }
        let (data, response) = try await URLSession.shared.data(for: request(url))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw IconThemeError.io(String(format: L("Download failed (HTTP %d)."), code))
        }
        return data
    }
}

@MainActor
final class ThemeRepoModel: ObservableObject {
    @Published var repos: [String] = ThemeRepoStore.loadRepoURLs()
    @Published var packages: [ThemeRepoPackage] = []
    @Published var errors: [String: String] = [:]
    @Published var refreshing = false

    func add(_ raw: String) -> Bool {
        guard let url = ThemeRepoStore.normalize(raw) else { return false }
        if !repos.contains(url) {
            repos.append(url)
            ThemeRepoStore.saveRepoURLs(repos)
        }
        Task { await refresh() }
        return true
    }

    func remove(_ url: String) {
        repos.removeAll { $0 == url }
        ThemeRepoStore.saveRepoURLs(repos)
        packages.removeAll { $0.repoURL == url }
        errors[url] = nil
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        let urls = repos
        var all: [ThemeRepoPackage] = []
        var errs: [String: String] = [:]
        await withTaskGroup(of: (String, Result<[ThemeRepoPackage], Error>).self) { group in
            for url in urls {
                group.addTask {
                    do { return (url, .success(try await ThemeRepoStore.themes(in: url))) }
                    catch { return (url, .failure(error)) }
                }
            }
            for await (url, result) in group {
                switch result {
                case .success(let list): all += list
                case .failure(let error): errs[url] = error.localizedDescription
                }
            }
        }
        packages = all.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        errors = errs
        refreshing = false
    }
}
