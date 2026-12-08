import Darwin
import Foundation

public enum LaunchdCommandBuilder {
    public static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func appleScriptStringEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    public static func adminShellScript(for shellCommand: String) -> String {
        "do shell script \"\(appleScriptStringEscaped(shellCommand))\" with administrator privileges"
    }

    public static func command(for action: LaunchdAction, job: LaunchdJob) -> String {
        let prefix = job.domain.requiresAdminForLifecycle ? "sudo " : ""
        let serviceTarget = "\(job.domainTarget)/\(job.label)"

        switch action {
        case .bootstrap:
            return "\(prefix)launchctl bootstrap \(displayArg(job.domainTarget)) \(shellQuoted(job.plistPath))"
        case .bootout:
            return "\(prefix)launchctl bootout \(displayArg(serviceTarget))"
        case .kickstart:
            return "\(prefix)launchctl kickstart -k \(displayArg(serviceTarget))"
        case .enable:
            return "\(prefix)launchctl enable \(displayArg(serviceTarget))"
        case .disable:
            return "\(prefix)launchctl disable \(displayArg(serviceTarget))"
        case .kill(let signal):
            return "\(prefix)launchctl kill \(displayArg(signal)) \(displayArg(serviceTarget))"
        case .print:
            return "launchctl print \(displayArg(serviceTarget))"
        case .blame:
            return "launchctl blame \(displayArg(serviceTarget))"
        case .validate:
            return "plutil -lint \(shellQuoted(job.plistPath))"
        case .reveal:
            return "open -R \(shellQuoted(job.plistPath))"
        case .logs(let stream):
            return logsCommand(stream: stream, job: job)
        }
    }

    public static func bootstrapCommand(for draft: LaunchdCreateDraft) -> String {
        let target = draft.domain == .systemDaemon ? "system" : "gui/\(getuid())"
        let prefix = draft.domain.requiresAdminForLifecycle ? "sudo " : ""
        return "\(prefix)launchctl bootstrap \(displayArg(target)) \(shellQuoted(draft.plistPath))"
    }

    static func unifiedLogPredicate(for job: LaunchdJob) -> String {
        let escapedLabel = predicateEscaped(job.label)
        if let executable = job.programArguments.first, !executable.isEmpty {
            let processName = predicateEscaped(URL(fileURLWithPath: executable).lastPathComponent)
            if !processName.isEmpty {
                return "subsystem == \"\(escapedLabel)\" OR process == \"\(processName)\""
            }
        }
        return "subsystem == \"\(escapedLabel)\""
    }

    static func privilegedCommand(executable: String, arguments: [String]) -> String {
        ([executable] + arguments).map(shellQuoted).joined(separator: " ")
    }

    private static func logsCommand(stream: String, job: LaunchdJob) -> String {
        let outPath = nonEmpty(job.stdoutPath)
        let errPath = nonEmpty(job.stderrPath)

        switch stream.lowercased() {
        case "stdout":
            if let outPath {
                return "tail -f \(shellQuoted(outPath))"
            }
        case "stderr":
            if let errPath {
                return "tail -f \(shellQuoted(errPath))"
            }
        default:
            if let outPath, let errPath, outPath != errPath {
                return "tail -f \(shellQuoted(outPath)) \(shellQuoted(errPath))"
            }
            if let path = outPath ?? errPath {
                return "tail -f \(shellQuoted(path))"
            }
        }

        let predicate = unifiedLogPredicate(for: job)
        return "log show --last 10m --style compact --predicate \(shellQuoted(predicate))"
    }

    private static func displayArg(_ value: String) -> String {
        guard !value.isEmpty else { return shellQuoted(value) }
        let isSimple = value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "."
                || scalar == "-"
                || scalar == "_"
                || scalar == "/"
                || scalar == ":"
                || scalar == "@"
        }
        return isSimple ? value : shellQuoted(value)
    }

    private static func predicateEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
