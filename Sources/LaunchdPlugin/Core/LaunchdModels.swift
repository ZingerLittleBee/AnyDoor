import Foundation

public enum LaunchdDomain: String, CaseIterable, Hashable, Sendable {
    case userAgent = "user-agent"
    case globalAgent = "global-agent"
    case systemDaemon = "system-daemon"
    case appleSystem = "apple-system"

    public var requiresAdminForPlistWrite: Bool {
        switch self {
        case .userAgent: return false
        case .globalAgent, .systemDaemon, .appleSystem: return true
        }
    }

    public var requiresAdminForLifecycle: Bool {
        switch self {
        case .userAgent, .globalAgent: return false
        case .systemDaemon, .appleSystem: return true
        }
    }

    public var isReadOnly: Bool {
        self == .appleSystem
    }
}

public enum LaunchdJobStatus: String, Hashable, Sendable {
    case running
    case scheduled
    case idle
    case error
    case disabled
    case unloaded
}

public enum LaunchdScheduleKind: String, Hashable, Sendable {
    case keepAlive
    case calendar
    case interval
    case watchPaths
    case onDemand
}

public struct LaunchdCalendarInterval: Hashable, Sendable {
    public let month: Int?
    public let day: Int?
    public let weekday: Int?
    public let hour: Int?
    public let minute: Int?

    public init(
        month: Int? = nil,
        day: Int? = nil,
        weekday: Int? = nil,
        hour: Int? = nil,
        minute: Int? = nil
    ) {
        self.month = month
        self.day = day
        self.weekday = weekday
        self.hour = hour
        self.minute = minute
    }
}

public enum LaunchdDiagnosticCode: String, Hashable, Sendable {
    case exit127MissingBinary = "EXIT_127"
    case exit126NotExecutable = "EXIT_126"
    case exit78CrashLoop = "EXIT_78_CRASH_LOOP"
    case badPlistPermissions = "BAD_PLIST_PERMS"
    case invalidPlistSyntax = "INVALID_PLIST_SYNTAX"
    case exitNonZero = "EXIT_NONZERO"
}

public enum LaunchdDiagnosticFix: Hashable, Sendable {
    case chmodExecutable(path: String)
    case replaceExecutablePath(oldPath: String, newPath: String)
    case repairPlistPermissions(plistPath: String)
    case none
}

public struct LaunchdDiagnostic: Identifiable, Hashable, Sendable {
    public enum Severity: String, Hashable, Sendable {
        case error
        case warning
    }

    public let id: String
    public let code: LaunchdDiagnosticCode
    public let severity: Severity
    public let titleKey: String
    public let detail: String
    public let cliFix: String?
    public let fix: LaunchdDiagnosticFix

    public init(
        id: String,
        code: LaunchdDiagnosticCode,
        severity: Severity,
        titleKey: String,
        detail: String,
        cliFix: String?,
        fix: LaunchdDiagnosticFix
    ) {
        self.id = id
        self.code = code
        self.severity = severity
        self.titleKey = titleKey
        self.detail = detail
        self.cliFix = cliFix
        self.fix = fix
    }
}

public struct LaunchdJob: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let displayName: String
    public let vendor: String
    public let domain: LaunchdDomain
    public let domainTarget: String
    public let plistPath: String
    public let status: LaunchdJobStatus
    public let loaded: Bool
    public let enabled: Bool
    public let pid: Int32?
    public let lastExitCode: Int32?
    public let nextRunAt: Date?
    public let fileOwner: String
    public let filePermissions: String
    public let fileMode: UInt16
    public let fileOwnerUID: UInt32
    public let fileGroupGID: UInt32
    public let programArguments: [String]
    public let workingDirectory: String?
    public let runAtLoad: Bool
    public let keepAlive: Bool
    public let throttleInterval: Int?
    public let scheduleKind: LaunchdScheduleKind
    public let calendarIntervals: [LaunchdCalendarInterval]
    public let intervalSeconds: Int?
    public let watchPaths: [String]
    public let environmentVariables: [String: String]
    public let stdoutPath: String?
    public let stderrPath: String?
    public let plistParseError: String?
    public let diagnostics: [LaunchdDiagnostic]

    public init(
        id: String,
        label: String,
        displayName: String,
        vendor: String,
        domain: LaunchdDomain,
        domainTarget: String,
        plistPath: String,
        status: LaunchdJobStatus,
        loaded: Bool,
        enabled: Bool,
        pid: Int32?,
        lastExitCode: Int32?,
        nextRunAt: Date?,
        fileOwner: String,
        filePermissions: String,
        fileMode: UInt16,
        fileOwnerUID: UInt32,
        fileGroupGID: UInt32,
        programArguments: [String],
        workingDirectory: String?,
        runAtLoad: Bool,
        keepAlive: Bool,
        throttleInterval: Int?,
        scheduleKind: LaunchdScheduleKind,
        calendarIntervals: [LaunchdCalendarInterval],
        intervalSeconds: Int?,
        watchPaths: [String],
        environmentVariables: [String: String],
        stdoutPath: String?,
        stderrPath: String?,
        plistParseError: String?,
        diagnostics: [LaunchdDiagnostic]
    ) {
        self.id = id
        self.label = label
        self.displayName = displayName
        self.vendor = vendor
        self.domain = domain
        self.domainTarget = domainTarget
        self.plistPath = plistPath
        self.status = status
        self.loaded = loaded
        self.enabled = enabled
        self.pid = pid
        self.lastExitCode = lastExitCode
        self.nextRunAt = nextRunAt
        self.fileOwner = fileOwner
        self.filePermissions = filePermissions
        self.fileMode = fileMode
        self.fileOwnerUID = fileOwnerUID
        self.fileGroupGID = fileGroupGID
        self.programArguments = programArguments
        self.workingDirectory = workingDirectory
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.throttleInterval = throttleInterval
        self.scheduleKind = scheduleKind
        self.calendarIntervals = calendarIntervals
        self.intervalSeconds = intervalSeconds
        self.watchPaths = watchPaths
        self.environmentVariables = environmentVariables
        self.stdoutPath = stdoutPath
        self.stderrPath = stderrPath
        self.plistParseError = plistParseError
        self.diagnostics = diagnostics
    }
}

public struct LaunchdJobDetailSnapshot: Hashable, Sendable {
    public let label: String
    public let plistXML: String
    public let runtimeState: String?
    public let blameReason: String?
    public let spawnCount: Int?
    public let runtimeEnvironment: [String: String]
    public let rawPrintOutput: String?
    public let stdoutLines: [String]
    public let stderrLines: [String]

    public init(
        label: String,
        plistXML: String,
        runtimeState: String?,
        blameReason: String?,
        spawnCount: Int?,
        runtimeEnvironment: [String: String],
        rawPrintOutput: String?,
        stdoutLines: [String],
        stderrLines: [String]
    ) {
        self.label = label
        self.plistXML = plistXML
        self.runtimeState = runtimeState
        self.blameReason = blameReason
        self.spawnCount = spawnCount
        self.runtimeEnvironment = runtimeEnvironment
        self.rawPrintOutput = rawPrintOutput
        self.stdoutLines = stdoutLines
        self.stderrLines = stderrLines
    }
}

public struct LaunchdLogEntry: Identifiable, Hashable, Sendable {
    public enum Stream: String, Hashable, Sendable {
        case stdout
        case stderr
    }

    public let id: String
    public let stream: Stream
    public let text: String

    public init(id: String, stream: Stream, text: String) {
        self.id = id
        self.stream = stream
        self.text = text
    }
}

public enum LaunchdAction: Hashable, Sendable {
    case bootstrap
    case bootout
    case kickstart
    case enable
    case disable
    case kill(signal: String)
    case print
    case blame
    case validate
    case reveal
    case logs(stream: String)
}

public struct LaunchdCreateDraft: Hashable, Sendable {
    public var label: String
    public var displayName: String
    public var domain: LaunchdDomain
    public var programArguments: [String]
    public var workingDirectory: String?
    public var runAtLoad: Bool
    public var keepAlive: Bool
    public var scheduleKind: LaunchdScheduleKind
    public var calendarIntervals: [LaunchdCalendarInterval]
    public var intervalSeconds: Int?
    public var watchPaths: [String]
    public var environmentVariables: [String: String]
    public var stdoutPath: String?
    public var stderrPath: String?
    public var scheduleSummary: String
    public var plistPath: String
    public var plistXML: String

    public init(
        label: String,
        displayName: String,
        domain: LaunchdDomain,
        programArguments: [String],
        workingDirectory: String?,
        runAtLoad: Bool,
        keepAlive: Bool,
        scheduleKind: LaunchdScheduleKind,
        calendarIntervals: [LaunchdCalendarInterval],
        intervalSeconds: Int?,
        watchPaths: [String],
        environmentVariables: [String: String],
        stdoutPath: String?,
        stderrPath: String?,
        scheduleSummary: String,
        plistPath: String,
        plistXML: String
    ) {
        self.label = label
        self.displayName = displayName
        self.domain = domain
        self.programArguments = programArguments
        self.workingDirectory = workingDirectory
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.scheduleKind = scheduleKind
        self.calendarIntervals = calendarIntervals
        self.intervalSeconds = intervalSeconds
        self.watchPaths = watchPaths
        self.environmentVariables = environmentVariables
        self.stdoutPath = stdoutPath
        self.stderrPath = stderrPath
        self.scheduleSummary = scheduleSummary
        self.plistPath = plistPath
        self.plistXML = plistXML
    }
}

public struct LaunchdTemplate: Identifiable, Hashable, Sendable {
    public let id: String
    public let titleKey: String
    public let subtitleKey: String
    public let symbol: String
    public let sampleInputEn: String
    public let sampleInputZh: String

    public init(
        id: String,
        titleKey: String,
        subtitleKey: String,
        symbol: String,
        sampleInputEn: String,
        sampleInputZh: String
    ) {
        self.id = id
        self.titleKey = titleKey
        self.subtitleKey = subtitleKey
        self.symbol = symbol
        self.sampleInputEn = sampleInputEn
        self.sampleInputZh = sampleInputZh
    }
}

public struct LaunchdLintResult: Equatable, Sendable {
    public let isValid: Bool
    public let errors: [String]

    public init(isValid: Bool, errors: [String]) {
        self.isValid = isValid
        self.errors = errors
    }
}

public enum LaunchdError: LocalizedError, Sendable {
    case sipProtected(label: String)
    case invalidPlist(errors: [String])
    case commandFailed(command: String, exitCode: Int32, stderr: String)
    case adminAuthCancelled
    case fileWriteFailed(path: String, reason: String)
    case unsupportedFix

    public var errorDescription: String? {
        switch self {
        case .sipProtected(let label):
            return "Service '\(label)' is protected by System Integrity Protection and cannot be modified."
        case .invalidPlist(let errors):
            return errors.isEmpty ? "Invalid property list." : errors.joined(separator: "\n")
        case .commandFailed(let command, let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Command failed (exit \(exitCode)): \(command)"
            }
            return "\(trimmed) (exit \(exitCode))"
        case .adminAuthCancelled:
            return "Administrator authorization was cancelled."
        case .fileWriteFailed(let path, let reason):
            return "Failed to write '\(path)': \(reason)"
        case .unsupportedFix:
            return "No automated fix is available for this diagnostic."
        }
    }
}
