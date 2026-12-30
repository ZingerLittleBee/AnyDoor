import Darwin
import Foundation

public enum LaunchdDiagnosticsEngine {
    public static func evaluate(
        label: String,
        domain: LaunchdDomain,
        plistPath: String,
        loaded: Bool,
        keepAlive: Bool,
        pid: Int32? = nil,
        lastExitCode: Int32?,
        fileOwnerUID: UInt32,
        fileMode: UInt16,
        programArguments: [String],
        plistParseError: String?
    ) -> [LaunchdDiagnostic] {
        var diagnostics: [LaunchdDiagnostic] = []
        let fileManager = FileManager.default

        if let parseError = plistParseError, !parseError.isEmpty {
            diagnostics.append(
                LaunchdDiagnostic(
                    id: "\(label):\(LaunchdDiagnosticCode.invalidPlistSyntax.rawValue)",
                    code: .invalidPlistSyntax,
                    severity: .error,
                    titleKey: "launchd.diag.invalidPlistSyntax",
                    detail: parseError,
                    cliFix: domain.isReadOnly ? nil : "plutil -lint \(LaunchdCommandBuilder.shellQuoted(plistPath))",
                    fix: .none
                )
            )
        }

        if (domain == .systemDaemon || domain == .globalAgent)
            && (fileOwnerUID != 0 || (fileMode & 0o022) != 0)
        {
            let modeText = String(format: "0%03o", UInt32(fileMode & 0o777))
            let cliFix = "sudo chown root:wheel \(LaunchdCommandBuilder.shellQuoted(plistPath)) && sudo chmod 644 \(LaunchdCommandBuilder.shellQuoted(plistPath))"
            diagnostics.append(
                LaunchdDiagnostic(
                    id: "\(label):\(LaunchdDiagnosticCode.badPlistPermissions.rawValue)",
                    code: .badPlistPermissions,
                    severity: .error,
                    titleKey: "launchd.diag.badPlistPerms",
                    detail: "Owner UID \(fileOwnerUID), mode \(modeText). Expected root:wheel (0644) with no group/other write bits.",
                    cliFix: cliFix,
                    fix: .repairPlistPermissions(plistPath: plistPath)
                )
            )
        }

        let rawExecutable = programArguments.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedExecutable = rawExecutable.map { NSString(string: $0).expandingTildeInPath }

        var isDir: ObjCBool = false
        let executableExistsOnDisk: Bool
        if (!domain.isReadOnly || lastExitCode == 127),
           let expandedExecutable,
           expandedExecutable.hasPrefix("/")
        {
            executableExistsOnDisk = fileManager.fileExists(atPath: expandedExecutable, isDirectory: &isDir)
        } else {
            executableExistsOnDisk = true
        }

        let isMissingBinary = lastExitCode == 127
            || (!domain.isReadOnly && loaded && expandedExecutable != nil && expandedExecutable!.hasPrefix("/") && !executableExistsOnDisk)

        if isMissingBinary {
            let candidate = rawExecutable.flatMap { resolveAlternateExecutable(for: $0, fileManager: fileManager) }
            let fix: LaunchdDiagnosticFix
            let cliFix: String?
            if !domain.isReadOnly, let oldPath = rawExecutable, let candidate {
                fix = .replaceExecutablePath(oldPath: oldPath, newPath: candidate)
                let sudoPrefix = domain.requiresAdminForPlistWrite ? "sudo " : ""
                cliFix = "\(sudoPrefix)plutil -replace ProgramArguments.0 -string \(LaunchdCommandBuilder.shellQuoted(candidate)) \(LaunchdCommandBuilder.shellQuoted(plistPath))"
            } else {
                fix = .none
                cliFix = nil
            }
            let detail: String
            if let rawExecutable, let candidate {
                detail = "Executable '\(rawExecutable)' was not found. Detected replacement at '\(candidate)'."
            } else if let rawExecutable {
                detail = "Executable '\(rawExecutable)' was not found on disk (exit 127)."
            } else {
                detail = "Program executable could not be found (exit 127)."
            }
            let severity: LaunchdDiagnostic.Severity = (domain.isReadOnly || pid != nil) ? .warning : .error
            diagnostics.append(
                LaunchdDiagnostic(
                    id: "\(label):\(LaunchdDiagnosticCode.exit127MissingBinary.rawValue)",
                    code: .exit127MissingBinary,
                    severity: severity,
                    titleKey: "launchd.diag.exit127",
                    detail: detail,
                    cliFix: cliFix,
                    fix: fix
                )
            )
        }

        let isNotExecutable = lastExitCode == 126
            || (!domain.isReadOnly
                && expandedExecutable != nil
                && expandedExecutable!.hasPrefix("/")
                && executableExistsOnDisk
                && !isDir.boolValue
                && !isExecutableOnDisk(at: expandedExecutable!, domain: domain, fileManager: fileManager))

        if isNotExecutable && !isMissingBinary {
            let fix: LaunchdDiagnosticFix
            let cliFix: String?
            if !domain.isReadOnly, let execPath = expandedExecutable, executableExistsOnDisk, !isDir.boolValue {
                fix = .chmodExecutable(path: execPath)
                let sudoPrefix = domain.requiresAdminForPlistWrite ? "sudo " : ""
                cliFix = "\(sudoPrefix)chmod +x \(LaunchdCommandBuilder.shellQuoted(execPath))"
            } else {
                fix = .none
                cliFix = nil
            }
            let detail = expandedExecutable.map {
                "Executable '\($0)' does not have execute permission (exit 126)."
            } ?? "Command cannot be executed due to permissions (exit 126)."
            let severity: LaunchdDiagnostic.Severity = (domain.isReadOnly || pid != nil) ? .warning : .error
            diagnostics.append(
                LaunchdDiagnostic(
                    id: "\(label):\(LaunchdDiagnosticCode.exit126NotExecutable.rawValue)",
                    code: .exit126NotExecutable,
                    severity: severity,
                    titleKey: "launchd.diag.exit126",
                    detail: detail,
                    cliFix: cliFix,
                    fix: fix
                )
            )
        }

        if lastExitCode == 78 {
            let detail: String
            if keepAlive {
                detail = "Exited with EX_CONFIG (78) while KeepAlive is enabled. launchd throttles restarts using ThrottleInterval; inspect plist configuration and logs."
            } else {
                detail = "Exited with EX_CONFIG (78), indicating a configuration or launch argument error. Inspect plist and stderr logs."
            }
            let severity: LaunchdDiagnostic.Severity = (domain.isReadOnly || pid != nil) ? .warning : .error
            diagnostics.append(
                LaunchdDiagnostic(
                    id: "\(label):\(LaunchdDiagnosticCode.exit78CrashLoop.rawValue)",
                    code: .exit78CrashLoop,
                    severity: severity,
                    titleKey: "launchd.diag.exit78",
                    detail: detail,
                    cliFix: nil,
                    fix: .none
                )
            )
        }

        if loaded,
           let exitCode = lastExitCode,
           exitCode != 0,
           exitCode != 127,
           exitCode != 126,
           exitCode != 78
        {
            let isAppleSignal = domain.isReadOnly && exitCode < 0
            if !isAppleSignal {
                let severity: LaunchdDiagnostic.Severity = (domain.isReadOnly || pid != nil) ? .warning : .error
                diagnostics.append(
                    LaunchdDiagnostic(
                        id: "\(label):\(LaunchdDiagnosticCode.exitNonZero.rawValue)",
                        code: .exitNonZero,
                        severity: severity,
                        titleKey: "launchd.diag.exitNonZero",
                        detail: describeExitCode(exitCode),
                        cliFix: nil,
                        fix: .none
                    )
                )
            }
        }

        return diagnostics
    }

    private static func isExecutableOnDisk(
        at path: String,
        domain: LaunchdDomain,
        fileManager: FileManager
    ) -> Bool {
        if domain == .systemDaemon {
            var st = stat()
            if stat(path, &st) == 0 {
                return (st.st_mode & 0o111) != 0
            }
        }
        return fileManager.isExecutableFile(atPath: path)
    }

    private static func resolveAlternateExecutable(
        for path: String,
        fileManager: FileManager
    ) -> String? {
        let basename = URL(fileURLWithPath: path).lastPathComponent
        guard !basename.isEmpty else { return nil }
        let searchDirectories = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        for dir in searchDirectories {
            let candidate = "\(dir)/\(basename)"
            if candidate != path && fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func describeExitCode(_ code: Int32) -> String {
        switch code {
        case 1:
            return "Last run exited with status 1 (general error)."
        case 2:
            return "Last run exited with status 2 (invalid shell or command arguments)."
        case 64:
            return "Last run exited with status 64 (EX_USAGE: command line usage error)."
        case 65:
            return "Last run exited with status 65 (EX_DATAERR: invalid input data)."
        case 66:
            return "Last run exited with status 66 (EX_NOINPUT: missing input file)."
        case 69:
            return "Last run exited with status 69 (EX_UNAVAILABLE: required service unavailable)."
        case 70:
            return "Last run exited with status 70 (EX_SOFTWARE: internal software error)."
        case 71:
            return "Last run exited with status 71 (EX_OSERR: system error)."
        case 73:
            return "Last run exited with status 73 (EX_CANTCREAT: cannot create output file)."
        case 74:
            return "Last run exited with status 74 (EX_IOERR: I/O error)."
        case 75:
            return "Last run exited with status 75 (EX_TEMPFAIL: temporary failure)."
        case 77:
            return "Last run exited with status 77 (EX_NOPERM: permission denied)."
        case -6, 134:
            return "Process terminated by SIGABRT (\(code))."
        case -9, 137:
            return "Process terminated by SIGKILL (\(code))."
        case -11, 139:
            return "Process terminated by SIGSEGV (\(code))."
        case -15, 143:
            return "Process terminated by SIGTERM (\(code))."
        default:
            if code < 0 {
                return "Process terminated by signal \(-code) (status \(code))."
            }
            return "Last run exited with non-zero status \(code)."
        }
    }
}
