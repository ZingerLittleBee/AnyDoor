import AppKit
import Darwin
import Foundation

public actor LaunchdExecutor {
    private let runner: any LaunchdSubprocessRunning
    private let runAppleScript: @Sendable (String) async throws -> String

    public init(
        runner: any LaunchdSubprocessRunning = LaunchdProcessRunner(),
        runAppleScript: @escaping @Sendable (String) async throws -> String
    ) {
        self.runner = runner
        self.runAppleScript = runAppleScript
    }

    public func bootstrap(_ job: LaunchdJob) async throws {
        try guardWritable(job)
        if job.domain.requiresAdminForLifecycle {
            let cmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/launchctl",
                arguments: ["bootstrap", job.domainTarget, job.plistPath]
            )
            try await runPrivileged(cmd)
        } else {
            try await runDirect(
                executable: "/bin/launchctl",
                arguments: ["bootstrap", job.domainTarget, job.plistPath]
            )
        }
    }

    public func bootout(_ job: LaunchdJob) async throws {
        try guardWritable(job)
        let serviceTarget = "\(job.domainTarget)/\(job.label)"
        if job.domain.requiresAdminForLifecycle {
            let primary = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/launchctl",
                arguments: ["bootout", serviceTarget]
            )
            let fallback = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/launchctl",
                arguments: ["bootout", job.domainTarget, job.plistPath]
            )
            try await runPrivileged("\(primary) || \(fallback)")
        } else {
            do {
                try await runDirect(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", serviceTarget]
                )
            } catch {
                try await runDirect(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", job.domainTarget, job.plistPath]
                )
            }
        }
    }

    public func kickstart(_ job: LaunchdJob) async throws {
        try guardWritable(job)
        let serviceTarget = "\(job.domainTarget)/\(job.label)"
        if job.domain.requiresAdminForLifecycle {
            let kickstartCmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/launchctl",
                arguments: ["kickstart", "-k", serviceTarget]
            )
            if !job.loaded {
                let bootstrapCmd = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootstrap", job.domainTarget, job.plistPath]
                )
                try await runPrivileged("(\(bootstrapCmd) || true) && \(kickstartCmd)")
            } else {
                try await runPrivileged(kickstartCmd)
            }
        } else {
            if !job.loaded {
                try? await bootstrap(job)
            }
            do {
                try await runDirect(
                    executable: "/bin/launchctl",
                    arguments: ["kickstart", "-k", serviceTarget]
                )
            } catch {
                try? await bootstrap(job)
                try await runDirect(
                    executable: "/bin/launchctl",
                    arguments: ["kickstart", "-k", serviceTarget]
                )
            }
        }
    }

    public func setEnabled(_ enabled: Bool, for job: LaunchdJob) async throws {
        try guardWritable(job)
        let serviceTarget = "\(job.domainTarget)/\(job.label)"
        let subcommand = enabled ? "enable" : "disable"

        if job.domain.requiresAdminForLifecycle {
            let toggleCmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/launchctl",
                arguments: [subcommand, serviceTarget]
            )
            if !enabled && job.loaded {
                let bootoutByTarget = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", serviceTarget]
                )
                let bootoutByPath = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", job.domainTarget, job.plistPath]
                )
                try await runPrivileged("\(toggleCmd) && (\(bootoutByTarget) || \(bootoutByPath) || true)")
            } else {
                try await runPrivileged(toggleCmd)
            }
        } else {
            try await runDirect(
                executable: "/bin/launchctl",
                arguments: [subcommand, serviceTarget]
            )
            if !enabled && job.loaded {
                try? await bootout(job)
            }
        }
    }

    public func kill(_ job: LaunchdJob, signal: String) async throws {
        try guardWritable(job)
        let serviceTarget = "\(job.domainTarget)/\(job.label)"
        let trimmedSignal = signal.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSignal = trimmedSignal.isEmpty ? "SIGTERM" : trimmedSignal
        if job.domain.requiresAdminForLifecycle {
            let cmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/launchctl",
                arguments: ["kill", cleanSignal, serviceTarget]
            )
            try await runPrivileged(cmd)
        } else {
            try await runDirect(
                executable: "/bin/launchctl",
                arguments: ["kill", cleanSignal, serviceTarget]
            )
        }
    }

    public func savePlistXML(_ xml: String, for job: LaunchdJob) async throws {
        try await writeAndReloadPlistXML(xml, for: job, kickstartAfter: false)
    }

    public func createAndBootstrap(_ draft: LaunchdCreateDraft) async throws -> String {
        if draft.domain.isReadOnly {
            throw LaunchdError.sipProtected(label: draft.label)
        }

        let xml = draft.plistXML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? LaunchdPlistCodec.generatePlistXML(for: draft)
            : draft.plistXML

        let lint = await LaunchdPlistCodec.validateXML(xml, runner: runner)
        guard lint.isValid else {
            throw LaunchdError.invalidPlist(errors: lint.errors)
        }

        let domainTarget = draft.domain == .systemDaemon ? "system" : "gui/\(getuid())"

        if draft.domain.requiresAdminForPlistWrite {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("anydoor-create-\(UUID().uuidString).plist")
            defer {
                try? FileManager.default.removeItem(at: tempURL)
            }
            do {
                try Data(xml.utf8).write(to: tempURL, options: .atomic)
            } catch {
                throw LaunchdError.fileWriteFailed(path: draft.plistPath, reason: error.localizedDescription)
            }

            let targetDir = URL(fileURLWithPath: draft.plistPath).deletingLastPathComponent().path
            var steps: [String] = [
                LaunchdCommandBuilder.privilegedCommand(executable: "/bin/mkdir", arguments: ["-p", targetDir]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/usr/bin/plutil", arguments: ["-lint", tempURL.path]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/usr/sbin/chown", arguments: ["root:wheel", tempURL.path]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/bin/chmod", arguments: ["0644", tempURL.path]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/bin/mv", arguments: ["-f", tempURL.path, draft.plistPath]),
            ]
            if draft.domain.requiresAdminForLifecycle {
                steps.append(
                    LaunchdCommandBuilder.privilegedCommand(
                        executable: "/bin/launchctl",
                        arguments: ["bootstrap", domainTarget, draft.plistPath]
                    )
                )
            }
            try await runPrivileged(steps.joined(separator: " && "))

            if !draft.domain.requiresAdminForLifecycle {
                try await runDirect(
                    executable: "/bin/launchctl",
                    arguments: ["bootstrap", domainTarget, draft.plistPath]
                )
            }
        } else {
            ensureLogDirectories(stdoutPath: draft.stdoutPath, stderrPath: draft.stderrPath)
            try LaunchdPlistCodec.writeUserAgentPlistAtomically(xml: xml, to: draft.plistPath)
            try await runDirect(
                executable: "/bin/launchctl",
                arguments: ["bootstrap", domainTarget, draft.plistPath]
            )
        }

        return draft.plistPath
    }

    public func delete(_ job: LaunchdJob) async throws {
        try guardWritable(job)
        let serviceTarget = "\(job.domainTarget)/\(job.label)"

        if job.domain.requiresAdminForPlistWrite {
            let removeCmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/rm",
                arguments: ["-f", job.plistPath]
            )
            if job.domain.requiresAdminForLifecycle {
                let bootoutByTarget = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", serviceTarget]
                )
                let bootoutByPath = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", job.domainTarget, job.plistPath]
                )
                try await runPrivileged("(\(bootoutByTarget) || \(bootoutByPath) || true) && \(removeCmd)")
            } else {
                try? await bootout(job)
                try await runPrivileged(removeCmd)
            }
        } else {
            try? await bootout(job)
            let url = URL(fileURLWithPath: job.plistPath)
            let fm = FileManager.default
            if fm.fileExists(atPath: job.plistPath) {
                do {
                    try fm.trashItem(at: url, resultingItemURL: nil)
                } catch {
                    do {
                        try fm.removeItem(at: url)
                    } catch {
                        throw LaunchdError.fileWriteFailed(
                            path: job.plistPath,
                            reason: error.localizedDescription
                        )
                    }
                }
            }
        }
    }

    public func applyFix(_ diagnostic: LaunchdDiagnostic, for job: LaunchdJob) async throws {
        try guardWritable(job)
        let serviceTarget = "\(job.domainTarget)/\(job.label)"

        switch diagnostic.fix {
        case .chmodExecutable(let path):
            let needsAdminForChmod = job.domain.requiresAdminForPlistWrite
                || !FileManager.default.isWritableFile(atPath: path)
            if needsAdminForChmod {
                let chmodCmd = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/chmod",
                    arguments: ["+x", path]
                )
                if job.domain.requiresAdminForLifecycle {
                    let kickstartCmd = LaunchdCommandBuilder.privilegedCommand(
                        executable: "/bin/launchctl",
                        arguments: ["kickstart", "-k", serviceTarget]
                    )
                    try await runPrivileged("\(chmodCmd) && \(kickstartCmd)")
                } else {
                    try await runPrivileged(chmodCmd)
                    try await kickstart(job)
                }
            } else {
                try await runDirect(executable: "/bin/chmod", arguments: ["+x", path])
                try await kickstart(job)
            }

        case .replaceExecutablePath(let oldPath, let newPath):
            let currentXML = LaunchdPlistCodec.readXMLString(at: job.plistPath)
            guard !currentXML.isEmpty else {
                throw LaunchdError.fileWriteFailed(
                    path: job.plistPath,
                    reason: "Unable to read plist file."
                )
            }
            let updatedXML = try LaunchdPlistCodec.replaceExecutablePath(
                in: currentXML,
                oldPath: oldPath,
                newPath: newPath
            )
            try await writeAndReloadPlistXML(updatedXML, for: job, kickstartAfter: true)

        case .repairPlistPermissions(let plistPath):
            let chownCmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/usr/sbin/chown",
                arguments: ["root:wheel", plistPath]
            )
            let chmodCmd = LaunchdCommandBuilder.privilegedCommand(
                executable: "/bin/chmod",
                arguments: ["0644", plistPath]
            )
            if job.domain.requiresAdminForLifecycle {
                let bootoutByTarget = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", serviceTarget]
                )
                let bootoutByPath = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", job.domainTarget, plistPath]
                )
                let bootstrapCmd = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootstrap", job.domainTarget, plistPath]
                )
                try await runPrivileged(
                    "\(chownCmd) && \(chmodCmd) && (\(bootoutByTarget) || \(bootoutByPath) || true) && \(bootstrapCmd)"
                )
            } else {
                try await runPrivileged("\(chownCmd) && \(chmodCmd)")
                if job.loaded {
                    try? await bootout(job)
                    try await bootstrap(job)
                }
            }

        case .none:
            throw LaunchdError.unsupportedFix
        }
    }

    public func revealInFinder(_ job: LaunchdJob) async {
        let url = URL(fileURLWithPath: job.plistPath)
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func writeAndReloadPlistXML(
        _ xml: String,
        for job: LaunchdJob,
        kickstartAfter: Bool
    ) async throws {
        try guardWritable(job)
        let lint = await LaunchdPlistCodec.validateXML(xml, runner: runner)
        guard lint.isValid else {
            throw LaunchdError.invalidPlist(errors: lint.errors)
        }

        let serviceTarget = "\(job.domainTarget)/\(job.label)"

        if job.domain.requiresAdminForPlistWrite {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("anydoor-save-\(UUID().uuidString).plist")
            defer {
                try? FileManager.default.removeItem(at: tempURL)
            }
            do {
                try Data(xml.utf8).write(to: tempURL, options: .atomic)
            } catch {
                throw LaunchdError.fileWriteFailed(path: job.plistPath, reason: error.localizedDescription)
            }

            var steps: [String] = [
                LaunchdCommandBuilder.privilegedCommand(executable: "/usr/bin/plutil", arguments: ["-lint", tempURL.path]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/usr/sbin/chown", arguments: ["root:wheel", tempURL.path]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/bin/chmod", arguments: ["0644", tempURL.path]),
                LaunchdCommandBuilder.privilegedCommand(executable: "/bin/mv", arguments: ["-f", tempURL.path, job.plistPath]),
            ]

            if job.domain.requiresAdminForLifecycle && (job.loaded || kickstartAfter) {
                let bootoutByTarget = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", serviceTarget]
                )
                let bootoutByPath = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", job.domainTarget, job.plistPath]
                )
                let bootstrapCmd = LaunchdCommandBuilder.privilegedCommand(
                    executable: "/bin/launchctl",
                    arguments: ["bootstrap", job.domainTarget, job.plistPath]
                )
                steps.append("(\(bootoutByTarget) || \(bootoutByPath) || true)")
                steps.append(bootstrapCmd)
                if kickstartAfter {
                    steps.append(
                        LaunchdCommandBuilder.privilegedCommand(
                            executable: "/bin/launchctl",
                            arguments: ["kickstart", "-k", serviceTarget]
                        )
                    )
                }
            }

            try await runPrivileged(steps.joined(separator: " && "))

            if !job.domain.requiresAdminForLifecycle {
                if job.loaded || kickstartAfter {
                    try? await bootout(job)
                    try await bootstrap(job)
                }
                if kickstartAfter {
                    try await kickstart(job)
                }
            }
        } else {
            try LaunchdPlistCodec.writeUserAgentPlistAtomically(xml: xml, to: job.plistPath)
            if job.loaded || kickstartAfter {
                try? await bootout(job)
                try await bootstrap(job)
            }
            if kickstartAfter {
                try await kickstart(job)
            }
        }
    }

    private func guardWritable(_ job: LaunchdJob) throws {
        if job.domain.isReadOnly {
            throw LaunchdError.sipProtected(label: job.label)
        }
    }

    private func runDirect(executable: String, arguments: [String]) async throws {
        let commandDisplay = ([executable] + arguments).joined(separator: " ")
        let result: LaunchdSubprocessResult
        do {
            result = try await runner.run(
                URL(fileURLWithPath: executable),
                arguments: arguments,
                timeout: .seconds(15)
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            throw LaunchdError.commandFailed(
                command: commandDisplay,
                exitCode: -1,
                stderr: error.localizedDescription
            )
        }

        if result.timedOut {
            throw LaunchdError.commandFailed(
                command: commandDisplay,
                exitCode: 124,
                stderr: "Command timed out."
            )
        }
        if result.exitCode != 0 {
            let errorOutput = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? result.stdout
                : result.stderr
            throw LaunchdError.commandFailed(
                command: commandDisplay,
                exitCode: result.exitCode,
                stderr: errorOutput
            )
        }
    }

    private func runPrivileged(_ shellCommand: String) async throws {
        let script = LaunchdCommandBuilder.adminShellScript(for: shellCommand)
        do {
            _ = try await runAppleScript(script)
        } catch let error as CancellationError {
            throw error
        } catch {
            let described = "\(String(describing: error)) \(error.localizedDescription)"
            if described.contains("-128")
                || described.localizedCaseInsensitiveContains("user canceled")
                || described.localizedCaseInsensitiveContains("user cancelled")
                || described.contains("用户已取消")
            {
                throw LaunchdError.adminAuthCancelled
            }
            throw LaunchdError.commandFailed(
                command: shellCommand,
                exitCode: 1,
                stderr: error.localizedDescription
            )
        }
    }

    private func ensureLogDirectories(stdoutPath: String?, stderrPath: String?) {
        let fm = FileManager.default
        for rawPath in [stdoutPath, stderrPath] {
            guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty
            else {
                continue
            }
            let expanded = NSString(string: trimmed).expandingTildeInPath
            let parent = URL(fileURLWithPath: expanded).deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
    }
}
