import AppKit
import PluginInterface
import SwiftUI

enum L10n {
    enum Key: String, CaseIterable, Sendable {
        case pluginName = "plugin.launchd.name"
        case pluginDescription = "plugin.launchd.description"
        case pluginUninstallImpact = "plugin.launchd.uninstallImpact"

        case commandPaletteSectionLaunchd = "commandPalette.section.launchd"
        case commandPaletteActionInspect = "commandPalette.launchd.action.inspect"
        case commandPaletteEntrySubtitle = "commandPalette.launchd.entry.subtitle"

        case breadcrumbRoot = "launchd.breadcrumb.root"
        case pageTitle = "launchd.page.title"
        case searchPlaceholder = "launchd.search.placeholder"
        case searchPrefixHint = "launchd.search.prefixHint"
        case resultsCount = "launchd.search.resultsCount"
        case refreshHelp = "launchd.action.refreshHelp"
        case clearFilters = "launchd.action.clearFilters"

        case filterAll = "launchd.filter.all"
        case filterBroken = "launchd.filter.broken"
        case filterRunning = "launchd.filter.running"
        case filterScheduled = "launchd.filter.scheduled"
        case filterUserAgents = "launchd.filter.userAgents"
        case filterSystemDaemons = "launchd.filter.systemDaemons"

        case sectionNeedsAttention = "launchd.section.needsAttention"
        case sectionPinned = "launchd.section.pinned"
        case sectionRunning = "launchd.section.running"
        case sectionScheduledAndIdle = "launchd.section.scheduledAndIdle"
        case sectionDisabledAndUnloaded = "launchd.section.disabledAndUnloaded"
        case sectionAppleSystem = "launchd.section.appleSystem"

        case domainUserAgent = "launchd.domain.userAgent"
        case domainGlobalAgent = "launchd.domain.globalAgent"
        case domainSystemDaemon = "launchd.domain.systemDaemon"
        case domainAppleSystem = "launchd.domain.appleSystem"

        case privilegeUser = "launchd.privilege.user"
        case privilegeAdmin = "launchd.privilege.admin"
        case privilegeSipReadOnly = "launchd.privilege.sipReadOnly"

        case statusRunning = "launchd.status.running"
        case statusScheduled = "launchd.status.scheduled"
        case statusIdle = "launchd.status.idle"
        case statusError = "launchd.status.error"
        case statusDisabled = "launchd.status.disabled"
        case statusUnloaded = "launchd.status.unloaded"

        case scheduleKeepAlive = "launchd.schedule.keepAlive"
        case scheduleOnDemand = "launchd.schedule.onDemand"
        case scheduleEverySeconds = "launchd.schedule.everySeconds"
        case scheduleEveryMinutes = "launchd.schedule.everyMinutes"
        case scheduleEveryHours = "launchd.schedule.everyHours"
        case scheduleWatchPaths = "launchd.schedule.watchPaths"
        case scheduleCalendar = "launchd.schedule.calendar"
        case scheduleDailyAt = "launchd.schedule.dailyAt"
        case scheduleWeeklyAt = "launchd.schedule.weeklyAt"

        case emptyListTitle = "launchd.empty.listTitle"
        case emptyListSubtitle = "launchd.empty.listSubtitle"
        case emptySelection = "launchd.empty.selection"
        case loadingServices = "launchd.loading.services"

        case previewSipTitle = "launchd.preview.sipTitle"
        case previewSipBody = "launchd.preview.sipBody"
        case previewMetaSchedule = "launchd.preview.meta.schedule"
        case previewMetaNextRun = "launchd.preview.meta.nextRun"
        case previewMetaPidExit = "launchd.preview.meta.pidExit"
        case previewMetaOwnerMode = "launchd.preview.meta.ownerMode"
        case previewExecutable = "launchd.preview.executable"
        case previewRecentLogs = "launchd.preview.recentLogs"
        case previewFullLogsButton = "launchd.preview.fullLogsButton"
        case previewNoLogs = "launchd.preview.noLogs"
        case previewCommand = "launchd.preview.command"
        case previewExitLabel = "launchd.preview.exitLabel"
        case previewPidLabel = "launchd.preview.pidLabel"
        case previewFixNow = "launchd.preview.fixNow"
        case previewCopyCliFix = "launchd.preview.copyCliFix"

        case diagnosticExit127 = "launchd.diag.exit127"
        case diagnosticExit126 = "launchd.diag.exit126"
        case diagnosticExit78 = "launchd.diag.exit78"
        case diagnosticBadPlistPerms = "launchd.diag.badPlistPerms"
        case diagnosticInvalidPlist = "launchd.diag.invalidPlistSyntax"
        case diagnosticExitNonZero = "launchd.diag.exitNonZero"
        case diagnosticHealthyTitle = "launchd.diagnostic.healthyTitle"
        case diagnosticHealthyBody = "launchd.diagnostic.healthyBody"

        case templateScheduledScript = "launchd.template.scheduledScript"
        case templateScheduledScriptSubtitle = "launchd.template.scheduledScript.subtitle"
        case templateAlwaysOnDaemon = "launchd.template.alwaysOnDaemon"
        case templateAlwaysOnDaemonSubtitle = "launchd.template.alwaysOnDaemon.subtitle"
        case templateFolderWatcher = "launchd.template.folderWatcher"
        case templateFolderWatcherSubtitle = "launchd.template.folderWatcher.subtitle"
        case templateLoginStartup = "launchd.template.loginStartup"
        case templateLoginStartupSubtitle = "launchd.template.loginStartup.subtitle"
        case templateCustomPlist = "launchd.template.customPlist"
        case templateCustomPlistSubtitle = "launchd.template.customPlist.subtitle"

        case footerNewJob = "launchd.footer.newJob"
        case footerInspectDetail = "launchd.footer.inspectDetail"
        case footerRunNow = "launchd.footer.runNow"
        case footerActions = "launchd.footer.actions"

        case detailBackToList = "launchd.detail.backToList"
        case detailTabPlist = "launchd.detail.tab.plist"
        case detailTabLogs = "launchd.detail.tab.logs"
        case detailTabEnvDiagnostics = "launchd.detail.tab.envDiagnostics"
        case detailCopyPrint = "launchd.detail.copyPrint"
        case detailLintValid = "launchd.detail.lint.valid"
        case detailLintInvalid = "launchd.detail.lint.invalid"
        case detailLintValidating = "launchd.detail.lint.validating"
        case detailCopyXml = "launchd.detail.copyXml"
        case detailRevert = "launchd.detail.revert"
        case detailApplyReload = "launchd.detail.applyReload"
        case detailReadOnlyHint = "launchd.detail.readOnlyHint"
        case detailLogsAll = "launchd.detail.logs.all"
        case detailLogsStdout = "launchd.detail.logs.stdout"
        case detailLogsStderr = "launchd.detail.logs.stderr"
        case detailLogsFilterPlaceholder = "launchd.detail.logs.filterPlaceholder"
        case detailLogsLiveStream = "launchd.detail.logs.liveStream"
        case detailLogsStreaming = "launchd.detail.logs.streaming"
        case detailLogsCopy = "launchd.detail.logs.copy"
        case detailLogsEmpty = "launchd.detail.logs.empty"
        case detailRuntimeMetadata = "launchd.detail.runtimeMetadata"
        case detailEnvVariables = "launchd.detail.envVariables"
        case detailEnvEmpty = "launchd.detail.envEmpty"
        case detailMetaLabel = "launchd.detail.meta.label"
        case detailMetaDomainTarget = "launchd.detail.meta.domainTarget"
        case detailMetaPlistPath = "launchd.detail.meta.plistPath"
        case detailMetaOwnerPerms = "launchd.detail.meta.ownerPerms"
        case detailMetaRuntimeState = "launchd.detail.meta.runtimeState"
        case detailMetaBlameReason = "launchd.detail.meta.blameReason"
        case detailMetaSpawnCount = "launchd.detail.meta.spawnCount"
        case detailMetaWorkingDir = "launchd.detail.meta.workingDir"
        case detailMetaProgramArgs = "launchd.detail.meta.programArgs"
        case detailMetaStdoutPath = "launchd.detail.meta.stdoutPath"
        case detailMetaStderrPath = "launchd.detail.meta.stderrPath"

        case quickCreateTitle = "launchd.quickCreate.title"
        case quickCreateInputPlaceholder = "launchd.quickCreate.inputPlaceholder"
        case quickCreateExamplesLabel = "launchd.quickCreate.examplesLabel"
        case quickCreateParsedTriggers = "launchd.quickCreate.parsedTriggers"
        case quickCreateTargetDomain = "launchd.quickCreate.targetDomain"
        case quickCreateDomainUser = "launchd.quickCreate.domain.user"
        case quickCreateDomainDaemon = "launchd.quickCreate.domain.daemon"
        case quickCreateDisplayName = "launchd.quickCreate.displayName"
        case quickCreateServiceLabel = "launchd.quickCreate.serviceLabel"
        case quickCreateTemplates = "launchd.quickCreate.templates"
        case quickCreateCommandPreview = "launchd.quickCreate.commandPreview"
        case quickCreateGeneratedXml = "launchd.quickCreate.generatedXml"
        case quickCreateSubmit = "launchd.quickCreate.submit"
        case quickCreateCancel = "launchd.quickCreate.cancel"
        case quickCreateRunAtLoad = "launchd.quickCreate.badge.runAtLoad"
        case quickCreateKeepAlive = "launchd.quickCreate.badge.keepAlive"
        case quickCreateExample1 = "launchd.quickCreate.example1"
        case quickCreateExample2 = "launchd.quickCreate.example2"
        case quickCreateExample3 = "launchd.quickCreate.example3"

        case actionMenuPlaceholder = "launchd.actionMenu.placeholder"
        case actionMenuEmpty = "launchd.actionMenu.empty"
        case actionApplyFix = "launchd.action.applyFix"
        case actionKickstart = "launchd.action.kickstart"
        case actionLoad = "launchd.action.load"
        case actionUnload = "launchd.action.unload"
        case actionEnable = "launchd.action.enable"
        case actionDisable = "launchd.action.disable"
        case actionKillTerm = "launchd.action.killTerm"
        case actionPin = "launchd.action.pin"
        case actionUnpin = "launchd.action.unpin"
        case actionViewLogs = "launchd.action.viewLogs"
        case actionViewPlist = "launchd.action.viewPlist"
        case actionCopyCommand = "launchd.action.copyCommand"
        case actionRevealInFinder = "launchd.action.revealInFinder"
        case actionDeletePlist = "launchd.action.deletePlist"
        case actionCopy = "launchd.action.copy"

        case confirmCancel = "launchd.confirm.cancel"
        case confirmProceed = "launchd.confirm.proceed"
        case confirmUnloadTitle = "launchd.confirm.unload.title"
        case confirmUnloadMessage = "launchd.confirm.unload.message"
        case confirmUnloadButton = "launchd.confirm.unload.button"
        case confirmKillTitle = "launchd.confirm.kill.title"
        case confirmKillMessage = "launchd.confirm.kill.message"
        case confirmKillButton = "launchd.confirm.kill.button"
        case confirmDeleteTitle = "launchd.confirm.delete.title"
        case confirmDeleteMessage = "launchd.confirm.delete.message"
        case confirmDeleteButton = "launchd.confirm.delete.button"
        case confirmAdminTitle = "launchd.confirm.admin.title"
        case confirmAdminMessage = "launchd.confirm.admin.message"
        case confirmAdminButton = "launchd.confirm.admin.button"

        case popoverTitle = "launchd.popover.title"
        case popoverSummaryRunning = "launchd.popover.summary.running"
        case popoverSummaryBroken = "launchd.popover.summary.broken"
        case popoverSummaryScheduled = "launchd.popover.summary.scheduled"
        case popoverBrokenHeader = "launchd.popover.brokenHeader"
        case popoverMoreBroken = "launchd.popover.moreBroken"
        case popoverPinnedHeader = "launchd.popover.pinnedHeader"
        case popoverPinnedEmptyTitle = "launchd.popover.pinnedEmpty.title"
        case popoverPinnedEmptySubtitle = "launchd.popover.pinnedEmpty.subtitle"
        case popoverOpenPalette = "launchd.popover.openPalette"
        case popoverNewTask = "launchd.popover.newTask"
        case popoverKickstartHelp = "launchd.popover.kickstartHelp"
        case popoverToggleLoadHelp = "launchd.popover.toggleLoadHelp"

        case toastCopied = "launchd.toast.copied"
        case toastBootstrapped = "launchd.toast.bootstrapped"
        case toastBootedOut = "launchd.toast.bootedOut"
        case toastKickstarted = "launchd.toast.kickstarted"
        case toastEnabled = "launchd.toast.enabled"
        case toastDisabled = "launchd.toast.disabled"
        case toastSignalSent = "launchd.toast.signalSent"
        case toastPlistSaved = "launchd.toast.plistSaved"
        case toastJobCreated = "launchd.toast.jobCreated"
        case toastJobDeleted = "launchd.toast.jobDeleted"
        case toastFixApplied = "launchd.toast.fixApplied"
        case toastPinned = "launchd.toast.pinned"
        case toastUnpinned = "launchd.toast.unpinned"

        case errorSipProtected = "launchd.error.sipProtected"
        case errorInvalidPlist = "launchd.error.invalidPlist"
        case errorCommandFailed = "launchd.error.commandFailed"
        case errorAdminCancelled = "launchd.error.adminCancelled"
        case errorFileWriteFailed = "launchd.error.fileWriteFailed"
        case errorUnsupportedFix = "launchd.error.unsupportedFix"
    }
}

@MainActor
func L(_ host: PluginHostContext?, _ key: L10n.Key, _ args: CVarArg...) -> String {
    host?.localizedString(key.rawValue, arguments: args) ?? key.rawValue
}

@MainActor
func LRaw(_ host: PluginHostContext?, _ rawKey: String, fallback: L10n.Key) -> String {
    if let resolved = host?.localizedString(rawKey), resolved != rawKey {
        return resolved
    }
    return L(host, fallback)
}

@MainActor
struct LocalizedText: View {
    private let key: L10n.Key

    init(_ key: L10n.Key) {
        self.key = key
    }

    var body: some View {
        PluginLocalizedText(key: key.rawValue)
    }
}

struct LaunchdDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(height: 1)
        } else {
            Divider().opacity(0.45)
        }
    }
}

struct LaunchdVerticalDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 1)
        } else {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.5))
                .frame(width: 1)
        }
    }
}

struct LaunchdKeyCap: View {
    let text: String?
    let symbol: String?
    var lit: Bool = false

    init(_ text: String, lit: Bool = false) {
        self.text = text
        self.symbol = nil
        self.lit = lit
    }

    init(symbol: String, lit: Bool = false) {
        self.text = nil
        self.symbol = symbol
        self.lit = lit
    }

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .medium))
            } else if let text {
                Text(text)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
            }
        }
        .foregroundStyle(lit ? AnyShapeStyle(Color.primary.opacity(0.92)) : AnyShapeStyle(.secondary))
        .frame(minWidth: 16, minHeight: 15)
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(lit ? 0.16 : 0.08))
        )
    }
}

extension View {
    func launchdOverlayScrollers() -> some View {
        background(LaunchdOverlayScrollerSetter())
    }
}

private struct LaunchdOverlayScrollerSetter: NSViewRepresentable {
    func makeNSView(context: Context) -> LaunchdOverlayScrollerProbe {
        LaunchdOverlayScrollerProbe()
    }

    func updateNSView(_ nsView: LaunchdOverlayScrollerProbe, context: Context) {
        nsView.applyOrRetry()
    }
}

private final class LaunchdOverlayScrollerProbe: NSView {
    private weak var cachedScrollView: NSScrollView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cachedScrollView = nil
        applyOrRetry()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        cachedScrollView = nil
        applyOrRetry()
    }

    func applyOrRetry() {
        if let scrollView = cachedScrollView,
           scrollView.window === window,
           scrollView.scrollerStyle == .overlay,
           scrollView.autohidesScrollers,
           scrollView.verticalScroller?.scrollerStyle ?? .overlay == .overlay {
            return
        }
        if applyOverlayStyle() { return }
        DispatchQueue.main.async { [weak self] in _ = self?.applyOverlayStyle() }
    }

    @discardableResult
    private func applyOverlayStyle() -> Bool {
        guard let scrollView = resolveScrollView() else { return false }
        cachedScrollView = scrollView
        if scrollView.scrollerStyle != .overlay {
            scrollView.scrollerStyle = .overlay
        }
        if !scrollView.autohidesScrollers {
            scrollView.autohidesScrollers = true
        }
        if let vertical = scrollView.verticalScroller, vertical.scrollerStyle != .overlay {
            vertical.scrollerStyle = .overlay
        }
        return true
    }

    private func resolveScrollView() -> NSScrollView? {
        if let enclosing = enclosingScrollView { return enclosing }
        var ancestor = superview
        while let current = ancestor {
            if let found = Self.firstScrollView(in: current) { return found }
            ancestor = current.superview
        }
        return nil
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        for subview in view.subviews {
            if let found = firstScrollView(in: subview) { return found }
        }
        return nil
    }
}
