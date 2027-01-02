import PluginInterface

enum PanelSection: CaseIterable, Hashable, Sendable {
    case session
    case quickToggles
    case brightness
    case desktop
    case capture
    case recognition
    case clipboard
    case power
    case maintenance
    case tools

    static let commandRows: [[PanelSection]] = [
        [.capture], [.recognition], [.clipboard, .power], [.maintenance], [.tools],
    ]

    var readingPriority: Double {
        -Double(Self.allCases.firstIndex(of: self) ?? 0)
    }

    var titleKey: L10n.Key {
        switch self {
        case .session:      return .panelSectionSession
        case .quickToggles: return .panelSectionQuickToggles
        case .brightness:   return .panelSectionBrightness
        case .desktop:      return .panelSectionDesktop
        case .capture:      return .panelSectionCapture
        case .recognition:  return .panelSectionRecognition
        case .clipboard:    return .panelSectionClipboard
        case .power:        return .panelSectionPower
        case .maintenance:  return .panelSectionMaintenance
        case .tools:        return .panelSectionTools
        }
    }
}

struct PanelLayout {
    struct Block: Identifiable {
        let section: PanelSection
        let entries: [PanelEntry]
        let columns: Int

        var id: PanelSection { section }
    }

    static let columns = 6

    private let entriesBySection: [PanelSection: [PanelEntry]]

    init(entries: [PanelEntry]) {
        entriesBySection = entries.filter(\.isVisible).groupedByPanelSection()
    }

    var isEmpty: Bool { entriesBySection.isEmpty }

    func entries(in section: PanelSection) -> [PanelEntry] {
        entriesBySection[section] ?? []
    }

    var commandRows: [[Block]] {
        PanelSection.commandRows.flatMap { sections -> [[Block]] in
            let filled = sections.filter { !entries(in: $0).isEmpty }
            let shared = Self.columns / max(filled.count, 1)
            if filled.count > 1, filled.allSatisfy({ entries(in: $0).count <= shared }) {
                return [filled.map { Block(section: $0, entries: entries(in: $0), columns: shared) }]
            }
            return filled.map { [Block(section: $0, entries: entries(in: $0), columns: Self.columns)] }
        }
    }
}

extension [PanelEntry] {
    func groupedByPanelSection() -> [PanelSection: [PanelEntry]] {
        reduce(into: [:]) { result, entry in
            guard let section = entry.builtinItem?.panelSection else { return }
            result[section, default: []].append(entry)
        }
    }
}

extension PanelEntry {
    var builtinItem: BuiltinItem? {
        guard case let .builtin(item) = source else { return nil }
        return item
    }
}

extension BuiltinItem {
    var panelSection: PanelSection? {
        switch self {
        case .keepAwake, .scheduledShutdown, .keyboardLock:
            return .session
        case .darkMode, .muteAudio, .microphoneMute, .clipboardMonitoring:
            return .quickToggles
        case .brightness:
            return .brightness
        case .hideDesktopIcons, .showHiddenFiles, .hideDock, .autoHideMenuBar:
            return .desktop
        case .screenshot, .captureWindow, .captureFullscreen, .captureTimer,
             .captureScrolling, .recordScreen:
            return .capture
        case .ocr, .qrcode, .pickColor, .translate, .screenshotTranslate, .translateSelection:
            return .recognition
        case .clipboardWall, .clearClipboard, .imageConversion:
            return .clipboard
        case .lockScreen, .displaySleep, .systemSleep:
            return .power
        case .clearNotifications, .emptyTrash, .flushDNS, .restartFinder, .restartDock,
             .restartMenuBar:
            return .maintenance
        case .appShortcuts, .windowLayout, .portManager, .cpuControl, .hostsManager,
             .launchdManager, .bluetoothBattery:
            return .tools
        case .brightnessUp, .brightnessDown,
             .windowLeftHalf, .windowRightHalf, .windowMaximize, .windowCenter,
             .windowTopHalf, .windowBottomHalf,
             .windowTopLeftQuarter, .windowTopRightQuarter,
             .windowBottomLeftQuarter, .windowBottomRightQuarter,
             .windowLeftThird, .windowCenterThird, .windowRightThird,
             .windowLeftTwoThirds, .windowRightTwoThirds,
             .windowMoveNextDisplay, .windowMovePreviousDisplay:
            return nil
        }
    }

    var panelLabelKey: L10n.Key {
        switch self {
        case .scheduledShutdown:  return .panelLabelScheduledShutdown
        case .screenshot:         return .panelLabelScreenshot
        case .captureWindow:      return .panelLabelCaptureWindow
        case .captureFullscreen:  return .panelLabelCaptureFullscreen
        case .captureTimer:       return .panelLabelCaptureTimer
        case .captureScrolling:   return .panelLabelCaptureScrolling
        case .recordScreen:       return .panelLabelRecordScreen
        case .ocr:                return .panelLabelOCR
        case .qrcode:             return .panelLabelQRCode
        case .pickColor:          return .panelLabelPickColor
        case .translateSelection: return .panelLabelTranslateSelection
        case .clearClipboard:     return .panelLabelClearClipboard
        case .imageConversion:    return .panelLabelImageConversion
        case .lockScreen:         return .panelLabelLockScreen
        case .displaySleep:       return .panelLabelDisplaySleep
        case .systemSleep:        return .panelLabelSystemSleep
        case .clearNotifications: return .panelLabelClearNotifications
        case .appShortcuts:       return .panelLabelAppShortcuts
        case .portManager:        return .panelLabelPortManager
        case .cpuControl:         return .panelLabelCPUControl
        case .bluetoothBattery:   return .panelLabelBluetoothBattery
        case .windowLayout:       return .panelLabelWindowLayout
        case .hostsManager:       return .panelLabelHostsManager
        case .launchdManager:     return .panelLabelLaunchdManager
        default:                  return titleKey
        }
    }

    var recentLabelKey: L10n.Key {
        switch self {
        case .screenshot, .captureWindow, .captureFullscreen, .captureTimer, .captureScrolling,
             .ocr, .pickColor, .clearClipboard, .windowLayout:
            return titleKey
        default:
            return panelLabelKey
        }
    }
}
