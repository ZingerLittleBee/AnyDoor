import PluginInterface

/// Core-side presentation and integration of the shared command catalog.
///
/// `BuiltinItem` itself lives in the lean `PluginInterface` target
/// (ADR-0006); members that pull in app subsystems — the L10n string catalog,
/// clipboard-history kinds, AppKit sound playback — stay here so the
/// interface target never depends on them.
extension BuiltinItem {
    var titleKey: L10n.Key {
        switch self {
        case .appShortcuts:      return .builtinAppShortcuts
        case .keepAwake:         return .builtinKeepAwake
        case .muteAudio:         return .builtinMuteAudio
        case .microphoneMute:    return .builtinMicrophoneMute
        case .hideDesktopIcons:  return .builtinHideDesktopIcons
        case .showHiddenFiles:   return .builtinShowHiddenFiles
        case .darkMode:          return .builtinDarkMode
        case .lockScreen:        return .builtinLockScreen
        case .emptyTrash:        return .builtinEmptyTrash
        case .screenshot:        return .builtinScreenshot
        case .captureWindow:     return .builtinCaptureWindow
        case .captureFullscreen: return .builtinCaptureFullscreen
        case .captureTimer:      return .builtinCaptureTimer
        case .recordScreen:      return .builtinRecordScreen
        case .captureScrolling:  return .builtinCaptureScrolling
        case .clearClipboard:    return .builtinClearClipboard
        case .ocr:               return .builtinOCR
        case .pickColor:         return .builtinPickColor
        case .clipboardWall:     return .builtinClipboardWall
        case .clipboardMonitoring: return .builtinClipboardMonitoring
        case .displaySleep:      return .builtinDisplaySleep
        case .systemSleep:       return .builtinSystemSleep
        case .scheduledShutdown: return .builtinScheduledShutdown
        case .hideDock:          return .builtinHideDock
        case .autoHideMenuBar:   return .builtinAutoHideMenuBar
        case .restartFinder:     return .builtinRestartFinder
        case .restartDock:       return .builtinRestartDock
        case .restartMenuBar:    return .builtinRestartMenuBar
        case .flushDNS:          return .builtinFlushDNS
        case .clearNotifications: return .builtinClearNotifications
        case .keyboardLock:      return .builtinKeyboardLock
        case .portManager:       return .builtinPortManager
        case .cpuControl:        return .builtinCPUControl
        case .qrcode:            return .builtinQRCode
        case .brightness:        return .builtinBrightness
        case .brightnessUp:      return .builtinBrightnessUp
        case .brightnessDown:    return .builtinBrightnessDown
        case .windowLeftHalf:    return .builtinWindowLeftHalf
        case .windowRightHalf:   return .builtinWindowRightHalf
        case .windowMaximize:    return .builtinWindowMaximize
        case .windowCenter:      return .builtinWindowCenter
        case .windowTopHalf:            return .builtinWindowTopHalf
        case .windowBottomHalf:         return .builtinWindowBottomHalf
        case .windowTopLeftQuarter:     return .builtinWindowTopLeftQuarter
        case .windowTopRightQuarter:    return .builtinWindowTopRightQuarter
        case .windowBottomLeftQuarter:  return .builtinWindowBottomLeftQuarter
        case .windowBottomRightQuarter: return .builtinWindowBottomRightQuarter
        case .windowLeftThird:          return .builtinWindowLeftThird
        case .windowCenterThird:        return .builtinWindowCenterThird
        case .windowRightThird:         return .builtinWindowRightThird
        case .windowLeftTwoThirds:      return .builtinWindowLeftTwoThirds
        case .windowRightTwoThirds:     return .builtinWindowRightTwoThirds
        case .windowMoveNextDisplay:    return .builtinWindowMoveNextDisplay
        case .windowMovePreviousDisplay: return .builtinWindowMovePreviousDisplay
        case .windowLayout:      return .builtinWindowLayout
        case .hostsManager:      return .builtinHostsManager
        case .launchdManager:    return .builtinLaunchdManager
        case .bluetoothBattery:  return .builtinBluetoothBattery
        case .translate:           return .builtinTranslate
        case .screenshotTranslate: return .builtinScreenshotTranslate
        case .translateSelection:  return .builtinTranslateSelection
        case .imageConversion:     return .builtinImageConversion
        }
    }

    /// Extra command-palette search terms in both app languages, so either UI
    /// finds a command by the names people type for it. They are match data,
    /// not catalog copy: never shown, and matched only where the query starts
    /// a term or one of its words. A hit ranks `.other`, below any exact or
    /// prefix title hit; section and display order break its tie with title
    /// substring hits (`CommandPaletteQueryMatch`). Keep each list to names
    /// the command's title lacks in at least one app language.
    var paletteAliases: [String] {
        switch self {
        case .screenshot:   return ["capture", "screenshot", "region", "截图", "截屏", "区域截图"]
        case .ocr:          return ["OCR"]
        case .recordScreen: return ["screen recording", "录屏"]
        case .captureTimer: return ["timer", "延时"]
        case .qrcode:       return ["scan", "QR", "扫描", "二维码"]
        case .keepAwake:      return ["keep awake", "保持唤醒"]
        case .cpuControl:     return ["cpu", "core", "cores", "throttle", "ecore", "taskpolicy", "核", "核心", "限速", "能效核", "防卡", "调度"]
        case .launchdManager: return ["launchd", "launchctl", "daemon", "agent", "plist", "cron", "服务", "定时任务", "守护进程", "后台"]
        default:              return []
        }
    }

    /// The clipboard history bucket this built-in writes into, if any.
    /// Non-history items (toggles, submenus, system actions) return nil.
    var historyKind: ClipboardHistoryKind? {
        switch self {
        case .ocr: return .ocr
        case .pickColor: return .color
        case .qrcode: return .qrcode
        case .screenshot: return .screenshot
        case .captureWindow, .captureFullscreen, .captureTimer: return .screenshot
        default: return nil
        }
    }

    /// Optional auditory feedback played the moment the user activates this item.
    /// Lock screen is intentionally silent: macOS transitions to the login window
    /// immediately and the system already provides its own auditory transition.
    var feedbackSound: SystemSound? {
        switch self {
        case .emptyTrash: return .emptyTrash
        default: return nil
        }
    }
}
