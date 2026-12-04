import Foundation
import Observation

/// User-facing language preference. `.system` follows macOS preferred languages
/// (resolved against the app's supported set); the others force a specific locale.
enum LanguagePreference: String, CaseIterable, Sendable {
    case system
    case zh
    case en
}

/// Resolves the active locale + resource bundle so all UI strings can be
/// re-localized without a relaunch. SwiftUI views observe this object to
/// re-render when the preference changes.
@MainActor
@Observable
final class LocalizationManager {
    static let shared = LocalizationManager()

    static let defaultsKey = "dev.bybee.AnyDoor.language"

    // A custom-installed macOS app keeps package resources in Contents/Resources.
    // Resolve that conventional location before Bundle.module: the legacy
    // SwiftPM accessor otherwise falls back to the build directory, which can
    // block behind the Documents privacy boundary after installation.
    private static let resourceBundle: Bundle = {
        let bundleURL = Bundle.main.resourceURL?
            .appendingPathComponent("AnyDoor_AnyDoor.bundle", isDirectory: true)
        if let bundleURL, let bundle = Bundle(url: bundleURL) {
            return bundle
        }
        return Bundle.module
    }()

    private let preferredLanguagesProvider: @Sendable () -> [String]
    private let defaults: UserDefaults
    private var _preference: LanguagePreference
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var cachedLocaleID: String = "en"
    @ObservationIgnored private var cachedLocale: Locale = Locale(identifier: "en")
    @ObservationIgnored private var cachedBundle: Bundle = LocalizationManager.resourceBundle
    @ObservationIgnored private var localeObserver: LocaleObserverToken?

    init(
        defaults: UserDefaults = .standard,
        preferredLanguagesProvider: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }
    ) {
        self.defaults = defaults
        self.preferredLanguagesProvider = preferredLanguagesProvider
        if let raw = defaults.string(forKey: Self.defaultsKey),
           let parsed = LanguagePreference(rawValue: raw) {
            self._preference = parsed
        } else {
            self._preference = .system
        }
        recomputeResolvedCache(bumpRevision: false)
        let observer = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemLocaleChange()
            }
        }
        self.localeObserver = LocaleObserverToken(observer: observer)
    }

    var preference: LanguagePreference {
        get { _preference }
        set {
            guard newValue != _preference else { return }
            _preference = newValue
            defaults.set(newValue.rawValue, forKey: Self.defaultsKey)
            recomputeResolvedCache(bumpRevision: true)
        }
    }

    func reloadFromDefaults() {
        let raw = defaults.string(forKey: Self.defaultsKey)
        let parsed = raw.flatMap(LanguagePreference.init(rawValue:)) ?? .system
        guard parsed != _preference else { return }
        _preference = parsed
        recomputeResolvedCache(bumpRevision: true)
    }

    var effectiveLocale: Locale {
        _ = revision
        return cachedLocale
    }

    var bundle: Bundle {
        _ = revision
        return cachedBundle
    }

    private func handleSystemLocaleChange() {
        guard _preference == .system else { return }
        let nextID = resolvedLocaleIdentifier()
        guard nextID != cachedLocaleID else { return }
        recomputeResolvedCache(bumpRevision: true)
    }

    private func recomputeResolvedCache(bumpRevision: Bool) {
        let id = resolvedLocaleIdentifier()
        cachedLocaleID = id
        cachedLocale = Locale(identifier: id)
        if let path = Self.resourceBundle.path(forResource: id, ofType: "lproj"),
           let lprojBundle = Bundle(path: path) {
            cachedBundle = lprojBundle
        } else {
            cachedBundle = Self.resourceBundle
        }
        if bumpRevision {
            revision &+= 1
        }
    }

    private func resolvedLocaleIdentifier() -> String {
        switch _preference {
        case .zh: return "zh-Hans"
        case .en: return "en"
        case .system:
            for code in preferredLanguagesProvider() {
                if let match = Self.matchSupportedLocale(for: code) {
                    return match
                }
            }
            return "en"
        }
    }

    private static func matchSupportedLocale(for languageCode: String) -> String? {
        let normalized = languageCode.lowercased()
        if normalized.hasPrefix("zh") { return "zh-Hans" }
        if normalized.hasPrefix("en") { return "en" }
        return nil
    }
}

private final class LocaleObserverToken: @unchecked Sendable {
    private let observer: NSObjectProtocol

    init(observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NotificationCenter.default.removeObserver(observer)
    }
}
