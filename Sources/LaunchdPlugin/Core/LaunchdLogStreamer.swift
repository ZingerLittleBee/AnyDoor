import Foundation

public enum LaunchdLogStreamer {
    public typealias LiveLogTailer = LaunchdPlugin.LiveLogTailer

    public static func readTailLines(
        path: String,
        maxBytes: Int = 65_536,
        maxLines: Int = 120
    ) -> [String] {
        guard maxBytes > 0, maxLines > 0 else { return [] }
        let expandedPath = NSString(string: path).expandingTildeInPath
        guard let handle = FileHandle(forReadingAtPath: expandedPath) else {
            return []
        }
        defer {
            try? handle.close()
        }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            return []
        }
        guard fileSize > 0 else { return [] }

        let limit = UInt64(maxBytes)
        let offset = fileSize > limit ? fileSize - limit : 0
        do {
            try handle.seek(toOffset: offset)
        } catch {
            return []
        }

        let data: Data
        do {
            data = try handle.readToEnd() ?? Data()
        } catch {
            return []
        }
        guard !data.isEmpty else { return [] }

        let decoded = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = decoded.components(separatedBy: "\n")

        if offset > 0, lines.count > 1 {
            lines.removeFirst()
        }
        if lines.last == "" {
            lines.removeLast()
        }
        if lines.count > maxLines {
            return Array(lines.suffix(maxLines))
        }
        return lines
    }
}

public actor LiveLogTailer {
    private var pollingTask: Task<Void, Never>?

    public init() {}

    deinit {
        pollingTask?.cancel()
    }

    public func start(
        stdoutPath: String?,
        stderrPath: String?,
        onLines: @escaping @Sendable ([LaunchdLogEntry]) -> Void
    ) {
        pollingTask?.cancel()

        let normalizedOut = normalizePath(stdoutPath)
        let normalizedErrRaw = normalizePath(stderrPath)
        let normalizedErr = (normalizedErrRaw == normalizedOut) ? nil : normalizedErrRaw

        guard normalizedOut != nil || normalizedErr != nil else {
            pollingTask = nil
            return
        }

        pollingTask = Task.detached(priority: .utility) {
            var stdoutOffset = currentFileSize(at: normalizedOut)
            var stderrOffset = currentFileSize(at: normalizedErr)
            var stdoutRemainder = ""
            var stderrRemainder = ""

            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(1500))
                } catch {
                    break
                }
                if Task.isCancelled { break }

                var entries: [LaunchdLogEntry] = []

                if let outPath = normalizedOut {
                    let lines = readAppendedLines(
                        path: outPath,
                        offset: &stdoutOffset,
                        remainder: &stdoutRemainder
                    )
                    for line in lines {
                        entries.append(
                            LaunchdLogEntry(
                                id: UUID().uuidString,
                                stream: .stdout,
                                text: line
                            )
                        )
                    }
                }

                if let errPath = normalizedErr {
                    let lines = readAppendedLines(
                        path: errPath,
                        offset: &stderrOffset,
                        remainder: &stderrRemainder
                    )
                    for line in lines {
                        entries.append(
                            LaunchdLogEntry(
                                id: UUID().uuidString,
                                stream: .stderr,
                                text: line
                            )
                        )
                    }
                }

                if !entries.isEmpty && !Task.isCancelled {
                    onLines(entries)
                }
            }
        }
    }

    public func stop() {
        pollingTask?.cancel()
        pollingTask = nil
    }
}

private func normalizePath(_ path: String?) -> String? {
    guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
        return nil
    }
    return NSString(string: trimmed).expandingTildeInPath
}

private func currentFileSize(at path: String?) -> UInt64 {
    guard let path else { return 0 }
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
          let size = attributes[.size] as? NSNumber
    else {
        return 0
    }
    return size.uint64Value
}

private func readAppendedLines(
    path: String,
    offset: inout UInt64,
    remainder: inout String
) -> [String] {
    guard let handle = FileHandle(forReadingAtPath: path) else {
        return []
    }
    defer {
        try? handle.close()
    }

    let fileSize: UInt64
    do {
        fileSize = try handle.seekToEnd()
    } catch {
        return []
    }

    if fileSize < offset {
        offset = 0
        remainder = ""
    }

    guard fileSize > offset else {
        return []
    }

    let maxChunk: UInt64 = 131_072
    if fileSize - offset > maxChunk {
        offset = fileSize - maxChunk
        remainder = ""
    }

    do {
        try handle.seek(toOffset: offset)
    } catch {
        return []
    }

    let data: Data
    do {
        data = try handle.readToEnd() ?? Data()
    } catch {
        return []
    }

    offset += UInt64(data.count)
    guard !data.isEmpty else { return [] }

    let chunk = String(decoding: data, as: UTF8.self)
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    let combined = remainder + chunk
    var parts = combined.components(separatedBy: "\n")

    if combined.hasSuffix("\n") {
        remainder = ""
        if parts.last == "" {
            parts.removeLast()
        }
    } else if let last = parts.popLast() {
        if last.utf8.count > 16_384 {
            parts.append(last)
            remainder = ""
        } else {
            remainder = last
        }
    }

    return parts
}
