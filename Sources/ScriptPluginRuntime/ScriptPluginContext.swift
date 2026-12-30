import Foundation
import JavaScriptCore
import JavaScriptCoreWatchdog
import PluginInterface

/// One plugin's execution home: a single `JSContext` confined to its own serial
/// queue (ADR-0008). Capability calls trampoline to the main actor and resolve
/// back on the queue; a hard watchdog (JavaScriptCore's execution-time-limit for
/// synchronous runaways, plus a host wall-clock timeout for never-settling
/// promises) destroys a hung context, which is recreated lazily on the next
/// invocation.
///
/// `@unchecked Sendable` is load-bearing and narrow: every stored property that
/// touches JavaScriptCore (`context`, `anydoor`,
/// `pendingResolvers`, `nextToken`) is read and written **only** inside a block
/// dispatched on `queue`. `JSValue`s never leave the queue — results are decoded
/// to `ScriptValue` on the queue before any `await` resumes.
final class ScriptPluginContext: @unchecked Sendable {
    let id: ScriptPluginID

    private let package: ScriptPluginPackage
    private let declaredCapabilities: Set<ScriptCapability>
    private let capabilityHost: ScriptCapabilityHost
    private let store: FileScriptKeyValueStore?
    private let timeout: TimeInterval
    private let diagnostics: any ScriptPluginDiagnostics
    private let queue: DispatchQueue

    // MARK: Queue-confined JavaScriptCore state

    private var context: JSContext?
    private var anydoor: JSValue?
    private var pendingResolvers: [Int: (resolve: JSValue, reject: JSValue)] = [:]
    private var nextToken = 0

    init(
        id: ScriptPluginID,
        package: ScriptPluginPackage,
        capabilityHost: ScriptCapabilityHost,
        store: FileScriptKeyValueStore?,
        timeout: TimeInterval,
        diagnostics: any ScriptPluginDiagnostics = NullScriptPluginDiagnostics()
    ) {
        self.id = id
        self.package = package
        self.declaredCapabilities = package.manifest.capabilities
        self.capabilityHost = capabilityHost
        self.store = store
        self.timeout = timeout
        self.diagnostics = diagnostics
        self.queue = DispatchQueue(label: "dev.bybee.AnyDoor.script-plugin.\(id.rawValue)")
    }

    /// Record a diagnostic event for this plugin. Every caller is already on the
    /// plugin queue; `diagnostics` serializes its own writes.
    private func record(_ category: ScriptDiagnosticCategory, _ message: String) {
        diagnostics.record(ScriptDiagnosticEvent(pluginID: id, category: category, message: message))
    }

    // MARK: - Invocation

    /// Run a plugin entry point under the watchdog and return its decoded result.
    /// A synchronous runaway is killed by the engine's execution-time-limit; a
    /// never-settling async result is killed by the wall-clock timeout. Either
    /// way the context is destroyed and the caller gets `.timedOut`.
    func invoke(_ entryPoint: String, arguments: [ScriptValue]) async throws -> ScriptValue {
        try await withCheckedThrowingContinuation { continuation in
            let box = InvocationBox(continuation: continuation)

            // The timeout timer lives on the same serial queue. If the queue is
            // blocked by a synchronous loop it cannot fire — but the engine's
            // execution-time-limit ends that loop, after which `runInvocation`
            // finishes first and cancels this. For a never-settling promise the
            // queue is idle, so this fires and tears the context down.
            let timeoutWork = DispatchWorkItem { [weak self] in
                self?.finish(box, result: .failure(ScriptPluginError.timedOut), tearDown: true)
            }
            box.timeoutWork = timeoutWork
            queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

            queue.async { [weak self] in
                self?.runInvocation(entryPoint, arguments: arguments, box: box)
            }
        }
    }

    /// Tear down the plugin's context and queue state (used on uninstall).
    ///
    /// Dispatched **async** on purpose: `teardown()` is called from the main
    /// actor (the registry's uninstall path), and a synchronous `queue.sync`
    /// would block that actor until the queue drains. If a synchronous runaway
    /// were mid-flight that wait could last until the execution-time-limit fires
    /// (up to `timeout`, 30 s in production), freezing the UI. Queuing the
    /// destroy behind any in-flight work lets uninstall return immediately;
    /// script deactivation has no external side effects, so nothing depends on
    /// the teardown having completed before uninstall proceeds. `self` is
    /// retained by the block, so the context outlives its removal from the
    /// runtime until the destroy runs.
    func teardown() {
        queue.async { [self] in destroyContext() }
        store?.flushSync()
    }

    /// Tear down the plugin's context and flush any coalesced key-value store
    /// writes off the main actor.
    func teardownAndFlush() async {
        queue.async { [self] in destroyContext() }
        await store?.flush()
    }

    func flushStore() async {
        await store?.flush()
    }

    func flushStoreSync() {
        store?.flushSync()
    }

    // MARK: - Queue-confined internals

    private func runInvocation(_ entryPoint: String, arguments: [ScriptValue], box: InvocationBox) {
        let context: JSContext
        do {
            context = try ensureContext()
        } catch {
            // The runtime could not bring the context up: unreadable bundle, a
            // bundle that threw, or a plugin that never registered — a load
            // refusal for the diagnostics log (user story 21).
            record(.loadRefused, describe(error))
            finish(box, result: .failure(error), tearDown: false)
            return
        }

        context.exception = nil
        guard let anydoor else {
            finish(box, result: .failure(ScriptPluginError.pluginNotRegistered), tearDown: false)
            return
        }

        guard anydoor.invokeMethod("__isRegistered", withArguments: [])?.toBool() == true else {
            finish(box, result: .failure(ScriptPluginError.pluginNotRegistered), tearDown: false)
            return
        }
        guard anydoor.invokeMethod("__hasEntry", withArguments: [entryPoint])?.toBool() == true else {
            finish(box, result: .failure(ScriptPluginError.entryPointMissing(entryPoint)), tearDown: false)
            return
        }

        let argsArray = ScriptValue.array(arguments).makeJSValue(in: context)
        guard let promise = anydoor.invokeMethod("__dispatch", withArguments: [entryPoint, argsArray]) else {
            finish(box, result: .failure(ScriptPluginError.invocationFailed("dispatch unavailable")), tearDown: false)
            return
        }

        // A synchronous throw or an execution-time-limit termination shows up as
        // an exception on the context after the dispatch call returns.
        if let exception = context.exception {
            context.exception = nil
            finishForException(exception, box: box)
            return
        }

        attachSettlement(to: promise, in: context, box: box)

        // Attaching `.then` drains microtasks; a runaway that surfaced during the
        // drain lands here.
        if let exception = context.exception {
            context.exception = nil
            finishForException(exception, box: box)
        }
    }

    private func attachSettlement(to promise: JSValue, in context: JSContext, box: InvocationBox) {
        let onFulfilled: @convention(block) (JSValue) -> Void = { [weak self] result in
            self?.finish(box, result: .success(ScriptValue(jsValue: result)), tearDown: false)
        }
        let onRejected: @convention(block) (JSValue) -> Void = { [weak self] reason in
            let message = Self.describeThrown(reason)
            self?.finish(box, result: .failure(ScriptPluginError.invocationFailed(message)), tearDown: false)
        }
        let fulfilledValue = JSValue(object: onFulfilled, in: context)
        let rejectedValue = JSValue(object: onRejected, in: context)
        promise.invokeMethod("then", withArguments: [fulfilledValue as Any, rejectedValue as Any])
    }

    private func finishForException(_ exception: JSValue, box: InvocationBox) {
        let description = Self.describeThrown(exception)
        // CONSTRAINT: JavaScriptCore's execution-time-limit aborts a synchronous
        // runaway with an uncatchable exception that stringifies to
        // "JavaScript execution terminated." — there is no structured flag for
        // it (the shim arms the limit with a NULL callback), so a watchdog kill
        // is recognized only by that text. The classification is asymmetric on
        // purpose: a false positive (a plugin that throws its own message
        // containing "terminated") merely destroys a healthy context, which is
        // lazily recreated on the next invocation — wasteful, not harmful. The
        // failure mode to avoid is a false negative (a real kill NOT matching),
        // which would keep a poisoned context; the engine's wording makes that
        // path unreachable today. Revisit if the shim ever adopts a callback
        // that can report the kill directly.
        if description.localizedCaseInsensitiveContains("terminated") {
            finish(box, result: .failure(ScriptPluginError.timedOut), tearDown: true)
        } else {
            finish(box, result: .failure(ScriptPluginError.invocationFailed(description)), tearDown: false)
        }
    }

    /// Resolve an invocation exactly once. Every caller — the settlement
    /// callbacks, the exception paths, and the timeout timer (scheduled with
    /// `queue.asyncAfter`) — already runs on the plugin queue, so the resume
    /// guard needs no locking.
    private func finish(_ box: InvocationBox, result: Result<ScriptValue, Error>, tearDown: Bool) {
        guard !box.hasResumed else { return }
        box.hasResumed = true
        box.timeoutWork?.cancel()
        // A tear-down finish carrying `.timedOut` is a watchdog kill (either the
        // wall-clock timer or the engine's execution-time-limit) — log it before
        // the context is destroyed.
        if case .failure(let error) = result, case ScriptPluginError.timedOut = error {
            record(.watchdogKill, "invocation exceeded the \(timeout)s watchdog and was terminated")
        }
        if tearDown { destroyContext() }
        box.continuation.resume(with: result)
    }

    private func ensureContext() throws -> JSContext {
        if let context { return context }

        guard let context = JSContext() else {
            throw ScriptPluginError.bundleEvaluationFailed("could not create JSContext")
        }
        if #available(macOS 13.3, *) {
            context.isInspectable = true
        }
        // Swallow the default console spew; exceptions are read explicitly.
        context.exceptionHandler = { _, _ in }

        // Arm the synchronous-runaway watchdog for this context's whole life.
        ADJSCArmExecutionTimeLimit(context.jsGlobalContextRef, timeout)

        context.evaluateScript(ScriptRuntimePrelude.source)
        guard let anydoor = context.objectForKeyedSubscript("anydoor"), !anydoor.isUndefined else {
            throw ScriptPluginError.bundleEvaluationFailed("prelude did not install anydoor")
        }
        injectCapabilities(into: anydoor, context: context)

        let source = try package.readBundleSource()
        context.evaluateScript(source, withSourceURL: package.bundleURL)
        if let exception = context.exception {
            context.exception = nil
            throw ScriptPluginError.bundleEvaluationFailed(exception.toString() ?? "bundle threw")
        }
        guard anydoor.invokeMethod("__isRegistered", withArguments: [])?.toBool() == true else {
            throw ScriptPluginError.pluginNotRegistered
        }

        self.context = context
        self.anydoor = anydoor
        return context
    }

    private func destroyContext() {
        if let context {
            ADJSCDisarmExecutionTimeLimit(context.jsGlobalContextRef)
        }
        pendingResolvers.removeAll()
        anydoor = nil
        context = nil
    }

    // MARK: - Promise plumbing (queue-confined)

    private func makePromise(in context: JSContext) -> (promise: JSValue, token: Int) {
        let token = nextToken
        nextToken += 1
        let promise = JSValue(newPromiseIn: context) { [weak self] resolve, reject in
            guard let resolve, let reject else { return }
            self?.pendingResolvers[token] = (resolve, reject)
        }
        return (promise ?? JSValue(undefinedIn: context) ?? JSValue(), token)
    }

    /// Settle a capability promise from off-queue work; hops onto the queue.
    private func settle(token: Int, _ outcome: CapabilityOutcome) {
        queue.async { [weak self] in self?.resolveOnQueue(token: token, outcome) }
    }

    /// Resolve/reject a pending capability promise. Must already be on the queue.
    private func resolveOnQueue(token: Int, _ outcome: CapabilityOutcome) {
        guard let context, let pair = pendingResolvers.removeValue(forKey: token) else { return }
        switch outcome {
        case .void:
            pair.resolve.call(withArguments: [JSValue(undefinedIn: context) as Any])
        case let .value(value):
            pair.resolve.call(withArguments: [value.makeJSValue(in: context)])
        case let .fetchResponse(response):
            pair.resolve.call(withArguments: [response.makeJSObject(in: context)])
        case let .failure(message):
            // A capability rejected the plugin's promise (fetch failed, invalid
            // openURL, …). Record it before rejecting, so a capability error is
            // in the plugin's log even when the plugin swallows the rejection.
            record(.capabilityError, message)
            let error = context.objectForKeyedSubscript("Error")?.construct(withArguments: [message])
            pair.reject.call(withArguments: [error ?? message as Any])
        }
    }

    // MARK: - Capability injection

    private func injectCapabilities(into anydoor: JSValue, context: JSContext) {
        for capability in ScriptCapability.allCases where declaredCapabilities.contains(capability) {
            inject(capability, into: anydoor, context: context)
        }
    }

    /// The single site pairing each capability with its JS surface. Exhaustive
    /// on purpose: a new `ScriptCapability` case fails to compile until it is
    /// given an injection here, so a capability can never be declared in a
    /// manifest yet silently missing from the context.
    private func inject(_ capability: ScriptCapability, into anydoor: JSValue, context: JSContext) {
        switch capability {
        case .fetch: injectFetch(into: anydoor)
        case .store: injectStore(into: anydoor, context: context)
        case .toast: injectToast(into: anydoor)
        case .pasteboard: injectPasteboard(into: anydoor)
        case .delay: injectDelay(into: anydoor)
        case .openURL: injectOpenURL(into: anydoor)
        case .translate: injectTranslate(into: anydoor)
        }
    }

    /// Shared skeleton for a promise-returning capability: mint a promise, run
    /// `work` in a task (which hops to whatever isolation it declares), and
    /// settle the promise back on the plugin queue. Must be called on the queue,
    /// which every capability block already is — JS only executes there.
    private func settleFromTask(
        in context: JSContext,
        _ work: @escaping @Sendable () async -> CapabilityOutcome
    ) -> JSValue {
        let (promise, token) = makePromise(in: context)
        Task {
            let outcome = await work()
            self.settle(token: token, outcome)
        }
        return promise
    }

    private func injectFetch(into anydoor: JSValue) {
        let transport = capabilityHost.transport
        let block: @convention(block) (JSValue, JSValue) -> JSValue = { [weak self] urlValue, optionsValue in
            guard let self, let context = self.context else { return JSValue() }
            let request = Self.decodeFetchRequest(url: urlValue, options: optionsValue)
            return self.settleFromTask(in: context) {
                do {
                    return .fetchResponse(try await transport.fetch(request))
                } catch {
                    return .failure("fetch failed: \(error.localizedDescription)")
                }
            }
        }
        anydoor.setObject(block, forKeyedSubscript: "fetch" as NSString)
    }

    private func injectStore(into anydoor: JSValue, context: JSContext) {
        // The store is Sendable and off-@MainActor; capture it directly so
        // capability calls never hop onto the main actor.
        guard let storeObject = JSValue(newObjectIn: context) else { return }
        let store = self.store

        let get: @convention(block) (JSValue) -> JSValue = { [weak self] keyValue in
            guard let self, let context = self.context else { return JSValue() }
            let key = keyValue.toString() ?? ""
            return self.settleFromTask(in: context) {
                guard let store else { return .value(.null) }
                return .value(await store.get(key) ?? .null)
            }
        }
        let set: @convention(block) (JSValue, JSValue) -> JSValue = { [weak self] keyValue, valueValue in
            guard let self, let context = self.context else { return JSValue() }
            let key = keyValue.toString() ?? ""
            let value = ScriptValue(jsValue: valueValue)
            return self.settleFromTask(in: context) {
                await store?.set(key, value: value)
                return .void
            }
        }
        let remove: @convention(block) (JSValue) -> JSValue = { [weak self] keyValue in
            guard let self, let context = self.context else { return JSValue() }
            let key = keyValue.toString() ?? ""
            return self.settleFromTask(in: context) {
                await store?.remove(key)
                return .void
            }
        }
        let keys: @convention(block) () -> JSValue = { [weak self] in
            guard let self, let context = self.context else { return JSValue() }
            return self.settleFromTask(in: context) {
                let allKeys = await store?.keys() ?? []
                return .value(.array(allKeys.map(ScriptValue.string)))
            }
        }
        storeObject.setObject(get, forKeyedSubscript: "get" as NSString)
        storeObject.setObject(set, forKeyedSubscript: "set" as NSString)
        storeObject.setObject(remove, forKeyedSubscript: "delete" as NSString)
        storeObject.setObject(keys, forKeyedSubscript: "keys" as NSString)
        anydoor.setObject(storeObject, forKeyedSubscript: "store" as NSString)
    }

    private func injectToast(into anydoor: JSValue) {
        let present = capabilityHost.presentToast
        let id = id
        let block: @convention(block) (JSValue, JSValue) -> JSValue = { [weak self] kindValue, messageValue in
            guard let self, let context = self.context else { return JSValue() }
            let toast = Self.makeToast(
                kind: kindValue.toString() ?? "info",
                message: messageValue.toString() ?? ""
            )
            return self.settleFromTask(in: context) { @MainActor in
                present(id, toast)
                return .void
            }
        }
        anydoor.setObject(block, forKeyedSubscript: "toast" as NSString)
    }

    private func injectPasteboard(into anydoor: JSValue) {
        let write = capabilityHost.writePasteboard
        let block: @convention(block) (JSValue) -> JSValue = { [weak self] textValue in
            guard let self, let context = self.context else { return JSValue() }
            let text = textValue.toString() ?? ""
            return self.settleFromTask(in: context) { @MainActor in
                write(text)
                return .void
            }
        }
        anydoor.setObject(block, forKeyedSubscript: "copy" as NSString)
    }

    private func injectTranslate(into anydoor: JSValue) {
        let translate = capabilityHost.translate
        let block: @convention(block) (JSValue) -> JSValue = { [weak self] textValue in
            guard let self, let context = self.context else { return JSValue() }
            let text = textValue.toString() ?? ""
            return self.settleFromTask(in: context) {
                // Enforced runtime-side so the cap holds for every host:
                // free providers have hard length limits and LLM providers
                // bill by volume, so reject instead of truncating.
                guard text.count <= ScriptCapabilityHost.maxTranslateCharacters else {
                    return .failure(
                        "translate: text exceeds \(ScriptCapabilityHost.maxTranslateCharacters) characters")
                }
                do {
                    return .value(.string(try await translate(text)))
                } catch {
                    return .failure("translate failed: \(error.localizedDescription)")
                }
            }
        }
        anydoor.setObject(block, forKeyedSubscript: "translate" as NSString)
    }

    private func injectDelay(into anydoor: JSValue) {
        let block: @convention(block) (JSValue) -> JSValue = { [weak self] msValue in
            guard let self, let context = self.context else { return JSValue() }
            let milliseconds = max(0, msValue.toDouble())
            let (promise, token) = self.makePromise(in: context)
            // The one capability with no off-queue work: a timer scheduled on
            // the plugin queue resolves the promise in place.
            self.queue.asyncAfter(deadline: .now() + milliseconds / 1000.0) { [weak self] in
                self?.resolveOnQueue(token: token, .void)
            }
            return promise
        }
        anydoor.setObject(block, forKeyedSubscript: "delay" as NSString)
    }

    private func injectOpenURL(into anydoor: JSValue) {
        let open = capabilityHost.openURL
        let block: @convention(block) (JSValue) -> JSValue = { [weak self] urlValue in
            guard let self, let context = self.context else { return JSValue() }
            let string = urlValue.toString() ?? ""
            return self.settleFromTask(in: context) { @MainActor in
                guard let url = URL(string: string) else {
                    return .failure("openURL: invalid URL \(string)")
                }
                // Confine openURL to its declared surface — the default browser
                // (ADR-0009). A non-web scheme (file://, custom app schemes)
                // would reach past the capability, so reject it with the same
                // capability error path fetch uses; the JS caller gets a
                // rejected promise and the rejection lands in the plugin's
                // diagnostics log.
                guard ScriptOpenURLPolicy.allows(url) else {
                    return .failure("openURL: only http and https URLs are permitted, got \(string)")
                }
                open(url)
                return .void
            }
        }
        anydoor.setObject(block, forKeyedSubscript: "openURL" as NSString)
    }

    // MARK: - Helpers

    private static func decodeFetchRequest(url: JSValue, options: JSValue) -> ScriptFetchRequest {
        let urlString = url.toString() ?? ""
        var method = "GET"
        var headers: [String: String] = [:]
        var body: String?
        if options.isObject {
            if let methodValue = options.objectForKeyedSubscript("method"), methodValue.isString {
                method = methodValue.toString() ?? method
            }
            if let headerValue = options.objectForKeyedSubscript("headers"), headerValue.isObject,
               let dictionary = headerValue.toDictionary() as? [String: Any] {
                for (key, value) in dictionary {
                    headers[key] = String(describing: value)
                }
            }
            if let bodyValue = options.objectForKeyedSubscript("body"), bodyValue.isString {
                body = bodyValue.toString()
            }
        }
        return ScriptFetchRequest(url: urlString, method: method, headers: headers, body: body)
    }

    /// A human-readable one-liner for a runtime error, for the diagnostics log.
    private func describe(_ error: Error) -> String {
        switch error {
        case ScriptPluginError.bundleUnreadable(let name): return "bundle unreadable: \(name)"
        case ScriptPluginError.bundleEvaluationFailed(let message): return "bundle evaluation failed: \(message)"
        case ScriptPluginError.pluginNotRegistered: return "plugin never called anydoor.registerPlugin"
        default: return String(describing: error)
        }
    }

    /// Stringify a thrown JS value, appending its `stack` when the engine
    /// attached one. Dev Plugin mode surfaces this whole message (message +
    /// stack) to the author; installed plugins show only a generic inline string,
    /// so carrying the stack here costs a normal user nothing (user story 21).
    private static func describeThrown(_ value: JSValue) -> String {
        let message = value.toString() ?? "unknown error"
        guard value.isObject,
              let stack = value.objectForKeyedSubscript("stack")?.toString(),
              !stack.isEmpty,
              !message.contains(stack) else {
            return message
        }
        return "\(message)\n\(stack)"
    }

    private static func makeToast(kind: String, message: String) -> PluginToast {
        switch kind.lowercased() {
        case "success": return .success(message)
        case "failure", "error": return .failure(message)
        default: return .info(message)
        }
    }
}

/// Per-invocation resume guard. Created on the caller's actor but read and
/// written only on the plugin queue thereafter, which is what makes the
/// `@unchecked Sendable` sound.
private final class InvocationBox: @unchecked Sendable {
    let continuation: CheckedContinuation<ScriptValue, Error>
    var hasResumed = false
    var timeoutWork: DispatchWorkItem?

    init(continuation: CheckedContinuation<ScriptValue, Error>) {
        self.continuation = continuation
    }
}

/// The Sendable result of a capability's off-queue work, converted to a JSValue
/// back on the plugin queue.
private enum CapabilityOutcome: Sendable {
    case void
    case value(ScriptValue)
    case fetchResponse(ScriptFetchResponse)
    case failure(String)
}

private extension ScriptFetchResponse {
    func makeJSObject(in context: JSContext) -> JSValue {
        guard let object = JSValue(newObjectIn: context) else {
            return JSValue(undefinedIn: context) ?? JSValue()
        }
        object.setObject(status, forKeyedSubscript: "status" as NSString)
        object.setObject(status >= 200 && status < 300, forKeyedSubscript: "ok" as NSString)
        object.setObject(headers, forKeyedSubscript: "headers" as NSString)
        object.setObject(body, forKeyedSubscript: "body" as NSString)
        return object
    }
}
