import Foundation
import PluginInterface

/// One registered command-palette option parent: a builtin that drills into a
/// second-level option list instead of acting directly.
struct CommandPaletteOptionParent {
    /// Whether `collectSections` lists the parent as a root command row.
    /// Consulted only for submenu/brightnessControl-kind parents — toggle and
    /// action parents are already listed by their own kind. (Brightness
    /// answers false without an external DDC display.)
    let listsAtRoot: @MainActor () -> Bool
    /// Builds the current second-level options, or nil when the item is not
    /// an option parent right now (brightness with no external DDC display).
    let buildOptions: @MainActor () async -> [CommandPaletteOption]?

    init(
        listsAtRoot: @escaping @MainActor () -> Bool = { false },
        buildOptions: @escaping @MainActor () async -> [CommandPaletteOption]?
    ) {
        self.listsAtRoot = listsAtRoot
        self.buildOptions = buildOptions
    }
}

struct CommandPalettePageParent {
    let subtitle: @MainActor () -> String?
    let buildPage: @MainActor (_ route: String?) -> PluginPalettePage?

    init(
        subtitle: @escaping @MainActor () -> String? = { nil },
        buildPage: @escaping @MainActor (_ route: String?) -> PluginPalettePage?
    ) {
        self.subtitle = subtitle
        self.buildPage = buildPage
    }
}

/// The command palette's generic extension points (ADR-0007): the
/// option-parent table and the plugin row sources. Any owner — the Core
/// today, an installed Native Plugin later — declares its parents and row
/// sources here; the palette's control flow (the commit-intent classifier,
/// the state's section assembly, and the window controller) reads only this
/// registry and never names a feature.
@MainActor
final class CommandPaletteExtensions {
    /// The production registry, pre-loaded with the Core's declarations
    /// (see `CommandPaletteExtensions.core()` next to the option builders).
    static let shared = CommandPaletteExtensions.core()

    /// One registered root-level plugin row source paired with the raw
    /// string-catalog key of the section title its rows appear under
    /// (hosts profiles today).
    struct RowSourceRegistration {
        let key: PluginRowSourceKey
        let sectionTitleKey: String
        let matchesSectionTitleAtRoot: Bool
        let source: any PluginRowSource

        init(
            key: PluginRowSourceKey,
            sectionTitleKey: String,
            matchesSectionTitleAtRoot: Bool = true,
            source: any PluginRowSource
        ) {
            self.key = key
            self.sectionTitleKey = sectionTitleKey
            self.matchesSectionTitleAtRoot = matchesSectionTitleAtRoot
            self.source = source
        }
    }

    private var optionParents: [BuiltinItem: CommandPaletteOptionParent] = [:]
    private var pageParents: [BuiltinItem: CommandPalettePageParent] = [:]
    private(set) var rowSources: [RowSourceRegistration] = []
    private(set) var revision: UInt64 = 0

    func registerOptionParent(for item: BuiltinItem, _ parent: CommandPaletteOptionParent) {
        optionParents[item] = parent
        revision &+= 1
    }

    func unregisterOptionParent(for item: BuiltinItem) {
        guard optionParents.removeValue(forKey: item) != nil else { return }
        revision &+= 1
    }

    func registerPageParent(for item: BuiltinItem, _ parent: CommandPalettePageParent) {
        pageParents[item] = parent
        revision &+= 1
    }

    func unregisterPageParent(for item: BuiltinItem) {
        guard pageParents.removeValue(forKey: item) != nil else { return }
        revision &+= 1
    }

    func isPageParent(_ item: BuiltinItem) -> Bool {
        pageParents[item] != nil
    }

    func page(for item: BuiltinItem, route: String? = nil) -> PluginPalettePage? {
        pageParents[item]?.buildPage(route)
    }

    func pageSubtitle(for item: BuiltinItem) -> String? {
        pageParents[item]?.subtitle()
    }

    /// Items that drill into a second level instead of acting directly.
    func isOptionParent(_ item: BuiltinItem) -> Bool {
        optionParents[item] != nil
    }

    /// Whether the palette should list `item` as a root row. Only consulted
    /// for submenu/brightnessControl kinds — see `CommandPaletteOptionParent`.
    func listsAtRoot(_ item: BuiltinItem) -> Bool {
        (optionParents[item]?.listsAtRoot() ?? false) || pageParents[item] != nil
    }

    /// Options for an option-bearing builtin, or nil when it is not
    /// registered or has no options right now.
    func options(for item: BuiltinItem) async -> [CommandPaletteOption]? {
        guard let parent = optionParents[item] else { return nil }
        return await parent.buildOptions()
    }

    // MARK: - Plugin row sources

    /// Registers a root-level row source; its rows surface in a section
    /// titled by the source's `sectionTitleKey` when they match the query.
    /// Re-registering the same plugin-local source replaces the previous
    /// registration without affecting another plugin using the same local id.
    func registerRowSource(_ source: any PluginRowSource, ownerID: NativePluginID) {
        let key = PluginRowSourceKey(pluginID: ownerID, localID: source.id)
        rowSources.removeAll { $0.key == key }
        rowSources.append(
            RowSourceRegistration(
                key: key,
                sectionTitleKey: source.sectionTitleKey,
                matchesSectionTitleAtRoot: source.matchesSectionTitleAtRoot,
                source: source
            )
        )
        revision &+= 1
    }

    func unregisterRowSource(key: PluginRowSourceKey) {
        let before = rowSources.count
        rowSources.removeAll { $0.key == key }
        if rowSources.count != before {
            revision &+= 1
        }
    }

    /// The source owning `key`, used to perform a committed plugin row.
    func rowSource(for key: PluginRowSourceKey) -> (any PluginRowSource)? {
        rowSources.first { $0.key == key }?.source
    }

    // MARK: - Plugin contributions (one registration unit per plugin)

    /// Registers everything a freshly installed Native Plugin contributes to
    /// the palette: its option parents (each mapped through the generic
    /// descriptor → option bridge, committing back via
    /// `performPaletteOption`) and its row sources. Plugin option parents
    /// always list at the root — a toggle/action parent is already listed by
    /// its own kind, and a submenu parent has no other way in.
    func registerContributions(of plugin: any NativePlugin) {
        for parent in plugin.paletteOptionParents {
            registerOptionParent(for: parent, CommandPaletteOptionParent(
                listsAtRoot: { true },
                buildOptions: {
                    await plugin.paletteOptions(for: parent).map { descriptor in
                        CommandPaletteOption(
                            id: descriptor.id,
                            title: descriptor.title,
                            subtitle: descriptor.subtitle,
                            symbol: descriptor.symbol,
                            isChecked: descriptor.isChecked,
                            actionLabel: descriptor.actionLabel,
                            staysOpen: descriptor.commit == .stayOpen,
                            footerShortcut: descriptor.footerShortcut,
                            perform: { await plugin.performPaletteOption(parent: parent, id: descriptor.id) }
                        )
                    }
                }
            ))
        }
        for parent in plugin.palettePageParents {
            registerPageParent(for: parent, CommandPalettePageParent(
                subtitle: { plugin.palettePageSubtitle(for: parent) },
                buildPage: { route in
                    plugin.palettePage(for: parent, route: route)
                }
            ))
        }
        for source in plugin.paletteRowSources {
            registerRowSource(source, ownerID: plugin.id)
        }
    }

    /// Drops every palette contribution of an uninstalled Native Plugin.
    func unregisterContributions(of plugin: any NativePlugin) {
        for parent in plugin.paletteOptionParents {
            unregisterOptionParent(for: parent)
        }
        for parent in plugin.palettePageParents {
            unregisterPageParent(for: parent)
        }
        for source in plugin.paletteRowSources {
            unregisterRowSource(
                key: PluginRowSourceKey(pluginID: plugin.id, localID: source.id)
            )
        }
    }
}
