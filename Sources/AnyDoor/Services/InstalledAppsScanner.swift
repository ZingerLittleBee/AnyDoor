import AppKit
import Darwin
import Foundation
import os

struct InstalledApp: Identifiable, Hashable, Sendable {
    let bundleID: String
    let displayName: String
    let path: String
    /// Unlocalized Info.plist names and the on-disk basename, when they differ
    /// from `displayName`. Palette search treats these as aliases so typing
    /// the internal bundle name still finds the localized display name.
    let searchAliases: [String]
    var id: String { bundleID }

    var isSystemApp: Bool { path.hasPrefix("/System/") }
}

/// Where a previously recorded app (an app shortcut's bundle ID and path) is
/// now, relative to a fresh scan.
enum RecordedAppLocation: Equatable, Sendable {
    /// The recorded path still holds the app.
    case unchanged
    /// The recorded path no longer holds the app, but a copy with the same
    /// bundle identifier is installed elsewhere, typically a reinstall under a
    /// new bundle name such as "T3 Code (Nightly)" → "T3 Code (Beta)".
    case moved(InstalledApp)
    /// No installed copy remains.
    case missing
}

/// Stateless filesystem scan for installed `.app` bundles. Deliberately
/// `nonisolated`: it only touches `FileManager`/`Bundle` and returns a Sendable
/// `[InstalledApp]`, so callers can (and the command palette does) run it off
/// the main actor via `Task.detached` to keep summoning the palette from
/// blocking on a `/Applications` walk + per-app Info.plist read.
enum InstalledAppsScanner {
    static let scanRoots: [String] = [
        "/Applications",
        "/Applications/Utilities",
        "/System/Applications",
        "/System/Applications/Utilities",
        NSHomeDirectory() + "/Applications",
    ]

    private static let extraAppPaths: [String] = [
        "/System/Library/CoreServices/Finder.app",
    ]

    private static let maxDepth = 2

    private static let embeddedAppDirectories = [
        "Contents/Applications",
        "Contents/Developer/Applications",
    ]

    private struct BundleMetadataKey: Hashable, Sendable {
        let path: String
        let preferredName: String?
        let localeID: String
    }

    private struct BundleStamp: Equatable, Sendable {
        let bundleMtimeSec: Int
        let bundleMtimeNsec: Int
        let bundleInode: UInt64
        let plistMtimeSec: Int
        let plistMtimeNsec: Int
        let plistInode: UInt64
    }

    private struct CachedBundleMetadata: Sendable {
        let stamp: BundleStamp
        let app: InstalledApp?
        let isAgent: Bool
    }

    private static let metadataCache = OSAllocatedUnfairLock<[BundleMetadataKey: CachedBundleMetadata]>(
        initialState: [:]
    )

    static func scan() -> [InstalledApp] {
        scan(roots: scanRoots, extraAppPaths: extraAppPaths)
    }

    static func scan(roots: [String], extraAppPaths: [String]) -> [InstalledApp] {
        let fm = FileManager.default
        let localeID = Locale.preferredLanguages.first ?? Locale.current.identifier
        var byBundleID: [String: InstalledApp] = [:]

        func record(_ app: InstalledApp) {
            if byBundleID[app.bundleID] == nil {
                byBundleID[app.bundleID] = app
            }
        }

        func recordBundle(at path: String, preferredName: String?) {
            let meta = bundleMetadata(at: path, preferredName: preferredName, localeID: localeID)
            guard let app = meta.app else { return }
            record(app)
            for subdirectory in embeddedAppDirectories {
                let dir = (path as NSString).appendingPathComponent(subdirectory)
                guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for entry in entries where !entry.hasPrefix(".") {
                    let entryPath = (dir as NSString).appendingPathComponent(entry)
                    let resolved = URL(fileURLWithPath: entryPath).resolvingSymlinksInPath().path
                    guard resolved.hasSuffix(".app") else { continue }
                    let embeddedMeta = bundleMetadata(at: resolved, preferredName: nil, localeID: localeID)
                    guard !embeddedMeta.isAgent, let embedded = embeddedMeta.app else { continue }
                    record(embedded)
                }
            }
        }

        func walk(_ dir: String, depth: Int) {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return }
            for entry in entries {
                if entry.hasPrefix(".") { continue }
                let entryPath = (dir as NSString).appendingPathComponent(entry)
                let resolved = URL(fileURLWithPath: entryPath).resolvingSymlinksInPath().path
                if resolved.hasSuffix(".app") {
                    let preferredName = entry.hasSuffix(".app") ? nil : entry
                    recordBundle(at: resolved, preferredName: preferredName)
                } else if depth < maxDepth {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue {
                        walk(resolved, depth: depth + 1)
                    }
                }
            }
        }

        for root in roots {
            walk(root, depth: 0)
        }

        for path in extraAppPaths where fm.fileExists(atPath: path) {
            recordBundle(at: path, preferredName: nil)
        }

        return byBundleID.values.sorted { lhs, rhs in
            lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    static func app(atPath path: String) -> InstalledApp? {
        let localeID = Locale.preferredLanguages.first ?? Locale.current.identifier
        return bundleMetadata(at: path, preferredName: nil, localeID: localeID).app
    }

    static func locate(
        bundleID: String,
        recordedPath: String,
        in installed: [InstalledApp]
    ) -> RecordedAppLocation {
        var byBundleID: [String: InstalledApp] = [:]
        byBundleID.reserveCapacity(installed.count)
        for app in installed where byBundleID[app.bundleID] == nil {
            byBundleID[app.bundleID] = app
        }
        return locate(bundleID: bundleID, recordedPath: recordedPath, in: byBundleID)
    }

    static func locate(
        bundleID: String,
        recordedPath: String,
        in installedByBundleID: [String: InstalledApp]
    ) -> RecordedAppLocation {
        if !recordedPath.isEmpty,
           FileManager.default.fileExists(atPath: recordedPath),
           bundleIdentifier(at: recordedPath) == bundleID {
            return .unchanged
        }
        if let app = installedByBundleID[bundleID] {
            return .moved(app)
        }
        return .missing
    }

    static func locateAll(
        records: [AppShortcutRecord],
        in installed: [InstalledApp]
    ) -> [(UUID, RecordedAppLocation)] {
        guard !records.isEmpty else { return [] }
        var byBundleID: [String: InstalledApp] = [:]
        byBundleID.reserveCapacity(installed.count)
        for app in installed where byBundleID[app.bundleID] == nil {
            byBundleID[app.bundleID] = app
        }
        return records.map { record in
            (
                record.id,
                locate(bundleID: record.bundleID, recordedPath: record.path, in: byBundleID)
            )
        }
    }

    private static func bundleIdentifier(at path: String) -> String? {
        let localeID = Locale.preferredLanguages.first ?? Locale.current.identifier
        if let cached = bundleMetadata(at: path, preferredName: nil, localeID: localeID).app {
            return cached.bundleID
        }
        return Bundle(path: path)?.bundleIdentifier
    }

    private static func bundleStamp(at path: String) -> BundleStamp? {
        var dirStat = stat()
        guard fstatat(AT_FDCWD, path, &dirStat, 0) == 0 else { return nil }
        let plistPath = (path as NSString).appendingPathComponent("Contents/Info.plist")
        var plistStat = stat()
        let hasPlist = fstatat(AT_FDCWD, plistPath, &plistStat, 0) == 0
        return BundleStamp(
            bundleMtimeSec: dirStat.st_mtimespec.tv_sec,
            bundleMtimeNsec: dirStat.st_mtimespec.tv_nsec,
            bundleInode: dirStat.st_ino,
            plistMtimeSec: hasPlist ? plistStat.st_mtimespec.tv_sec : 0,
            plistMtimeNsec: hasPlist ? plistStat.st_mtimespec.tv_nsec : 0,
            plistInode: hasPlist ? plistStat.st_ino : 0
        )
    }

    private static func bundleMetadata(
        at path: String,
        preferredName: String?,
        localeID: String
    ) -> CachedBundleMetadata {
        guard let stamp = bundleStamp(at: path) else {
            return CachedBundleMetadata(
                stamp: BundleStamp(
                    bundleMtimeSec: 0,
                    bundleMtimeNsec: 0,
                    bundleInode: 0,
                    plistMtimeSec: 0,
                    plistMtimeNsec: 0,
                    plistInode: 0
                ),
                app: nil,
                isAgent: false
            )
        }
        let key = BundleMetadataKey(path: path, preferredName: preferredName, localeID: localeID)
        if let hit = metadataCache.withLock({ $0[key] }), hit.stamp == stamp {
            return hit
        }
        let parsed = parseBundleMetadata(at: path, preferredName: preferredName, stamp: stamp)
        metadataCache.withLock { $0[key] = parsed }
        return parsed
    }

    private static func parseBundleMetadata(
        at path: String,
        preferredName: String?,
        stamp: BundleStamp
    ) -> CachedBundleMetadata {
        let url = URL(fileURLWithPath: path)
        guard let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier,
              !bundleID.isEmpty else {
            return CachedBundleMetadata(stamp: stamp, app: nil, isAgent: false)
        }
        let info = bundle.infoDictionary
        let agent = isAgent(info: info)
        let localized = nonEmptyString(bundle.object(forInfoDictionaryKey: "CFBundleDisplayName"))
            ?? nonEmptyString(bundle.object(forInfoDictionaryKey: kCFBundleNameKey as String))
        let unlocalized = nonEmptyString(info?["CFBundleDisplayName"])
            ?? nonEmptyString(info?[kCFBundleNameKey as String])
        let basename = url.deletingPathExtension().lastPathComponent
        let name = preferredName ?? localized ?? unlocalized ?? basename
        let app = InstalledApp(
            bundleID: bundleID,
            displayName: name,
            path: path,
            searchAliases: aliases(
                forDisplayName: name,
                localized: localized,
                unlocalized: unlocalized,
                basename: basename
            )
        )
        return CachedBundleMetadata(stamp: stamp, app: app, isAgent: agent)
    }

    private static func isAgent(info: [String: Any]?) -> Bool {
        guard let info else { return false }
        return ["LSUIElement", "LSBackgroundOnly"].contains { key in
            switch info[key] {
            case let flag as Bool:
                return flag
            case let flag as String:
                return ["1", "yes", "true"].contains(flag.lowercased())
            default:
                return false
            }
        }
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func aliases(
        forDisplayName name: String,
        localized: String?,
        unlocalized: String?,
        basename: String
    ) -> [String] {
        var seen: Set<String> = [folded(name)]
        var result: [String] = []
        for candidate in [localized, unlocalized, basename] {
            guard let candidate, !candidate.isEmpty else { continue }
            if seen.insert(folded(candidate)).inserted {
                result.append(candidate)
            }
        }
        return result
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: .caseInsensitive, locale: .current)
    }
}
