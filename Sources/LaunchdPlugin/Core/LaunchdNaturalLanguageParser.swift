import Darwin
import Foundation

public enum LaunchdNaturalLanguageParser {
    public static let templates: [LaunchdTemplate] = [
        LaunchdTemplate(
            id: "scheduled-script",
            titleKey: "launchd.template.scheduledScript",
            subtitleKey: "launchd.template.scheduledScript.subtitle",
            symbol: "calendar.badge.clock",
            sampleInputEn: "daily at 09:00 run ~/scripts/backup.sh",
            sampleInputZh: "每天 09:00 运行 ~/scripts/backup.sh"
        ),
        LaunchdTemplate(
            id: "always-on-daemon",
            titleKey: "launchd.template.alwaysOnDaemon",
            subtitleKey: "launchd.template.alwaysOnDaemon.subtitle",
            symbol: "bolt.circle",
            sampleInputEn: "keep alive run /opt/homebrew/bin/caddy run --config ~/Caddyfile",
            sampleInputZh: "开机常驻 运行 /opt/homebrew/bin/caddy run --config ~/Caddyfile"
        ),
        LaunchdTemplate(
            id: "folder-watcher",
            titleKey: "launchd.template.folderWatcher",
            subtitleKey: "launchd.template.folderWatcher.subtitle",
            symbol: "folder.badge.gearshape",
            sampleInputEn: "watch ~/Downloads run ~/scripts/organize.py",
            sampleInputZh: "监听 ~/Downloads 运行 ~/scripts/organize.py"
        ),
        LaunchdTemplate(
            id: "login-startup",
            titleKey: "launchd.template.loginStartup",
            subtitleKey: "launchd.template.loginStartup.subtitle",
            symbol: "sunrise",
            sampleInputEn: "at login run /bin/zsh -c 'echo started'",
            sampleInputZh: "登录时运行 /bin/zsh -c 'echo started'"
        ),
        LaunchdTemplate(
            id: "custom-plist",
            titleKey: "launchd.template.customPlist",
            subtitleKey: "launchd.template.customPlist.subtitle",
            symbol: "doc.text",
            sampleInputEn: "every 30 minutes run /bin/echo hello",
            sampleInputZh: "每 30 分钟运行 /bin/echo hello"
        ),
    ]

    public static func parse(
        input: String,
        domain: LaunchdDomain,
        customLabel: String = "",
        customName: String = "",
        uid: UInt32 = getuid(),
        username: String = NSUserName(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> LaunchdCreateDraft {
        let normalized = input
            .replacingOccurrences(of: "：", with: ":")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let (schedulePart, commandPart) = splitScheduleAndCommand(normalized)

        var scheduleKind: LaunchdScheduleKind = .onDemand
        var calendarIntervals: [LaunchdCalendarInterval] = []
        var intervalSeconds: Int?
        var watchPaths: [String] = []
        var runAtLoad = false
        var keepAlive = false
        var scheduleSummary = "On Demand"
        var residualCommand = commandPart

        if let weekly = parseWeekly(schedulePart, residual: &residualCommand) {
            scheduleKind = .calendar
            calendarIntervals = [weekly.interval]
            scheduleSummary = weekly.summary
        } else if let daily = parseDaily(schedulePart, residual: &residualCommand) {
            scheduleKind = .calendar
            calendarIntervals = [daily.interval]
            scheduleSummary = daily.summary
        } else if let interval = parseInterval(schedulePart, residual: &residualCommand) {
            scheduleKind = .interval
            intervalSeconds = interval.seconds
            scheduleSummary = interval.summary
        } else if let watch = parseWatch(schedulePart, homeDirectory: homeDirectory, residual: &residualCommand) {
            scheduleKind = .watchPaths
            watchPaths = [watch.expandedPath]
            scheduleSummary = watch.summary
        } else if matchesRegex(schedulePart, pattern: #"(?i)(开机常驻|常驻|保持运行|守护|keep\s*alive|always[\s-]*on|daemon)"#) {
            scheduleKind = .keepAlive
            runAtLoad = true
            keepAlive = true
            scheduleSummary = "Keep Alive (Run at Load)"
            if residualCommand.isEmpty {
                residualCommand = stripFirstMatch(
                    schedulePart,
                    pattern: #"(?i)(开机常驻|常驻|保持运行|守护|keep\s*alive|always[\s-]*on|daemon)"#
                )
            }
        } else if matchesRegex(schedulePart, pattern: #"(?i)(登录时|开机启动|开机运行|启动时|at\s+login|on\s+login|at\s+startup|run\s+at\s+load)"#) {
            scheduleKind = .onDemand
            runAtLoad = true
            scheduleSummary = "Run at Login"
            if residualCommand.isEmpty {
                residualCommand = stripFirstMatch(
                    schedulePart,
                    pattern: #"(?i)(登录时|开机启动|开机运行|启动时|at\s+login|on\s+login|at\s+startup|run\s+at\s+load)"#
                )
            }
        } else {
            runAtLoad = true
            scheduleSummary = "Run at Load"
            if residualCommand.isEmpty && !normalized.isEmpty {
                residualCommand = normalized
            }
        }

        let (programArguments, inferredScriptName) = buildProgramArguments(
            from: residualCommand,
            homeDirectory: homeDirectory
        )

        let slug = sanitizeSlug(inferredScriptName)
        let userSlug = sanitizeSlug(username, fallback: "user")

        let trimmedCustomLabel = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = trimmedCustomLabel.isEmpty ? "dev.\(userSlug).\(slug)" : trimmedCustomLabel

        let trimmedCustomName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDisplayName = trimmedCustomName.isEmpty ? titleCaseSlug(slug) : trimmedCustomName

        let effectiveDomain: LaunchdDomain = domain.isReadOnly ? .userAgent : domain
        let plistPath: String
        switch effectiveDomain {
        case .userAgent:
            plistPath = "\(homeDirectory)/Library/LaunchAgents/\(resolvedLabel).plist"
        case .globalAgent:
            plistPath = "/Library/LaunchAgents/\(resolvedLabel).plist"
        case .systemDaemon:
            plistPath = "/Library/LaunchDaemons/\(resolvedLabel).plist"
        case .appleSystem:
            plistPath = "\(homeDirectory)/Library/LaunchAgents/\(resolvedLabel).plist"
        }

        let stdoutPath: String
        let stderrPath: String
        if effectiveDomain == .systemDaemon {
            stdoutPath = "/var/log/\(resolvedLabel).out.log"
            stderrPath = "/var/log/\(resolvedLabel).err.log"
        } else {
            stdoutPath = "\(homeDirectory)/Library/Logs/AnyDoor/\(slug).out.log"
            stderrPath = "\(homeDirectory)/Library/Logs/AnyDoor/\(slug).err.log"
        }

        let environmentVariables = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        ]

        var draft = LaunchdCreateDraft(
            label: resolvedLabel,
            displayName: resolvedDisplayName,
            domain: effectiveDomain,
            programArguments: programArguments,
            workingDirectory: nil,
            runAtLoad: runAtLoad,
            keepAlive: keepAlive,
            scheduleKind: scheduleKind,
            calendarIntervals: calendarIntervals,
            intervalSeconds: intervalSeconds,
            watchPaths: watchPaths,
            environmentVariables: environmentVariables,
            stdoutPath: stdoutPath,
            stderrPath: stderrPath,
            scheduleSummary: scheduleSummary,
            plistPath: plistPath,
            plistXML: ""
        )

        draft.plistXML = LaunchdPlistCodec.generatePlistXML(for: draft)
        return draft
    }

    private static func splitScheduleAndCommand(_ text: String) -> (String, String) {
        let patterns = [
            #"(?:运行|执行|启动|调用)\s*"#,
            #"(?i)\b(?:run|execute|exec|start)\b\s+"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = text as NSString
            let range = NSRange(location: 0, length: ns.length)
            if let match = regex.firstMatch(in: text, range: range) {
                let left = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = ns.substring(from: match.range.location + match.range.length)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !right.isEmpty {
                    return (left, right)
                }
            }
        }
        return (text, "")
    }

    private struct CalendarParseResult {
        let interval: LaunchdCalendarInterval
        let summary: String
    }

    private static func parseWeekly(
        _ text: String,
        residual: inout String
    ) -> CalendarParseResult? {
        if let match = firstMatch(
            text,
            pattern: #"每(?:周|星期)(一|二|三|四|五|六|日|天)(?:\s*(\d{1,2})(?::(\d{2}))?)?"#
        ) {
            let dayToken = match.group(1) ?? "一"
            let weekday = chineseWeekday(dayToken)
            let hour = clamp(Int(match.group(2) ?? "") ?? 9, min: 0, max: 23)
            let minute = clamp(Int(match.group(3) ?? "") ?? 0, min: 0, max: 59)
            if residual.isEmpty {
                residual = match.remainder
            }
            let summary = String(format: "Weekly %@ %02d:%02d", weekdayDisplayName(weekday), hour, minute)
            return CalendarParseResult(
                interval: LaunchdCalendarInterval(weekday: weekday, hour: hour, minute: minute),
                summary: summary
            )
        }

        if let match = firstMatch(
            text,
            pattern: #"(?i)(?:every|weekly(?:\s+on)?)\s+(sunday|sun|monday|mon|tuesday|tue|wednesday|wed|thursday|thu|friday|fri|saturday|sat)(?:\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?)?"#
        ) {
            let dayToken = (match.group(1) ?? "monday").lowercased()
            let weekday = englishWeekday(dayToken)
            let hour = clamp(Int(match.group(2) ?? "") ?? 9, min: 0, max: 23)
            let minute = clamp(Int(match.group(3) ?? "") ?? 0, min: 0, max: 59)
            if residual.isEmpty {
                residual = match.remainder
            }
            let summary = String(format: "Weekly %@ %02d:%02d", weekdayDisplayName(weekday), hour, minute)
            return CalendarParseResult(
                interval: LaunchdCalendarInterval(weekday: weekday, hour: hour, minute: minute),
                summary: summary
            )
        }

        return nil
    }

    private static func parseDaily(
        _ text: String,
        residual: inout String
    ) -> CalendarParseResult? {
        if let match = firstMatch(
            text,
            pattern: #"每[天日](?:\s*(\d{1,2})(?::(\d{2}))?)?"#
        ) {
            let hour = clamp(Int(match.group(1) ?? "") ?? 9, min: 0, max: 23)
            let minute = clamp(Int(match.group(2) ?? "") ?? 0, min: 0, max: 59)
            if residual.isEmpty {
                residual = match.remainder
            }
            let summary = String(format: "Daily at %02d:%02d", hour, minute)
            return CalendarParseResult(
                interval: LaunchdCalendarInterval(hour: hour, minute: minute),
                summary: summary
            )
        }

        if let match = firstMatch(
            text,
            pattern: #"(?i)(?:daily|every\s+day)(?:\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?)?"#
        ) {
            let hour = clamp(Int(match.group(1) ?? "") ?? 9, min: 0, max: 23)
            let minute = clamp(Int(match.group(2) ?? "") ?? 0, min: 0, max: 59)
            if residual.isEmpty {
                residual = match.remainder
            }
            let summary = String(format: "Daily at %02d:%02d", hour, minute)
            return CalendarParseResult(
                interval: LaunchdCalendarInterval(hour: hour, minute: minute),
                summary: summary
            )
        }

        return nil
    }

    private struct IntervalParseResult {
        let seconds: Int
        let summary: String
    }

    private static func parseInterval(
        _ text: String,
        residual: inout String
    ) -> IntervalParseResult? {
        if let match = firstMatch(text, pattern: #"每\s*(\d+)\s*(秒|分钟|分|小时|时|天)"#) {
            let amount = max(1, Int(match.group(1) ?? "1") ?? 1)
            let unit = match.group(2) ?? "分钟"
            let (multiplier, label): (Int, String)
            switch unit {
            case "秒": (multiplier, label) = (1, amount == 1 ? "second" : "seconds")
            case "分钟", "分": (multiplier, label) = (60, amount == 1 ? "minute" : "minutes")
            case "小时", "时": (multiplier, label) = (3600, amount == 1 ? "hour" : "hours")
            case "天": (multiplier, label) = (86400, amount == 1 ? "day" : "days")
            default: (multiplier, label) = (60, "minutes")
            }
            if residual.isEmpty {
                residual = match.remainder
            }
            return IntervalParseResult(
                seconds: amount * multiplier,
                summary: "Every \(amount) \(label)"
            )
        }

        if let match = firstMatch(
            text,
            pattern: #"(?i)every\s+(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d)\b"#
        ) {
            let amount = max(1, Int(match.group(1) ?? "1") ?? 1)
            let unit = (match.group(2) ?? "minutes").lowercased()
            let (multiplier, label): (Int, String)
            if unit.hasPrefix("s") {
                (multiplier, label) = (1, amount == 1 ? "second" : "seconds")
            } else if unit.hasPrefix("m") {
                (multiplier, label) = (60, amount == 1 ? "minute" : "minutes")
            } else if unit.hasPrefix("h") {
                (multiplier, label) = (3600, amount == 1 ? "hour" : "hours")
            } else {
                (multiplier, label) = (86400, amount == 1 ? "day" : "days")
            }
            if residual.isEmpty {
                residual = match.remainder
            }
            return IntervalParseResult(
                seconds: amount * multiplier,
                summary: "Every \(amount) \(label)"
            )
        }

        if let match = firstMatch(text, pattern: #"(?i)(每小时|hourly)"#) {
            if residual.isEmpty {
                residual = match.remainder
            }
            return IntervalParseResult(seconds: 3600, summary: "Every hour")
        }

        if let match = firstMatch(text, pattern: #"(?i)(每分钟|minutely)"#) {
            if residual.isEmpty {
                residual = match.remainder
            }
            return IntervalParseResult(seconds: 60, summary: "Every minute")
        }

        return nil
    }

    private struct WatchParseResult {
        let expandedPath: String
        let summary: String
    }

    private static func parseWatch(
        _ text: String,
        homeDirectory: String,
        residual: inout String
    ) -> WatchParseResult? {
        if let match = firstMatch(text, pattern: #"(?:监听|监控|监视)\s+(\S+)"#) {
            let rawPath = match.group(1) ?? "~/Downloads"
            let expanded = expandTilde(rawPath, homeDirectory: homeDirectory)
            if residual.isEmpty {
                residual = match.remainder
            }
            return WatchParseResult(expandedPath: expanded, summary: "Watch \(rawPath)")
        }

        if let match = firstMatch(text, pattern: #"(?i)watch(?:\s+folder|\s+path)?\s+(\S+)"#) {
            let rawPath = match.group(1) ?? "~/Downloads"
            let expanded = expandTilde(rawPath, homeDirectory: homeDirectory)
            if residual.isEmpty {
                residual = match.remainder
            }
            return WatchParseResult(expandedPath: expanded, summary: "Watch \(rawPath)")
        }

        return nil
    }

    private static func buildProgramArguments(
        from commandText: String,
        homeDirectory: String
    ) -> ([String], String) {
        let rawTokens = tokenizeShellCommand(commandText)
        guard !rawTokens.isEmpty else {
            return (["/bin/echo", "hello"], "custom-task")
        }

        let expandedTokens = rawTokens.map { expandTilde($0, homeDirectory: homeDirectory) }
        guard let first = expandedTokens.first else {
            return (["/bin/echo", "hello"], "custom-task")
        }

        let lower = first.lowercased()
        let finalArgs: [String]
        let inferredNameSource: String

        if lower.hasSuffix(".sh") || lower.hasSuffix(".zsh") {
            finalArgs = ["/bin/zsh"] + expandedTokens
            inferredNameSource = URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
        } else if lower.hasSuffix(".py") {
            let python = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/python3")
                ? "/opt/homebrew/bin/python3"
                : "/usr/bin/python3"
            finalArgs = [python] + expandedTokens
            inferredNameSource = URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
        } else if lower.hasSuffix(".js") || lower.hasSuffix(".mjs") {
            let node = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/node")
                ? "/opt/homebrew/bin/node"
                : "/usr/local/bin/node"
            finalArgs = [node] + expandedTokens
            inferredNameSource = URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
        } else {
            finalArgs = expandedTokens
            inferredNameSource = URL(fileURLWithPath: first).deletingPathExtension().lastPathComponent
        }

        return (finalArgs, inferredNameSource)
    }

    private static func tokenizeShellCommand(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaping = false

        for ch in input {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaping = true
                continue
            }
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }

        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func expandTilde(_ token: String, homeDirectory: String) -> String {
        if token == "~" {
            return homeDirectory
        }
        if token.hasPrefix("~/") {
            return homeDirectory + String(token.dropFirst())
        }
        return token
    }

    private static func sanitizeSlug(_ raw: String, fallback: String = "custom-task") -> String {
        let lower = raw.lowercased()
        var result = ""
        var previousDash = false
        for scalar in lower.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                result.unicodeScalars.append(scalar)
                previousDash = false
            } else if !previousDash && !result.isEmpty {
                result.append("-")
                previousDash = true
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        return result.isEmpty ? fallback : result
    }

    private static func titleCaseSlug(_ slug: String) -> String {
        slug.split(separator: "-")
            .map { part in
                let word = String(part)
                return word.prefix(1).uppercased() + word.dropFirst()
            }
            .joined(separator: " ")
    }

    private struct RegexMatchResult {
        private let nsString: NSString
        private let match: NSTextCheckingResult

        init(text: String, match: NSTextCheckingResult) {
            self.nsString = text as NSString
            self.match = match
        }

        func group(_ index: Int) -> String? {
            guard index < match.numberOfRanges else { return nil }
            let range = match.range(at: index)
            guard range.location != NSNotFound else { return nil }
            return nsString.substring(with: range)
        }

        var remainder: String {
            let end = match.range.location + match.range.length
            guard end < nsString.length else { return "" }
            return nsString.substring(from: end).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func firstMatch(_ text: String, pattern: String) -> RegexMatchResult? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return RegexMatchResult(text: text, match: match)
    }

    private static func matchesRegex(_ text: String, pattern: String) -> Bool {
        firstMatch(text, pattern: pattern) != nil
    }

    private static func stripFirstMatch(_ text: String, pattern: String) -> String {
        guard let match = firstMatch(text, pattern: pattern) else { return "" }
        return match.remainder
    }

    private static func chineseWeekday(_ token: String) -> Int {
        switch token {
        case "日", "天": return 0
        case "一": return 1
        case "二": return 2
        case "三": return 3
        case "四": return 4
        case "五": return 5
        case "六": return 6
        default: return 1
        }
    }

    private static func englishWeekday(_ token: String) -> Int {
        switch token {
        case "sunday", "sun": return 0
        case "monday", "mon": return 1
        case "tuesday", "tue": return 2
        case "wednesday", "wed": return 3
        case "thursday", "thu": return 4
        case "friday", "fri": return 5
        case "saturday", "sat": return 6
        default: return 1
        }
    }

    private static func weekdayDisplayName(_ weekday: Int) -> String {
        switch weekday {
        case 0, 7: return "Sunday"
        case 1: return "Monday"
        case 2: return "Tuesday"
        case 3: return "Wednesday"
        case 4: return "Thursday"
        case 5: return "Friday"
        case 6: return "Saturday"
        default: return "Monday"
        }
    }

    private static func clamp(_ value: Int, min lower: Int, max upper: Int) -> Int {
        Swift.max(lower, Swift.min(upper, value))
    }
}
