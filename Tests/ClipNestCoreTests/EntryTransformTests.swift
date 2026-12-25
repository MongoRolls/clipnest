import XCTest
@testable import ClipNestCore

final class EntryTransformTests: XCTestCase {
    func testTextJSONAndURL() throws {
        XCTAssertEqual(try EntryTransform.trim.transformed(.text(" \n猫 \n")), .text("猫"))
        XCTAssertEqual(try EntryTransform.singleLine.transformed(.text(" One\n\t二 ")), .text("One 二"))
        XCTAssertEqual(try EntryTransform.lower.transformed(.text("Test")), .text("test"))
        XCTAssertEqual(try EntryTransform.upper.transformed(.text("test")), .text("TEST"))
        XCTAssertEqual(try EntryTransform.compactJSON.transformed(.text("{ \"b\": 1, \"a\": true }")), .text("{\"a\":true,\"b\":1}"))
        XCTAssertThrowsError(try EntryTransform.prettyJSON.transformed(.text("{")))
        XCTAssertEqual(try EntryTransform.encodeURL.transformed(.text("a/猫 #")), .text("a%2F%E7%8C%AB%20%23"))
        XCTAssertEqual(try EntryTransform.decodeURL.transformed(.text("a%2F%E7%8C%AB")), .text("a/猫"))
        XCTAssertThrowsError(try EntryTransform.decodeURL.transformed(.text("%zz")))
    }

    func testAvailableActionsAndColorRoundTrip() throws {
        let input = Content.text("#40802080")
        for action in [EntryTransform.hex, .rgb, .hsl] {
            let result = try action.transformed(input)
            XCTAssertEqual(try EntryTransform.hex.transformed(result.content), .text("#40802080"))
        }
        XCTAssertFalse(EntryTransform.available(for: .text("example")).contains(.hex))
        XCTAssertEqual(EntryTransform.available(for: .image(width: 1, height: 1)), [.savePNG])
        XCTAssertEqual(try EntryTransform.paths.transformed(.files(["/a", "/b c"])), .text("/a\n/b c"))
    }
}
