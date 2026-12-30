import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import ClipboardHistory

final class ClipboardHistoryFileTreePerformanceTests: XCTestCase {
    func testHugeDirectoryTreeRoundTripAndBenchmarks() throws {
        let root = try makeTemporaryRoot("filetree-perf-500")
        let source = root.appendingPathComponent("SourceTree", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)

        let directoryCount = 50
        let fileCount = 500
        let payloadSize = 32 * 1_024
        let samplePayload = Data((0..<payloadSize).map { UInt8(($0 &* 31 &+ 7) & 0xFF) })

        for dirIndex in 0..<directoryCount {
            let group = String(format: "group-%02d", dirIndex / 5)
            let nested = source
                .appendingPathComponent(group, isDirectory: true)
                .appendingPathComponent(String(format: "dir-%02d", dirIndex), isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        }
        // Include empty directories, symlinks, xattrs, and special COLLATE BINARY siblings.
        let emptyDir = source.appendingPathComponent("empty-dir/deep-empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        let siblingDash = source.appendingPathComponent("group-00-dash.txt")
        try Data("dash sorts before slash in UTF-8".utf8).write(to: siblingDash)
        let symlinkPath = source.appendingPathComponent("group-00/relative-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkPath.path, withDestinationPath: "dir-00/file-000.bin")

        for fileIndex in 0..<fileCount {
            let dirIndex = fileIndex % directoryCount
            let group = String(format: "group-%02d", dirIndex / 5)
            let dirName = String(format: "dir-%02d", dirIndex)
            let fileURL = source
                .appendingPathComponent(group, isDirectory: true)
                .appendingPathComponent(dirName, isDirectory: true)
                .appendingPathComponent(String(format: "file-%03d.bin", fileIndex))
            var data = samplePayload
            data[0] = UInt8(fileIndex & 0xFF)
            data[1] = UInt8((fileIndex >> 8) & 0xFF)
            try data.write(to: fileURL)
            if fileIndex % 25 == 0 {
                let xattrValue = Data("xattr-\(fileIndex)".utf8)
                XCTAssertEqual(
                    xattrValue.withUnsafeBytes {
                        setxattr(fileURL.path, "com.example.AnyDoor.bench", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
                    },
                    0
                )
            }
        }

        let clock = ContinuousClock()

        let scanStart = clock.now
        let tree = try ClipboardFileTree(source)
        let scanMs = Self.elapsedMilliseconds(clock.now - scanStart)

        let planned = try tree.plannedLengths()
        let streamed = try tree.streamBytes { _ in }
        XCTAssertEqual(planned.original, streamed.original, "plannedLengths original must match streamed original byte-for-bit")
        XCTAssertEqual(planned.encoded, streamed.encoded, "plannedLengths encoded must match streamed encoded byte-for-bit")

        let treeObsStart = clock.now
        let treeObservation = try tree.observationFingerprint()
        let treeObsMs = Self.elapsedMilliseconds(clock.now - treeObsStart)

        let directObsStart = clock.now
        let directObservation = try ClipboardFileTree.observationFingerprint(at: source)
        let directObsMs = Self.elapsedMilliseconds(clock.now - directObsStart)

        XCTAssertEqual(
            directObservation,
            treeObservation,
            "Direct in-memory observationFingerprint(at:) must be bit-for-bit identical to ClipboardFileTree.observationFingerprint()"
        )

        let (bookmark, identity) = try makeBookmarkAndIdentity(for: source)
        let (account, control, key) = makeSyncContext()
        let objectID = UUID()
        let versionID = UUID()
        let encryptedDirectory = root.appendingPathComponent("FrozenSegments", isDirectory: true)

        let freezeStart = clock.now
        let frozen = try ClipboardSyncFileTransfer.freezeTree(
            url: source,
            bookmark: bookmark,
            identity: identity,
            directory: encryptedDirectory,
            account: account,
            control: control,
            key: key,
            objectID: objectID,
            versionID: versionID,
            faults: .init()
        )
        let freezeMs = Self.elapsedMilliseconds(clock.now - freezeStart)

        XCTAssertEqual(frozen.bodyFormat, .treeSegmentsV1)
        XCTAssertEqual(frozen.kind, .directory)
        XCTAssertEqual(frozen.originalByteCount, streamed.original)
        XCTAssertEqual(frozen.encodedByteCount, streamed.encoded)
        XCTAssertEqual(frozen.contentDigest, streamed.digest)
        XCTAssertGreaterThan(frozen.upload.record.chunkCount, 1, "16+ MB tree must span multiple 4 MiB encrypted segments")

        let descriptor = ClipboardSyncFileDescriptor(
            objectID: objectID,
            versionID: versionID,
            displayName: source.lastPathComponent,
            originalByteCount: frozen.originalByteCount,
            contentDigest: frozen.contentDigest,
            body: frozen.upload.record,
            state: .available,
            bodyFormat: frozen.bodyFormat,
            kind: frozen.kind,
            encodedByteCount: frozen.encodedByteCount
        )

        let validateStart = clock.now
        try ClipboardFileTreeDecoding.decode(
            descriptor: descriptor,
            encryptedDirectory: encryptedDirectory,
            account: account,
            control: control,
            key: key,
            destination: nil
        )
        let decodeValidateMs = Self.elapsedMilliseconds(clock.now - validateStart)

        let outputParent = root.appendingPathComponent("Output", isDirectory: true)
        try FileManager.default.createDirectory(at: outputParent, withIntermediateDirectories: false)
        let parentFD = open(outputParent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(parentFD, 0)
        defer { if parentFD >= 0 { close(parentFD) } }
        let constructed = outputParent.appendingPathComponent("ConstructedTree", isDirectory: true)

        let constructStart = clock.now
        _ = try ClipboardFileTreeDecoding.decode(
            descriptor: descriptor,
            encryptedDirectory: encryptedDirectory,
            account: account,
            control: control,
            key: key,
            destination: constructed,
            destinationParent: parentFD
        )
        let decodeConstructMs = Self.elapsedMilliseconds(clock.now - constructStart)

        let reconstructedTree = try ClipboardFileTree(constructed)
        let reconstructedMeasurement = try reconstructedTree.streamBytes { _ in }
        XCTAssertEqual(reconstructedMeasurement.original, frozen.originalByteCount)
        XCTAssertEqual(reconstructedMeasurement.encoded, frozen.encodedByteCount)
        XCTAssertEqual(reconstructedMeasurement.digest, frozen.contentDigest)

        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: constructed.appendingPathComponent("group-00/relative-link").path
            ),
            "dir-00/file-000.bin"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: constructed.appendingPathComponent("empty-dir/deep-empty").path))
        XCTAssertEqual(
            try Data(contentsOf: constructed.appendingPathComponent("group-00-dash.txt")),
            Data("dash sorts before slash in UTF-8".utf8)
        )

        print(
            String(
                format: "10WH_BENCH: filetree_500_scan_ms=%.2f freeze_ms=%.2f decode_validate_ms=%.2f decode_construct_ms=%.2f obs_direct_ms=%.2f obs_tree_ms=%.2f",
                scanMs, freezeMs, decodeValidateMs, decodeConstructMs, directObsMs, treeObsMs
            )
        )
    }

    func testObservationFingerprintBitForBitParityWithSpecialFilenamesSymlinksAndEmptyDirs() throws {
        let root = try makeTemporaryRoot("filetree-obs-parity")
        let outside = root.appendingPathComponent("outside.txt")
        try Data("outside initial".utf8).write(to: outside)

        let source = root.appendingPathComponent("SpecialTree", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)

        // Exercise ASCII characters sorting before '/' (0x2F): space (0x20), '-' (0x2D), '.' (0x2E)
        // and after '/': '0' (0x30), '_' (0x5F), plus UTF-8 multibyte / emoji names.
        try FileManager.default.createDirectory(at: source.appendingPathComponent("a/nested"), withIntermediateDirectories: true)
        try Data("inside a".utf8).write(to: source.appendingPathComponent("a/nested/child.txt"))
        try Data("space".utf8).write(to: source.appendingPathComponent("a space.txt"))
        try Data("dash".utf8).write(to: source.appendingPathComponent("a-dash.txt"))
        try Data("dot".utf8).write(to: source.appendingPathComponent("a.dot.txt"))
        try Data("zero".utf8).write(to: source.appendingPathComponent("a0.txt"))
        try FileManager.default.createDirectory(at: source.appendingPathComponent("empty/inner-empty"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("日本語/folder 🚀"), withIntermediateDirectories: true)
        try Data("utf8 content".utf8).write(to: source.appendingPathComponent("日本語/folder 🚀/café.txt"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("external-link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(atPath: source.appendingPathComponent("a/parent-cycle").path, withDestinationPath: "..")

        let execFile = source.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: execFile)
        XCTAssertEqual(chmod(execFile.path, 0o755), 0)
        let attrBytes = Data("meta-value".utf8)
        XCTAssertEqual(
            attrBytes.withUnsafeBytes {
                setxattr(execFile.path, "com.example.AnyDoor.special", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            },
            0
        )

        let tree = try ClipboardFileTree(source)
        let fromTree = try tree.observationFingerprint()
        let direct = try ClipboardFileTree.observationFingerprint(at: source)
        XCTAssertEqual(direct, fromTree, "Direct observationFingerprint(at:) must match SQLite-backed tree bit-for-bit")

        let proof = try ClipboardLinkedFileIO.inspect(source)
        let locationSource = ClipboardLinkedLocationSource(
            id: UUID(),
            objectID: UUID(),
            url: proof.url,
            identity: proof.identity,
            bookmark: proof.bookmark,
            revision: 1,
            nativeIdentity: proof.nativeIdentity,
            hasPendingApplication: false,
            baseVersionID: UUID(),
            baseDigest: proof.digest,
            state: .current
        )
        let cache = try ClipboardLinkedObservationCache(source: locationSource, proof: proof)
        XCTAssertTrue(try cache.isUnchanged(locationSource))

        // Modifying the outside target of a symlink must not change the tree fingerprint.
        try Data("outside modified bytes".utf8).write(to: outside)
        XCTAssertEqual(try ClipboardFileTree.observationFingerprint(at: source), fromTree)
        XCTAssertTrue(try cache.isUnchanged(locationSource))

        // Modifying a nested file in-place must change the fingerprint.
        let nestedChild = source.appendingPathComponent("a/nested/child.txt")
        let handle = try FileHandle(forWritingTo: nestedChild)
        try handle.write(contentsOf: Data("updated nested bytes".utf8))
        try handle.close()
        XCTAssertNotEqual(try ClipboardFileTree.observationFingerprint(at: source), fromTree)
        XCTAssertFalse(try cache.isUnchanged(locationSource))
    }

    func testPlannedLengthsParityWithSingleFileXattrsAndEmptyFiles() throws {
        let root = try makeTemporaryRoot("filetree-planned-parity")

        // Single regular file with xattrs + executable bit (non-directory root).
        let singleFile = root.appendingPathComponent("script.sh")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: singleFile)
        XCTAssertEqual(chmod(singleFile.path, 0o755), 0)
        let attrA = Data("alpha".utf8)
        let attrB = Data(repeating: 0xAB, count: 1_500)
        XCTAssertEqual(attrA.withUnsafeBytes { setxattr(singleFile.path, "com.example.a", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }, 0)
        XCTAssertEqual(attrB.withUnsafeBytes { setxattr(singleFile.path, "com.example.b", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }, 0)

        XCTAssertTrue(try ClipboardFileTree.needsEncoding(singleFile))
        let fileTree = try ClipboardFileTree(singleFile)
        let filePlanned = try fileTree.plannedLengths()
        let fileStreamed = try fileTree.stream { _ in }
        let fileStreamedBytes = try fileTree.streamBytes { _ in }
        XCTAssertEqual(filePlanned.original, fileStreamed.original)
        XCTAssertEqual(filePlanned.encoded, fileStreamed.encoded)
        XCTAssertEqual(fileStreamedBytes, fileStreamed)
        XCTAssertEqual(try ClipboardFileTree.observationFingerprint(at: singleFile), try fileTree.observationFingerprint())

        // Directory with zero-byte files and multiple xattrs.
        let dir = root.appendingPathComponent("EmptyFilesDir", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data().write(to: dir.appendingPathComponent("empty.bin"))
        let dirTree = try ClipboardFileTree(dir)
        let dirPlanned = try dirTree.plannedLengths()
        let dirStreamed = try dirTree.streamBytes { _ in }
        XCTAssertEqual(dirPlanned.original, dirStreamed.original)
        XCTAssertEqual(dirPlanned.encoded, dirStreamed.encoded)
    }

    func testCancellationMidScanAndMidStreamStopsCleanly() async throws {
        let root = try makeTemporaryRoot("filetree-cancel")
        let source = root.appendingPathComponent("CancelTree", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        for index in 0..<400 {
            let dir = source.appendingPathComponent(String(format: "d-%02d", index % 20), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: UInt8(index & 0xFF), count: 4_096)
                .write(to: dir.appendingPathComponent(String(format: "f-%03d.bin", index)))
        }

        // Cancelled before entering ClipboardFileTree.init
        let cancelledInit = Task { () throws -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try ClipboardFileTree(source)
        }
        do {
            try await cancelledInit.value
            XCTFail("Expected CancellationError when task is cancelled before scan")
        } catch is CancellationError {}

        // Cancelled before entering observationFingerprint(at:)
        let cancelledObs = Task { () throws -> Data in
            withUnsafeCurrentTask { $0?.cancel() }
            return try ClipboardFileTree.observationFingerprint(at: source)
        }
        do {
            _ = try await cancelledObs.value
            XCTFail("Expected CancellationError when task is cancelled before observationFingerprint(at:)")
        } catch is CancellationError {}

        // Cancelled mid-stream after the first chunk
        let tree = try ClipboardFileTree(source)
        let cancelledStream = Task { () throws -> ClipboardFileTree.Measurement in
            var chunksSeen = 0
            return try tree.streamBytes { _ in
                chunksSeen += 1
                if chunksSeen == 2 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            _ = try await cancelledStream.value
            XCTFail("Expected CancellationError when task is cancelled mid-stream")
        } catch is CancellationError {}
    }

    func testMidTreeModificationTOCTOURejected() throws {
        let root = try makeTemporaryRoot("filetree-toctou")
        let source = root.appendingPathComponent("MutableTree", isDirectory: true)
        let nested = source.appendingPathComponent("sub/member.txt")
        try FileManager.default.createDirectory(at: nested.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("initial content".utf8).write(to: nested)

        let tree = try ClipboardFileTree(source)
        // Mutate nested file after inventory construction.
        try Data("mutated content with different length".utf8).write(to: nested)

        XCTAssertThrowsError(try tree.streamBytes { _ in }) { error in
            guard case ClipboardHistoryStorageError.fileOperationFailed(let code) = error else {
                return XCTFail("Expected fileOperationFailed(ESTALE), got \(error)")
            }
            XCTAssertEqual(code, ESTALE)
        }
        XCTAssertThrowsError(try tree.verify()) { error in
            guard case ClipboardHistoryStorageError.fileOperationFailed(let code) = error else {
                return XCTFail("Expected fileOperationFailed(ESTALE), got \(error)")
            }
            XCTAssertEqual(code, ESTALE)
        }

        // Mutate during freezeTree right before final verification.
        let (bookmark, identity) = try makeBookmarkAndIdentity(for: source)
        let (account, control, key) = makeSyncContext()
        let frozenDir = root.appendingPathComponent("TOCTOUFrozen", isDirectory: true)
        let targetFile = nested
        let faultInjector = ClipboardHistoryFaultInjector { point in
            if point == .syncFileTreeBeforeFreezeVerification {
                try? Data("concurrent save during freeze".utf8).write(to: targetFile)
            }
            return false
        }
        XCTAssertThrowsError(
            try ClipboardSyncFileTransfer.freezeTree(
                url: source,
                bookmark: bookmark,
                identity: identity,
                directory: frozenDir,
                account: account,
                control: control,
                key: key,
                objectID: UUID(),
                versionID: UUID(),
                faults: faultInjector
            )
        ) { error in
            guard case ClipboardHistoryStorageError.fileOperationFailed(let code) = error else {
                return XCTFail("Expected fileOperationFailed(ESTALE), got \(error)")
            }
            XCTAssertEqual(code, ESTALE)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: frozenDir.path), "Failed freeze must clean up its partial segment directory")
    }

    func testSymlinkRootAndTraversalEscapeRejected() throws {
        let root = try makeTemporaryRoot("filetree-symlink-escape")
        let targetDir = root.appendingPathComponent("RealDir", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: false)
        try Data("secret".utf8).write(to: targetDir.appendingPathComponent("note.txt"))
        let symlinkRoot = root.appendingPathComponent("LinkRoot")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: targetDir)

        XCTAssertThrowsError(try ClipboardFileTree(symlinkRoot)) { error in
            guard case ClipboardHistoryStorageError.fileOperationFailed(let code) = error else {
                return XCTFail("Expected ELOOP for symlink root, got \(error)")
            }
            XCTAssertEqual(code, ELOOP)
        }
        XCTAssertThrowsError(try ClipboardFileTree.observationFingerprint(at: symlinkRoot)) { error in
            guard case ClipboardHistoryStorageError.fileOperationFailed(let code) = error else {
                return XCTFail("Expected ELOOP for symlink root observationFingerprint, got \(error)")
            }
            XCTAssertEqual(code, ELOOP)
        }

        // Verify malformed tree stream attempting parent traversal and symlink descendant escape is rejected by decode.
        let outsideDir = root.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: false)
        let sentinel = outsideDir.appendingPathComponent("sentinel.txt")
        let protectedBytes = Data("untouched sentinel".utf8)
        try protectedBytes.write(to: sentinel)

        let (account, control, key) = makeSyncContext()
        let objectID = UUID()
        let versionID = UUID()

        for maliciousPath in ["../Outside/sentinel.txt", "escape-link/sentinel.txt"] {
            let rootHeader = ClipboardFileTree.Header(
                path: "", kind: "directory", mode: 0o700,
                modifiedSeconds: 1_700_000_000, modifiedNanoseconds: 0,
                size: 0, link: nil, forkSize: 0, attributeCount: 0, attributes: nil
            )
            let linkHeader = ClipboardFileTree.Header(
                path: "escape-link", kind: "link", mode: 0o777,
                modifiedSeconds: 1_700_000_000, modifiedNanoseconds: 0,
                size: 0, link: outsideDir.path, forkSize: 0, attributeCount: 0, attributes: nil
            )
            let badHeader = ClipboardFileTree.Header(
                path: maliciousPath, kind: "file", mode: 0o600,
                modifiedSeconds: 1_700_000_000, modifiedNanoseconds: 0,
                size: 4, link: nil, forkSize: 0, attributeCount: 0, attributes: nil
            )
            let headers = maliciousPath.hasPrefix("..") ? [rootHeader, badHeader] : [rootHeader, linkHeader, badHeader]
            var archive = Data("AnyDoorTree1\n".utf8)
            for header in headers {
                let encoded = try ClipboardFileTree.encode(header)
                var length = UInt32(encoded.count).bigEndian
                archive.append(withUnsafeBytes(of: &length) { Data($0) })
                archive.append(encoded)
                if header.kind == "file" {
                    archive.append(Data("evil".utf8))
                }
            }

            let segDir = root.appendingPathComponent("Malicious-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: segDir, withIntermediateDirectories: false)
            let encrypted = try ClipboardSyncCodec.sealFileSegment(
                archive,
                account: account,
                control: control,
                key: key,
                objectID: objectID,
                versionID: versionID,
                originalByteCount: 4,
                index: 0,
                count: 1,
                encodedByteCount: Int64(archive.count)
            )
            try ClipboardSyncFileTransfer.persistSegment(encrypted, in: segDir, index: 0)
            let record = ClipboardSyncRemoteRecord(
                recordID: "v1-\(versionID.uuidString.lowercased())",
                operationID: versionID,
                epoch: control.epoch,
                keyID: control.keyID,
                kind: .fileBody,
                chunkCount: 1,
                encryptedByteCount: Int64(encrypted.count),
                digest: Data(SHA256.hash(data: encrypted))
            )
            let descriptor = ClipboardSyncFileDescriptor(
                objectID: objectID,
                versionID: versionID,
                displayName: "MaliciousTree",
                originalByteCount: 4,
                contentDigest: Data(SHA256.hash(data: archive)),
                body: record,
                state: .available,
                bodyFormat: .treeSegmentsV1,
                kind: .directory,
                encodedByteCount: Int64(archive.count)
            )

            XCTAssertThrowsError(
                try ClipboardFileTreeDecoding.decode(
                    descriptor: descriptor,
                    encryptedDirectory: segDir,
                    account: account,
                    control: control,
                    key: key,
                    destination: nil
                )
            ) { error in
                guard case ClipboardSyncServiceError.corruptData = error else {
                    return XCTFail("Expected corruptData for malicious path \(maliciousPath), got \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: sentinel), protectedBytes)
        }
    }

    func testHugeThousandFileTreeScaleAndBenchmarks() throws {
        let root = try makeTemporaryRoot("filetree-perf-1000")
        let source = root.appendingPathComponent("ThousandTree", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)

        let directoryCount = 50
        let fileCount = 1_000
        for dirIndex in 0..<directoryCount {
            let dir = source.appendingPathComponent(String(format: "bucket-%02d", dirIndex), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let body = Data(repeating: 0x42, count: 4_096)
        for fileIndex in 0..<fileCount {
            let dir = source.appendingPathComponent(String(format: "bucket-%02d", fileIndex % directoryCount), isDirectory: true)
            try body.write(to: dir.appendingPathComponent(String(format: "item-%04d.dat", fileIndex)))
        }

        let clock = ContinuousClock()
        let scanStart = clock.now
        let tree = try ClipboardFileTree(source)
        let scanMs = Self.elapsedMilliseconds(clock.now - scanStart)

        let planned = try tree.plannedLengths()
        let directObsStart = clock.now
        let directObs = try ClipboardFileTree.observationFingerprint(at: source)
        let directObsMs = Self.elapsedMilliseconds(clock.now - directObsStart)
        XCTAssertEqual(directObs, try tree.observationFingerprint())

        let (bookmark, identity) = try makeBookmarkAndIdentity(for: source)
        let (account, control, key) = makeSyncContext()
        let objectID = UUID()
        let versionID = UUID()
        let segDir = root.appendingPathComponent("Segments1000", isDirectory: true)

        let freezeStart = clock.now
        let frozen = try ClipboardSyncFileTransfer.freezeTree(
            url: source,
            bookmark: bookmark,
            identity: identity,
            directory: segDir,
            account: account,
            control: control,
            key: key,
            objectID: objectID,
            versionID: versionID,
            faults: .init()
        )
        let freezeMs = Self.elapsedMilliseconds(clock.now - freezeStart)
        XCTAssertEqual(frozen.originalByteCount, planned.original)
        XCTAssertEqual(frozen.encodedByteCount, planned.encoded)

        let descriptor = ClipboardSyncFileDescriptor(
            objectID: objectID,
            versionID: versionID,
            displayName: source.lastPathComponent,
            originalByteCount: frozen.originalByteCount,
            contentDigest: frozen.contentDigest,
            body: frozen.upload.record,
            state: .available,
            bodyFormat: frozen.bodyFormat,
            kind: frozen.kind,
            encodedByteCount: frozen.encodedByteCount
        )

        let decodeStart = clock.now
        try ClipboardFileTreeDecoding.decode(
            descriptor: descriptor,
            encryptedDirectory: segDir,
            account: account,
            control: control,
            key: key,
            destination: nil
        )
        let decodeValidateMs = Self.elapsedMilliseconds(clock.now - decodeStart)

        print(
            String(
                format: "10WH_BENCH: filetree_1000_scan_ms=%.2f freeze_ms=%.2f decode_validate_ms=%.2f obs_direct_ms=%.2f",
                scanMs, freezeMs, decodeValidateMs, directObsMs
            )
        )
    }

    private func makeTemporaryRoot(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeBookmarkAndIdentity(for url: URL) throws -> (Data, Data) {
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: [.fileResourceIdentifierKey], relativeTo: nil)
        let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey])
        let identifier = try XCTUnwrap(values.fileResourceIdentifier as? NSObject)
        let identity = try NSKeyedArchiver.archivedData(withRootObject: identifier, requiringSecureCoding: true)
        return (bookmark, identity)
    }

    private func makeSyncContext() -> (ClipboardSyncAccount, ClipboardSyncControl, Data) {
        let account = ClipboardSyncAccount(container: "dev.bybee.AnyDoor.test", environment: "test", owner: "bench")
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let keyID = UUID()
        let control = ClipboardSyncControl(
            accountID: account.identifier,
            keyID: keyID,
            keyCheck: ClipboardSyncCodec.check(key: key, account: account, keyID: keyID),
            epoch: UUID(),
            phase: "active",
            serverToken: nil
        )
        return (account, control, key)
    }

    private static func elapsedMilliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}
