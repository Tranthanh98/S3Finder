import Foundation

public protocol S3ClientProtocol: Sendable {
    var profile: S3Profile { get }

    func listBuckets() async throws -> [S3BucketSummary]
    func headBucket() async throws
    func listObjectsV2(
        prefix: String,
        delimiter: String?,
        continuationToken: String?,
        maxKeys: Int
    ) async throws -> S3ListResult
    func headObject(key: String) async throws -> S3ObjectMetadata
    func downloadObject(key: String, to destinationURL: URL, progress: Progress?) async throws -> S3ObjectMetadata
    func uploadObject(key: String, from fileURL: URL, contentType: String?, progress: Progress?) async throws -> S3ObjectMetadata
    func createFolderMarker(key: String) async throws
    func copyObject(from sourceKey: String, to destinationKey: String, sizeHint: Int64?) async throws -> S3ObjectMetadata
    func deleteObject(key: String) async throws
    func deleteObjects(keys: [String]) async throws -> [S3DeleteFailure]
    func client(forBucket bucket: String) -> any S3ClientProtocol
}

public extension S3ClientProtocol {
    func listBuckets() async throws -> [S3BucketSummary] { [] }
    func client(forBucket bucket: String) -> any S3ClientProtocol { self }
}

public final class S3Client: S3ClientProtocol, Sendable {
    public let profile: S3Profile
    private let signer: SigV4Signer
    private let session: URLSession
    public let retryPolicy: RetryPolicy
    public let multipartConcurrency: Int
    public let multipartThresholdBytes: Int64
    public let multipartPartSizeBytes: Int64

    public init(
        profile: S3Profile,
        credentials: S3Credentials,
        session: URLSession? = nil,
        retryPolicy: RetryPolicy = .default,
        multipartConcurrency: Int = S3FinderConstants.defaultMultipartConcurrency,
        multipartThresholdBytes: Int64 = S3FinderConstants.multipartThresholdBytes,
        multipartPartSizeBytes: Int64 = S3FinderConstants.defaultMultipartPartSizeBytes
    ) {
        self.profile = profile
        self.signer = SigV4Signer(credentials: credentials, region: profile.region)
        self.retryPolicy = retryPolicy
        self.multipartConcurrency = max(1, multipartConcurrency)
        self.multipartThresholdBytes = max(1, multipartThresholdBytes)
        self.multipartPartSizeBytes = max(1, multipartPartSizeBytes)
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            self.session = URLSession(configuration: config)
        }
    }

    /// Returns a client sharing the same credentials, `URLSession`, and retry policy, scoped to `bucket`.
    public func forBucket(_ bucket: String) -> S3Client {
        S3Client(
            profile: profile.scopedToBucket(bucket),
            credentials: signer.credentials,
            session: session,
            retryPolicy: retryPolicy,
            multipartConcurrency: multipartConcurrency,
            multipartThresholdBytes: multipartThresholdBytes,
            multipartPartSizeBytes: multipartPartSizeBytes
        )
    }

    public func client(forBucket bucket: String) -> any S3ClientProtocol {
        forBucket(bucket)
    }

    // MARK: - Bucket & Listing

    /// Lists all buckets accessible to the configured credentials (`GET /` against the service endpoint).
    public func listBuckets() async throws -> [S3BucketSummary] {
        try await retryPolicy.execute {
            let (url, canonicalPath) = try self.buildServiceRootURL()
            let request = try self.signer.signedRequest(
                method: "GET",
                url: url,
                canonicalPath: canonicalPath,
                payloadHash: .empty
            )
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            return try S3XMLParser.parseListBuckets(data)
        }
    }

    public func headBucket() async throws {
        try await retryPolicy.execute {
            let request = try self.buildSignedRequest(method: "HEAD", key: nil)
            let (_, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: nil)
        }
    }

    public func listObjectsV2(
        prefix: String,
        delimiter: String? = "/",
        continuationToken: String? = nil,
        maxKeys: Int = S3FinderConstants.defaultMaxKeys
    ) async throws -> S3ListResult {
        var query: [(String, String)] = [
            ("list-type", "2"),
            ("max-keys", String(maxKeys))
        ]
        if !prefix.isEmpty {
            query.append(("prefix", prefix))
        }
        if let delimiter, !delimiter.isEmpty {
            query.append(("delimiter", delimiter))
        }
        if let continuationToken, !continuationToken.isEmpty {
            query.append(("continuation-token", continuationToken))
        }

        let finalQuery = query
        return try await retryPolicy.execute {
            let request = try self.buildSignedRequest(method: "GET", key: nil, queryItems: finalQuery)
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            return try S3XMLParser.parseListObjectsV2(data)
        }
    }

    /// Lists all keys recursively under a prefix (no delimiter).
    public func listAllKeys(under prefix: String) async throws -> [S3ObjectEntry] {
        var results: [S3ObjectEntry] = []
        var token: String?
        repeat {
            let page = try await listObjectsV2(
                prefix: prefix,
                delimiter: nil,
                continuationToken: token,
                maxKeys: S3FinderConstants.defaultMaxKeys
            )
            results.append(contentsOf: page.objects)
            token = page.isTruncated ? page.nextContinuationToken : nil
        } while token != nil
        return results
    }

    // MARK: - Object Metadata & Transfer (Disk-Streaming)

    public func headObject(key: String) async throws -> S3ObjectMetadata {
        try await retryPolicy.execute {
            let request = try self.buildSignedRequest(method: "HEAD", key: key)
            let (_, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: nil)
            return Self.metadata(from: response)
        }
    }

    // MARK: - Presigned URLs

    public func presignedGetURL(
        key: String,
        expiresIn: TimeInterval,
        date: Date = Date()
    ) throws -> URL {
        let (url, canonicalPath) = try buildRequestURL(key: key)
        return try signer.presignedURL(
            method: "GET",
            url: url,
            canonicalPath: canonicalPath,
            expiresIn: expiresIn,
            date: date
        )
    }

    public func presignedGetURL(
        key: String,
        expiry: S3PresignExpiry,
        date: Date = Date()
    ) throws -> URL {
        try presignedGetURL(key: key, expiresIn: expiry.timeInterval, date: date)
    }

    public func downloadObject(
        key: String,
        to destinationURL: URL,
        progress: Progress? = nil
    ) async throws -> S3ObjectMetadata {
        try await downloadObject(key: key, versionId: nil, to: destinationURL, progress: progress)
    }

    public func downloadObject(
        key: String,
        versionId: String?,
        to destinationURL: URL,
        progress: Progress? = nil
    ) async throws -> S3ObjectMetadata {
        try await retryPolicy.execute {
            try await self.performDownload(key: key, versionId: versionId, to: destinationURL, progress: progress)
        }
    }

    private func performDownload(
        key: String,
        versionId: String?,
        to destinationURL: URL,
        progress: Progress?
    ) async throws -> S3ObjectMetadata {
        var query: [(String, String)] = []
        if let versionId, !versionId.isEmpty {
            query.append(("versionId", versionId))
        }
        let request = try buildSignedRequest(method: "GET", key: key, queryItems: query)
        let taskBox = TaskBox()
        let observerBox = ObservationBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request) { tempURL, response, error in
                    observerBox.clear()
                    if let error {
                        continuation.resume(throwing: Self.mapURLSessionError(error))
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: S3Error.networkError("Invalid HTTP response"))
                        return
                    }
                    guard let tempURL else {
                        continuation.resume(throwing: S3Error.fileIOError("Download produced no temporary file"))
                        return
                    }
                    if !(200...299).contains(httpResponse.statusCode) {
                        let errorData = try? Data(contentsOf: tempURL)
                        continuation.resume(throwing: Self.makeHTTPError(response: httpResponse, body: errorData))
                        return
                    }
                    do {
                        let fm = FileManager.default
                        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if fm.fileExists(atPath: destinationURL.path) {
                            try fm.removeItem(at: destinationURL)
                        }
                        try fm.moveItem(at: tempURL, to: destinationURL)
                        let fileSize = (try? fm.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
                        let meta = Self.metadata(from: httpResponse, fallbackSize: fileSize)
                        progress?.completedUnitCount = progress?.totalUnitCount ?? 100
                        continuation.resume(returning: meta)
                    } catch {
                        continuation.resume(throwing: S3Error.fileIOError(error.localizedDescription))
                    }
                }
                if let progress {
                    progress.totalUnitCount = max(progress.totalUnitCount, 100)
                    let total = progress.totalUnitCount
                    observerBox.set(task.progress.observe(\.fractionCompleted, options: [.new]) { tp, _ in
                        progress.completedUnitCount = Int64(Double(total) * tp.fractionCompleted)
                    })
                }
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            observerBox.clear()
            taskBox.cancel()
        }
    }

    public func uploadObject(
        key: String,
        from fileURL: URL,
        contentType: String? = nil,
        progress: Progress? = nil
    ) async throws -> S3ObjectMetadata {
        try await uploadObject(
            key: key,
            from: fileURL,
            contentType: contentType,
            ifMatchETag: nil,
            progress: progress
        )
    }

    public func uploadObject(
        key: String,
        from fileURL: URL,
        contentType: String? = nil,
        ifMatchETag: String?,
        progress: Progress? = nil
    ) async throws -> S3ObjectMetadata {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        } catch {
            throw S3Error.fileIOError(error.localizedDescription)
        }
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        if fileSize >= multipartThresholdBytes {
            return try await uploadObjectMultipart(
                key: key,
                from: fileURL,
                fileSize: fileSize,
                contentType: contentType,
                progress: progress
            )
        }

        return try await retryPolicy.execute {
            try await self.putSingleObject(
                key: key,
                from: fileURL,
                fileSize: fileSize,
                contentType: contentType,
                ifMatchETag: ifMatchETag,
                progress: progress
            )
        }
    }

    public func createFolderMarker(key: String) async throws {
        let folderKey = key.hasSuffix("/") ? key : key + "/"
        var headers: [String: String] = [
            "Content-Length": "0",
            "Content-Type": "application/x-directory"
        ]
        for (k, v) in profile.encryptionMode.sseHeaders {
            headers[k] = v
        }
        let finalHeaders = headers
        try await retryPolicy.execute {
            let request = try self.buildSignedRequest(
                method: "PUT",
                key: folderKey,
                headers: finalHeaders,
                payloadHash: .empty
            )
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
        }
    }

    // MARK: - Copy & Delete

    public func copyObject(
        from sourceKey: String,
        to destinationKey: String,
        sizeHint: Int64? = nil
    ) async throws -> S3ObjectMetadata {
        try await copyObject(fromBucket: profile.bucket, sourceKey: sourceKey, to: destinationKey, sizeHint: sizeHint)
    }

    public func copyObject(
        fromBucket sourceBucket: String,
        sourceKey: String,
        to destinationKey: String,
        sizeHint: Int64? = nil
    ) async throws -> S3ObjectMetadata {
        let effectiveSize: Int64
        if let sizeHint {
            effectiveSize = sizeHint
        } else {
            let sourceClient = (sourceBucket == profile.bucket) ? self : forBucket(sourceBucket)
            effectiveSize = try await sourceClient.headObject(key: sourceKey).size
        }

        if effectiveSize > S3FinderConstants.singlePartCopyLimitBytes {
            return try await copyObjectMultipart(
                fromBucket: sourceBucket,
                sourceKey: sourceKey,
                to: destinationKey,
                totalSize: effectiveSize
            )
        }

        let copySource = "/\(SigV4Signer.uriEncode(sourceBucket, encodeSlash: true))/\(SigV4Signer.uriEncode(sourceKey, encodeSlash: false))"
        var headers: [String: String] = ["x-amz-copy-source": copySource]
        for (k, v) in profile.encryptionMode.sseHeaders {
            headers[k] = v
        }
        let finalHeaders = headers
        return try await retryPolicy.execute {
            let request = try self.buildSignedRequest(
                method: "PUT",
                key: destinationKey,
                headers: finalHeaders,
                payloadHash: .empty
            )
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            let copyETag = try? S3XMLParser.parseCopyPartResult(data)
            let headerMeta = Self.metadata(from: response, fallbackSize: effectiveSize)
            return S3ObjectMetadata(
                size: effectiveSize,
                etag: copyETag ?? headerMeta.etag,
                lastModified: headerMeta.lastModified ?? Date(),
                contentType: headerMeta.contentType,
                storageClass: headerMeta.storageClass,
                restoreStatus: headerMeta.restoreStatus,
                versionId: headerMeta.versionId
            )
        }
    }

    public func deleteObject(key: String) async throws {
        try await deleteObject(key: key, versionId: nil)
    }

    public func deleteObject(key: String, versionId: String?) async throws {
        var query: [(String, String)] = []
        if let versionId, !versionId.isEmpty {
            query.append(("versionId", versionId))
        }
        let finalQuery = query
        try await retryPolicy.execute {
            let request = try self.buildSignedRequest(method: "DELETE", key: key, queryItems: finalQuery)
            let (data, response) = try await self.performDataRequest(request)
            if response.statusCode == 404 {
                return
            }
            try self.validate(response: response, body: data)
        }
    }

    public func deleteObjects(keys: [String]) async throws -> [S3DeleteFailure] {
        try await deleteObjectVersions(targets: keys.map { S3VersionDeleteTarget(key: $0, versionId: nil) })
    }

    public func deleteObjectVersions(targets: [S3VersionDeleteTarget]) async throws -> [S3DeleteFailure] {
        guard !targets.isEmpty else { return [] }
        var allFailures: [S3DeleteFailure] = []
        let chunkSize = 1000
        var index = 0
        while index < targets.count {
            try Task.checkCancellation()
            let end = min(index + chunkSize, targets.count)
            let batch = Array(targets[index..<end])
            let body = S3XMLParser.buildDeleteObjectVersionsXML(targets: batch)
            let md5 = SigV4Signer.contentMD5Base64(body)
            let failures = try await retryPolicy.execute {
                var request = try self.buildSignedRequest(
                    method: "POST",
                    key: nil,
                    queryItems: [("delete", "")],
                    headers: [
                        "Content-Type": "application/xml",
                        "Content-MD5": md5,
                        "Content-Length": String(body.count)
                    ],
                    payloadHash: .data(body)
                )
                request.httpBody = body
                let (data, response) = try await self.performDataRequest(request)
                try self.validate(response: response, body: data)
                return try S3XMLParser.parseDeleteResult(data)
            }
            allFailures.append(contentsOf: failures)
            index = end
        }
        return allFailures
    }

    // MARK: - Versioning & Glacier Restore

    public func getBucketVersioning() async throws -> S3BucketVersioningStatus {
        try await retryPolicy.execute {
            let request = try self.buildSignedRequest(method: "GET", key: nil, queryItems: [("versioning", "")])
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            return try S3XMLParser.parseBucketVersioning(data)
        }
    }

    public func listObjectVersions(
        prefix: String,
        keyMarker: String? = nil,
        versionIdMarker: String? = nil,
        maxKeys: Int = S3FinderConstants.defaultMaxKeys
    ) async throws -> S3VersionListResult {
        var query: [(String, String)] = [
            ("versions", ""),
            ("max-keys", String(maxKeys))
        ]
        if !prefix.isEmpty {
            query.append(("prefix", prefix))
        }
        if let keyMarker, !keyMarker.isEmpty {
            query.append(("key-marker", keyMarker))
        }
        if let versionIdMarker, !versionIdMarker.isEmpty {
            query.append(("version-id-marker", versionIdMarker))
        }
        let finalQuery = query
        return try await retryPolicy.execute {
            let request = try self.buildSignedRequest(method: "GET", key: nil, queryItems: finalQuery)
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            return try S3XMLParser.parseListObjectVersions(data)
        }
    }

    /// Lists all object versions and delete markers under `prefix` (optionally filtered to `exactKey`).
    public func listAllVersions(under prefix: String, exactKey: String? = nil) async throws -> [S3ObjectVersion] {
        var results: [S3ObjectVersion] = []
        var keyMarker: String?
        var versionIdMarker: String?
        repeat {
            let page = try await listObjectVersions(
                prefix: exactKey ?? prefix,
                keyMarker: keyMarker,
                versionIdMarker: versionIdMarker,
                maxKeys: S3FinderConstants.defaultMaxKeys
            )
            if let exactKey {
                results.append(contentsOf: page.versions.filter { $0.key == exactKey })
                // Keys are returned in lexicographical order; once past exactKey we can stop.
                if page.versions.contains(where: { $0.key > exactKey }) {
                    break
                }
            } else {
                results.append(contentsOf: page.versions)
            }
            if page.isTruncated {
                keyMarker = page.nextKeyMarker
                versionIdMarker = page.nextVersionIdMarker
                if keyMarker == nil { break }
            } else {
                keyMarker = nil
                versionIdMarker = nil
            }
        } while keyMarker != nil
        return results
    }

    /// Restores an older version to become the latest version via server-side CopyObject with `?versionId=...`.
    public func restoreObjectVersion(key: String, versionId: String) async throws -> S3ObjectMetadata {
        let encodedSource = "/\(SigV4Signer.uriEncode(profile.bucket, encodeSlash: true))/\(SigV4Signer.uriEncode(key, encodeSlash: false))?versionId=\(SigV4Signer.uriEncode(versionId, encodeSlash: true))"
        var headers: [String: String] = ["x-amz-copy-source": encodedSource]
        for (k, v) in profile.encryptionMode.sseHeaders {
            headers[k] = v
        }
        let finalHeaders = headers
        return try await retryPolicy.execute {
            let request = try self.buildSignedRequest(
                method: "PUT",
                key: key,
                headers: finalHeaders,
                payloadHash: .empty
            )
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            let copyETag = try? S3XMLParser.parseCopyPartResult(data)
            let headerMeta = Self.metadata(from: response)
            return S3ObjectMetadata(
                size: headerMeta.size,
                etag: copyETag ?? headerMeta.etag,
                lastModified: headerMeta.lastModified ?? Date(),
                contentType: headerMeta.contentType,
                storageClass: headerMeta.storageClass,
                restoreStatus: headerMeta.restoreStatus,
                versionId: headerMeta.versionId
            )
        }
    }

    /// Initiates a temporary restore for an archived (Glacier / Deep Archive) object or specific version.
    public func restoreArchivedObject(
        key: String,
        versionId: String? = nil,
        days: Int = 7,
        tier: S3RestoreTier = .standard
    ) async throws {
        let body = S3XMLParser.buildRestoreObjectXML(days: days, tier: tier)
        let md5 = SigV4Signer.contentMD5Base64(body)
        var query: [(String, String)] = [("restore", "")]
        if let versionId, !versionId.isEmpty {
            query.append(("versionId", versionId))
        }
        let finalQuery = query
        try await retryPolicy.execute {
            var request = try self.buildSignedRequest(
                method: "POST",
                key: key,
                queryItems: finalQuery,
                headers: [
                    "Content-Type": "application/xml",
                    "Content-MD5": md5,
                    "Content-Length": String(body.count)
                ],
                payloadHash: .data(body)
            )
            request.httpBody = body
            let (data, response) = try await self.performDataRequest(request)
            // 200 = already restored, 202 = restore initiated, 409 RestoreAlreadyInProgress = already in progress.
            if response.statusCode == 409,
               S3XMLParser.parseError(data)?.code == "RestoreAlreadyInProgress" {
                return
            }
            try self.validate(response: response, body: data)
        }
    }

    // MARK: - Single PUT & Multipart Upload/Copy

    private func putSingleObject(
        key: String,
        from fileURL: URL,
        fileSize: Int64,
        contentType: String?,
        ifMatchETag: String?,
        progress: Progress?
    ) async throws -> S3ObjectMetadata {
        let isHTTPS = profile.endpointURL.scheme?.lowercased() == "https"
        let payloadHash: SigV4Signer.PayloadHash
        if fileSize == 0 {
            payloadHash = .empty
        } else if isHTTPS {
            payloadHash = .unsigned
        } else {
            let digest = try SigV4Signer.sha256Hex(fileURL: fileURL)
            payloadHash = .precomputed(digest)
        }

        var headers: [String: String] = [
            "Content-Length": String(fileSize)
        ]
        if let contentType, !contentType.isEmpty {
            headers["Content-Type"] = contentType
        }
        if let etag = S3ObjectEntry.cleanETag(ifMatchETag), profile.provider != .backblazeB2 {
            headers["If-Match"] = "\"\(etag)\""
        }
        for (k, v) in profile.encryptionMode.sseHeaders {
            headers[k] = v
        }

        let request = try buildSignedRequest(
            method: "PUT",
            key: key,
            headers: headers,
            payloadHash: payloadHash
        )
        let taskBox = TaskBox()
        let observerBox = ObservationBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: fileURL) { data, response, error in
                    observerBox.clear()
                    if let error {
                        continuation.resume(throwing: Self.mapURLSessionError(error))
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: S3Error.networkError("Invalid HTTP response"))
                        return
                    }
                    if !(200...299).contains(httpResponse.statusCode) {
                        continuation.resume(throwing: Self.makeHTTPError(response: httpResponse, body: data))
                        return
                    }
                    let meta = Self.metadata(from: httpResponse, fallbackSize: fileSize)
                    progress?.completedUnitCount = max(fileSize, 1)
                    continuation.resume(returning: meta)
                }
                if let progress {
                    progress.totalUnitCount = max(fileSize, 1)
                    let total = progress.totalUnitCount
                    observerBox.set(task.progress.observe(\.fractionCompleted, options: [.new]) { tp, _ in
                        progress.completedUnitCount = Int64(Double(total) * tp.fractionCompleted)
                    })
                }
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            observerBox.clear()
            taskBox.cancel()
        }
    }

    private struct PartSlice: Sendable {
        let partNumber: Int
        let offset: Int64
        let length: Int64
    }

    private func uploadObjectMultipart(
        key: String,
        from fileURL: URL,
        fileSize: Int64,
        contentType: String?,
        progress: Progress?
    ) async throws -> S3ObjectMetadata {
        let partSize = Self.choosePartSize(totalSize: fileSize, minimumPartSize: multipartPartSizeBytes)
        let uploadID = try await initiateMultipartUpload(key: key, contentType: contentType)

        var slices: [PartSlice] = []
        var offset: Int64 = 0
        var partNumber = 1
        while offset < fileSize {
            let length = min(partSize, fileSize - offset)
            slices.append(PartSlice(partNumber: partNumber, offset: offset, length: length))
            offset += length
            partNumber += 1
        }

        progress?.totalUnitCount = max(fileSize, 1)
        var completedParts: [S3CompletedPart] = []
        var uploadedBytes: Int64 = 0

        do {
            try await withThrowingTaskGroup(of: (S3CompletedPart, Int64).self) { group in
                var nextIndex = 0
                let limit = min(multipartConcurrency, slices.count)

                func enqueue(_ slice: PartSlice) {
                    group.addTask {
                        try Task.checkCancellation()
                        let tempPartURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent("s3finder-part-\(UUID().uuidString)")
                        defer { try? FileManager.default.removeItem(at: tempPartURL) }
                        try Self.writeSlice(from: fileURL, offset: slice.offset, length: slice.length, to: tempPartURL)

                        let etag = try await self.retryPolicy.execute {
                            try await self.uploadPart(
                                key: key,
                                uploadID: uploadID,
                                partNumber: slice.partNumber,
                                fileURL: tempPartURL,
                                byteCount: slice.length
                            )
                        }
                        return (S3CompletedPart(partNumber: slice.partNumber, etag: etag), slice.length)
                    }
                }

                while nextIndex < limit {
                    enqueue(slices[nextIndex])
                    nextIndex += 1
                }

                while let (part, bytes) = try await group.next() {
                    completedParts.append(part)
                    uploadedBytes += bytes
                    progress?.completedUnitCount = uploadedBytes
                    if nextIndex < slices.count {
                        enqueue(slices[nextIndex])
                        nextIndex += 1
                    }
                }
            }

            completedParts.sort { $0.partNumber < $1.partNumber }
            let finalETag = try await completeMultipartUpload(key: key, uploadID: uploadID, parts: completedParts)
            return S3ObjectMetadata(size: fileSize, etag: finalETag, lastModified: Date(), contentType: contentType)
        } catch {
            try? await abortMultipartUpload(key: key, uploadID: uploadID)
            throw error
        }
    }

    /// Streams a byte range from `sourceURL` to `destinationURL` in 1 MiB chunks to keep RAM low.
    private static func writeSlice(from sourceURL: URL, offset: Int64, length: Int64, to destinationURL: URL) throws {
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        try reader.seek(toOffset: UInt64(offset))

        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer { try? writer.close() }

        let bufferSize = 1024 * 1024 // 1 MiB
        var remaining = length
        while remaining > 0 {
            let chunkLen = Int(min(Int64(bufferSize), remaining))
            guard let chunk = try reader.read(upToCount: chunkLen), !chunk.isEmpty else { break }
            try writer.write(contentsOf: chunk)
            remaining -= Int64(chunk.count)
        }
    }

    private func copyObjectMultipart(
        fromBucket sourceBucket: String,
        sourceKey: String,
        to destinationKey: String,
        totalSize: Int64
    ) async throws -> S3ObjectMetadata {
        let partSize = Self.choosePartSize(totalSize: totalSize, minimumPartSize: 64 * 1024 * 1024)
        let uploadID = try await initiateMultipartUpload(key: destinationKey, contentType: nil)
        let copySource = "/\(SigV4Signer.uriEncode(sourceBucket, encodeSlash: true))/\(SigV4Signer.uriEncode(sourceKey, encodeSlash: false))"

        var completedParts: [S3CompletedPart] = []
        do {
            var offset: Int64 = 0
            var partNumber = 1
            while offset < totalSize {
                try Task.checkCancellation()
                let end = min(offset + partSize - 1, totalSize - 1)
                let request = try buildSignedRequest(
                    method: "PUT",
                    key: destinationKey,
                    queryItems: [
                        ("partNumber", String(partNumber)),
                        ("uploadId", uploadID)
                    ],
                    headers: [
                        "x-amz-copy-source": copySource,
                        "x-amz-copy-source-range": "bytes=\(offset)-\(end)"
                    ],
                    payloadHash: .empty
                )
                let (data, response) = try await performDataRequest(request)
                try validate(response: response, body: data)
                let etag = try S3XMLParser.parseCopyPartResult(data)
                completedParts.append(S3CompletedPart(partNumber: partNumber, etag: etag))
                offset = end + 1
                partNumber += 1
            }

            let finalETag = try await completeMultipartUpload(key: destinationKey, uploadID: uploadID, parts: completedParts)
            return S3ObjectMetadata(size: totalSize, etag: finalETag, lastModified: Date(), contentType: nil)
        } catch {
            try? await abortMultipartUpload(key: destinationKey, uploadID: uploadID)
            throw error
        }
    }

    private func initiateMultipartUpload(key: String, contentType: String?) async throws -> String {
        var headers: [String: String] = profile.encryptionMode.sseHeaders
        if let contentType, !contentType.isEmpty {
            headers["Content-Type"] = contentType
        }
        let finalHeaders = headers
        return try await retryPolicy.execute {
            let request = try self.buildSignedRequest(
                method: "POST",
                key: key,
                queryItems: [("uploads", "")],
                headers: finalHeaders,
                payloadHash: .empty
            )
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            return try S3XMLParser.parseInitiateMultipartUpload(data)
        }
    }

    private func uploadPart(
        key: String,
        uploadID: String,
        partNumber: Int,
        fileURL: URL,
        byteCount: Int64
    ) async throws -> String {
        let isHTTPS = profile.endpointURL.scheme?.lowercased() == "https"
        let payloadHash: SigV4Signer.PayloadHash = isHTTPS
            ? .unsigned
            : .precomputed(try SigV4Signer.sha256Hex(fileURL: fileURL))
        let request = try buildSignedRequest(
            method: "PUT",
            key: key,
            queryItems: [
                ("partNumber", String(partNumber)),
                ("uploadId", uploadID)
            ],
            headers: ["Content-Length": String(byteCount)],
            payloadHash: payloadHash
        )
        let taskBox = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: fileURL) { data, response, error in
                    if let error {
                        continuation.resume(throwing: Self.mapURLSessionError(error))
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: S3Error.networkError("Invalid HTTP response"))
                        return
                    }
                    if !(200...299).contains(httpResponse.statusCode) {
                        continuation.resume(throwing: Self.makeHTTPError(response: httpResponse, body: data))
                        return
                    }
                    let etag = S3ObjectEntry.cleanETag(httpResponse.value(forHTTPHeaderField: "ETag")) ?? ""
                    continuation.resume(returning: etag)
                }
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func completeMultipartUpload(
        key: String,
        uploadID: String,
        parts: [S3CompletedPart]
    ) async throws -> String? {
        let body = S3XMLParser.buildCompleteMultipartUploadXML(parts: parts)
        return try await retryPolicy.execute {
            var request = try self.buildSignedRequest(
                method: "POST",
                key: key,
                queryItems: [("uploadId", uploadID)],
                headers: [
                    "Content-Type": "application/xml",
                    "Content-Length": String(body.count)
                ],
                payloadHash: .data(body)
            )
            request.httpBody = body
            let (data, response) = try await self.performDataRequest(request)
            try self.validate(response: response, body: data)
            return try? S3XMLParser.parseCopyPartResult(data)
        }
    }

    private func abortMultipartUpload(key: String, uploadID: String) async throws {
        let request = try buildSignedRequest(
            method: "DELETE",
            key: key,
            queryItems: [("uploadId", uploadID)],
            payloadHash: .empty
        )
        _ = try await performDataRequest(request)
    }

    private static func choosePartSize(
        totalSize: Int64,
        minimumPartSize: Int64 = S3FinderConstants.defaultMultipartPartSizeBytes
    ) -> Int64 {
        let maxParts: Int64 = 10_000
        let required = (totalSize + maxParts - 1) / maxParts
        return max(minimumPartSize, required)
    }

    // MARK: - URL Construction & HTTP Helpers

    private func buildServiceRootURL() throws -> (url: URL, canonicalPath: String) {
        guard let scheme = profile.endpointURL.scheme,
              let host = profile.endpointURL.host, !host.isEmpty else {
            throw S3Error.invalidConfiguration("Endpoint URL is invalid")
        }
        var rawPathSegments: [String] = []
        let basePath = profile.endpointURL.path
        if !basePath.isEmpty && basePath != "/" {
            rawPathSegments.append(contentsOf: basePath.split(separator: "/").map(String.init))
        }
        let encodedSegments = rawPathSegments.map { SigV4Signer.uriEncode($0, encodeSlash: true) }
        var canonicalPath = "/" + encodedSegments.joined(separator: "/")
        if !canonicalPath.hasSuffix("/") {
            canonicalPath += "/"
        }
        let portSuffix = profile.endpointURL.port.map { ":\($0)" } ?? ""
        let urlString = "\(scheme)://\(host)\(portSuffix)\(canonicalPath)"
        guard let url = URL(string: urlString) else {
            throw S3Error.invalidConfiguration("Failed to construct service URL: \(urlString)")
        }
        return (url, canonicalPath)
    }

    public func buildRequestURL(key: String?, queryItems: [(String, String)] = []) throws -> (url: URL, canonicalPath: String) {
        guard let scheme = profile.endpointURL.scheme,
              let host = profile.endpointURL.host,
              !profile.bucket.isEmpty else {
            throw S3Error.invalidConfiguration("Endpoint URL or bucket name is invalid")
        }

        let targetHost: String
        var rawPathSegments: [String] = []
        var trailingSlash = false

        let basePath = profile.endpointURL.path
        if !basePath.isEmpty && basePath != "/" {
            rawPathSegments.append(contentsOf: basePath.split(separator: "/").map(String.init))
        }

        switch profile.addressingStyle {
        case .pathStyle:
            targetHost = host
            rawPathSegments.append(profile.bucket)
        case .virtualHosted:
            targetHost = "\(profile.bucket).\(host)"
        }

        if let key, !key.isEmpty {
            trailingSlash = key.hasSuffix("/")
            let cleanKey = key.hasPrefix("/") ? String(key.dropFirst()) : key
            let keyParts = cleanKey.split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
            // Drop the trailing empty segment from split if key ends with "/"; we re-append "/" below.
            if trailingSlash, keyParts.last == "" {
                rawPathSegments.append(contentsOf: keyParts.dropLast())
            } else {
                rawPathSegments.append(contentsOf: keyParts)
            }
        }

        let encodedSegments = rawPathSegments.map { SigV4Signer.uriEncode($0, encodeSlash: true) }
        var canonicalPath = "/" + encodedSegments.joined(separator: "/")
        if trailingSlash && !canonicalPath.hasSuffix("/") {
            canonicalPath += "/"
        }

        let portSuffix = profile.endpointURL.port.map { ":\($0)" } ?? ""
        let queryString = SigV4Signer.canonicalQueryString(from: queryItems)
        var urlString = "\(scheme)://\(targetHost)\(portSuffix)\(canonicalPath)"
        if !queryString.isEmpty {
            urlString += "?\(queryString)"
        }
        guard let url = URL(string: urlString) else {
            throw S3Error.invalidConfiguration("Failed to construct URL: \(urlString)")
        }
        return (url, canonicalPath)
    }

    private func buildSignedRequest(
        method: String,
        key: String?,
        queryItems: [(String, String)] = [],
        headers: [String: String] = [:],
        payloadHash: SigV4Signer.PayloadHash = .empty
    ) throws -> URLRequest {
        let (url, canonicalPath) = try buildRequestURL(key: key, queryItems: queryItems)
        return try signer.signedRequest(
            method: method,
            url: url,
            canonicalPath: canonicalPath,
            queryItems: queryItems,
            headers: headers,
            payloadHash: payloadHash
        )
    }

    private func performDataRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let taskBox = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: Self.mapURLSessionError(error))
                        return
                    }
                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.resume(throwing: S3Error.networkError("Invalid HTTP response"))
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), httpResponse))
                }
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func validate(response: HTTPURLResponse, body: Data?) throws {
        guard (200...299).contains(response.statusCode) else {
            throw Self.makeHTTPError(response: response, body: body)
        }
    }

    private static func makeHTTPError(response: HTTPURLResponse, body: Data?) -> S3Error {
        let xmlError = body.flatMap { S3XMLParser.parseError($0) }
        let code = xmlError?.code
        let message = xmlError?.message ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)

        switch response.statusCode {
        case 401:
            return .authenticationFailed(message)
        case 403:
            if code == "InvalidAccessKeyId" || code == "SignatureDoesNotMatch" || code == "ExpiredToken" {
                return .authenticationFailed("\(code ?? "403"): \(message)")
            }
            if code == "InvalidObjectState" {
                let storageClass = response.value(forHTTPHeaderField: "x-amz-storage-class") ?? "GLACIER"
                let restore = S3RestoreStatus.parse(header: response.value(forHTTPHeaderField: "x-amz-restore"))
                return .archivedObject(storageClass: storageClass, restoreInProgress: restore == .inProgress)
            }
            return .accessDenied(message)
        case 404:
            return .notFound(message)
        case 409, 412:
            return .conflict(message)
        default:
            return .httpError(statusCode: response.statusCode, code: code, message: message)
        }
    }

    private static func mapURLSessionError(_ error: Error) -> S3Error {
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return .cancelled
        }
        return .networkError(error.localizedDescription)
    }

    private func metadata(from response: HTTPURLResponse, fallbackSize: Int64 = 0) -> S3ObjectMetadata {
        Self.metadata(from: response, fallbackSize: fallbackSize)
    }

    private static func metadata(from response: HTTPURLResponse, fallbackSize: Int64 = 0) -> S3ObjectMetadata {
        let contentLength = response.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) } ?? fallbackSize
        let etag = response.value(forHTTPHeaderField: "ETag")
        let lastModified = response.value(forHTTPHeaderField: "Last-Modified").flatMap { S3XMLParser.parseHTTPDate($0) }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        let storageClass = response.value(forHTTPHeaderField: "x-amz-storage-class")
        let restoreStatus = S3RestoreStatus.parse(header: response.value(forHTTPHeaderField: "x-amz-restore"))
        let versionId = response.value(forHTTPHeaderField: "x-amz-version-id")
        return S3ObjectMetadata(
            size: contentLength,
            etag: etag,
            lastModified: lastModified,
            contentType: contentType,
            storageClass: storageClass,
            restoreStatus: restoreStatus,
            versionId: versionId
        )
    }
}

private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var isCancelled = false

    func set(_ task: URLSessionTask) {
        lock.withLock {
            self.task = task
            if isCancelled {
                task.cancel()
            }
        }
    }

    func cancel() {
        lock.withLock {
            isCancelled = true
            task?.cancel()
        }
    }
}

private final class ObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?

    func set(_ observation: NSKeyValueObservation) {
        lock.withLock {
            self.observation?.invalidate()
            self.observation = observation
        }
    }

    func clear() {
        lock.withLock {
            self.observation?.invalidate()
            self.observation = nil
        }
    }
}
