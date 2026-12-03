import Foundation
import OSLog

private let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "clearNotifications")

struct SystemNotificationPass: Sendable, Equatable {
    var present: [SystemNotificationElement]
    var clearAllControls: [SystemNotificationClearAllControl] = []
    var isComplete: Bool
    var actedOn: UInt?
    var actedOnClearAll: SystemNotificationClearAllControl? = nil
}

protocol SystemNotificationSurface: Sendable {
    func pass(
        timeLimit: Duration,
        choose: @escaping @Sendable ([SystemNotificationElement], [SystemNotificationClearAllControl]) -> SystemNotificationActionChoice?
    ) async -> SystemNotificationPass
}

enum SystemNotificationDismissOutcome: Sendable, Equatable {
    case nothingToDismiss
    case dismissed
    case partial
    case failed
}

struct SystemNotificationDismisser<C: Clock<Duration>>: Sendable {
    let surface: any SystemNotificationSurface
    let labels: SystemNotificationDismissLabels
    let clock: C
    let settleInterval: Duration
    let dismissalWait: Duration
    let maxActions: Int
    let timeLimit: Duration

    private let finalLookReserve: Duration = .milliseconds(1_500)
    private let maxAttemptsPerElement = 3
    private let maxStalledPasses = 6
    private let maxIncompleteRereads = 3
    private let maxClearAllPresses = 3

    init(
        surface: any SystemNotificationSurface,
        labels: SystemNotificationDismissLabels,
        clock: C,
        settleInterval: Duration = .milliseconds(150),
        dismissalWait: Duration = .milliseconds(1_500),
        maxActions: Int = 100,
        timeLimit: Duration = .seconds(15)
    ) {
        self.surface = surface
        self.labels = labels
        self.clock = clock
        self.settleInterval = settleInterval
        self.dismissalWait = dismissalWait
        self.maxActions = maxActions
        self.timeLimit = timeLimit
    }

    func run() async -> SystemNotificationDismissOutcome {
        let deadline = clock.now.advanced(by: timeLimit)
        var attempts: [UInt: Int] = [:]
        var skipping: Set<UInt> = []
        var actedAt: [UInt: C.Instant] = [:]
        var previousIndexByID: [UInt: Int] = [:]
        var triedClearAll: Set<SystemNotificationClearAllAttempt> = []
        var clearAllPresses = 0
        var clearAllActedAt: C.Instant?
        var lastClearAllRole: String?
        var clearAllExhausted = false
        var actions = 0
        var confirmedDismissals = 0
        var mostSeen = 0
        var fewestSeen = Int.max
        var stalledPasses = 0
        var incompleteRereads = 0
        var onlyFinalLookLeft = false

        while true {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return .failed }
            let actingTime = remaining - settleInterval - finalLookReserve
            let mayAct = !onlyFinalLookLeft && actions < maxActions && actingTime > .zero
            let passTime = mayAct ? actingTime : remaining
            let isStalled = stalledPasses >= maxStalledPasses
            let labels = labels
            let now = clock.now
            let leaving = Set(actedAt.compactMap { id, instant in
                instant.duration(to: now) < dismissalWait ? id : nil
            })
            let skip = skipping.union(leaving)
            let fewest = fewestSeen
            let clearAllPending = clearAllActedAt.map { $0.duration(to: now) < dismissalWait } ?? false
            if clearAllActedAt != nil && !clearAllPending {
                clearAllActedAt = nil
                lastClearAllRole = nil
                if clearAllPresses >= maxClearAllPresses {
                    clearAllExhausted = true
                    logger.info("Header clear-all did not empty notifications within wait; falling back to per-notification dismissal")
                }
            }
            let allowClearAll = !clearAllExhausted && clearAllPresses < maxClearAllPresses
            let triedControls = triedClearAll
            let waitForClearAll = clearAllPending
            let previousClearAllRole = lastClearAllRole
            let pass = await surface.pass(timeLimit: passTime) { elements, clearAllControls in
                guard mayAct, !elements.isEmpty else { return nil }
                if waitForClearAll {
                    if allowClearAll,
                       previousClearAllRole == "AXMenuButton",
                       let controlChoice = SystemNotificationDismissPolicy.nextClearAllTarget(
                           in: clearAllControls,
                           labels: labels,
                           skipping: triedControls,
                           onlyMenuItems: true
                       ) {
                        return .clearAll(controlChoice)
                    }
                    return nil
                }
                if allowClearAll,
                   let controlChoice = SystemNotificationDismissPolicy.nextClearAllTarget(
                       in: clearAllControls,
                       labels: labels,
                       skipping: triedControls
                   ) {
                    return .clearAll(controlChoice)
                }
                guard !isStalled || elements.count < fewest else { return nil }
                return SystemNotificationDismissPolicy.nextTarget(in: elements, labels: labels, skipping: skip)
                    .map(SystemNotificationActionChoice.notification)
            }
            let count = pass.present.count
            let seenBefore = mostSeen
            mostSeen = max(mostSeen, count)

            var madeProgress = false
            if pass.isComplete {
                let presentIDs = Set(pass.present.map(\.id))
                let disappeared = actedAt.keys.filter { !presentIDs.contains($0) }
                for id in disappeared {
                    actedAt.removeValue(forKey: id)
                }
                if count < fewestSeen {
                    fewestSeen = count
                    stalledPasses = 0
                    madeProgress = true
                } else if !disappeared.isEmpty {
                    let siblingShifted = pass.present.enumerated().contains { index, element in
                        previousIndexByID[element.id].map { $0 != index } ?? false
                    }
                    if siblingShifted {
                        confirmedDismissals += disappeared.count
                        stalledPasses = 0
                        madeProgress = true
                    }
                }
                previousIndexByID = Dictionary(
                    pass.present.enumerated().map { ($0.element.id, $0.offset) },
                    uniquingKeysWith: { first, _ in first }
                )
            }

            if let control = pass.actedOnClearAll {
                triedClearAll.insert(SystemNotificationClearAllAttempt(id: control.id, label: control.label))
                clearAllPresses += 1
                clearAllActedAt = clock.now
                lastClearAllRole = control.role
                actions += 1
                await pause(before: deadline)
                continue
            }

            if let target = pass.actedOn {
                actedAt[target] = clock.now
                actions += 1
                attempts[target, default: 0] += 1
                if attempts[target, default: 0] >= maxAttemptsPerElement {
                    skipping.insert(target)
                }
                if !pass.isComplete && count < fewestSeen {
                    fewestSeen = count
                    stalledPasses = 0
                    madeProgress = true
                }
                if !madeProgress {
                    let hasLeavingInPresent = pass.present.contains { leaving.contains($0.id) }
                    if !hasLeavingInPresent {
                        stalledPasses += 1
                    }
                }
                await pause(before: deadline)
                continue
            }

            if pass.isComplete, count == 0 {
                if clearAllPresses > 0 {
                    logger.info("Header clear-all cleared notifications in \(clearAllPresses) press(es)")
                } else if confirmedDismissals > 0 {
                    logger.info("Per-notification dismissal cleared notifications (confirmed: \(confirmedDismissals))")
                }
                return actions > 0 ? .dismissed : .nothingToDismiss
            }

            if pass.isComplete, clearAllPending || pass.present.contains(where: { leaving.contains($0.id) }) {
                await pause(before: deadline)
                continue
            }

            if pass.isComplete {
                if confirmedDismissals > 0 {
                    logger.info("Per-notification dismissal ended with \(count) remaining (confirmed: \(confirmedDismissals))")
                }
                return (count < seenBefore || confirmedDismissals > 0) ? .partial : .failed
            }

            incompleteRereads += 1
            if incompleteRereads > maxIncompleteRereads {
                guard mayAct, passTime < finalLookReserve else { return .failed }
                onlyFinalLookLeft = true
            }
            await pause(before: deadline)
        }
    }

    private func pause(before deadline: C.Instant) async {
        let wait = min(settleInterval, clock.now.duration(to: deadline))
        guard wait > .zero else { return }
        try? await clock.sleep(for: wait)
    }
}

extension SystemNotificationDismisser where C == ContinuousClock {
    init(surface: any SystemNotificationSurface, labels: SystemNotificationDismissLabels) {
        self.init(surface: surface, labels: labels, clock: ContinuousClock())
    }
}
