import Darwin
import Dispatch
import Foundation
import os

final class CPUInteractionProbe: Sendable {
    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct State: @unchecked Sendable {
        var ringBuffer: [Double]
        var writeIndex: Int
        var sampleCount: Int
        var expectedTickMach: UInt64
        var isRunning: Bool
        var timer: DispatchSourceTimer?
        var activityToken: NSObjectProtocol?

        init(capacity: Int) {
            self.ringBuffer = Array(repeating: 0.0, count: capacity)
            self.writeIndex = 0
            self.sampleCount = 0
            self.expectedTickMach = 0
            self.isRunning = false
            self.timer = nil
            self.activityToken = nil
        }
    }

    private let capacity: Int
    private let intervalMs: Int
    private let intervalMachTicks: UInt64
    private let machTicksToMs: Double
    private let queue: DispatchQueue
    private let state: OSAllocatedUnfairLock<State>

    init(intervalMs: Int = 50, capacity: Int = 40) {
        let clampedInterval = max(10, intervalMs)
        let clampedCapacity = max(8, capacity)
        self.capacity = clampedCapacity
        self.intervalMs = clampedInterval

        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let numer = Double(info.numer == 0 ? 1 : info.numer)
        let denom = Double(info.denom == 0 ? 1 : info.denom)
        self.machTicksToMs = (numer / denom) / 1_000_000.0
        let intervalNs = Double(clampedInterval) * 1_000_000.0
        self.intervalMachTicks = UInt64((intervalNs * denom / numer).rounded())

        self.queue = DispatchQueue(
            label: "dev.bybee.AnyDoor.CPUInteractionProbe",
            qos: .userInteractive
        )
        self.state = OSAllocatedUnfairLock(initialState: State(capacity: clampedCapacity))
    }

    deinit {
        stop()
    }

    var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    var p95JitterMs: Double {
        let samples: [Double] = state.withLock { s in
            guard s.isRunning, s.sampleCount >= 5 else { return [] }
            let count = min(s.sampleCount, capacity)
            return Array(s.ringBuffer.prefix(count))
        }
        guard !samples.isEmpty else { return 0.0 }
        let sorted = samples.sorted()
        let rawIndex = Int(ceil(Double(sorted.count) * 0.95)) - 1
        let index = min(sorted.count - 1, max(0, rawIndex))
        return sorted[index]
    }

    func start() {
        let boxedTimer: UncheckedBox<DispatchSourceTimer?> = state.withLock { s in
            guard !s.isRunning else { return UncheckedBox(value: nil) }
            s.isRunning = true
            s.writeIndex = 0
            s.sampleCount = 0
            s.expectedTickMach = mach_absolute_time() &+ intervalMachTicks

            let token = ProcessInfo.processInfo.beginActivity(
                options: .latencyCritical,
                reason: "AnyDoor CPU interactivity probe"
            )
            s.activityToken = token

            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(
                deadline: .now() + .milliseconds(intervalMs),
                repeating: .milliseconds(intervalMs),
                leeway: .microseconds(500)
            )
            timer.setEventHandler { [weak self] in
                self?.recordTick()
            }
            s.timer = timer
            return UncheckedBox(value: timer)
        }
        boxedTimer.value?.resume()
    }

    func stop() {
        let boxedResources: UncheckedBox<(DispatchSourceTimer?, NSObjectProtocol?)> = state.withLock { s in
            let timer = s.timer
            let token = s.activityToken
            s.timer = nil
            s.activityToken = nil
            s.isRunning = false
            s.writeIndex = 0
            s.sampleCount = 0
            s.expectedTickMach = 0
            return UncheckedBox(value: (timer, token))
        }
        boxedResources.value.0?.setEventHandler {}
        boxedResources.value.0?.cancel()
        if let token = boxedResources.value.1 {
            ProcessInfo.processInfo.endActivity(token)
        }
    }

    func reset() {
        state.withLock { s in
            s.writeIndex = 0
            s.sampleCount = 0
            if s.isRunning {
                s.expectedTickMach = mach_absolute_time() &+ intervalMachTicks
            } else {
                s.expectedTickMach = 0
            }
        }
    }

    private func recordTick() {
        let now = mach_absolute_time()
        state.withLock { s in
            guard s.isRunning else { return }
            if s.expectedTickMach > 0 {
                let delayTicks = now > s.expectedTickMach ? (now - s.expectedTickMach) : 0
                let jitterMs = Double(delayTicks) * machTicksToMs
                s.ringBuffer[s.writeIndex] = jitterMs
                s.writeIndex = (s.writeIndex + 1) % capacity
                if s.sampleCount < capacity {
                    s.sampleCount += 1
                }
            }
            s.expectedTickMach = now &+ intervalMachTicks
        }
    }
}
