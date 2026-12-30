import AppKit
import PluginInterface
import SwiftData
import SwiftUI

@MainActor
public final class LaunchdNativePlugin: NativePlugin {
    nonisolated public static let pluginID = NativePluginID(rawValue: "launchd")

    public let id = LaunchdNativePlugin.pluginID

    private let hostContext: PluginHostContext
    private let store: LaunchdStore
    private let jobRowSource: LaunchdJobRowSource
    private var activePageContext: PluginPalettePageContext?

    public convenience init(host: any PluginHostServices) {
        let hostContext = PluginHostContext(services: host)
        let store = LaunchdStore(hostContext: hostContext)
        self.init(hostContext: hostContext, store: store)
    }

    init(hostContext: PluginHostContext, store: LaunchdStore) {
        self.hostContext = hostContext
        self.store = store
        self.jobRowSource = LaunchdJobRowSource(host: hostContext, store: store)
    }

    public var localizedName: String { L(hostContext, .pluginName) }

    public var localizedDescription: String { L(hostContext, .pluginDescription) }

    public var localizedUninstallImpact: String? { L(hostContext, .pluginUninstallImpact) }

    public let claimedCommands: Set<BuiltinItem> = [.launchdManager]

    public let providers: [any BuiltinProvider] = []

    public let palettePageParents: Set<BuiltinItem> = [.launchdManager]

    public var paletteRowSources: [any PluginRowSource] { [jobRowSource] }

    public func palettePage(for parent: BuiltinItem, route: String?) -> PluginPalettePage? {
        guard parent == .launchdManager else { return nil }
        let store = self.store
        let hostContext = self.hostContext
        return PluginPalettePage(
            preferredSize: CGSize(width: 900, height: 560),
            makeContent: { [weak self] context in
                self?.activePageContext = context
                return AnyView(
                    LaunchdPalettePageView(store: store, pageContext: context)
                        .pluginHostContext(hostContext)
                )
            },
            handleKeyDown: { [weak self] keyCode, modifiers, characters, isComposing in
                guard let context = self?.activePageContext else { return false }
                return store.handleKeyDown(
                    keyCode: keyCode,
                    modifiers: modifiers,
                    characters: characters,
                    isComposing: isComposing,
                    context: context
                )
            },
            onAppear: {
                store.handlePageAppear(route: route)
                await store.refresh(force: true)
            },
            onDisappear: { [weak self] in
                store.handlePageDisappear()
                self?.activePageContext = nil
            }
        )
    }

    public func palettePageSubtitle(for parent: BuiltinItem) -> String? {
        guard parent == .launchdManager else { return nil }
        guard store.hasLoadedOnce || !store.jobs.isEmpty else {
            return L(hostContext, .commandPaletteEntrySubtitle)
        }
        let running = store.runningCount
        let broken = store.brokenCount
        if broken > 0 {
            return "\(L(hostContext, .popoverSummaryRunning, running)) · \(L(hostContext, .popoverSummaryBroken, broken))"
        }
        let scheduled = store.scheduledCount
        if scheduled > 0 {
            return "\(L(hostContext, .popoverSummaryRunning, running)) · \(L(hostContext, .popoverSummaryScheduled, scheduled))"
        }
        return L(hostContext, .popoverSummaryRunning, running)
    }

    public func panelRowBadge(for command: BuiltinItem) -> PluginPanelBadge? {
        guard command == .launchdManager else { return nil }
        store.refreshIfStale()
        let broken = store.brokenCount
        guard broken > 0 else { return nil }
        return PluginPanelBadge(text: "\(broken)", tone: .critical)
    }

    public func panelPopover(for command: BuiltinItem) -> PluginPanelPopover? {
        guard command == .launchdManager else { return nil }
        let store = self.store
        let hostContext = self.hostContext
        return PluginPanelPopover(
            needsKeyFocus: false,
            makeContent: { context in
                AnyView(
                    LaunchdPopoverView(store: store, context: context)
                        .pluginHostContext(hostContext)
                )
            },
            refresh: {
                await store.refresh(force: true)
            }
        )
    }

    public nonisolated static var modelSchemaTypes: [any PersistentModel.Type] { [] }

    public nonisolated static var syncedDefaults: [PluginSyncedDefault] {
        [PluginSyncedDefault(key: LaunchdPinStore.defaultsKey, type: .stringArray)]
    }

    public func hasUsageTrace(in context: ModelContext) throws -> Bool {
        false
    }

    public func activate() {
        store.activate()
    }

    public func deactivate() async throws {
        await store.deactivate()
    }

    public func reconcileAfterImport() {
        store.reconcileAfterImport()
    }
}
