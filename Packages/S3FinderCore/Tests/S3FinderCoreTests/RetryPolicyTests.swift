import Foundation
import XCTest
@testable import S3FinderCore

final class RetryPolicyTests: XCTestCase {
    func testRetryableClassification() {
        XCTAssertTrue(RetryPolicy.isRetryable(S3Error.networkError("timeout")))
        XCTAssertTrue(RetryPolicy.isRetryable(S3Error.httpError(statusCode: 429, code: "SlowDown", message: nil)))
        XCTAssertTrue(RetryPolicy.isRetryable(S3Error.httpError(statusCode: 503, code: nil, message: nil)))
        XCTAssertTrue(RetryPolicy.isRetryable(S3Error.httpError(statusCode: 408, code: nil, message: nil)))

        XCTAssertFalse(RetryPolicy.isRetryable(S3Error.accessDenied("forbidden")))
        XCTAssertFalse(RetryPolicy.isRetryable(S3Error.authenticationFailed("bad key")))
        XCTAssertFalse(RetryPolicy.isRetryable(S3Error.notFound("missing")))
        XCTAssertFalse(RetryPolicy.isRetryable(S3Error.cancelled))
        XCTAssertFalse(RetryPolicy.isRetryable(CancellationError()))
    }

    func testRetriesTransientFailureThenSucceeds() async throws {
        let policy = RetryPolicy(maxAttempts: 4, baseDelay: 0.001, maxDelay: 0.01, jitterRatio: 0)
        let counter = AttemptCounter()

        let value: String = try await policy.execute {
            let n = counter.next()
            if n < 3 {
                throw S3Error.httpError(statusCode: 503, code: "ServiceUnavailable", message: "try again")
            }
            return "ok"
        }

        XCTAssertEqual(value, "ok")
        XCTAssertEqual(counter.value, 3)
    }

    func testDoesNotRetryNonRetryableError() async {
        let policy = RetryPolicy(maxAttempts: 4, baseDelay: 0.001, maxDelay: 0.01, jitterRatio: 0)
        let counter = AttemptCounter()

        do {
            _ = try await policy.execute { () async throws -> String in
                _ = counter.next()
                throw S3Error.accessDenied("nope")
            }
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(counter.value, 1)
        }
    }

    func testExponentialDelayIsCapped() {
        let policy = RetryPolicy(maxAttempts: 5, baseDelay: 1.0, maxDelay: 3.0, jitterRatio: 0)
        XCTAssertEqual(policy.delay(forAttempt: 1), 1.0, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 2), 2.0, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 3), 3.0, accuracy: 0.0001)
        XCTAssertEqual(policy.delay(forAttempt: 4), 3.0, accuracy: 0.0001)
    }

    func testProfileDecodingDefaultsPollIntervalWhenMissing() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "displayName": "B2",
          "provider": "backblazeB2",
          "endpointURL": "https://s3.eu-central-003.backblazeb2.com",
          "region": "eu-central-003",
          "bucket": "my-bucket",
          "rootPrefix": "",
          "addressingStyle": "pathStyle",
          "isReadOnly": false,
          "isEnabled": true,
          "createdAt": 0,
          "updatedAt": 0
        }
        """
        let decoded = try JSONDecoder().decode(S3Profile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.pollIntervalSeconds, S3FinderConstants.defaultPollIntervalSeconds)
    }
}

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
