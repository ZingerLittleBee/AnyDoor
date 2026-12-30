import Foundation
import os
import XCTest
@testable import AnyDoor

/// Thread-safe in-memory WebDAV server with configurable validator modes,
/// simulated per-verb/per-peer latency, fault injection, and traffic counters.
private final class InstrumentedDAVServer: Sendable {
    enum ValidatorMode: Sendable {
        /// Standard WebDAV server returning both `getetag` and `getlastmodified` in PROPFIND
        /// as well as `ETag` and `Last-Modified` on GET (with `If-None-Match` -> 304).
        case propfindETagAndLastModified
        /// Server omitting ETag everywhere and returning only `getlastmodified` / `Last-Modified`.
        case propfindLastModifiedOnly
        /// Server omitting validators in PROPFIND, returning `ETag` on GET and honoring `If-None-Match`.
        case getETagOnly
        /// Minimal legacy server returning neither ETag nor Last-Modified anywhere.
        case none
    }

    struct StoredFile: Sendable {
        var data: Data
        var etag: String
        var lastModified: String
    }

    struct Metrics: Sendable {
        var propfindCount = 0
        var getCount = 0
        var notModifiedCount = 0
        var propfindBytes = 0
        var getBytes = 0
        var maxConcurrentGets = 0
        var lastPropfindBody: String?

        var totalRPCs: Int { propfindCount + getCount }
        var totalBytes: Int { propfindBytes + getBytes }
    }

    private struct State: Sendable {
        var files: [String: StoredFile] = [:]
        var directoryExists = true
        var validatorMode: ValidatorMode = .propfindETagAndLastModified
        var propfindDelayNanoseconds: UInt64 = 0
        var getDelayNanoseconds: UInt64 = 0
        var getDelayByPeer: [String: UInt64] = [:]
        var droppedPeerNames: Set<String> = []
        var unauthorizedPeerNames: Set<String> = []
        var statusOverrideByPeer: [String: Int] = [:]
        var inFlightGets = 0
        var metrics = Metrics()
    }

    private let username: String
    private let password: String
    private let state: OSAllocatedUnfairLock<State>

    init(
        username: String = "bee",
        password: String = "secret",
        validatorMode: ValidatorMode = .propfindETagAndLastModified,
        propfindDelayNanoseconds: UInt64 = 0,
        getDelayNanoseconds: UInt64 = 0
    ) {
        self.username = username
        self.password = password
        var initial = State()
        initial.validatorMode = validatorMode
        initial.propfindDelayNanoseconds = propfindDelayNanoseconds
        initial.getDelayNanoseconds = getDelayNanoseconds
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    var executor: SyncHTTPExecutor {
        { [self] request in
            try await handle(request)
        }
    }

    var metrics: Metrics {
        state.withLock { $0.metrics }
    }

    func resetMetrics() {
        state.withLock { $0.metrics = Metrics() }
    }

    func setDirectoryExists(_ exists: Bool) {
        state.withLock { $0.directoryExists = exists }
    }

    func setFile(_ name: String, data: Data, etag: String, lastModified: String) {
        state.withLock {
            $0.files[name] = StoredFile(data: data, etag: etag, lastModified: lastModified)
        }
    }

    func removeFile(_ name: String) {
        state.withLock { _ = $0.files.removeValue(forKey: name) }
    }

    func setDroppedPeers(_ names: Set<String>) {
        state.withLock { $0.droppedPeerNames = names }
    }

    func setUnauthorizedPeers(_ names: Set<String>) {
        state.withLock { $0.unauthorizedPeerNames = names }
    }

    func setPeerDelay(_ name: String, nanoseconds: UInt64) {
        state.withLock { $0.getDelayByPeer[name] = nanoseconds }
    }

    func setStatusOverride(_ name: String, status: Int?) {
        state.withLock { $0.statusOverrideByPeer[name] = status }
    }

    private func handle(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let expectedAuth = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        let authHeader = request.value(forHTTPHeaderField: "Authorization")
        let method = request.httpMethod ?? "GET"
        let name = url.lastPathComponent

        switch method {
        case "PROPFIND":
            let requestBodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
            let delay: UInt64 = state.withLock { s in
                if let requestBodyText {
                    s.metrics.lastPropfindBody = requestBodyText
                }
                return s.propfindDelayNanoseconds
            }
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            return state.withLock { s in
                guard authHeader == expectedAuth else {
                    return Self.respond(url, 401)
                }
                guard s.directoryExists else {
                    return Self.respond(url, 404)
                }
                s.metrics.propfindCount += 1
                let basePath = url.path.hasSuffix("/") ? url.path : url.path + "/"
                var xml = #"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">"#
                xml += "<D:response><D:href>\(url.path)</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                for fileName in s.files.keys.sorted() {
                    guard let file = s.files[fileName] else { continue }
                    xml += "<D:response><D:href>\(basePath)\(fileName)</D:href>"
                    switch s.validatorMode {
                    case .propfindETagAndLastModified:
                        xml += "<D:propstat><D:prop><D:resourcetype/><D:getetag>\(Self.xmlEscape(file.etag))</D:getetag><D:getlastmodified>\(Self.xmlEscape(file.lastModified))</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"
                    case .propfindLastModifiedOnly:
                        xml += "<D:propstat><D:prop><D:resourcetype/><D:getlastmodified>\(Self.xmlEscape(file.lastModified))</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"
                        xml += "<D:propstat><D:prop><D:getetag/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>"
                    case .getETagOnly, .none:
                        xml += "<D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"
                    }
                    xml += "</D:response>"
                }
                xml += "</D:multistatus>"
                let body = Data(xml.utf8)
                s.metrics.propfindBytes += body.count
                return Self.respond(url, 207, body)
            }

        case "GET":
            let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            let ifModifiedSince = request.value(forHTTPHeaderField: "If-Modified-Since")
            let delay: UInt64 = state.withLock { s in
                s.inFlightGets += 1
                if s.inFlightGets > s.metrics.maxConcurrentGets {
                    s.metrics.maxConcurrentGets = s.inFlightGets
                }
                return s.getDelayByPeer[name] ?? s.getDelayNanoseconds
            }
            defer {
                state.withLock { s in
                    s.inFlightGets -= 1
                }
            }
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            return try state.withLock { s in
                s.metrics.getCount += 1
                guard authHeader == expectedAuth else {
                    return Self.respond(url, 401)
                }
                if s.unauthorizedPeerNames.contains(name) {
                    return Self.respond(url, 401)
                }
                if s.droppedPeerNames.contains(name) {
                    throw URLError(.networkConnectionLost)
                }
                if let statusOverride = s.statusOverrideByPeer[name] {
                    return Self.respond(url, statusOverride)
                }
                guard let file = s.files[name] else {
                    return Self.respond(url, 404)
                }
                var headers: [String: String] = [:]
                switch s.validatorMode {
                case .propfindETagAndLastModified:
                    headers["ETag"] = file.etag
                    headers["Last-Modified"] = file.lastModified
                case .propfindLastModifiedOnly:
                    headers["Last-Modified"] = file.lastModified
                case .getETagOnly:
                    headers["ETag"] = file.etag
                case .none:
                    break
                }

                if let ifNoneMatch,
                   let serverETag = headers["ETag"],
                   ifNoneMatch == serverETag
                {
                    s.metrics.notModifiedCount += 1
                    return Self.respond(url, 304, Data(), headers: headers)
                }
                if let ifModifiedSince,
                   let serverLastModified = headers["Last-Modified"],
                   ifModifiedSince == serverLastModified
                {
                    s.metrics.notModifiedCount += 1
                    return Self.respond(url, 304, Data(), headers: headers)
                }

                s.metrics.getBytes += file.data.count
                return Self.respond(url, 200, file.data, headers: headers)
            }

        default:
            return Self.respond(url, 405)
        }
    }

    private static func respond(
        _ url: URL,
        _ status: Int,
        _ data: Data = Data(),
        headers: [String: String]? = nil
    ) -> (Data, HTTPURLResponse) {
        (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }

    private static func xmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

final class SyncWebDAVPerformanceTests: XCTestCase {

    private let baseURL = URL(string: "https://dav.example.com/AnyDoor")!

    private func makeTransport(
        server: InstrumentedDAVServer,
        maxConcurrentPeerFetches: Int = SyncWebDAVTransport.defaultMaxConcurrentPeerFetches,
        password: String = "secret"
    ) -> SyncWebDAVTransport {
        SyncWebDAVTransport(
            config: SyncWebDAVConfiguration(baseURL: baseURL, username: "bee", password: password),
            maxConcurrentPeerFetches: maxConcurrentPeerFetches,
            execute: server.executor
        )
    }

    private func makeSizedDocument(
        deviceID: String,
        version: Int = 1,
        targetBytes: Int = 50_000
    ) throws -> Data {
        var entries: [SyncKey: SyncEntry] = [:]
        let clock = SyncTimestamp(
            wallMillis: 1_700_000_000_000 + Int64(version),
            counter: version,
            deviceID: deviceID
        )
        let chunk = String(repeating: "x", count: 400)
        let count = max(1, targetBytes / 500)
        for index in 0..<count {
            entries[.setting(key: "bench.\(deviceID).k\(index)")] = SyncEntry(
                payload: .setting(.string("v\(version)-\(chunk)")),
                clock: clock
            )
        }
        return try SyncStateCodec.encode(SyncDocument(
            deviceID: deviceID,
            deviceName: "Device \(deviceID)",
            entries: entries
        ))
    }

    private func populatePeers(
        on server: InstrumentedDAVServer,
        count: Int,
        targetBytes: Int = 50_000
    ) throws -> [String] {
        var ids: [String] = []
        for index in 1...count {
            let id = String(format: "peer-%02d", index)
            let data = try makeSizedDocument(deviceID: id, version: 1, targetBytes: targetBytes)
            server.setFile(
                SyncStateFile.name(forDeviceID: id),
                data: data,
                etag: "\"\(id)-v1\"",
                lastModified: "Tue, 29 Dec 2026 12:00:00 GMT"
            )
            ids.append(id)
        }
        return ids
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000.0
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000.0
    }

    // MARK: - Benchmarks

    func testSteadyStatePollingBenchmark() async throws {
        let peerCount = 10
        let pollCount = 20
        let rttNs: UInt64 = 15_000_000 // 15 ms simulated RTT

        // Baseline: uncached legacy server (no validators) + serial fetch (pre-change behavior).
        let baselineServer = InstrumentedDAVServer(
            validatorMode: .none,
            propfindDelayNanoseconds: rttNs,
            getDelayNanoseconds: rttNs
        )
        let expectedIDs = try populatePeers(on: baselineServer, count: peerCount, targetBytes: 50_000)
        let baselineTransport = makeTransport(server: baselineServer, maxConcurrentPeerFetches: 1)

        let clock = ContinuousClock()
        let baselineStart = clock.now
        for _ in 0..<pollCount {
            let docs = try await baselineTransport.readPeerDocuments(excludingDeviceID: "own-id")
            XCTAssertEqual(docs.map(\.deviceID), expectedIDs)
        }
        let baselineMs = milliseconds(clock.now - baselineStart)
        let baselineMetrics = baselineServer.metrics

        // Optimized: ETag/Last-Modified cached transport across 20 steady-state polls (after warm-up)
        // plus measurement of the full 20-poll window including cold start.
        let optimizedServer = InstrumentedDAVServer(
            validatorMode: .propfindETagAndLastModified,
            propfindDelayNanoseconds: rttNs,
            getDelayNanoseconds: rttNs
        )
        _ = try populatePeers(on: optimizedServer, count: peerCount, targetBytes: 50_000)
        let optimizedTransport = makeTransport(server: optimizedServer)

        let sessionStart = clock.now
        let coldDocs = try await optimizedTransport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(coldDocs.map(\.deviceID), expectedIDs)
        for _ in 1..<pollCount {
            let docs = try await optimizedTransport.readPeerDocuments(excludingDeviceID: "own-id")
            XCTAssertEqual(docs.map(\.deviceID), expectedIDs)
        }
        let sessionMs = milliseconds(clock.now - sessionStart)
        let sessionMetrics = optimizedServer.metrics

        // Pure 20-poll steady-state window (cached transport).
        optimizedServer.resetMetrics()
        let steadyStart = clock.now
        for _ in 0..<pollCount {
            let docs = try await optimizedTransport.readPeerDocuments(excludingDeviceID: "own-id")
            XCTAssertEqual(docs.map(\.deviceID), expectedIDs)
        }
        let steadyMs = milliseconds(clock.now - steadyStart)
        let steadyMetrics = optimizedServer.metrics

        // Verify PROPFIND requested getetag and getlastmodified.
        let propfindBody = try XCTUnwrap(steadyMetrics.lastPropfindBody)
        XCTAssertTrue(propfindBody.contains("getetag"))
        XCTAssertTrue(propfindBody.contains("getlastmodified"))

        let rpcRatio = Double(baselineMetrics.totalRPCs) / Double(max(1, steadyMetrics.totalRPCs))
        let byteRatio = Double(baselineMetrics.totalBytes) / Double(max(1, steadyMetrics.totalBytes))
        let timeRatio = baselineMs / max(0.001, steadyMs)

        print(String(
            format: "10WH_BENCH: steady_state_20polls_10peers_50KB_15msRTT baseline_rpcs=%d optimized_rpcs=%d rpc_reduction=%.1fx baseline_gets=%d optimized_gets=%d baseline_bytes=%d optimized_bytes=%d byte_reduction=%.1fx baseline_ms=%.1f optimized_ms=%.1f speedup=%.1fx",
            baselineMetrics.totalRPCs,
            steadyMetrics.totalRPCs,
            rpcRatio,
            baselineMetrics.getCount,
            steadyMetrics.getCount,
            baselineMetrics.totalBytes,
            steadyMetrics.totalBytes,
            byteRatio,
            baselineMs,
            steadyMs,
            timeRatio
        ))
        print(String(
            format: "10WH_BENCH: full_session_1cold_19steady_10peers_50KB_15msRTT baseline_rpcs=%d session_rpcs=%d baseline_bytes=%d session_bytes=%d baseline_ms=%.1f session_ms=%.1f speedup=%.1fx",
            baselineMetrics.totalRPCs,
            sessionMetrics.totalRPCs,
            baselineMetrics.totalBytes,
            sessionMetrics.totalBytes,
            baselineMs,
            sessionMs,
            baselineMs / max(0.001, sessionMs)
        ))

        XCTAssertEqual(baselineMetrics.getCount, peerCount * pollCount)
        XCTAssertEqual(steadyMetrics.getCount, 0)
        XCTAssertEqual(steadyMetrics.propfindCount, pollCount)
        XCTAssertEqual(sessionMetrics.getCount, peerCount)
        XCTAssertEqual(optimizedTransport.cachedPeerCount, peerCount)
        XCTAssertGreaterThan(byteRatio, 50.0)
        XCTAssertGreaterThan(timeRatio, 5.0)
    }

    func testColdConcurrentFetchBenchmark() async throws {
        let peerCount = 10
        let getLatencyNs: UInt64 = 40_000_000 // 40 ms simulated latency
        let propfindLatencyNs: UInt64 = 10_000_000

        let serialServer = InstrumentedDAVServer(
            validatorMode: .propfindETagAndLastModified,
            propfindDelayNanoseconds: propfindLatencyNs,
            getDelayNanoseconds: getLatencyNs
        )
        let expectedIDs = try populatePeers(on: serialServer, count: peerCount, targetBytes: 50_000)
        let serialTransport = makeTransport(server: serialServer, maxConcurrentPeerFetches: 1)

        let concurrentServer = InstrumentedDAVServer(
            validatorMode: .propfindETagAndLastModified,
            propfindDelayNanoseconds: propfindLatencyNs,
            getDelayNanoseconds: getLatencyNs
        )
        _ = try populatePeers(on: concurrentServer, count: peerCount, targetBytes: 50_000)
        let concurrentTransport = makeTransport(server: concurrentServer)

        let clock = ContinuousClock()
        let serialStart = clock.now
        let serialDocs = try await serialTransport.readPeerDocuments(excludingDeviceID: "own-id")
        let serialMs = milliseconds(clock.now - serialStart)

        let concurrentStart = clock.now
        let concurrentDocs = try await concurrentTransport.readPeerDocuments(excludingDeviceID: "own-id")
        let concurrentMs = milliseconds(clock.now - concurrentStart)

        let speedup = serialMs / max(0.001, concurrentMs)
        let concurrentMetrics = concurrentServer.metrics

        print(String(
            format: "10WH_BENCH: cold_fetch_10peers_50KB_40msRTT serial_ms=%.1f concurrent_ms=%.1f speedup=%.2fx peak_concurrency=%d",
            serialMs,
            concurrentMs,
            speedup,
            concurrentMetrics.maxConcurrentGets
        ))

        XCTAssertEqual(serialDocs.map(\.deviceID), expectedIDs)
        XCTAssertEqual(concurrentDocs, serialDocs)
        XCTAssertEqual(serialServer.metrics.maxConcurrentGets, 1)
        XCTAssertGreaterThanOrEqual(concurrentMetrics.maxConcurrentGets, 2)
        XCTAssertLessThanOrEqual(
            concurrentMetrics.maxConcurrentGets,
            SyncWebDAVTransport.defaultMaxConcurrentPeerFetches
        )
        XCTAssertLessThan(concurrentMs, serialMs * 0.6)
    }

    // MARK: - Caching, Fallbacks, and Bad Conditions

    func testLastModifiedOnlyServerCachesWithoutETag() async throws {
        let server = InstrumentedDAVServer(validatorMode: .propfindLastModifiedOnly)
        let p1 = SyncStateFile.name(forDeviceID: "peer-1")
        let p2 = SyncStateFile.name(forDeviceID: "peer-2")
        server.setFile(p1, data: try makeSizedDocument(deviceID: "peer-1", version: 1, targetBytes: 1_000), etag: "\"ignored\"", lastModified: "Tue, 29 Dec 2026 12:00:00 GMT")
        server.setFile(p2, data: try makeSizedDocument(deviceID: "peer-2", version: 1, targetBytes: 1_000), etag: "\"ignored\"", lastModified: "Tue, 29 Dec 2026 12:00:00 GMT")

        let transport = makeTransport(server: server)

        let first = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(first.map(\.deviceID), ["peer-1", "peer-2"])
        XCTAssertEqual(server.metrics.getCount, 2)

        // Unchanged Last-Modified -> 0 GETs.
        server.resetMetrics()
        let second = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(second, first)
        XCTAssertEqual(server.metrics.getCount, 0)

        // Update peer-2 with new Last-Modified -> only peer-2 is fetched.
        let updatedData = try makeSizedDocument(deviceID: "peer-2", version: 2, targetBytes: 1_000)
        server.setFile(p2, data: updatedData, etag: "\"ignored\"", lastModified: "Tue, 29 Dec 2026 12:01:30 GMT")
        server.resetMetrics()
        let third = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(server.metrics.getCount, 1)
        XCTAssertEqual(third.map(\.deviceID), ["peer-1", "peer-2"])
        XCTAssertNotEqual(third[1], first[1])
        XCTAssertEqual(third[0], first[0])
    }

    func testGetETagIfNoneMatch304FallbackWhenPropfindOmitsValidators() async throws {
        let server = InstrumentedDAVServer(validatorMode: .getETagOnly)
        let p1 = SyncStateFile.name(forDeviceID: "peer-1")
        let v1 = try makeSizedDocument(deviceID: "peer-1", version: 1, targetBytes: 20_000)
        server.setFile(p1, data: v1, etag: "\"get-etag-v1\"", lastModified: "Tue, 29 Dec 2026 12:00:00 GMT")

        let transport = makeTransport(server: server)

        // Cold poll: GET returns 200 + ETag header.
        let first = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(first.map(\.deviceID), ["peer-1"])
        XCTAssertEqual(server.metrics.getCount, 1)
        XCTAssertEqual(server.metrics.notModifiedCount, 0)
        XCTAssertEqual(server.metrics.getBytes, v1.count)

        // Second poll: PROPFIND has no validators, so GET sends If-None-Match -> 304 (0 GET bytes).
        server.resetMetrics()
        let second = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(second, first)
        XCTAssertEqual(server.metrics.getCount, 1)
        XCTAssertEqual(server.metrics.notModifiedCount, 1)
        XCTAssertEqual(server.metrics.getBytes, 0)

        // File updates with new ETag -> If-None-Match misses -> 200 OK with fresh body.
        let v2 = try makeSizedDocument(deviceID: "peer-1", version: 2, targetBytes: 20_000)
        server.setFile(p1, data: v2, etag: "\"get-etag-v2\"", lastModified: "Tue, 29 Dec 2026 12:02:00 GMT")
        server.resetMetrics()
        let third = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(server.metrics.getCount, 1)
        XCTAssertEqual(server.metrics.notModifiedCount, 0)
        XCTAssertEqual(server.metrics.getBytes, v2.count)
        XCTAssertNotEqual(third, first)
    }

    func testServerOmittingAllValidatorsFallsBackCleanly() async throws {
        let server = InstrumentedDAVServer(validatorMode: .none)
        let p1 = SyncStateFile.name(forDeviceID: "peer-1")
        server.setFile(p1, data: try makeSizedDocument(deviceID: "peer-1", version: 1, targetBytes: 1_000), etag: "\"unused\"", lastModified: "Tue, 29 Dec 2026 12:00:00 GMT")

        let transport = makeTransport(server: server)

        let first = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(first.map(\.deviceID), ["peer-1"])
        XCTAssertEqual(transport.cachedPeerCount, 0)

        server.setFile(p1, data: try makeSizedDocument(deviceID: "peer-1", version: 2, targetBytes: 1_000), etag: "\"unused\"", lastModified: "Tue, 29 Dec 2026 12:00:00 GMT")
        let second = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(server.metrics.getCount, 2)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(transport.cachedPeerCount, 0)
    }

    func testPeerUpdatedWithNewETagInvalidatesOnlyChangedPeer() async throws {
        let server = InstrumentedDAVServer(validatorMode: .propfindETagAndLastModified)
        _ = try populatePeers(on: server, count: 5, targetBytes: 2_000)
        let transport = makeTransport(server: server)

        let initial = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(initial.count, 5)
        XCTAssertEqual(server.metrics.getCount, 5)

        // Update only peer-03 with a new ETag.
        let p3 = SyncStateFile.name(forDeviceID: "peer-03")
        server.setFile(
            p3,
            data: try makeSizedDocument(deviceID: "peer-03", version: 2, targetBytes: 2_000),
            etag: "\"peer-03-v2\"",
            lastModified: "Tue, 29 Dec 2026 12:01:00 GMT"
        )

        server.resetMetrics()
        let updated = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(server.metrics.getCount, 1)
        XCTAssertEqual(updated.map(\.deviceID), initial.map(\.deviceID))
        XCTAssertNotEqual(updated[2], initial[2])
        XCTAssertEqual(updated[0], initial[0])
        XCTAssertEqual(updated[1], initial[1])
        XCTAssertEqual(updated[3], initial[3])
        XCTAssertEqual(updated[4], initial[4])
    }

    func testRemovedPeerAndMissingDirectoryPruneCache() async throws {
        let server = InstrumentedDAVServer(validatorMode: .propfindETagAndLastModified)
        _ = try populatePeers(on: server, count: 5, targetBytes: 1_000)
        let transport = makeTransport(server: server)

        _ = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(transport.cachedPeerCount, 5)

        // Retire two peers from the server.
        server.removeFile(SyncStateFile.name(forDeviceID: "peer-02"))
        server.removeFile(SyncStateFile.name(forDeviceID: "peer-04"))
        server.resetMetrics()

        let remaining = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(remaining.map(\.deviceID), ["peer-01", "peer-03", "peer-05"])
        XCTAssertEqual(server.metrics.getCount, 0)
        XCTAssertEqual(transport.cachedPeerCount, 3)

        // Directory disappears (404) -> returns empty and clears cache.
        server.setDirectoryExists(false)
        let empty = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(transport.cachedPeerCount, 0)
    }

    func testUnauthorizedDuringConcurrentPeerFetchThrowsUnauthorized() async throws {
        let server = InstrumentedDAVServer(
            validatorMode: .propfindETagAndLastModified,
            getDelayNanoseconds: 10_000_000
        )
        _ = try populatePeers(on: server, count: 8, targetBytes: 1_000)
        server.setUnauthorizedPeers([SyncStateFile.name(forDeviceID: "peer-05")])
        let transport = makeTransport(server: server)

        do {
            _ = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
            XCTFail("expected SyncTransportError.unauthorized")
        } catch {
            XCTAssertEqual(error as? SyncTransportError, .unauthorized)
        }
    }

    func testDroppedConnectionSlowPeerCorruptAndFutureSchemaSkipGracefully() async throws {
        let server = InstrumentedDAVServer(
            validatorMode: .propfindETagAndLastModified,
            getDelayNanoseconds: 5_000_000
        )
        _ = try populatePeers(on: server, count: 8, targetBytes: 1_000)

        let dropped = SyncStateFile.name(forDeviceID: "peer-03")
        let slow = SyncStateFile.name(forDeviceID: "peer-05")
        let corrupt = SyncStateFile.name(forDeviceID: "peer-06")
        let futureSchema = SyncStateFile.name(forDeviceID: "peer-07")

        server.setDroppedPeers([dropped])
        server.setPeerDelay(slow, nanoseconds: 60_000_000)
        server.setFile(corrupt, data: Data("{broken json".utf8), etag: "\"corrupt-v1\"", lastModified: "Tue, 29 Dec 2026 12:00:00 GMT")
        server.setFile(
            futureSchema,
            data: try SyncStateCodec.encode(SyncDocument(schemaVersion: 99, deviceID: "peer-07")),
            etag: "\"future-v1\"",
            lastModified: "Tue, 29 Dec 2026 12:00:00 GMT"
        )

        let transport = makeTransport(server: server)

        let first = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(first.map(\.deviceID), ["peer-01", "peer-02", "peer-04", "peer-05", "peer-08"])
        XCTAssertEqual(transport.cachedPeerCount, 5)

        // Dropped peer recovers -> next poll fetches dropped + uncached bad peers, zero GETs for the 5 healthy cached peers.
        server.setDroppedPeers([])
        server.setPeerDelay(slow, nanoseconds: 5_000_000)
        server.resetMetrics()

        let second = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(second.map(\.deviceID), ["peer-01", "peer-02", "peer-03", "peer-04", "peer-05", "peer-08"])
        XCTAssertEqual(server.metrics.getCount, 3) // peer-03 + uncached corrupt peer-06 + uncached future peer-07
        XCTAssertEqual(transport.cachedPeerCount, 6)
    }

    func testCorruptUpdateEvictsPreviouslyCachedPeer() async throws {
        let server = InstrumentedDAVServer(validatorMode: .propfindETagAndLastModified)
        _ = try populatePeers(on: server, count: 2, targetBytes: 1_000)
        let transport = makeTransport(server: server)

        let initial = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(initial.map(\.deviceID), ["peer-01", "peer-02"])
        XCTAssertEqual(transport.cachedPeerCount, 2)

        // Peer-01 becomes corrupt with a new ETag -> skipped and evicted from cache.
        server.setFile(
            SyncStateFile.name(forDeviceID: "peer-01"),
            data: Data("not-json".utf8),
            etag: "\"peer-01-corrupt\"",
            lastModified: "Tue, 29 Dec 2026 12:05:00 GMT"
        )
        let afterCorruption = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(afterCorruption.map(\.deviceID), ["peer-02"])
        XCTAssertEqual(transport.cachedPeerCount, 1)
    }

    func testBoundedConcurrencyCapsAtSixWithManyPeers() async throws {
        let peerCount = 18
        let server = InstrumentedDAVServer(
            validatorMode: .propfindETagAndLastModified,
            getDelayNanoseconds: 25_000_000
        )
        let expectedIDs = try populatePeers(on: server, count: peerCount, targetBytes: 1_000)
        let transport = makeTransport(server: server)

        let docs = try await transport.readPeerDocuments(excludingDeviceID: "own-id")
        XCTAssertEqual(docs.map(\.deviceID), expectedIDs)
        XCTAssertGreaterThanOrEqual(server.metrics.maxConcurrentGets, 2)
        XCTAssertLessThanOrEqual(
            server.metrics.maxConcurrentGets,
            SyncWebDAVTransport.defaultMaxConcurrentPeerFetches
        )
    }
}
