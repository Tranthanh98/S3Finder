import Foundation
import XCTest
@testable import S3FinderCore

final class Phase6CoreTests: XCTestCase {
    override func setUp() {
        StubURLProtocol.requests = []
        StubURLProtocol.handler = nil
    }

    // MARK: - Conflict Resolver

    func testConflictResolverParsesETagAndGeneratesUniqueNames() {
        let versionData = Data("3:abc123def".utf8)
        XCTAssertEqual(ConflictResolver.parseETag(fromContentVersion: versionData), "abc123def")
        XCTAssertNil(ConflictResolver.parseETag(fromContentVersion: Data("3:".utf8)))
        XCTAssertNil(ConflictResolver.parseETag(fromContentVersion: Data("invalid".utf8)))

        let date = Date(timeIntervalSince1970: 1_767_268_800) // 2026-01-01 12:00:00 UTC
        let first = ConflictResolver.conflictFilename(
            originalName: "quarterly.report.pdf",
            hostName: "MacBook-Pro.local",
            date: date
        )
        XCTAssertEqual(first, "quarterly.report (Conflicted Copy from MacBook-Pro-local 2026-01-01 12-00-00).pdf")

        let second = ConflictResolver.conflictFilename(
            originalName: "quarterly.report.pdf",
            hostName: "MacBook-Pro.local",
            date: date,
            existingNames: [first]
        )
        XCTAssertEqual(second, "quarterly.report (Conflicted Copy from MacBook-Pro-local 2026-01-01 12-00-00 2).pdf")

        let noExt = ConflictResolver.conflictFilename(originalName: "README", hostName: "Studio", date: date)
        XCTAssertEqual(noExt, "README (Conflicted Copy from Studio 2026-01-01 12-00-00)")
    }

    // MARK: - Atomic Save Exclusions & MetadataStore v2

    func testExclusionFilterBlocksMacOSAtomicSaveTempAndLockFiles() {
        // Cocoa / Preview / Pages / Word / LibreOffice / Vim temp & lock files
        XCTAssertTrue(ExclusionFilter.isExcluded(name: "(A Document Being Saved By Preview)"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".sb-a1b2c3-d4e5f6"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".dat.nosync1234.5678"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: "~$Report.docx"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: "~WRL0001.tmp"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".~lock.sheet.xlsx#"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: "notes.md.swp"))
        XCTAssertTrue(ExclusionFilter.isExcluded(name: ".#draft.txt"))

        // Legitimate user / Obsidian / VS Code files must NOT be excluded
        XCTAssertFalse(ExclusionFilter.isExcluded(name: "Report.docx"))
        XCTAssertFalse(ExclusionFilter.isExcluded(name: "workspace.json"))
        XCTAssertFalse(ExclusionFilter.isExcluded(key: ".obsidian/workspace.json"))
        XCTAssertFalse(ExclusionFilter.isExcluded(key: ".vscode/settings.json"))
    }

    func testMetadataStoreV1ToV2MigrationAndMetadataUpdate() throws {
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("s3finder-v1-mig-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: dbURL) }

        // Create a legacy v1 table without `storage_class`
        do {
            let raw = try SQLiteDatabase(path: dbURL.path)
            try raw.execute("""
                CREATE TABLE items (
                    item_id TEXT PRIMARY KEY,
                    parent_id TEXT NOT NULL,
                    s3_key TEXT NOT NULL,
                    name TEXT NOT NULL,
                    is_folder INTEGER NOT NULL,
                    is_implicit_folder INTEGER NOT NULL DEFAULT 0,
                    size INTEGER NOT NULL DEFAULT 0,
                    etag TEXT,
                    content_version INTEGER NOT NULL DEFAULT 1,
                    metadata_version INTEGER NOT NULL DEFAULT 1,
                    mtime REAL,
                    is_deleted INTEGER NOT NULL DEFAULT 0,
                    updated_anchor INTEGER NOT NULL DEFAULT 0
                )
                """)
            try raw.execute("""
                INSERT INTO items(item_id, parent_id, s3_key, name, is_folder, size, etag)
                VALUES ('id-1', 'NSFileProviderRootContainerItemIdentifier', 'doc.txt', 'doc.txt', 0, 12, 'e1')
                """)
        }

        // Opening MetadataStore should migrate cleanly to v2 and preserve existing rows
        let store = try MetadataStore(url: dbURL)
        let migrated = try XCTUnwrap(try store.item(id: "id-1"))
        XCTAssertEqual(migrated.name, "doc.txt")
        XCTAssertNil(migrated.storageClass)

        // Updating mtime bumps metadataVersion only (Atomic Save metadata touch)
        let newDate = Date(timeIntervalSince1970: 1_770_000_000)
        let touched = try store.updateMetadata(id: "id-1", mtime: newDate)
        XCTAssertEqual(touched.contentVersion, migrated.contentVersion)
        XCTAssertEqual(touched.metadataVersion, migrated.metadataVersion + 1)
        XCTAssertEqual(touched.mtime, newDate)

        // Move with overwriteExisting tombstones colliding file cleanly
        let second = try store.createItem(
            parentID: S3FinderConstants.rootContainerIdentifier,
            name: "draft.txt",
            isFolder: false,
            size: 20,
            etag: "e2",
            storageClass: "GLACIER"
        )
        XCTAssertTrue(second.isArchived)

        let moved = try store.moveItem(
            id: second.itemID,
            newParentID: S3FinderConstants.rootContainerIdentifier,
            newName: "doc.txt",
            overwriteExisting: true
        )
        XCTAssertEqual(moved.s3Key, "doc.txt")
        XCTAssertTrue(try XCTUnwrap(try store.item(id: "id-1")).isDeleted)
    }

    // MARK: - XML Parsing: StorageClass, BucketVersioning, ListObjectVersions

    func testXMLParserParsesStorageClassAndObjectVersions() throws {
        let listXML = """
        <ListBucketResult><IsTruncated>false</IsTruncated>
        <Contents>
            <Key>cold.tar.gz</Key>
            <Size>4096</Size>
            <ETag>"abc"</ETag>
            <StorageClass>DEEP_ARCHIVE</StorageClass>
        </Contents></ListBucketResult>
        """
        let list = try S3XMLParser.parseListObjectsV2(Data(listXML.utf8))
        XCTAssertEqual(list.objects.first?.storageClass, "DEEP_ARCHIVE")
        XCTAssertTrue(S3StorageClass.isArchived(list.objects.first?.storageClass))
        XCTAssertFalse(S3StorageClass.isArchived("GLACIER_IR"))

        let verStatusXML = "<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>"
        XCTAssertEqual(try S3XMLParser.parseBucketVersioning(Data(verStatusXML.utf8)), .enabled)
        XCTAssertEqual(try S3XMLParser.parseBucketVersioning(Data("<VersioningConfiguration/>".utf8)), .disabled)

        let versionsXML = """
        <ListVersionsResult>
            <IsTruncated>true</IsTruncated>
            <NextKeyMarker>a.txt</NextKeyMarker>
            <NextVersionIdMarker>v2</NextVersionIdMarker>
            <Version>
                <Key>a.txt</Key>
                <VersionId>v1</VersionId>
                <IsLatest>false</IsLatest>
                <LastModified>2025-01-01T00:00:00.000Z</LastModified>
                <ETag>"e1"</ETag>
                <Size>100</Size>
                <StorageClass>STANDARD</StorageClass>
            </Version>
            <DeleteMarker>
                <Key>a.txt</Key>
                <VersionId>dm1</VersionId>
                <IsLatest>true</IsLatest>
                <LastModified>2025-01-02T00:00:00.000Z</LastModified>
            </DeleteMarker>
        </ListVersionsResult>
        """
        let versions = try S3XMLParser.parseListObjectVersions(Data(versionsXML.utf8))
        XCTAssertTrue(versions.isTruncated)
        XCTAssertEqual(versions.nextKeyMarker, "a.txt")
        XCTAssertEqual(versions.nextVersionIdMarker, "v2")
        XCTAssertEqual(versions.versions.count, 2)
        XCTAssertFalse(versions.versions[0].isDeleteMarker)
        XCTAssertEqual(versions.versions[0].versionId, "v1")
        XCTAssertTrue(versions.versions[1].isDeleteMarker)
        XCTAssertTrue(versions.versions[1].isLatest)
        XCTAssertEqual(versions.versions[1].versionId, "dm1")
    }

    func testRestoreStatusHeaderParsing() {
        XCTAssertEqual(S3RestoreStatus.parse(header: nil), .notRestored)
        XCTAssertEqual(S3RestoreStatus.parse(header: "ongoing-request=\"true\""), .inProgress)
        let restored = S3RestoreStatus.parse(
            header: "ongoing-request=\"false\", expiry-date=\"Fri, 01 Jan 2027 00:00:00 GMT\""
        )
        if case .restored(let expiry) = restored {
            XCTAssertNotNil(expiry)
        } else {
            XCTFail("Expected restored status, got \(restored)")
        }
    }

    // MARK: - S3Client: SSE Headers, If-Match, Versioning, Glacier

    func testUploadAndCopySendSSEHeadersAndIfMatch() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("s3finder-sse-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "AWS KMS",
            provider: .awsS3,
            endpointURL: URL(string: "https://s3.us-east-1.amazonaws.com")!,
            region: "us-east-1",
            bucket: "sec-bucket",
            encryptionMode: .sseKMS(keyID: "arn:aws:kms:us-east-1:123:key/abc")
        )
        let client = S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: .none
        )

        StubURLProtocol.handler = { _ in (200, ["ETag": "\"new-etag\""], Data()) }
        _ = try await client.uploadObject(key: "notes.txt", from: tempFile, contentType: "text/plain", ifMatchETag: "old-etag")

        let req = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(req.value(forHTTPHeaderField: "If-Match"), "\"old-etag\"")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-amz-server-side-encryption"), "aws:kms")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-amz-server-side-encryption-aws-kms-key-id"), "arn:aws:kms:us-east-1:123:key/abc")
    }

    func testInvalidObjectStateMapsToArchivedObjectError() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "AWS",
            provider: .awsS3,
            endpointURL: URL(string: "https://s3.us-east-1.amazonaws.com")!,
            bucket: "archive-bucket"
        )
        let client = S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: .none
        )

        let errorXML = "<Error><Code>InvalidObjectState</Code><Message>Object is archived</Message></Error>"
        StubURLProtocol.handler = { _ in (403, ["x-amz-storage-class": "GLACIER"], Data(errorXML.utf8)) }

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("glacier-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }

        do {
            _ = try await client.downloadObject(key: "old.zip", to: dest)
            XCTFail("Expected archivedObject error")
        } catch let err as S3Error {
            XCTAssertEqual(err, .archivedObject(storageClass: "GLACIER", restoreInProgress: false))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRestoreObjectVersionSendsVersionedCopySource() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "B2",
            provider: .backblazeB2,
            endpointURL: URL(string: "https://s3.us-west-004.backblazeb2.com")!,
            bucket: "my-b2",
            encryptionMode: .sseS3
        )
        let client = S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: .none
        )

        StubURLProtocol.handler = { _ in
            (200, [:], Data("<CopyObjectResult><ETag>\"restored-etag\"</ETag></CopyObjectResult>".utf8))
        }

        let meta = try await client.restoreObjectVersion(key: "dir/file 1.txt", versionId: "4_z123+abc")
        XCTAssertEqual(meta.etag, "restored-etag")
        let req = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(req.httpMethod, "PUT")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-amz-copy-source"), "/my-b2/dir/file%201.txt?versionId=4_z123%2Babc")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-amz-server-side-encryption"), "AES256")
    }

    func testProfilePhase6BackwardsCompatibilityDefaults() throws {
        let legacyJSON = """
        {
          "id": "22222222-3333-4444-5555-666666666666",
          "displayName": "Legacy",
          "provider": "backblazeB2",
          "endpointURL": "https://s3.us-west-004.backblazeb2.com",
          "region": "us-west-004",
          "bucket": "b",
          "rootPrefix": "",
          "addressingStyle": "pathStyle",
          "isReadOnly": false,
          "isEnabled": true,
          "createdAt": 0,
          "updatedAt": 0
        }
        """
        let decoded = try JSONDecoder().decode(S3Profile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.conflictPolicy, .keepBoth)
        XCTAssertEqual(decoded.deleteBehavior, .standard)
        XCTAssertEqual(decoded.encryptionMode, .none)
    }

    func testStorageClassStandardNormalizesToNilAndClearsGlacierOnOverwrite() throws {
        XCTAssertNil(S3StorageClass.normalize(nil))
        XCTAssertNil(S3StorageClass.normalize(""))
        XCTAssertNil(S3StorageClass.normalize("STANDARD"))
        XCTAssertEqual(S3StorageClass.normalize("glacier"), "GLACIER")

        let entry = S3ObjectEntry(key: "a.txt", size: 10, etag: "e1", lastModified: nil, storageClass: "STANDARD")
        XCTAssertNil(entry.storageClass)

        let store = try MetadataStore(path: nil)
        let archived = try store.createItem(
            parentID: S3FinderConstants.rootContainerIdentifier,
            name: "archive.zip",
            isFolder: false,
            size: 100,
            etag: "e1",
            storageClass: "GLACIER"
        )
        XCTAssertTrue(archived.isArchived)

        // Overwriting with a STANDARD upload (`storageClass == nil`) must clear the GLACIER flag.
        let overwritten = try store.updateContent(id: archived.itemID, size: 120, etag: "e2", storageClass: nil, mtime: nil)
        XCTAssertFalse(overwritten.isArchived)
        XCTAssertNil(overwritten.storageClass)
    }

    func testRetryPolicyDoesNotRetry501AndRestoreArchivedSendsVersionId() async throws {
        XCTAssertFalse(RetryPolicy.isRetryable(S3Error.httpError(statusCode: 501, code: "NotImplemented", message: "unsupported")))

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let profile = S3Profile(
            displayName: "AWS",
            provider: .awsS3,
            endpointURL: URL(string: "https://s3.us-east-1.amazonaws.com")!,
            bucket: "archive"
        )
        let client = S3Client(
            profile: profile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: .none
        )

        StubURLProtocol.handler = { _ in (202, [:], Data()) }
        try await client.restoreArchivedObject(key: "old.zip", versionId: "ver-42", days: 7, tier: .standard)
        let query = try XCTUnwrap(StubURLProtocol.requests.first?.url?.query)
        XCTAssertTrue(query.contains("restore"))
        XCTAssertTrue(query.contains("versionId=ver-42"))
    }

    func testListBucketsAndMultiBucketFolderReconciler() async throws {
        XCTAssertEqual(S3Profile.splitMultiBucketKey("photos/")?.bucket, "photos")
        XCTAssertEqual(S3Profile.splitMultiBucketKey("photos/")?.objectKey, "")
        XCTAssertEqual(S3Profile.splitMultiBucketKey("photos/2026/a.jpg")?.bucket, "photos")
        XCTAssertEqual(S3Profile.splitMultiBucketKey("photos/2026/a.jpg")?.objectKey, "2026/a.jpg")
        XCTAssertNil(S3Profile.splitMultiBucketKey(""))

        let listBucketsXML = """
        <ListAllMyBucketsResult>
            <Buckets>
                <Bucket><Name>photos</Name><CreationDate>2025-01-01T00:00:00.000Z</CreationDate></Bucket>
                <Bucket><Name>backups</Name><CreationDate>2025-06-01T00:00:00.000Z</CreationDate></Bucket>
            </Buckets>
        </ListAllMyBucketsResult>
        """
        let listPhotosXML = """
        <ListBucketResult><IsTruncated>false</IsTruncated>
            <Contents><Key>cat.jpg</Key><Size>1234</Size><ETag>"e1"</ETag></Contents>
            <CommonPrefixes><Prefix>2026/</Prefix></CommonPrefixes>
        </ListBucketResult>
        """

        StubURLProtocol.handler = { req in
            if req.url?.path == "/" {
                return (200, [:], Data(listBucketsXML.utf8))
            }
            if req.url?.path == "/photos" {
                return (200, [:], Data(listPhotosXML.utf8))
            }
            return (404, [:], Data())
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let accountProfile = S3Profile(
            displayName: "All B2",
            provider: .backblazeB2,
            endpointURL: URL(string: "https://s3.us-west-004.backblazeb2.com")!,
            bucket: "",
            addressingStyle: .pathStyle
        )
        XCTAssertTrue(accountProfile.isMultiBucket)

        let client = S3Client(
            profile: accountProfile,
            credentials: S3Credentials(accessKeyId: "AK", secretAccessKey: "SK"),
            session: URLSession(configuration: config),
            retryPolicy: .none
        )
        let store = try MetadataStore(path: nil)
        let reconciler = FolderReconciler(store: store, client: client)

        // Root lists buckets as top-level folders
        let rootChildren = try await reconciler.reconcile(folderID: S3FinderConstants.rootContainerIdentifier, force: true)
        XCTAssertEqual(rootChildren.map(\.name), ["backups", "photos"])
        XCTAssertTrue(rootChildren.allSatisfy(\.isFolder))
        let photosFolder = try XCTUnwrap(rootChildren.first { $0.name == "photos" })
        XCTAssertEqual(photosFolder.s3Key, "photos/")

        // Opening `photos/` lists objects inside bucket `photos` prefixed with `photos/`
        let photosChildren = try await reconciler.reconcile(folderID: photosFolder.itemID, force: true)
        XCTAssertEqual(photosChildren.map(\.s3Key), ["photos/2026/", "photos/cat.jpg"])
    }

    func testIsValidBucketName() {
        XCTAssertTrue(S3Profile.isValidBucketName("my-bucket-1"))
        XCTAssertTrue(S3Profile.isValidBucketName("a.b.c"))
        XCTAssertTrue(S3Profile.isValidBucketName("Bucket_01"))

        XCTAssertFalse(S3Profile.isValidBucketName(""))
        XCTAssertFalse(S3Profile.isValidBucketName("ab"))
        XCTAssertFalse(S3Profile.isValidBucketName(String(repeating: "a", count: 64)))
        XCTAssertFalse(S3Profile.isValidBucketName("-leading"))
        XCTAssertFalse(S3Profile.isValidBucketName("trailing-"))
        XCTAssertFalse(S3Profile.isValidBucketName("a..b"))
        XCTAssertFalse(S3Profile.isValidBucketName("attacker.example.com/"))
        XCTAssertFalse(S3Profile.isValidBucketName("user@host"))
        XCTAssertFalse(S3Profile.isValidBucketName("host:8080"))
        XCTAssertFalse(S3Profile.isValidBucketName("has space"))
        XCTAssertFalse(S3Profile.isValidBucketName("foo?bar=1"))
        XCTAssertFalse(S3Profile.isValidBucketName("foo#frag"))
    }
}
