import Foundation
import XCTest
@testable import S3FinderCore

final class S3XMLParserTests: XCTestCase {
    func testParseListObjectsV2() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
          <Name>bucket</Name><Prefix>docs/</Prefix><KeyCount>3</KeyCount>
          <IsTruncated>true</IsTruncated>
          <NextContinuationToken>tok123</NextContinuationToken>
          <Contents>
            <Key>docs/Báo cáo &amp; tổng kết.txt</Key>
            <LastModified>2024-05-01T10:20:30.000Z</LastModified>
            <ETag>&quot;abc123&quot;</ETag>
            <Size>42</Size>
          </Contents>
          <CommonPrefixes><Prefix>docs/sub/</Prefix></CommonPrefixes>
        </ListBucketResult>
        """
        let result = try S3XMLParser.parseListObjectsV2(Data(xml.utf8))
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.nextContinuationToken, "tok123")
        XCTAssertEqual(result.commonPrefixes, ["docs/sub/"])
        XCTAssertEqual(result.objects.count, 1)
        XCTAssertEqual(result.objects[0].key, "docs/Báo cáo & tổng kết.txt")
        XCTAssertEqual(result.objects[0].etag, "abc123")
        XCTAssertEqual(result.objects[0].size, 42)
        XCTAssertNotNil(result.objects[0].lastModified)
    }

    func testParseError() {
        let xml = "<Error><Code>NoSuchKey</Code><Message>missing</Message></Error>"
        let err = S3XMLParser.parseError(Data(xml.utf8))
        XCTAssertEqual(err, S3ErrorResponse(code: "NoSuchKey", message: "missing"))
    }

    func testDeleteXMLEscapesKeys() {
        let data = S3XMLParser.buildDeleteObjectsXML(keys: ["a&b.txt", "<c>.txt"])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("a&amp;b.txt"))
        XCTAssertTrue(text.contains("&lt;c&gt;.txt"))
    }
}
