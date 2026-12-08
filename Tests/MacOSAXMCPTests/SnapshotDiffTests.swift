import XCTest
@testable import MacOSAXMCP

final class SnapshotDiffTests: XCTestCase {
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

    // MARK: - Incremental Diff Engine

    func testFirstSnapshotReturnsFull() {
        let curr = SnapshotRecord(url: "https://example.com/cars", title: "Cars", lines: [
            "# Cars",
            "[e1] input \"City\" val=\"Shanghai\"",
            "[e2] btn \"Search\"",
        ])
        let res = SnapshotDiff.computeDiff(previous: nil, current: curr)
        XCTAssertEqual(res.kind, .full)
        XCTAssertEqual(res.text, curr.lines.joined(separator: "\n"))
        XCTAssertEqual(res.addedCount, 3)
    }

    func testIdenticalSnapshotReturnsUnchanged() {
        let lines = ["# Cars", "[e1] input \"City\" val=\"Shanghai\"", "[e2] btn \"Search\""]
        let prev = SnapshotRecord(url: "https://example.com/cars", title: "Cars", lines: lines)
        let curr = SnapshotRecord(url: "https://example.com/cars", title: "Cars", lines: lines)
        let res = SnapshotDiff.computeDiff(previous: prev, current: curr)
        XCTAssertEqual(res.kind, .unchanged)
        XCTAssertEqual(res.text, "(unchanged)")
        XCTAssertEqual(res.addedCount, 0)
        XCTAssertEqual(res.removedCount, 0)
        XCTAssertEqual(res.changedCount, 0)
    }

    func testLocalPopupAndPriceUpdateProducesCompactDiff() {
        let prevLines = [
            "# 携程租车",
            "[e1] input \"取车城市\" val=\"上海浦东\"",
            "[e2] btn \"2026-12-10\"",
            "[e3] btn \"去选车\"",
            "- 经济型 | 大众朗逸 | ¥189/天 [e4] btn \"预订\"",
            "- 舒适型 | 丰田凯美瑞 | ¥260/天 [e5] btn \"预订\"",
            "- SUV | 丰田RAV4 | ¥320/天 [e6] btn \"预订\"",
            "- 豪华型 | 宝马3系 | ¥499/天 [e7] btn \"预订\"",
        ]
        var currLines = prevLines
        // Price updated in place + calendar popup added
        currLines[4] = "- 经济型 | 大众朗逸 | ¥169/天 [e4] btn \"预订\""
        currLines.append("[e8] btn \"12月11日\"")
        currLines.append("[e9] btn \"确认日期\"")

        let prev = SnapshotRecord(url: "https://car.example.com/list?city=sha", title: "携程租车", lines: prevLines)
        let curr = SnapshotRecord(url: "https://car.example.com/list?city=sha&sort=price", title: "携程租车", lines: currLines)

        let res = SnapshotDiff.computeDiff(previous: prev, current: curr)
        XCTAssertEqual(res.kind, .diff)
        XCTAssertEqual(res.changedCount, 1)
        XCTAssertEqual(res.addedCount, 2)
        XCTAssertEqual(res.removedCount, 0)
        XCTAssertTrue(res.text.contains("~ - 经济型 | 大众朗逸 | ¥189/天 [e4] btn \"预订\" -> - 经济型 | 大众朗逸 | ¥169/天 [e4] btn \"预订\""))
        XCTAssertTrue(res.text.contains("+ [e8] btn \"12月11日\""))
        XCTAssertTrue(res.text.contains("+ [e9] btn \"确认日期\""))
        XCTAssertFalse(res.text.contains("宝马3系"), "unchanged lines must be omitted")
        XCTAssertLessThan(res.text.count, currLines.joined(separator: "\n").count)
    }

    func testLargeRemovalCollapsesIntoSummaryCount() {
        let base = (1...25).map { "- Item \($0) [e\($0)] btn \"Open\"" }
        // Keep 15 lines, remove 10 lines (40% change -> stays diff, but > 8 removed -> collapsed)
        let next = Array(base.prefix(15)) + ["[e99] btn \"Reload\""]
        let prev = SnapshotRecord(url: "https://example.com/list", title: "List", lines: base)
        let curr = SnapshotRecord(url: "https://example.com/list", title: "List", lines: next)

        let res = SnapshotDiff.computeDiff(previous: prev, current: curr)
        XCTAssertEqual(res.kind, .diff)
        XCTAssertEqual(res.removedCount, 10)
        XCTAssertTrue(res.text.contains("+ [e99] btn \"Reload\""))
        XCTAssertTrue(res.text.contains("- (10 lines removed)"))
    }

    func testOverSixtyPercentChangeFallsBackToFull() {
        let prev = SnapshotRecord(url: "https://example.com/app", title: "App", lines: (1...10).map { "Old line \($0)" })
        let curr = SnapshotRecord(url: "https://example.com/app", title: "App", lines: (1...3).map { "Old line \($0)" } + (1...7).map { "Brand new \($0)" })

        let res = SnapshotDiff.computeDiff(previous: prev, current: curr)
        XCTAssertEqual(res.kind, .full)
        XCTAssertEqual(res.text, curr.lines.joined(separator: "\n"))
    }

    func testURLNavigationFallsBackToFullWhileQueryChangeDiffs() {
        let linesA = ["# Page", "[e1] btn \"Next\"", "Body line 1", "Body line 2", "Body line 3"]
        let linesB = ["# Page", "[e1] btn \"Next\"", "Body line 1", "Body line 2", "Body line 3", "+ Extra"]

        let prev = SnapshotRecord(url: "https://example.com/step1?a=1", title: "Page", lines: linesA)
        let samePath = SnapshotRecord(url: "https://example.com/step1?a=2", title: "Page", lines: linesB)
        let diffPath = SnapshotRecord(url: "https://example.com/step2", title: "Page", lines: linesB)

        XCTAssertEqual(SnapshotDiff.computeDiff(previous: prev, current: samePath).kind, .diff)
        XCTAssertEqual(SnapshotDiff.computeDiff(previous: prev, current: diffPath).kind, .full)
    }

    func testSnapshotCacheIsolationAndCleanup() {
        let cache = SnapshotCache()
        let rec = SnapshotRecord(url: "https://a.com", title: "A", lines: ["hello"])
        cache.set(rec, tabId: "tab1", frameKey: "main")
        cache.set(rec, tabId: "tab1", frameKey: "frameA")
        cache.set(rec, tabId: "tab2", frameKey: "main")
        XCTAssertEqual(cache.count, 3)

        cache.clear(tabId: "tab1")
        XCTAssertNil(cache.get(tabId: "tab1", frameKey: "main"))
        XCTAssertNil(cache.get(tabId: "tab1", frameKey: "frameA"))
        XCTAssertNotNil(cache.get(tabId: "tab2", frameKey: "main"))

        cache.clearAll()
        XCTAssertEqual(cache.count, 0)
    }

    // MARK: - browser_batch Validation & Schemas

    func testBatchStepParsingAndValidation() throws {
        // Empty steps -> invalid
        XCTAssertThrowsError(try BrowserBatchTool.parseSteps(.array([])))

        // Non-array -> invalid
        XCTAssertThrowsError(try BrowserBatchTool.parseSteps(.string("nope")))

        // Over 30 steps -> invalid
        let tooMany = JSONValue.array((0..<31).map { _ in ["action": "key", "keys": "Enter"] })
        XCTAssertThrowsError(try BrowserBatchTool.parseSteps(tooMany))

        // Illegal action -> invalid
        XCTAssertThrowsError(try BrowserBatchTool.parseSteps(.array([["action": "eval", "expression": "1"]])))

        // Missing target for click -> invalid
        XCTAssertThrowsError(try BrowserBatchTool.parseSteps(.array([["action": "click"]])))

        // wait ms > 5000 -> invalid
        XCTAssertThrowsError(try BrowserBatchTool.parseSteps(.array([["action": "wait", "ms": 9000]])))

        // Valid multi-step batch
        let valid: JSONValue = .array([
            ["action": "click", "ref": "e1"],
            ["action": "click", "text": "上海浦东"],
            ["action": "type", "ref": "e2", "text": "2026-12-10", "clear": true],
            ["action": "wait", "ms": 200],
            ["action": "scroll", "direction": "down"],
            ["action": "key", "keys": "Enter"],
            ["action": "navigate", "url": "reload"],
        ])
        let parsed = try BrowserBatchTool.parseSteps(valid)
        XCTAssertEqual(parsed.count, 7)
        XCTAssertEqual(parsed.map(\.action), ["click", "click", "type", "wait", "scroll", "key", "navigate"])
    }

    func testBatchAndReturnDiffSchemas() throws {
        XCTAssertTrue(registry.has("browser_batch"))

        let batchProps = try toolProps("browser_batch")
        XCTAssertEqual(batchProps["steps"]?["type"]?.stringValue, "array")
        XCTAssertEqual(batchProps["return_snapshot"]?["default"]?.stringValue, "diff")
        XCTAssertEqual(batchProps["confirm_user_tab"]?["default"], .bool(false))

        let readProps = try toolProps("browser_read_page")
        XCTAssertEqual(readProps["diff"]?["default"], .bool(false))

        for name in ["browser_click", "browser_type", "browser_key", "browser_scroll", "browser_hover"] {
            let props = try toolProps(name)
            XCTAssertEqual(props["return_diff"]?["default"], .bool(true), "\(name) should default return_diff=true")
        }
    }

    func testBatchToolRejectsInvalidStepsBeforeTouchingChrome() throws {
        let outcome = try XCTUnwrap(registry.call(name: "browser_batch", arguments: ["tab": "active", "steps": .array([])]))
        XCTAssertTrue(outcome.isError)
        XCTAssertEqual(outcome.payload["error_code"]?.stringValue, ErrorCode.invalidArgument)
    }

    func testRefRenumberingDoesNotTriggerFullFallback() {
        let prevLines = (1...10).map { "[e\($0)] btn \"Item \($0)\"" }
        var currLines = ["[e1] btn \"关闭弹窗\""]
        currLines.append(contentsOf: (1...10).map { "[e\($0 + 1)] btn \"Item \($0)\"" })

        let prev = SnapshotRecord(url: "https://car.ctrip.com/list", title: "租车", lines: prevLines)
        let curr = SnapshotRecord(url: "https://car.ctrip.com/list", title: "租车", lines: currLines)
        let res = SnapshotDiff.computeDiff(previous: prev, current: curr)

        XCTAssertEqual(res.kind, .diff)
        XCTAssertEqual(res.addedCount, 1)
        XCTAssertEqual(res.removedCount, 0)
        XCTAssertEqual(res.changedCount, 0)
        XCTAssertEqual(res.text, "+ [e1] btn \"关闭弹窗\"")
    }

    func testCompactTabURLAndListTabsSchema() throws {
        let longURL = "https://car.ctrip.com/list?city=2&pickup=2026-12-10&return=2026-12-12&utm_source=very_long_tracking_parameter_1234567890"
        let compact = BrowserTools.compactTabURL(longURL, maxLen: 100)
        XCTAssertEqual(compact, "https://car.ctrip.com/list?…")

        let props = try toolProps("browser_list_tabs")
        XCTAssertEqual(props["compact"]?["default"], .bool(true))
        XCTAssertEqual(props["active_only"]?["default"], .bool(false))
        XCTAssertEqual(props["limit"]?["default"], .int(50))
        XCTAssertNotNil(props["query"])
    }
}
