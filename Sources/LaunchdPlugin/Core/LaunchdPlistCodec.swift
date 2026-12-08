import Darwin
import Foundation

public enum LaunchdPlistCodec {
    public struct ParsedPlist: Sendable {
        public let label: String
        public let programArguments: [String]
        public let workingDirectory: String?
        public let runAtLoad: Bool
        public let keepAlive: Bool
        public let throttleInterval: Int?
        public let calendarIntervals: [LaunchdCalendarInterval]
        public let intervalSeconds: Int?
        public let watchPaths: [String]
        public let environmentVariables: [String: String]
        public let stdoutPath: String?
        public let stderrPath: String?
        public let disabledFlag: Bool?
        public let parseError: String?
    }

    public static func parseFile(at path: String) -> ParsedPlist {
        let fallbackLabel = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let object = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            )
            guard let dict = object as? [String: Any] else {
                return failedParse(label: fallbackLabel, error: "Root property list object is not a dictionary.")
            }

            let label = (dict["Label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = (label?.isEmpty == false) ? label! : fallbackLabel

            let program = dict["Program"] as? String
            let rawArgs = dict["ProgramArguments"] as? [String] ?? []
            let programArguments: [String]
            if let program, !program.isEmpty {
                if rawArgs.isEmpty {
                    programArguments = [program]
                } else if rawArgs[0] == program {
                    programArguments = rawArgs
                } else {
                    programArguments = [program] + Array(rawArgs.dropFirst())
                }
            } else {
                programArguments = rawArgs
            }

            let runAtLoad = (dict["RunAtLoad"] as? Bool) ?? false

            let keepAlive: Bool
            if let flag = dict["KeepAlive"] as? Bool {
                keepAlive = flag
            } else if let keepAliveDict = dict["KeepAlive"] as? [String: Any] {
                keepAlive = !keepAliveDict.isEmpty
            } else {
                keepAlive = false
            }

            let rawInterval = intValue(dict["StartInterval"])
            let intervalSeconds = rawInterval.flatMap { $0 > 0 ? $0 : nil }

            let calendarIntervals = parseCalendarIntervals(dict["StartCalendarInterval"])
            let watchPaths = (dict["WatchPaths"] as? [String]) ?? []
            let workingDirectory = nonEmptyString(dict["WorkingDirectory"])
            let throttleInterval = intValue(dict["ThrottleInterval"])

            var envVars: [String: String] = [:]
            if let rawEnv = dict["EnvironmentVariables"] as? [String: Any] {
                for (key, value) in rawEnv {
                    if let stringVal = value as? String {
                        envVars[key] = stringVal
                    } else {
                        envVars[key] = "\(value)"
                    }
                }
            }

            let stdoutPath = nonEmptyString(dict["StandardOutPath"])
            let stderrPath = nonEmptyString(dict["StandardErrorPath"])
            let disabledFlag = dict["Disabled"] as? Bool

            return ParsedPlist(
                label: resolvedLabel,
                programArguments: programArguments,
                workingDirectory: workingDirectory,
                runAtLoad: runAtLoad,
                keepAlive: keepAlive,
                throttleInterval: throttleInterval,
                calendarIntervals: calendarIntervals,
                intervalSeconds: intervalSeconds,
                watchPaths: watchPaths,
                environmentVariables: envVars,
                stdoutPath: stdoutPath,
                stderrPath: stderrPath,
                disabledFlag: disabledFlag,
                parseError: nil
            )
        } catch {
            return failedParse(label: fallbackLabel, error: error.localizedDescription)
        }
    }

    public static func readXMLString(at path: String) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return ""
        }
        let binaryHeader = Data("bplist".utf8)
        if data.starts(with: binaryHeader) {
            if let object = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ),
                let xmlData = try? PropertyListSerialization.data(
                    fromPropertyList: object,
                    format: .xml,
                    options: 0
                )
            {
                return String(decoding: xmlData, as: UTF8.self)
            }
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        if let object = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ),
            let xmlData = try? PropertyListSerialization.data(
                fromPropertyList: object,
                format: .xml,
                options: 0
            )
        {
            return String(decoding: xmlData, as: UTF8.self)
        }
        return String(decoding: data, as: UTF8.self)
    }

    public static func validateXML(
        _ xml: String,
        runner: any LaunchdSubprocessRunning = LaunchdProcessRunner()
    ) async -> LaunchdLintResult {
        let trimmed = xml.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LaunchdLintResult(isValid: false, errors: ["Plist XML is empty."])
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("anydoor-lint-\(UUID().uuidString).plist")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        do {
            try Data(xml.utf8).write(to: tempURL, options: .atomic)
        } catch {
            return validateWithPropertyListSerializationOnly(xml)
        }

        do {
            let result = try await runner.run(
                URL(fileURLWithPath: "/usr/bin/plutil"),
                arguments: ["-lint", tempURL.path],
                timeout: .seconds(5)
            )
            if result.exitCode != 0 {
                let combined = [result.stdout, result.stderr]
                    .joined(separator: "\n")
                    .components(separatedBy: .newlines)
                    .map { line -> String in
                        var cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        let prefix = "\(tempURL.path): "
                        if cleaned.hasPrefix(prefix) {
                            cleaned = String(cleaned.dropFirst(prefix.count))
                        }
                        return cleaned
                    }
                    .filter { !$0.isEmpty }
                let errors = combined.isEmpty ? ["plutil -lint failed with exit code \(result.exitCode)."] : combined
                return LaunchdLintResult(isValid: false, errors: errors)
            }
        } catch {
            let fallback = validateWithPropertyListSerializationOnly(xml)
            if !fallback.isValid {
                return fallback
            }
        }

        return validateStructure(xml)
    }

    public static func generatePlistXML(for draft: LaunchdCreateDraft) -> String {
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">",
            "<plist version=\"1.0\">",
            "<dict>",
            "    <key>Label</key>",
            "    <string>\(xmlEscaped(draft.label))</string>",
        ]

        if !draft.programArguments.isEmpty {
            lines.append("    <key>ProgramArguments</key>")
            lines.append("    <array>")
            for argument in draft.programArguments {
                lines.append("        <string>\(xmlEscaped(argument))</string>")
            }
            lines.append("    </array>")
        }

        if let workingDir = nonEmptyString(draft.workingDirectory) {
            lines.append("    <key>WorkingDirectory</key>")
            lines.append("    <string>\(xmlEscaped(workingDir))</string>")
        }

        if draft.runAtLoad {
            lines.append("    <key>RunAtLoad</key>")
            lines.append("    <true/>")
        }

        if draft.keepAlive {
            lines.append("    <key>KeepAlive</key>")
            lines.append("    <true/>")
        }

        if draft.scheduleKind == .interval, let seconds = draft.intervalSeconds, seconds > 0 {
            lines.append("    <key>StartInterval</key>")
            lines.append("    <integer>\(seconds)</integer>")
        }

        if draft.scheduleKind == .calendar, !draft.calendarIntervals.isEmpty {
            lines.append("    <key>StartCalendarInterval</key>")
            if draft.calendarIntervals.count == 1 {
                appendCalendarDict(draft.calendarIntervals[0], indent: "    ", to: &lines)
            } else {
                lines.append("    <array>")
                for interval in draft.calendarIntervals {
                    appendCalendarDict(interval, indent: "        ", to: &lines)
                }
                lines.append("    </array>")
            }
        }

        if !draft.watchPaths.isEmpty {
            lines.append("    <key>WatchPaths</key>")
            lines.append("    <array>")
            for path in draft.watchPaths {
                lines.append("        <string>\(xmlEscaped(path))</string>")
            }
            lines.append("    </array>")
        }

        if !draft.environmentVariables.isEmpty {
            lines.append("    <key>EnvironmentVariables</key>")
            lines.append("    <dict>")
            for key in draft.environmentVariables.keys.sorted() {
                if let value = draft.environmentVariables[key] {
                    lines.append("        <key>\(xmlEscaped(key))</key>")
                    lines.append("        <string>\(xmlEscaped(value))</string>")
                }
            }
            lines.append("    </dict>")
        }

        if let stdoutPath = nonEmptyString(draft.stdoutPath) {
            lines.append("    <key>StandardOutPath</key>")
            lines.append("    <string>\(xmlEscaped(stdoutPath))</string>")
        }

        if let stderrPath = nonEmptyString(draft.stderrPath) {
            lines.append("    <key>StandardErrorPath</key>")
            lines.append("    <string>\(xmlEscaped(stderrPath))</string>")
        }

        lines.append("</dict>")
        lines.append("</plist>")
        return lines.joined(separator: "\n") + "\n"
    }

    public static func replaceExecutablePath(
        in xml: String,
        oldPath: String,
        newPath: String
    ) throws -> String {
        let data = Data(xml.utf8)
        let object = try PropertyListSerialization.propertyList(
            from: data,
            options: .mutableContainersAndLeaves,
            format: nil
        )
        guard var dict = object as? [String: Any] else {
            throw LaunchdError.invalidPlist(errors: ["Root plist element must be a dictionary."])
        }

        var updated = false
        if let program = dict["Program"] as? String, program == oldPath {
            dict["Program"] = newPath
            updated = true
        }
        if var args = dict["ProgramArguments"] as? [String], !args.isEmpty {
            if args[0] == oldPath {
                args[0] = newPath
                dict["ProgramArguments"] = args
                updated = true
            }
        }
        if !updated {
            if var args = dict["ProgramArguments"] as? [String], !args.isEmpty {
                args[0] = newPath
                dict["ProgramArguments"] = args
            } else {
                dict["ProgramArguments"] = [newPath]
            }
        }

        let encoded = try PropertyListSerialization.data(
            fromPropertyList: dict,
            format: .xml,
            options: 0
        )
        return String(decoding: encoded, as: UTF8.self)
    }

    static func writeUserAgentPlistAtomically(xml: String, to targetPath: String) throws {
        let targetURL = URL(fileURLWithPath: targetPath)
        let parentURL = targetURL.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true
            )
        } catch {
            throw LaunchdError.fileWriteFailed(path: targetPath, reason: error.localizedDescription)
        }

        let tempURL = parentURL.appendingPathComponent(".anydoor-\(UUID().uuidString).plist.tmp")
        do {
            try Data(xml.utf8).write(to: tempURL)
            if Darwin.chmod(tempURL.path, 0o644) != 0 {
                let code = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw LaunchdError.fileWriteFailed(
                    path: targetPath,
                    reason: String(cString: strerror(code))
                )
            }
            if Darwin.rename(tempURL.path, targetURL.path) != 0 {
                let code = errno
                try? FileManager.default.removeItem(at: tempURL)
                throw LaunchdError.fileWriteFailed(
                    path: targetPath,
                    reason: String(cString: strerror(code))
                )
            }
        } catch let error as LaunchdError {
            throw error
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw LaunchdError.fileWriteFailed(path: targetPath, reason: error.localizedDescription)
        }
    }

    private static func validateWithPropertyListSerializationOnly(_ xml: String) -> LaunchdLintResult {
        do {
            let object = try PropertyListSerialization.propertyList(
                from: Data(xml.utf8),
                options: [],
                format: nil
            )
            guard let dict = object as? [String: Any] else {
                return LaunchdLintResult(isValid: false, errors: ["Root plist element must be a dictionary."])
            }
            return validateDictionary(dict)
        } catch {
            return LaunchdLintResult(isValid: false, errors: [error.localizedDescription])
        }
    }

    private static func validateStructure(_ xml: String) -> LaunchdLintResult {
        do {
            let object = try PropertyListSerialization.propertyList(
                from: Data(xml.utf8),
                options: [],
                format: nil
            )
            guard let dict = object as? [String: Any] else {
                return LaunchdLintResult(isValid: false, errors: ["Root plist element must be a dictionary."])
            }
            return validateDictionary(dict)
        } catch {
            return LaunchdLintResult(isValid: false, errors: [error.localizedDescription])
        }
    }

    private static func validateDictionary(_ dict: [String: Any]) -> LaunchdLintResult {
        var errors: [String] = []
        let label = (dict["Label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if label.isEmpty {
            errors.append("Missing required key: Label")
        }
        return LaunchdLintResult(isValid: errors.isEmpty, errors: errors)
    }

    private static func appendCalendarDict(
        _ interval: LaunchdCalendarInterval,
        indent: String,
        to lines: inout [String]
    ) {
        lines.append("\(indent)<dict>")
        let inner = indent + "    "
        if let month = interval.month {
            lines.append("\(inner)<key>Month</key>")
            lines.append("\(inner)<integer>\(month)</integer>")
        }
        if let day = interval.day {
            lines.append("\(inner)<key>Day</key>")
            lines.append("\(inner)<integer>\(day)</integer>")
        }
        if let weekday = interval.weekday {
            lines.append("\(inner)<key>Weekday</key>")
            lines.append("\(inner)<integer>\(weekday)</integer>")
        }
        if let hour = interval.hour {
            lines.append("\(inner)<key>Hour</key>")
            lines.append("\(inner)<integer>\(hour)</integer>")
        }
        if let minute = interval.minute {
            lines.append("\(inner)<key>Minute</key>")
            lines.append("\(inner)<integer>\(minute)</integer>")
        }
        lines.append("\(indent)</dict>")
    }

    private static func parseCalendarIntervals(_ raw: Any?) -> [LaunchdCalendarInterval] {
        if let single = raw as? [String: Any] {
            return [parseSingleCalendarDict(single)]
        }
        if let array = raw as? [[String: Any]] {
            return array.map(parseSingleCalendarDict)
        }
        return []
    }

    private static func parseSingleCalendarDict(_ dict: [String: Any]) -> LaunchdCalendarInterval {
        LaunchdCalendarInterval(
            month: intValue(dict["Month"]),
            day: intValue(dict["Day"]),
            weekday: intValue(dict["Weekday"]),
            hour: intValue(dict["Hour"]),
            minute: intValue(dict["Minute"])
        )
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int {
            return intVal
        }
        if let number = raw as? NSNumber {
            return number.intValue
        }
        return nil
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func failedParse(label: String, error: String) -> ParsedPlist {
        ParsedPlist(
            label: label,
            programArguments: [],
            workingDirectory: nil,
            runAtLoad: false,
            keepAlive: false,
            throttleInterval: nil,
            calendarIntervals: [],
            intervalSeconds: nil,
            watchPaths: [],
            environmentVariables: [:],
            stdoutPath: nil,
            stderrPath: nil,
            disabledFlag: nil,
            parseError: error
        )
    }
}
