import Foundation
import os

public struct LaunchdSubprocessResult: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let timedOut: Bool

    public init(stdout: String, stderr: String, exitCode: Int32, timedOut: Bool) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
    }
}

public enum LaunchdSubprocessError: Error, Equatable, Sendable {
    case spawnFailed(String)
}

public protocol LaunchdSubprocessRunning: Sendable {
    func run(_ executableURL: URL, arguments: [String], timeout: Duration?) async throws -> LaunchdSubprocessResult
}

public struct LaunchdProcessRunner: LaunchdSubprocessRunning {
    public init() {}

    public func run(
        _ executableURL: URL,
        arguments: [String],
        timeout: Duration? = .seconds(5)
    ) async throws -> LaunchdSubprocessResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let tracker = LaunchdExitTracker()
        process.terminationHandler = { _ in tracker.markExited() }

        try Task.checkCancellation()
        do {
            try process.run()
        } catch {
            throw LaunchdSubprocessError.spawnFailed("\(error)")
        }

        return try await withTaskCancellationHandler {
            async let outData: Data = drainFileHandle(outPipe.fileHandleForReading)
            async let errData: Data = drainFileHandle(errPipe.fileHandleForReading)

            let watchdog = timeout.map { budget in
                Task {
                    do {
                        try await Task.sleep(for: budget)
                    } catch {
                        return
                    }
                    if tracker.claimTimeout() {
                        process.terminate()
                    }
                }
            }

            let out = await outData
            let err = await errData
            await tracker.waitForExit()
            watchdog?.cancel()

            try Task.checkCancellation()
            return LaunchdSubprocessResult(
                stdout: String(decoding: out, as: UTF8.self),
                stderr: String(decoding: err, as: UTF8.self),
                exitCode: process.terminationStatus,
                timedOut: tracker.timedOut
            )
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }
}

private final class LaunchdExitTracker: Sendable {
    private struct State {
        var exited = false
        var timedOut = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var timedOut: Bool {
        lock.withLock { $0.timedOut }
    }

    func markExited() {
        let waiter = lock.withLock { state -> CheckedContinuation<Void, Never>? in
            state.exited = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func waitForExit() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let exited = lock.withLock { state -> Bool in
                if !state.exited {
                    state.waiter = continuation
                }
                return state.exited
            }
            if exited {
                continuation.resume()
            }
        }
    }

    func claimTimeout() -> Bool {
        lock.withLock { state in
            guard !state.exited else { return false }
            state.timedOut = true
            return true
        }
    }
}

private func drainFileHandle(_ handle: FileHandle) async -> Data {
    await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
        DispatchQueue.global(qos: .userInitiated).async {
            let data = (try? handle.readToEnd()) ?? Data()
            continuation.resume(returning: data)
        }
    }
}
