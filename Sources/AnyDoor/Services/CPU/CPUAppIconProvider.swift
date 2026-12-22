import AppKit
import Foundation

enum CPUSymbolTone: Equatable, Sendable {
    case systemDaemon
    case simulator
    case cliTool
    case cargo
    case generic
}

enum CPUResolvedIcon {
    case appIcon(NSImage, isSimulatorApp: Bool)
    case symbol(name: String, tint: CPUSymbolTone)

    var isAppIcon: Bool {
        if case .appIcon = self {
            return true
        }
        return false
    }
}

@MainActor
final class CPUAppIconProvider {
    static let shared = CPUAppIconProvider()

    private enum CachedBundleIcon {
        case resolved(CPUResolvedIcon)
        case missing
    }

    private var cachedAppearance: NSAppearance.Name
    private var bundleIconCache: [String: CachedBundleIcon] = [:]
    private var processPathCache: [String: CPUResolvedIcon] = [:]
    private var pidFallbackCache: [String: CPUResolvedIcon] = [:]
    private var toolCache: [CPUToolID: CPUResolvedIcon] = [:]
    private var ruleNameCache: [String: CPUResolvedIcon] = [:]

    private nonisolated static let simulatorProcessNames: Set<String> = [
        "simmetalhost",
        "simrenderserver",
        "simulatortrampoline",
        "simctl",
        "launchd_sim",
        "coresimulatorservice"
    ]

    private nonisolated static let cliToolNames: Set<String> = [
        "claude",
        "node",
        "python",
        "python3",
        "rustc",
        "cargo",
        "swift",
        "swiftc",
        "swift-frontend",
        "swift-package",
        "clang",
        "clang++",
        "git",
        "gh",
        "zsh",
        "bash",
        "fish",
        "sh",
        "bun",
        "deno",
        "npm",
        "npx",
        "pnpm",
        "yarn",
        "go",
        "ruby",
        "perl",
        "java",
        "javac",
        "gradle",
        "mvn",
        "docker",
        "kubectl",
        "ffmpeg",
        "rg",
        "fd",
        "agy",
        "opencode",
        "codex",
        "nvim",
        "vim",
        "tmux",
        "ssh",
        "curl",
        "uv",
        "pip",
        "pip3",
        "brew",
        "make",
        "cmake",
        "ninja",
        "esbuild",
        "vite",
        "tsc",
        "tsx",
        "webpack",
        "turbo",
        "bazel",
        "xcodebuild",
        "orb",
        "sourcekit-lsp",
        "rust-analyzer"
    ]

    private nonisolated static let nonDaemonTrailingDSuffixes: [String] = [
        "build",
        "word",
        "card",
        "cord",
        "bird",
        "wind",
        "mind",
        "cloud",
        "sound",
        "world",
        "find",
        "head",
        "read",
        "send",
        "load",
        "grid",
        "feed",
        "seed",
        "cmd",
        "pod",
        "mod",
        "pad"
    ]

    init() {
        self.cachedAppearance = NSApp?.effectiveAppearance.name ?? .aqua
    }

    func icon(for process: CPUProcessInfo) -> CPUResolvedIcon {
        syncAppearanceIfNeeded()

        if let executablePath = process.executablePath, !executablePath.isEmpty {
            if let cached = processPathCache[executablePath] {
                return cached
            }
            let resolved = resolveUncachedProcess(
                pid: process.pid,
                name: process.name,
                executablePath: executablePath
            )
            processPathCache[executablePath] = resolved
            return resolved
        }

        let pidKey = "\(process.pid):\(process.name)"
        if let cached = pidFallbackCache[pidKey] {
            return cached
        }
        if pidFallbackCache.count > 256 {
            pidFallbackCache.removeAll()
        }
        let resolved = resolveUncachedProcess(
            pid: process.pid,
            name: process.name,
            executablePath: nil
        )
        pidFallbackCache[pidKey] = resolved
        return resolved
    }

    func icon(forTool tool: CPUToolID) -> CPUResolvedIcon {
        syncAppearanceIfNeeded()

        if let cached = toolCache[tool] {
            return cached
        }

        let resolved: CPUResolvedIcon
        switch tool {
        case .xcode:
            if let path = resolveXcodeAppPath(),
               let icon = resolveAppBundleIcon(at: path) {
                resolved = icon
            } else {
                resolved = .symbol(name: "hammer.fill", tint: .cliTool)
            }
        case .orbStack:
            if let path = resolveOrbStackAppPath(),
               let icon = resolveAppBundleIcon(at: path) {
                resolved = icon
            } else {
                resolved = .symbol(name: "cube.fill", tint: .cliTool)
            }
        case .cargo:
            resolved = .symbol(name: "shippingbox.fill", tint: .cargo)
        }

        toolCache[tool] = resolved
        return resolved
    }

    func icon(forRuleProcessName name: String, activeProcess: CPUProcessInfo?) -> CPUResolvedIcon {
        syncAppearanceIfNeeded()

        let normalizedKey = Self.normalizedRuleName(name).lowercased()

        if let activeProcess {
            let activeIcon = icon(for: activeProcess)
            if activeIcon.isAppIcon {
                if ruleNameCache[normalizedKey]?.isAppIcon != true {
                    ruleNameCache[normalizedKey] = activeIcon
                }
                return activeIcon
            }
            if let cached = ruleNameCache[normalizedKey], cached.isAppIcon {
                return cached
            }
            ruleNameCache[normalizedKey] = activeIcon
            return activeIcon
        }

        if let cached = ruleNameCache[normalizedKey] {
            return cached
        }

        let resolved: CPUResolvedIcon
        if let appPath = resolveAppPathByName(name),
           let icon = resolveAppBundleIcon(at: appPath) {
            resolved = icon
        } else {
            resolved = Self.semanticFallback(name: name, executablePath: nil)
        }

        ruleNameCache[normalizedKey] = resolved
        return resolved
    }

    nonisolated static func outermostAppBundlePath(from executablePath: String) -> String? {
        let components = (executablePath as NSString).pathComponents
        var builtComponents: [String] = []
        for component in components {
            builtComponents.append(component)
            if component.count > 4 && component.lowercased().hasSuffix(".app") {
                return NSString.path(withComponents: builtComponents)
            }
        }
        return nil
    }

    private func syncAppearanceIfNeeded() {
        let current = NSApp?.effectiveAppearance.name ?? .aqua
        guard current != cachedAppearance else { return }
        cachedAppearance = current
        bundleIconCache.removeAll()
        processPathCache.removeAll()
        pidFallbackCache.removeAll()
        toolCache.removeAll()
        ruleNameCache.removeAll()
    }

    private func resolveUncachedProcess(
        pid: pid_t,
        name: String,
        executablePath: String?
    ) -> CPUResolvedIcon {
        if let executablePath,
           let appPath = Self.outermostAppBundlePath(from: executablePath),
           FileManager.default.fileExists(atPath: appPath),
           let icon = resolveAppBundleIcon(at: appPath) {
            return icon
        }

        if let runningIcon = resolveRunningApplicationIcon(pid: pid) {
            return runningIcon
        }

        return Self.semanticFallback(name: name, executablePath: executablePath)
    }

    private func resolveRunningApplicationIcon(pid: pid_t) -> CPUResolvedIcon? {
        guard let runningApp = NSRunningApplication(processIdentifier: pid) else {
            return nil
        }

        if let bundleURL = runningApp.bundleURL {
            guard let appPath = Self.outermostAppBundlePath(from: bundleURL.path),
                  FileManager.default.fileExists(atPath: appPath) else {
                return nil
            }
            return resolveAppBundleIcon(at: appPath)
        }

        if runningApp.activationPolicy == .regular, let appIcon = runningApp.icon {
            return .appIcon(appIcon, isSimulatorApp: false)
        }

        return nil
    }

    private func resolveAppBundleIcon(at appPath: String) -> CPUResolvedIcon? {
        if let cached = bundleIconCache[appPath] {
            switch cached {
            case .resolved(let icon):
                return icon
            case .missing:
                return nil
            }
        }

        if appPath.contains("/CoreSimulator/Devices/") {
            let resolved: CPUResolvedIcon
            if let simulatorImage = Self.loadSimulatorAppIcon(bundlePath: appPath) {
                resolved = .appIcon(simulatorImage, isSimulatorApp: true)
            } else {
                resolved = .symbol(name: "iphone", tint: .simulator)
            }
            bundleIconCache[appPath] = .resolved(resolved)
            return resolved
        }

        guard Self.appBundleDeclaresIcon(at: appPath) else {
            bundleIconCache[appPath] = .missing
            return nil
        }

        let resolved: CPUResolvedIcon
        if let prewarmed = AppIconCache.cached(appPath) {
            resolved = .appIcon(prewarmed, isSimulatorApp: false)
        } else {
            let icon = NSWorkspace.shared.icon(forFile: appPath)
            resolved = .appIcon(icon, isSimulatorApp: false)
        }

        bundleIconCache[appPath] = .resolved(resolved)
        return resolved
    }

    private nonisolated static func appBundleDeclaresIcon(at appPath: String) -> Bool {
        let infoPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
        if let plist = NSDictionary(contentsOfFile: infoPath) {
            if let iconFile = plist["CFBundleIconFile"] as? String,
               !iconFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let iconName = plist["CFBundleIconName"] as? String,
               !iconName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let icons = plist["CFBundleIcons"] as? [String: Any], !icons.isEmpty {
                return true
            }
        }
        let customIconPath = (appPath as NSString).appendingPathComponent("Icon\r")
        return FileManager.default.fileExists(atPath: customIconPath)
    }

    private func resolveXcodeAppPath() -> String? {
        let fm = FileManager.default
        let standardPath = "/Applications/Xcode.app"
        if fm.fileExists(atPath: standardPath) {
            return standardPath
        }

        if let linkTarget = try? fm.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"),
           let appPath = Self.outermostAppBundlePath(from: linkTarget),
           fm.fileExists(atPath: appPath) {
            return appPath
        }

        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode"),
           fm.fileExists(atPath: url.path) {
            return url.path
        }

        if let catalogApp = InstalledAppsCatalog.shared.apps.first(where: {
            $0.bundleID == "com.apple.dt.Xcode" || $0.displayName.caseInsensitiveCompare("Xcode") == .orderedSame
        }), fm.fileExists(atPath: catalogApp.path) {
            return catalogApp.path
        }

        return nil
    }

    private func resolveOrbStackAppPath() -> String? {
        let fm = FileManager.default
        let candidates = [
            "/Applications/OrbStack.app",
            "\(NSHomeDirectory())/Applications/OrbStack.app"
        ]
        for candidate in candidates where fm.fileExists(atPath: candidate) {
            return candidate
        }

        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.kdrag0n.MacVirt"),
           fm.fileExists(atPath: url.path) {
            return url.path
        }

        if let catalogApp = InstalledAppsCatalog.shared.apps.first(where: {
            $0.displayName.caseInsensitiveCompare("OrbStack") == .orderedSame
        }), fm.fileExists(atPath: catalogApp.path) {
            return catalogApp.path
        }

        return nil
    }

    private func resolveAppPathByName(_ rawName: String) -> String? {
        let baseName = Self.normalizedRuleName(rawName)
        guard !baseName.isEmpty else { return nil }

        let fm = FileManager.default
        let candidates = [
            "/Applications/\(baseName).app",
            "\(NSHomeDirectory())/Applications/\(baseName).app",
            "/System/Applications/\(baseName).app",
            "/System/Applications/Utilities/\(baseName).app"
        ]
        for candidate in candidates where fm.fileExists(atPath: candidate) {
            return candidate
        }

        if let catalogApp = InstalledAppsCatalog.shared.apps.first(where: { app in
            if app.displayName.caseInsensitiveCompare(baseName) == .orderedSame {
                return true
            }
            if app.searchAliases.contains(where: { $0.caseInsensitiveCompare(baseName) == .orderedSame }) {
                return true
            }
            let fileBase = ((app.path as NSString).lastPathComponent as NSString).deletingPathExtension
            return fileBase.caseInsensitiveCompare(baseName) == .orderedSame
        }), fm.fileExists(atPath: catalogApp.path) {
            return catalogApp.path
        }

        if let running = NSWorkspace.shared.runningApplications.first(where: { app in
            guard let localized = app.localizedName else { return false }
            return localized.caseInsensitiveCompare(baseName) == .orderedSame
        }), let bundleURL = running.bundleURL,
           let appPath = Self.outermostAppBundlePath(from: bundleURL.path),
           fm.fileExists(atPath: appPath) {
            return appPath
        }

        return nil
    }

    private nonisolated static func normalizedRuleName(_ rawName: String) -> String {
        var trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 && trimmed.hasPrefix("(") && trimmed.hasSuffix(")") {
            trimmed = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.count > 4 && trimmed.lowercased().hasSuffix(".app") {
            trimmed = String(trimmed.dropLast(4))
        }
        return trimmed
    }

    private nonisolated static func loadSimulatorAppIcon(bundlePath: String) -> NSImage? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: bundlePath) else {
            return nil
        }

        var candidates = entries.filter { entry in
            let lower = entry.lowercased()
            return lower.hasPrefix("appicon") && lower.hasSuffix(".png")
        }

        if candidates.isEmpty {
            let infoPath = (bundlePath as NSString).appendingPathComponent("Info.plist")
            if let plist = NSDictionary(contentsOfFile: infoPath),
               let bundleIcons = plist["CFBundleIcons"] as? [String: Any],
               let primary = bundleIcons["CFBundlePrimaryIcon"] as? [String: Any],
               let iconFiles = primary["CFBundleIconFiles"] as? [String] {
                let loweredPrefixes = iconFiles.map { $0.lowercased() }
                candidates = entries.filter { entry in
                    let lower = entry.lowercased()
                    guard lower.hasSuffix(".png") else { return false }
                    return loweredPrefixes.contains { lower.hasPrefix($0) }
                }
            }
        }

        let sorted = candidates.sorted { lhs, rhs in
            simulatorIconScore(filename: lhs) > simulatorIconScore(filename: rhs)
        }

        for filename in sorted {
            let fullPath = (bundlePath as NSString).appendingPathComponent(filename)
            if let image = NSImage(contentsOfFile: fullPath),
               image.isValid,
               image.size.width > 0,
               image.size.height > 0 {
                return image
            }
        }

        return nil
    }

    private nonisolated static func simulatorIconScore(filename: String) -> Int {
        let lower = filename.lowercased()
        let scale: Int
        if lower.contains("@3x") {
            scale = 3
        } else if lower.contains("@2x") {
            scale = 2
        } else {
            scale = 1
        }

        var baseSize = 40
        var digits = ""
        for ch in lower {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                if let parsed = Int(digits) {
                    baseSize = parsed
                    break
                }
                digits = ""
            }
        }
        if baseSize == 40, let parsed = Int(digits) {
            baseSize = parsed
        }

        let effectivePixels = baseSize * scale
        let deviceBonus = lower.contains("~ipad") ? 0 : 10
        return effectivePixels * 100 + deviceBonus
    }

    private nonisolated static func semanticFallback(name: String, executablePath: String?) -> CPUResolvedIcon {
        let lowerName = normalizedRuleName(name).lowercased()

        if let path = executablePath {
            if path.contains("CoreSimulator") {
                return .symbol(name: "iphone", tint: .simulator)
            }

            if path.hasPrefix("/System/")
                || path.contains("/usr/libexec/")
                || path.contains("/usr/sbin/")
                || path.hasPrefix("/sbin/") {
                return .symbol(name: "gearshape.2", tint: .systemDaemon)
            }
        }

        if simulatorProcessNames.contains(lowerName)
            || lowerName.hasPrefix("simmetal")
            || lowerName.hasPrefix("simrender") {
            return .symbol(name: "iphone", tint: .simulator)
        }

        if let path = executablePath {
            if path.hasPrefix("/opt/homebrew/")
                || path.hasPrefix("/usr/local/")
                || path.contains("/.local/")
                || path.contains("/.cargo/")
                || path.contains("/.rustup/")
                || path.contains("/.nvm/")
                || path.contains("/.bun/")
                || path.contains("/.opencode/")
                || path.contains("/.pyenv/")
                || path.contains("/.rbenv/")
                || path.contains("/.volta/")
                || path.contains("/node_modules/") {
                return .symbol(name: "terminal", tint: .cliTool)
            }
        }

        if cliToolNames.contains(lowerName) || lowerName.hasPrefix("python") {
            return .symbol(name: "terminal", tint: .cliTool)
        }

        if isLikelyDaemonName(lowerName) {
            return .symbol(name: "gearshape.2", tint: .systemDaemon)
        }

        return .symbol(name: "cpu", tint: .generic)
    }

    private nonisolated static func isLikelyDaemonName(_ lowerName: String) -> Bool {
        guard lowerName.count >= 4,
              lowerName.hasSuffix("d"),
              !lowerName.contains(" ") else {
            return false
        }
        if nonDaemonTrailingDSuffixes.contains(where: { lowerName.hasSuffix($0) }) {
            return false
        }
        return lowerName.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }
    }
}
