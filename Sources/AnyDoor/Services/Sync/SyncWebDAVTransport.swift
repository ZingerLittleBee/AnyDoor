import AppIdentity
import Foundation
import os
import OSLog
import Security

private let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "sync")

/// Connection settings for a WebDAV sync location. `baseURL` is the directory
/// that holds the state files (https only, loopback http excepted — enforced
/// by the coordinator).
struct SyncWebDAVConfiguration: Equatable, Sendable {
    var baseURL: URL
    var username: String
    var password: String
}

/// Executes one HTTP request. The seam that keeps the transport testable —
/// tests plug an in-memory WebDAV server in here; production uses URLSession.
typealias SyncHTTPExecutor = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

/// Metadata for one non-collection file entry returned by `PROPFIND Depth:1`.
struct WebDAVResource: Equatable, Sendable {
    let name: String
    let etag: String?
    let lastModified: String?

    init(name: String, etag: String? = nil, lastModified: String? = nil) {
        self.name = name
        self.etag = Self.normalize(etag)
        self.lastModified = Self.normalize(lastModified)
    }

    var cacheValidator: String? {
        Self.makeValidator(etag: etag, lastModified: lastModified)
    }

    static func makeValidator(etag: String?, lastModified: String?) -> String? {
        if let normalizedETag = normalize(etag) {
            return "etag:\(normalizedETag)"
        }
        if let normalizedLastModified = normalize(lastModified) {
            return "last-modified:\(normalizedLastModified)"
        }
        return nil
    }

    static func normalize(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

/// The v2 transport of ADR-0010: a WebDAV directory on a self-hosted or
/// account-based server (Nextcloud, 坚果云, Synology…). Same file layout as
/// the folder transport — one state file per device — reached through
/// PROPFIND / GET / PUT instead of the filesystem.
struct SyncWebDAVTransport: SyncTransport {
    static let defaultMaxConcurrentPeerFetches = 6

    static let defaultExecutor: SyncHTTPExecutor = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SyncTransportError.badResponse
        }
        return (data, http)
    }

    private struct CachedPeerDocument: Sendable {
        let etag: String?
        let lastModified: String?
        let document: SyncDocument

        var cacheValidator: String? {
            WebDAVResource.makeValidator(etag: etag, lastModified: lastModified)
        }

        func matches(_ resource: WebDAVResource) -> Bool {
            if let resourceETag = resource.etag {
                return etag == resourceETag
            }
            if let resourceLastModified = resource.lastModified {
                return lastModified == resourceLastModified
            }
            return false
        }
    }

    private struct PeerFetchTarget: Sendable {
        let resource: WebDAVResource
        let cached: CachedPeerDocument?
    }

    private enum PeerFetchOutcome: Sendable {
        case document(name: String, document: SyncDocument, cacheEntry: CachedPeerDocument?)
        case skip(name: String, invalidateCache: Bool)
    }

    private enum GetResponse: Sendable {
        case ok(data: Data, etag: String?, lastModified: String?)
        case notModified(etag: String?, lastModified: String?)
    }

    let config: SyncWebDAVConfiguration
    var timeout: TimeInterval
    var maxConcurrentPeerFetches: Int
    var execute: SyncHTTPExecutor
    private let peerCache: OSAllocatedUnfairLock<[String: CachedPeerDocument]>

    init(
        config: SyncWebDAVConfiguration,
        timeout: TimeInterval = 15,
        maxConcurrentPeerFetches: Int = SyncWebDAVTransport.defaultMaxConcurrentPeerFetches,
        execute: @escaping SyncHTTPExecutor = SyncWebDAVTransport.defaultExecutor
    ) {
        self.config = config
        self.timeout = timeout
        self.maxConcurrentPeerFetches = maxConcurrentPeerFetches
        self.execute = execute
        self.peerCache = OSAllocatedUnfairLock(initialState: [:])
    }

    var watchableDirectory: URL? { nil }

    /// Number of peer documents currently held in the in-memory validator cache.
    var cachedPeerCount: Int {
        peerCache.withLock { $0.count }
    }

    func readPeerDocuments(excludingDeviceID own: String) async throws -> [SyncDocument] {
        let resources: [WebDAVResource]
        do {
            resources = try await listStateFiles()
        } catch SyncTransportError.http(404) {
            // Directory not created yet — a fresh setup, not an error.
            peerCache.withLock { $0.removeAll() }
            return []
        }

        // Keep only peer state files, deduplicating repeated responses by filename
        // while preserving any validator metadata, and sort deterministically.
        var peerByName: [String: WebDAVResource] = [:]
        for resource in resources {
            guard let deviceID = SyncStateFile.deviceID(fromFileName: resource.name),
                  deviceID != own
            else { continue }
            if let existing = peerByName[resource.name] {
                peerByName[resource.name] = WebDAVResource(
                    name: resource.name,
                    etag: existing.etag ?? resource.etag,
                    lastModified: existing.lastModified ?? resource.lastModified
                )
            } else {
                peerByName[resource.name] = resource
            }
        }

        let sortedPeers = peerByName.values.sorted { $0.name < $1.name }
        let activeNames = Set(peerByName.keys)

        // Prune retired/removed peers and serve matching cached peers with zero GETs.
        let (cachedDocuments, toFetch): ([String: SyncDocument], [PeerFetchTarget]) = peerCache.withLock { cache in
            var staleKeys: [String] = []
            for key in cache.keys where !activeNames.contains(key) {
                staleKeys.append(key)
            }
            for key in staleKeys {
                cache.removeValue(forKey: key)
            }
            var cachedDocs: [String: SyncDocument] = [:]
            cachedDocs.reserveCapacity(sortedPeers.count)
            var targets: [PeerFetchTarget] = []
            for resource in sortedPeers {
                if let cached = cache[resource.name], cached.matches(resource) {
                    cachedDocs[resource.name] = cached.document
                } else {
                    targets.append(PeerFetchTarget(resource: resource, cached: cache[resource.name]))
                }
            }
            return (cachedDocs, targets)
        }
        var documentsByName = cachedDocuments

        if !toFetch.isEmpty {
            let limit = max(1, maxConcurrentPeerFetches)
            try await withThrowingTaskGroup(of: PeerFetchOutcome.self) { group in
                var iterator = toFetch.makeIterator()
                for _ in 0..<limit {
                    guard let target = iterator.next() else { break }
                    group.addTask {
                        try await self.fetchPeer(target.resource, cached: target.cached)
                    }
                }

                while let outcome = try await group.next() {
                    switch outcome {
                    case .document(let name, let document, let cacheEntry):
                        documentsByName[name] = document
                        peerCache.withLock { cache in
                            if let cacheEntry {
                                cache[name] = cacheEntry
                            } else {
                                cache.removeValue(forKey: name)
                            }
                        }
                    case .skip(let name, let invalidateCache):
                        if invalidateCache {
                            _ = peerCache.withLock { $0.removeValue(forKey: name) }
                        }
                    }
                    if let target = iterator.next() {
                        group.addTask {
                            try await self.fetchPeer(target.resource, cached: target.cached)
                        }
                    }
                }
            }
        }

        var documents: [SyncDocument] = []
        documents.reserveCapacity(sortedPeers.count)
        for peer in sortedPeers {
            if let document = documentsByName[peer.name] {
                documents.append(document)
            }
        }
        return documents
    }

    func writeOwnDocument(_ data: Data, deviceID: String) async throws {
        let name = SyncStateFile.name(forDeviceID: deviceID)
        do {
            try await put(name, data: data)
        } catch SyncTransportError.http(let status) where status == 404 || status == 409 {
            // Parent collection missing: create the leaf directory and retry.
            try await makeCollection()
            try await put(name, data: data)
        }
    }

    // MARK: - Peer fetch

    private func fetchPeer(
        _ resource: WebDAVResource,
        cached: CachedPeerDocument?
    ) async throws -> PeerFetchOutcome {
        let name = resource.name
        // Only send conditional GET validators when PROPFIND gave no validator;
        // if PROPFIND already reported a changed validator, fetch unconditionally.
        let ifNoneMatch: String?
        let ifModifiedSince: String?
        if resource.cacheValidator == nil, let cached {
            ifNoneMatch = cached.etag
            ifModifiedSince = cached.etag == nil ? cached.lastModified : nil
        } else {
            ifNoneMatch = nil
            ifModifiedSince = nil
        }

        do {
            switch try await get(name, ifNoneMatch: ifNoneMatch, ifModifiedSince: ifModifiedSince) {
            case .notModified(let responseETag, let responseLastModified):
                guard let cached else {
                    logger.warning("skipping \(name): 304 Not Modified without cached peer state")
                    return .skip(name: name, invalidateCache: true)
                }
                let updated = CachedPeerDocument(
                    etag: responseETag ?? cached.etag,
                    lastModified: responseLastModified ?? cached.lastModified,
                    document: cached.document
                )
                return .document(
                    name: name,
                    document: cached.document,
                    cacheEntry: updated.cacheValidator != nil ? updated : nil
                )

            case .ok(let data, let responseETag, let responseLastModified):
                let document = try SyncStateCodec.decode(SyncDocument.self, from: data)
                guard document.schemaVersion == SyncDocument.currentSchemaVersion else {
                    logger.warning("skipping \(name): schema \(document.schemaVersion)")
                    return .skip(name: name, invalidateCache: true)
                }
                let mergedETag = responseETag ?? resource.etag
                let etagChangedDuringFetch = responseETag != nil
                    && resource.etag != nil
                    && responseETag != resource.etag
                let mergedLastModified = responseLastModified
                    ?? (etagChangedDuringFetch ? nil : resource.lastModified)
                let entry = CachedPeerDocument(
                    etag: mergedETag,
                    lastModified: mergedLastModified,
                    document: document
                )
                return .document(
                    name: name,
                    document: document,
                    cacheEntry: entry.cacheValidator != nil ? entry : nil
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch SyncTransportError.unauthorized {
            throw SyncTransportError.unauthorized
        } catch SyncTransportError.http(404) {
            logger.warning("skipping missing peer state \(name): HTTP 404")
            return .skip(name: name, invalidateCache: true)
        } catch let error as DecodingError {
            logger.warning("skipping unreadable peer state \(name): \(error)")
            return .skip(name: name, invalidateCache: true)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            logger.warning("skipping unreadable peer state \(name): \(error)")
            return .skip(name: name, invalidateCache: false)
        }
    }

    // MARK: - WebDAV verbs

    private func listStateFiles() async throws -> [WebDAVResource] {
        var request = makeRequest(url: collectionURL(), method: "PROPFIND")
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            #"<?xml version="1.0"?><D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getetag/><D:getlastmodified/></D:prop></D:propfind>"#
                .utf8
        )
        let data = try await send(request, accepting: [207])
        return WebDAVMultistatusParser.resources(from: data)
    }

    private func get(
        _ name: String,
        ifNoneMatch: String?,
        ifModifiedSince: String?
    ) async throws -> GetResponse {
        var request = makeRequest(url: fileURL(name), method: "GET")
        if let ifNoneMatch {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        } else if let ifModifiedSince {
            request.setValue(ifModifiedSince, forHTTPHeaderField: "If-Modified-Since")
        }
        let (data, response) = try await sendWithResponse(request, accepting: [200, 304])
        let etag = WebDAVResource.normalize(response.value(forHTTPHeaderField: "ETag"))
        let lastModified = WebDAVResource.normalize(response.value(forHTTPHeaderField: "Last-Modified"))
        if response.statusCode == 304 {
            return .notModified(etag: etag, lastModified: lastModified)
        }
        return .ok(data: data, etag: etag, lastModified: lastModified)
    }

    private func put(_ name: String, data: Data) async throws {
        var request = makeRequest(url: fileURL(name), method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        _ = try await send(request, accepting: [200, 201, 204])
    }

    private func makeCollection() async throws {
        let request = makeRequest(url: collectionURL(), method: "MKCOL")
        // 405 = collection already exists; a concurrent creator beat us, fine.
        _ = try await send(request, accepting: [201, 405])
    }

    // MARK: - Plumbing

    /// WebDAV collection URLs must end with a slash or some servers redirect
    /// PROPFIND (and drop the auth header on the hop).
    private func collectionURL() -> URL {
        var path = config.baseURL.absoluteString
        if !path.hasSuffix("/") { path += "/" }
        return URL(string: path) ?? config.baseURL
    }

    private func fileURL(_ name: String) -> URL {
        collectionURL().appendingPathComponent(name)
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let credentials = Data("\(config.username):\(config.password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ request: URLRequest, accepting statuses: Set<Int>) async throws -> Data {
        try await sendWithResponse(request, accepting: statuses).0
    }

    private func sendWithResponse(
        _ request: URLRequest,
        accepting statuses: Set<Int>
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await execute(request)
        if statuses.contains(response.statusCode) { return (data, response) }
        if response.statusCode == 401 { throw SyncTransportError.unauthorized }
        throw SyncTransportError.http(response.statusCode)
    }
}

/// Extracts file entries (name, ETag, Last-Modified) from a PROPFIND Depth:1
/// multistatus response. Namespace-aware (`D:*`, `d:*`, default-namespace `*`
/// all match) and tolerant of absolute-path vs full-URL hrefs; collections
/// (href ending in `/` or `<resourcetype><collection/></resourcetype>`) are
/// dropped.
enum WebDAVMultistatusParser {
    static func fileNames(from data: Data) -> [String] {
        resources(from: data).map(\.name)
    }

    static func resources(from data: Data) -> [WebDAVResource] {
        let collector = ResourceCollector()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = collector
        parser.parse()
        return collector.resources
    }

    private final class ResourceCollector: NSObject, XMLParserDelegate {
        private enum TextField {
            case href
            case etag
            case lastModified
            case status
        }

        private struct PropstatBuilder {
            var isCollection = false
            var etag: String?
            var lastModified: String?
            var status: String?
        }

        private struct ResponseBuilder {
            var href: String?
            var isCollection = false
            var etag: String?
            var lastModified: String?
        }

        var resources: [WebDAVResource] = []
        private var currentResponse: ResponseBuilder?
        private var currentPropstat: PropstatBuilder?
        private var inProp = false
        private var inResourceType = false
        private var activeTextField: TextField?
        private var textBuffer = ""

        func parser(
            _ parser: XMLParser, didStartElement elementName: String,
            namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String]
        ) {
            guard namespaceURI == "DAV:" else { return }
            switch elementName {
            case "response":
                currentResponse = ResponseBuilder()
                currentPropstat = nil
                inProp = false
                inResourceType = false
                activeTextField = nil
                textBuffer = ""
            case "href" where currentResponse != nil && currentPropstat == nil:
                activeTextField = .href
                textBuffer = ""
            case "propstat" where currentResponse != nil:
                currentPropstat = PropstatBuilder()
                inProp = false
                inResourceType = false
            case "prop" where currentPropstat != nil:
                inProp = true
            case "resourcetype" where inProp:
                inResourceType = true
            case "collection" where inResourceType:
                currentPropstat?.isCollection = true
            case "getetag" where inProp:
                activeTextField = .etag
                textBuffer = ""
            case "getlastmodified" where inProp:
                activeTextField = .lastModified
                textBuffer = ""
            case "status" where currentPropstat != nil && !inProp:
                activeTextField = .status
                textBuffer = ""
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if activeTextField != nil {
                textBuffer += string
            }
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String,
            namespaceURI: String?, qualifiedName: String?
        ) {
            guard namespaceURI == "DAV:" else { return }
            switch elementName {
            case "href" where activeTextField == .href:
                if let value = WebDAVResource.normalize(textBuffer) {
                    currentResponse?.href = value
                }
                activeTextField = nil
                textBuffer = ""
            case "getetag" where activeTextField == .etag:
                if let value = WebDAVResource.normalize(textBuffer) {
                    currentPropstat?.etag = value
                }
                activeTextField = nil
                textBuffer = ""
            case "getlastmodified" where activeTextField == .lastModified:
                if let value = WebDAVResource.normalize(textBuffer) {
                    currentPropstat?.lastModified = value
                }
                activeTextField = nil
                textBuffer = ""
            case "status" where activeTextField == .status:
                if let value = WebDAVResource.normalize(textBuffer) {
                    currentPropstat?.status = value
                }
                activeTextField = nil
                textBuffer = ""
            case "resourcetype":
                inResourceType = false
            case "prop":
                inProp = false
                inResourceType = false
            case "propstat":
                if let propstat = currentPropstat, Self.isSuccessfulStatus(propstat.status) {
                    if propstat.isCollection {
                        currentResponse?.isCollection = true
                    }
                    if let etag = propstat.etag {
                        currentResponse?.etag = etag
                    }
                    if let lastModified = propstat.lastModified {
                        currentResponse?.lastModified = lastModified
                    }
                }
                currentPropstat = nil
                inProp = false
                inResourceType = false
            case "response":
                if let response = currentResponse,
                   !response.isCollection,
                   let href = response.href,
                   !href.hasSuffix("/")
                {
                    let decoded = href.removingPercentEncoding ?? href
                    if let last = decoded.split(separator: "/").last {
                        resources.append(WebDAVResource(
                            name: String(last),
                            etag: response.etag,
                            lastModified: response.lastModified
                        ))
                    }
                }
                currentResponse = nil
                currentPropstat = nil
                inProp = false
                inResourceType = false
                activeTextField = nil
                textBuffer = ""
            default:
                break
            }
        }

        private static func isSuccessfulStatus(_ status: String?) -> Bool {
            guard let status else { return true }
            let parts = status.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let code = Int(parts[1]) else { return false }
            return (200..<300).contains(code)
        }
    }
}

/// Keychain storage for the WebDAV password. Same `kSecClassGenericPassword`
/// shape as `TranslationKeychainStore`; secrets never touch UserDefaults and
/// are excluded from backup and sync.
struct SyncWebDAVCredentialStore: Sendable {
    private let service: String
    private let usesKeychain: Bool
    private static let account = "webdav"

    init(
        service: String = AppIdentity.current.bundleIdentifier + ".sync",
        usesKeychain: Bool = AppIdentity.current.usesKeychain
    ) {
        self.service = service
        self.usesKeychain = usesKeychain
    }

    func setPassword(_ password: String) {
        deletePassword()
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !usesKeychain {
            DevLocalCredentialStore.shared.setValue(trimmed, service: service, account: Self.account)
            return
        }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account,
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status != errSecSuccess {
            logger.error("SecItemAdd failed for WebDAV password: OSStatus \(status, privacy: .public)")
        }
    }

    func password() -> String? {
        if !usesKeychain {
            return DevLocalCredentialStore.shared.value(service: service, account: Self.account)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }

    func deletePassword() {
        if !usesKeychain {
            DevLocalCredentialStore.shared.deleteValue(service: service, account: Self.account)
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
