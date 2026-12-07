import XCTest
@testable import MacOSAXMCP

final class ListFoldingAndNetworkTests: XCTestCase {
    private let registry = ToolRegistry.makeDefault()

    private func toolProps(_ name: String) throws -> [String: JSONValue] {
        let tools = try XCTUnwrap(registry.listJSON().arrayValue)
        let tool = try XCTUnwrap(tools.first { $0["name"]?.stringValue == name }, "missing tool \(name)")
        guard case .object(let props) = tool["inputSchema"]?["properties"] else {
            XCTFail("missing properties for \(name)")
            return [:]
        }
        return props
    }

    // MARK: - List / Card Folding

    func testFiftyRentalCarCardsFoldToTenWithOver10xCompression() {
        // Simulate 50 Ctrip-style car cards with verbose DOM/JSON payloads
        let cards: [BrowserSnapshotEntry] = (1...50).map { i in
            BrowserSnapshotEntry(
                kind: .item,
                parts: ["大众朗逸 Model-\(i)", "自动 5座", "一嗨租车 4.9分", "¥\(180 + i)/天", "自动 5座"], // duplicate part deduplicated
                children: [BrowserSnapshotEntry(kind: .interactive, ref: "e\(i)", role: "btn", label: "预订")]
            )
        }
        // Baseline verbose representation (what un-folded elements/DOM JSON looks like for 50 cards)
        let verboseJSON = JSONValue.array((1...50).map { i in
            [
                "tag": "div",
                "selector": .string("main > div.car-list-container > div.car-card-wrapper:nth-of-type(\(i)) > div.card-footer > button.book-now-primary-btn"),
                "title": .string("大众朗逸 Model-\(i) 经济型 自动挡 5座 1.5L 三厢"),
                "supplier": "一嗨租车 4.9分 浦东机场T2航站楼免费接送 闪租免押金 免费取消",
                "price": .string("¥\(180 + i)/天 (含基础服务费与车辆整备费)"),
                "href": .string("https://car.ctrip.com/rental/detail?cityId=2&carId=1000\(i)&pickupStoreId=8899\(i)&token=abcdef0123456789"),
                "action": "立即预订",
            ]
        }).compactString()

        var opts = BrowserSnapshotOptions()
        opts.foldLists = true
        opts.listLimit = 10
        opts.listOffset = 0
        let folded = BrowserSnapshotFormatter.format(title: "携程租车", entries: cards, options: opts)

        XCTAssertTrue(folded.text.contains("[list: 50 items, showing 1..10 (use list_offset=10 for more)]"))
        XCTAssertTrue(folded.text.contains("1. 大众朗逸 Model-1 | 自动 5座 | 一嗨租车 4.9分 | ¥181/天 | [e1] 预订"))
        XCTAssertTrue(folded.text.contains("10. 大众朗逸 Model-10"))
        XCTAssertFalse(folded.text.contains("Model-11"))
        XCTAssertEqual(folded.elementCount, 10)
        XCTAssertGreaterThan(verboseJSON.count / max(folded.text.count, 1), 10, "expected >10x compression vs verbose 50-card payload")
    }

    func testListPaginationAndUnfoldedFallback() {
        let cards: [BrowserSnapshotEntry] = (1...25).map { i in
            BrowserSnapshotEntry(
                kind: .item,
                parts: ["Car \(i)", "¥\(100 + i)"],
                children: [BrowserSnapshotEntry(kind: .interactive, ref: "e\(i)", role: "btn", label: "Book")]
            )
        }

        // Page 2: offset 10, limit 5 -> items 11..15
        var p2 = BrowserSnapshotOptions()
        p2.listOffset = 10
        p2.listLimit = 5
        let r2 = BrowserSnapshotFormatter.format(title: nil, entries: cards, options: p2)
        XCTAssertTrue(r2.text.contains("[list: 25 items, showing 11..15 (use list_offset=15 for more)]"))
        XCTAssertTrue(r2.text.contains("11. Car 11"))
        XCTAssertTrue(r2.text.contains("15. Car 15"))
        XCTAssertFalse(r2.text.contains("Car 16"))

        // Last page: offset 20, limit 10 -> items 21..25 (no "for more")
        var last = BrowserSnapshotOptions()
        last.listOffset = 20
        last.listLimit = 10
        let rLast = BrowserSnapshotFormatter.format(title: nil, entries: cards, options: last)
        XCTAssertTrue(rLast.text.contains("[list: 25 items, showing 21..25]"))
        XCTAssertFalse(rLast.text.contains("for more"))

        // Past end
        var past = BrowserSnapshotOptions()
        past.listOffset = 30
        let rPast = BrowserSnapshotFormatter.format(title: nil, entries: cards, options: past)
        XCTAssertTrue(rPast.text.contains("offset 30 past end"))

        // Fewer than 3 items stay normal `- ` rows (non-destructive)
        let twoItems = Array(cards.prefix(2))
        let rTwo = BrowserSnapshotFormatter.format(title: nil, entries: twoItems, options: BrowserSnapshotOptions())
        XCTAssertFalse(rTwo.text.contains("[list:"))
        XCTAssertTrue(rTwo.text.contains("- Car 1"))

        // foldLists = false disables folding
        var noFold = BrowserSnapshotOptions()
        noFold.foldLists = false
        let rUnfolded = BrowserSnapshotFormatter.format(title: nil, entries: Array(cards.prefix(4)), options: noFold)
        XCTAssertFalse(rUnfolded.text.contains("[list:"))
        XCTAssertTrue(rUnfolded.text.contains("- Car 4"))
    }

    // MARK: - Network Filtering

    func testNetworkFilterDefaultsToXHRFetchDocument() {
        let entries: [CDPClient.NetworkEntry] = [
            .init(seq: 1, requestID: "1", url: "https://shop.com/", method: "GET", resourceType: "Document", status: 200, finished: true),
            .init(seq: 2, requestID: "2", url: "https://shop.com/api/cars?city=sha", method: "POST", resourceType: "XHR", status: 200, finished: true),
            .init(seq: 3, requestID: "3", url: "https://shop.com/api/prices", method: "GET", resourceType: "Fetch", status: 500, finished: true),
            .init(seq: 4, requestID: "4", url: "https://cdn.shop.com/logo.png", method: "GET", resourceType: "Image", status: 200, finished: true),
            .init(seq: 5, requestID: "5", url: "https://cdn.shop.com/app.css", method: "GET", resourceType: "Stylesheet", status: 200, finished: true),
            .init(seq: 6, requestID: "6", url: "https://cdn.shop.com/bundle.js", method: "GET", resourceType: "Script", status: 200, finished: true),
        ]

        // Default: XHR, Fetch, Document only
        let def = NetworkFilter.filter(entries: entries)
        XCTAssertEqual(def.map(\.requestID), ["1", "2", "3"])

        // include_static = true returns all
        let all = NetworkFilter.filter(entries: entries, includeStatic: true)
        XCTAssertEqual(all.count, 6)

        // Explicit resource_types overrides default
        let onlyXHR = NetworkFilter.filter(entries: entries, resourceTypes: "XHR")
        XCTAssertEqual(onlyXHR.map(\.requestID), ["2"])

        // Combined failed_only + url_contains
        let failedAPI = NetworkFilter.filter(entries: entries, urlContains: "/api/", failedOnly: true)
        XCTAssertEqual(failedAPI.map(\.requestID), ["3"])

        // URL compaction
        let longAPI = "https://shop.com/api/cars?" + String(repeating: "param=1234567890&", count: 30)
        let compact = NetworkFilter.compactURL(longAPI, maxLength: 100)
        XCTAssertEqual(compact.count, 101)
        XCTAssertTrue(compact.hasSuffix("…"))
    }

    // MARK: - Pure Swift JSON Extractor

    func testJSONExtractorPathsSlicesAndProjections() throws {
        let body = #"""
        {
          "code": 0,
          "data": {
            "total": 3,
            "cars": [
              {"name": "大众朗逸", "price": 189, "supplier": "一嗨租车", "fee": {"total": 210}, "extra": "ignored"},
              {"name": "丰田卡罗拉", "price": 205, "supplier": "神州租车", "fee": {"total": 225}, "extra": "ignored"},
              {"name": "宝马3系", "price": 499, "supplier": "悟空租车", "fee": {"total": 520}, "extra": "ignored"}
            ]
          }
        }
        """#

        // Nested path
        let total = try JSONExtractor.extract(from: body, expression: "data.total")
        XCTAssertEqual(total, .int(3))

        // Array index (positive & negative)
        let first = try JSONExtractor.extract(from: body, expression: "data.cars[0].name")
        XCTAssertEqual(first, .string("大众朗逸"))
        let last = try JSONExtractor.extract(from: body, expression: "data.cars[-1].price")
        XCTAssertEqual(last, .int(499))

        // Slice + field projection
        let projected = try JSONExtractor.extract(from: body, expression: "data.cars[0:2].{name,price,supplier}")
        let arr = try XCTUnwrap(projected.arrayValue)
        XCTAssertEqual(arr.count, 2)
        XCTAssertEqual(arr[0], ["name": "大众朗逸", "price": 189, "supplier": "一嗨租车"])
        XCTAssertNil(arr[0]["extra"])
        XCTAssertEqual(arr[1]["name"], .string("丰田卡罗拉"))

        // Nested alias projection
        let aliased = try JSONExtractor.extract(from: body, expression: "$.data.cars[:1].{name,grand_total:fee.total}")
        XCTAssertEqual(aliased.arrayValue?.first, ["name": "大众朗逸", "grand_total": 210])

        // Error handling
        XCTAssertThrowsError(try JSONExtractor.extract(from: "not json", expression: "data"))
        XCTAssertThrowsError(try JSONExtractor.extract(from: body, expression: "data.missing"))
        XCTAssertThrowsError(try JSONExtractor.extract(from: body, expression: "data.total[0:2]"))
        XCTAssertThrowsError(try JSONExtractor.extract(from: body, expression: "data.cars[99]"))
        XCTAssertThrowsError(try JSONExtractor.extract(from: body, expression: "data.cars[0:2"))

        // JS expression detection
        XCTAssertTrue(JSONExtractor.isJSExpression("d => d.data.cars.slice(0, 5)"))
        XCTAssertTrue(JSONExtractor.isJSExpression("function(d) { return d.code; }"))
        XCTAssertFalse(JSONExtractor.isJSExpression("data.cars[0:10].{name,price}"))
    }

    // MARK: - Tool Schemas

    func testListFoldingAndNetworkSchemasExposed() throws {
        let readProps = try toolProps("browser_read_page")
        XCTAssertEqual(readProps["fold_lists"]?["default"], .bool(true))
        XCTAssertEqual(readProps["list_limit"]?["default"], .int(10))
        XCTAssertEqual(readProps["list_offset"]?["default"], .int(0))

        let netProps = try toolProps("browser_network")
        XCTAssertEqual(netProps["resource_types"]?["type"]?.stringValue, "string")
        XCTAssertEqual(netProps["include_static"]?["default"], .bool(false))
        XCTAssertEqual(netProps["extract"]?["type"]?.stringValue, "string")
        XCTAssertEqual(netProps["max_chars"]?["default"], .int(30_000))
        XCTAssertEqual(netProps["max_entries"]?["default"], .int(30))
    }
}
