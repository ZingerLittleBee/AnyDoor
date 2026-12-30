import Foundation
import PluginInterface
import ScriptPluginRuntime
import XCTest
@testable import AnyDoor

/// Performance and resilience tests for Script Plugin cold-launch laziness
/// (ADR-0008) and off-`@MainActor` coalesced `FileScriptKeyValueStore`
/// persistence. Emits `10WH_BENCH:` lines so real macOS ARM64 CI timings are
/// captured directly in test logs.
@MainActor
final class ScriptPluginPerformanceTests: XCTestCase {

    // MARK: - Helpers

    private nonisolated static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
    }

    private func writePackage(
        at directory: URL,
        id: String,
        title: String,
        capabilities: [String] = ["toast", "store"]
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "id": id,
            "name": title,
            "description": "Benchmark fixture plugin \(title).",
            "version": "1.0.0",
            "apiVersion": 1,
            "capabilities": capabilities,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try manifestData.write(to: directory.appendingPathComponent("manifest.json"))

        let bundle = """
        anydoor.registerPlugin({
          rows: async function (query) {
            await anydoor.toast("info", "rows:\(id)");
            return [{ id: "row-\(id)", title: "\(title)", commit: "stayOpen" }];
          }
        });
        """
        try bundle.write(
            to: directory.appendingPathComponent("bundle.js"),
            atomically: true,
            encoding: .utf8
        )
    }

    // MARK: - 1. Lazy bootstrap benchmark (20 installed + 5 dev plugins)

    func testBootstrapWith20InstalledAndDevPluginsCreatesZeroJSContextsAndLazilyLoadsOnReload() async throws {
        let defaults = makeTemporaryDefaults()
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("script-perf-bootstrap-\(UUID().uuidString)", isDirectory: true)
        let packagesDir = rootDir.appendingPathComponent("packages", isDirectory: true)
        let devRootDir = rootDir.appendingPathComponent("dev", isDirectory: true)
        let storeDir = rootDir.appendingPathComponent("stores", isDirectory: true)
        try FileManager.default.createDirectory(at: packagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: devRootDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        var installedIDs: [ScriptPluginID] = []
        for i in 0..<20 {
            let rawID = "com.bench.installed.\(i)"
            let id = ScriptPluginID(rawID)
            installedIDs.append(id)
            let encoded = rawID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? rawID
            try writePackage(
                at: packagesDir.appendingPathComponent(encoded, isDirectory: true),
                id: rawID,
                title: "Installed Plugin \(i)"
            )
        }
        defaults.set(installedIDs.map(\.rawValue), forKey: ScriptPluginRegistry.installStateKey)

        var devPaths: [String] = []
        var devIDs: [ScriptPluginID] = []
        for i in 0..<5 {
            let rawID = "com.bench.dev.\(i)"
            devIDs.append(ScriptPluginID(rawID))
            let dir = devRootDir.appendingPathComponent("dev-\(i)", isDirectory: true)
            try writePackage(at: dir, id: rawID, title: "Dev Plugin \(i)")
            devPaths.append(dir.path)
        }
        defaults.set(true, forKey: ScriptPluginRegistry.developerModeKey)
        defaults.set(devPaths, forKey: ScriptPluginRegistry.devDirectoriesKey)

        let spy = ScriptCapabilitySpy()
        let host = ScriptRuntimeHarness.makeCapabilityHost(
            spy: spy,
            transport: RecordingFetchTransport(response: ScriptFetchResponse(status: 200, body: "{}")),
            storeDirectory: storeDir
        )
        let runtime = ScriptPluginRuntime(capabilityHost: host)
        let palette = CommandPaletteExtensions()
        let registry = ScriptPluginRegistry(
            runtime: runtime,
            packagesDirectory: packagesDir,
            paletteExtensions: palette,
            defaults: defaults,
            languageCode: { "en" },
            refreshCommandPalette: {}
        )
        defer { registry.setDeveloperMode(false) }

        let bootstrapStart = ContinuousClock.now
        registry.bootstrap()
        let bootstrapDuration = ContinuousClock.now - bootstrapStart

        // ADR-0008: zero JSContexts created and zero scripts evaluated at launch.
        XCTAssertEqual(runtime.activeContextCount, 0, "bootstrap() must not create any JSContext eagerly")
        XCTAssertEqual(registry.installedManifests.count, 20)
        XCTAssertEqual(registry.devPluginManifests.count, 5)
        XCTAssertEqual(palette.rowSources.count, 25)

        // Allow any stray detached Tasks a chance to run; still zero contexts.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runtime.activeContextCount, 0, "bootstrap() must not schedule background reload tasks")
        XCTAssertTrue(spy.toasts.isEmpty, "bootstrap() must not evaluate any plugin script")

        // First reload lazily instantiates ONLY the requested plugin's JSContext.
        let firstID = installedIDs[0]
        let firstSource = try XCTUnwrap(registry.rowSource(for: firstID))
        await firstSource.refresh()
        XCTAssertTrue(runtime.hasActiveContext(for: firstID))
        XCTAssertEqual(runtime.activeContextCount, 1, "only the refreshed plugin should instantiate a JSContext")
        XCTAssertEqual(firstSource.rows().map(\.title), ["Installed Plugin 0"])

        // Dev plugin also lazily loads on first refresh.
        let firstDevID = devIDs[0]
        let firstDevSource = try XCTUnwrap(registry.rowSource(for: firstDevID))
        XCTAssertFalse(runtime.hasActiveContext(for: firstDevID))
        await firstDevSource.refresh()
        XCTAssertTrue(runtime.hasActiveContext(for: firstDevID))
        XCTAssertEqual(firstDevSource.rows().map(\.title), ["Dev Plugin 0"])

        // Measure the full eager cost across all 20 installed plugins that
        // bootstrap() used to trigger eagerly on every cold launch.
        let eagerRuntime = ScriptPluginRuntime(capabilityHost: host)
        for i in 0..<20 {
            let rawID = "com.bench.installed.\(i)"
            let encoded = rawID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? rawID
            let pkg = try ScriptPluginPackage.load(
                fromDirectory: packagesDir.appendingPathComponent(encoded, isDirectory: true)
            )
            try eagerRuntime.load(pkg)
        }
        let eagerStart = ContinuousClock.now
        for id in installedIDs {
            let rows = try await eagerRuntime.buildRows(pluginID: id, query: "")
            XCTAssertEqual(rows.count, 1)
        }
        let eager20Duration = ContinuousClock.now - eagerStart
        XCTAssertEqual(eagerRuntime.activeContextCount, 20)

        let bootstrapMs = Self.milliseconds(bootstrapDuration)
        let eager20Ms = Self.milliseconds(eager20Duration)
        let speedup = eager20Ms / max(bootstrapMs, 0.001)
        print(String(
            format: "10WH_BENCH: script_plugin_bootstrap_20_plugins bootstrap_ms=%.2f eager_20_contexts_ms=%.2f launch_contexts=0 eager_contexts=%d speedup=%.1fx",
            bootstrapMs, eager20Ms, eagerRuntime.activeContextCount, speedup
        ))
        fflush(stdout)
    }

    // MARK: - 2. FileScriptKeyValueStore burst-write benchmark (200 x 1KB)

    func testFileScriptKeyValueStoreBurstWriteCoalescingAndBenchmark() async throws {
        let storeDir = ScriptPluginFixture.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let payload = String(repeating: "a", count: 1024)
        let writeCount = 200

        // Baseline: reproduce the previous uncoalesced per-set full JSON serialize + atomic write.
        let baselineURL = storeDir.appendingPathComponent("baseline-uncoalesced.json")
        var baselineDict: [String: ScriptValue] = [:]
        let uncoalescedStart = ContinuousClock.now
        for i in 0..<writeCount {
            baselineDict["k-\(i)"] = .string(payload)
            let object = baselineDict.mapValues(\.foundationJSON)
            let data = try JSONSerialization.data(withJSONObject: object)
            try data.write(to: baselineURL, options: .atomic)
        }
        let uncoalescedDuration = ContinuousClock.now - uncoalescedStart

        // Optimized: off-@MainActor coalesced FileScriptKeyValueStore.
        let pluginID = ScriptPluginID("com.bench.kv.coalesced")
        let store = FileScriptKeyValueStore(id: pluginID, directory: storeDir)
        let coalescedDuration = await Task.detached {
            let start = ContinuousClock.now
            for i in 0..<writeCount {
                await store.set("k-\(i)", value: .string(payload))
            }
            await store.flush()
            return ContinuousClock.now - start
        }.value

        XCTAssertEqual(
            store.diskWriteCount, 1,
            "200 burst writes followed by flush() must coalesce into 1 atomic disk write"
        )

        // Verify durability on disk via a brand-new store instance.
        let fresh = FileScriptKeyValueStore(id: pluginID, directory: storeDir)
        let freshKeys = await fresh.keys()
        let freshFirst = await fresh.get("k-0")
        let freshLast = await fresh.get("k-\(writeCount - 1)")
        XCTAssertEqual(freshKeys.count, writeCount)
        XCTAssertEqual(freshFirst, .string(payload))
        XCTAssertEqual(freshLast, .string(payload))

        // Verify raw file on disk is valid, uncorrupted JSON.
        let fileURL = FileScriptKeyValueStore.fileURL(for: pluginID, inDirectory: storeDir)
        let rawData = try Data(contentsOf: fileURL)
        let parsed = try JSONSerialization.jsonObject(with: rawData) as? [String: Any]
        XCTAssertEqual(parsed?.count, writeCount)

        // End-to-end JS benchmark: 200x `anydoor.store.set` from real JavaScriptCore.
        let jsPackageDir = try ScriptPluginFixture.writePackage(
            id: "com.bench.kv.js",
            capabilities: ["store"],
            bundle: """
            anydoor.registerPlugin({
              action: async function (rowID, actionID) {
                var payload = "x".repeat(1024);
                for (var i = 0; i < \(writeCount); i++) {
                  await anydoor.store.set("js-" + i, payload);
                }
                return "done";
              }
            });
            """
        )
        defer { try? FileManager.default.removeItem(at: jsPackageDir) }

        let host = ScriptRuntimeHarness.makeCapabilityHost(
            spy: ScriptCapabilitySpy(),
            transport: RecordingFetchTransport(response: ScriptFetchResponse(status: 200, body: "{}")),
            storeDirectory: storeDir
        )
        let runtime = ScriptPluginRuntime(capabilityHost: host)
        let jsPluginID = try runtime.load(fromDirectory: jsPackageDir)
        let jsStart = ContinuousClock.now
        let result = try await runtime.performAction(pluginID: jsPluginID, rowID: "r", actionID: "burst")
        await runtime.flushAllStores()
        let jsBurstDuration = ContinuousClock.now - jsStart
        XCTAssertEqual(result, .string("done"))

        let verifyJSStore = FileScriptKeyValueStore(id: jsPluginID, directory: storeDir)
        let jsKeys = await verifyJSStore.keys()
        let jsFirst = await verifyJSStore.get("js-0")
        let jsLast = await verifyJSStore.get("js-\(writeCount - 1)")
        XCTAssertEqual(jsKeys.count, writeCount)
        XCTAssertEqual(jsFirst, .string(String(repeating: "x", count: 1024)))
        XCTAssertEqual(jsLast, .string(String(repeating: "x", count: 1024)))

        let uncoalescedMs = Self.milliseconds(uncoalescedDuration)
        let coalescedMs = Self.milliseconds(coalescedDuration)
        let jsBurstMs = Self.milliseconds(jsBurstDuration)
        let speedup = uncoalescedMs / max(coalescedMs, 0.001)
        print(String(
            format: "10WH_BENCH: script_kv_store_200x1kb uncoalesced_ms=%.2f coalesced_ms=%.2f js_burst_ms=%.2f disk_writes=%d uncoalesced_writes=%d speedup=%.1fx",
            uncoalescedMs, coalescedMs, jsBurstMs, store.diskWriteCount, writeCount, speedup
        ))
        fflush(stdout)
    }

    // MARK: - 3. Bad condition: concurrent set/delete/get/keys burst off @MainActor

    nonisolated func testFileScriptKeyValueStoreConcurrentBurstMutations() async throws {
        let storeDir = ScriptPluginFixture.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let id = ScriptPluginID("com.bench.kv.concurrent")

        // Seed initial data on disk so concurrent tasks race against lazy disk loading.
        do {
            let seeder = FileScriptKeyValueStore(id: id, directory: storeDir)
            for i in 0..<10 {
                await seeder.set("seed-\(i)", value: .string("keep-\(i)"))
                await seeder.set("drop-\(i)", value: .string("remove-\(i)"))
            }
            await seeder.flush()
        }

        // Fresh, unloaded store hit concurrently by writers, deleters, and readers.
        let store = FileScriptKeyValueStore(id: id, directory: storeDir)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<50 {
                group.addTask {
                    await store.set("w-\(i)", value: .string("val-\(i)"))
                }
            }
            for i in 0..<10 {
                group.addTask {
                    await store.remove("drop-\(i)")
                }
            }
            for i in 0..<20 {
                group.addTask {
                    _ = await store.get("seed-\(i % 10)")
                    _ = await store.keys()
                }
            }
        }
        await store.flush()

        let fresh = FileScriptKeyValueStore(id: id, directory: storeDir)
        let keys = await fresh.keys()
        XCTAssertEqual(keys.count, 60)
        for i in 0..<10 {
            let seedVal = await fresh.get("seed-\(i)")
            XCTAssertEqual(seedVal, .string("keep-\(i)"), "pre-existing seed key must survive concurrent cold load")
            let droppedVal = await fresh.get("drop-\(i)")
            XCTAssertNil(droppedVal, "deleted key must stay removed")
        }
        for i in 0..<50 {
            let writtenVal = await fresh.get("w-\(i)")
            XCTAssertEqual(writtenVal, .string("val-\(i)"))
        }
    }

    // MARK: - 4. Bad condition: teardown / unload mid-debounce flushes without data loss

    func testTeardownMidDebounceFlushesCleanlyWithoutDataLoss() async throws {
        let storeDir = ScriptPluginFixture.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: storeDir) }

        // Subcase A: Store deallocates mid-debounce (10s window cannot expire naturally).
        let deinitID = ScriptPluginID("com.bench.kv.deinit")
        do {
            let store = FileScriptKeyValueStore(
                id: deinitID,
                directory: storeDir,
                flushDebounceInterval: 10.0
            )
            for i in 0..<10 {
                await store.set("d-\(i)", value: .number(Double(i)))
            }
            XCTAssertEqual(store.diskWriteCount, 0, "debounce timer should not have fired yet")
        }
        let afterDeinit = FileScriptKeyValueStore(id: deinitID, directory: storeDir)
        let afterDeinitKeys = await afterDeinit.keys()
        let afterDeinitLast = await afterDeinit.get("d-9")
        XCTAssertEqual(afterDeinitKeys.count, 10)
        XCTAssertEqual(afterDeinitLast, .number(9))

        // Subcase B & C: ScriptPluginRuntime synchronous unload() and async unloadAndFlush() mid-debounce.
        let pkgDir = try ScriptPluginFixture.writePackage(
            id: "com.bench.kv.teardown",
            capabilities: ["store"],
            bundle: """
            anydoor.registerPlugin({
              action: async function (rowID, actionID) {
                if (actionID === "writeSync") {
                  for (var i = 0; i < 15; i++) { await anydoor.store.set("s-" + i, i); }
                  return "ok";
                }
                if (actionID === "writeAsync") {
                  for (var j = 0; j < 15; j++) { await anydoor.store.set("a-" + j, j + 100); }
                  return "ok";
                }
                return await anydoor.store.get(rowID);
              }
            });
            """
        )
        defer { try? FileManager.default.removeItem(at: pkgDir) }

        let host = ScriptRuntimeHarness.makeCapabilityHost(
            spy: ScriptCapabilitySpy(),
            transport: RecordingFetchTransport(response: ScriptFetchResponse(status: 200, body: "{}")),
            storeDirectory: storeDir
        )

        // Synchronous unload mid-debounce.
        do {
            let runtime = ScriptPluginRuntime(capabilityHost: host)
            let id = try runtime.load(fromDirectory: pkgDir)
            _ = try await runtime.performAction(pluginID: id, rowID: "r", actionID: "writeSync")
            runtime.unload(id)
        }
        do {
            let runtime2 = ScriptPluginRuntime(capabilityHost: host)
            let id = try runtime2.load(fromDirectory: pkgDir)
            let val = try await runtime2.performAction(pluginID: id, rowID: "s-14", actionID: "read")
            XCTAssertEqual(val, .number(14))

            // Async unloadAndFlush mid-debounce.
            _ = try await runtime2.performAction(pluginID: id, rowID: "r", actionID: "writeAsync")
            await runtime2.unloadAndFlush(id)
        }
        do {
            let runtime3 = ScriptPluginRuntime(capabilityHost: host)
            let id = try runtime3.load(fromDirectory: pkgDir)
            let val = try await runtime3.performAction(pluginID: id, rowID: "a-14", actionID: "read")
            XCTAssertEqual(val, .number(114))
        }
    }

    // MARK: - 5. Bad condition: corrupt & missing store file recovery

    nonisolated func testCorruptAndMissingStoreFileRecovery() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("script-kv-recovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // Missing nested directory and file.
        let nestedDir = baseDir.appendingPathComponent("does/not/exist/yet", isDirectory: true)
        let missingID = ScriptPluginID("com.bench.kv.missing")
        let missingStore = FileScriptKeyValueStore(id: missingID, directory: nestedDir)
        let initialMissing = await missingStore.get("k")
        let initialKeys = await missingStore.keys()
        XCTAssertNil(initialMissing)
        XCTAssertTrue(initialKeys.isEmpty)
        await missingStore.set("created", value: .number(7))
        await missingStore.flush()

        let reopenedMissing = FileScriptKeyValueStore(id: missingID, directory: nestedDir)
        let reopenedVal = await reopenedMissing.get("created")
        XCTAssertEqual(reopenedVal, .number(7))

        // Corrupt truncated JSON file.
        let corruptID = ScriptPluginID("com.bench.kv.corrupt")
        let corruptURL = FileScriptKeyValueStore.fileURL(for: corruptID, inDirectory: nestedDir)
        try Data("{ truncated garbage".utf8).write(to: corruptURL)

        let corruptStore = FileScriptKeyValueStore(id: corruptID, directory: nestedDir)
        let corruptKeys = await corruptStore.keys()
        XCTAssertTrue(corruptKeys.isEmpty, "corrupt JSON must recover to empty store")
        await corruptStore.set("healed", value: .bool(true))
        await corruptStore.flush()

        let healedStore = FileScriptKeyValueStore(id: corruptID, directory: nestedDir)
        let healedVal = await healedStore.get("healed")
        XCTAssertEqual(healedVal, .bool(true))

        // Non-dictionary JSON file (array instead of object).
        let arrayID = ScriptPluginID("com.bench.kv.array")
        let arrayURL = FileScriptKeyValueStore.fileURL(for: arrayID, inDirectory: nestedDir)
        try Data("[1, 2, 3]".utf8).write(to: arrayURL)

        let arrayStore = FileScriptKeyValueStore(id: arrayID, directory: nestedDir)
        let arrayKeys = await arrayStore.keys()
        XCTAssertTrue(arrayKeys.isEmpty)
        await arrayStore.set("ok", value: .string("yes"))
        await arrayStore.flush()

        let healedArrayStore = FileScriptKeyValueStore(id: arrayID, directory: nestedDir)
        let arrayVal = await healedArrayStore.get("ok")
        XCTAssertEqual(arrayVal, .string("yes"))
    }

    // MARK: - 6. Automatic debounce flush without explicit flush()

    nonisolated func testDebounceTimerFlushesAutomaticallyWithoutExplicitFlush() async throws {
        let storeDir = ScriptPluginFixture.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let id = ScriptPluginID("com.bench.kv.autofire")
        let store = FileScriptKeyValueStore(
            id: id,
            directory: storeDir,
            flushDebounceInterval: 0.05
        )
        for i in 0..<20 {
            await store.set("auto-\(i)", value: .number(Double(i)))
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while store.diskWriteCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(store.diskWriteCount, 1, "20 rapid mutations should coalesce into 1 automatic debounced write")

        let fresh = FileScriptKeyValueStore(id: id, directory: storeDir)
        let freshKeys = await fresh.keys()
        XCTAssertEqual(freshKeys.count, 20)
        let lastVal = await fresh.get("auto-19")
        XCTAssertEqual(lastVal, .number(19))
    }
}
