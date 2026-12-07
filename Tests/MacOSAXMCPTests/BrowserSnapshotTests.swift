import XCTest
@testable import MacOSAXMCP

final class BrowserSnapshotTests: XCTestCase {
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

    // MARK: - Schema & Protocol Checks

    func testReadPageSchemaSupportsSnapshotAndFilters() throws {
        let props = try toolProps("browser_read_page")
        let modes = try XCTUnwrap(props["mode"]?["enum"]?.arrayValue?.compactMap(\.stringValue))
        XCTAssertEqual(modes, ["snapshot", "text", "elements", "frames", "html"])
        XCTAssertEqual(props["mode"]?["default"]?.stringValue, "snapshot")

        XCTAssertEqual(props["visible_only"]?["default"], .bool(true))
        XCTAssertEqual(props["viewport_only"]?["default"], .bool(true))
        XCTAssertEqual(props["include_urls"]?["default"], .bool(false))
        XCTAssertEqual(props["include_selectors"]?["default"], .bool(false))

        let scopes = try XCTUnwrap(props["scope"]?["enum"]?.arrayValue?.compactMap(\.stringValue))
        XCTAssertEqual(scopes, ["auto", "main", "all"])
        XCTAssertEqual(props["scope"]?["default"]?.stringValue, "auto")

        XCTAssertNotNil(props["query"])
        XCTAssertNotNil(props["selector"])
        XCTAssertEqual(props["max_chars"]?["default"], .int(8000))
        XCTAssertEqual(props["max_elements"]?["default"], .int(80))
    }

    func testActionToolsExposeRefAlongsideSelector() throws {
        for name in ["browser_click", "browser_type", "browser_hover", "browser_scroll", "browser_upload_file"] {
            let props = try toolProps(name)
            XCTAssertEqual(props["ref"]?["type"]?.stringValue, "string", "\(name) should accept ref")
            XCTAssertEqual(props["selector"]?["type"]?.stringValue, "string", "\(name) should retain selector")
        }
        let dragProps = try toolProps("browser_drag")
        XCTAssertEqual(dragProps["from_ref"]?["type"]?.stringValue, "string")
        XCTAssertEqual(dragProps["to_ref"]?["type"]?.stringValue, "string")
        XCTAssertEqual(dragProps["from_selector"]?["type"]?.stringValue, "string")
        XCTAssertEqual(dragProps["to_selector"]?["type"]?.stringValue, "string")
    }

    func testServerInstructionsUpdatedForBrowserSnapshot() {
        XCTAssertFalse(ServerInfo.instructions.lowercased().contains("out of scope"))
        XCTAssertTrue(ServerInfo.instructions.contains("snapshot"))
        XCTAssertTrue(ServerInfo.instructions.contains("ref"))
    }

    // MARK: - Compact Snapshot Formatting

    func testCompactSnapshotFormatAndURLOmission() {
        let entries: [BrowserSnapshotEntry] = [
            BrowserSnapshotEntry(kind: .interactive, ref: "e1", role: "input", label: "取车城市", value: "上海浦东国际机场"),
            BrowserSnapshotEntry(kind: .interactive, ref: "e2", role: "btn", label: "2026-12-10 10:00"),
            BrowserSnapshotEntry(kind: .interactive, ref: "e3", role: "link", label: "查看详情", href: "https://example.com/very/long/path?token=abcdef"),
            BrowserSnapshotEntry(
                kind: .item,
                parts: ["经济型", "大众朗逸", "自动 5座", "¥189/天"],
                children: [BrowserSnapshotEntry(kind: .interactive, ref: "e4", role: "btn", label: "预订")]
            ),
            BrowserSnapshotEntry(kind: .text, label: "   "), // empty text dropped
        ]

        let resDefault = BrowserSnapshotFormatter.format(title: "携程租车 - 上海浦东机场", entries: entries, options: BrowserSnapshotOptions())
        XCTAssertFalse(resDefault.truncated)
        XCTAssertEqual(resDefault.elementCount, 4)
        XCTAssertEqual(resDefault.text, """
        # 携程租车 - 上海浦东机场
        [e1] input "取车城市" val="上海浦东国际机场"
        [e2] btn "2026-12-10 10:00"
        [e3] link "查看详情"
        - 经济型 | 大众朗逸 | 自动 5座 | ¥189/天 [e4] btn "预订"
        """)

        var optsURL = BrowserSnapshotOptions()
        optsURL.includeURLs = true
        let resURL = BrowserSnapshotFormatter.format(title: "携程租车 - 上海浦东机场", entries: entries, options: optsURL)
        XCTAssertTrue(resURL.text.contains("href=\"https://example.com/very/long/path?token=abcdef\""))
    }

    func testSnapshotQueryFilterPreservesMatchingItemRow() {
        let entries: [BrowserSnapshotEntry] = [
            BrowserSnapshotEntry(kind: .interactive, ref: "e1", role: "btn", label: "首页"),
            BrowserSnapshotEntry(
                kind: .item,
                parts: ["经济型", "大众朗逸", "¥189/天"],
                children: [BrowserSnapshotEntry(kind: .interactive, ref: "e2", role: "btn", label: "预订")]
            ),
            BrowserSnapshotEntry(
                kind: .item,
                parts: ["SUV", "丰田RAV4", "¥320/天"],
                children: [BrowserSnapshotEntry(kind: .interactive, ref: "e3", role: "btn", label: "预订")]
            ),
        ]

        var opts = BrowserSnapshotOptions()
        opts.query = "rav4"
        let res = BrowserSnapshotFormatter.format(title: "选车", entries: entries, options: opts)
        XCTAssertTrue(res.text.contains("丰田RAV4"))
        XCTAssertTrue(res.text.contains("[e3] btn \"预订\""))
        XCTAssertFalse(res.text.contains("大众朗逸"))
        XCTAssertEqual(res.elementCount, 1)
    }

    func testSnapshotMaxElementsAndMaxCharsTruncation() {
        let entries = (1...20).map { i in
            BrowserSnapshotEntry(kind: .interactive, ref: "e\(i)", role: "btn", label: "Action Button Number \(i)")
        }

        var elemOpts = BrowserSnapshotOptions()
        elemOpts.maxElements = 5
        let rElem = BrowserSnapshotFormatter.format(title: nil, entries: entries, options: elemOpts)
        XCTAssertTrue(rElem.truncated)
        XCTAssertEqual(rElem.elementCount, 5)
        XCTAssertFalse(rElem.text.contains("[e6]"))

        var charOpts = BrowserSnapshotOptions()
        charOpts.maxElements = 80
        charOpts.maxChars = 90
        let rChar = BrowserSnapshotFormatter.format(title: nil, entries: entries, options: charOpts)
        XCTAssertTrue(rChar.truncated)
        XCTAssertLessThanOrEqual(rChar.text.count, 90)
        XCTAssertGreaterThan(rChar.totalChars, 90)
    }

    func testFilterElementsOmitsSelectorsByDefaultAndAppliesQuery() {
        let raw: [JSONValue] = [
            ["ref": "e1", "tag": "button", "text": "Submit Order", "selector": "div > form > button:nth-of-type(1)"],
            ["ref": "e2", "tag": "a", "text": "Cancel", "selector": "#cancel-btn"],
            ["ref": "e3", "tag": "input", "placeholder": "Search orders", "selector": "input.search"],
        ]

        let filtered = BrowserSnapshotFormatter.filterElements(raw, query: "order", maxElements: 10, includeSelectors: false)
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(filtered[0]["ref"]?.stringValue, "e1")
        XCTAssertNil(filtered[0]["selector"], "selector omitted by default")
        XCTAssertEqual(filtered[1]["ref"]?.stringValue, "e3")

        let withSelectors = BrowserSnapshotFormatter.filterElements(raw, query: "cancel", maxElements: 10, includeSelectors: true)
        XCTAssertEqual(withSelectors.count, 1)
        XCTAssertEqual(withSelectors[0]["selector"]?.stringValue, "#cancel-btn")
    }

    // MARK: - Ref Errors & Compact Helpers

    func testRefErrorsAndCompactHelpers() {
        let stale = BrowserRefs.refError(ref: "e5", reason: "stale")
        XCTAssertEqual(stale.code, ErrorCode.elementStale)
        XCTAssertTrue(stale.detail.contains("snapshot"))

        let missing = BrowserRefs.refError(ref: "e99", reason: "missing")
        XCTAssertEqual(missing.code, ErrorCode.elementNotFound)
        XCTAssertTrue(missing.detail.contains("snapshot"))

        let longURL = "https://example.com/" + String(repeating: "a", count: 200)
        let compact = BrowserRefs.compactURL(longURL, maxLength: 60)
        XCTAssertEqual(compact.count, 61)
        XCTAssertTrue(compact.hasSuffix("…"))

        let slim = BrowserRefs.compactElement([
            "found": true, "x": 10, "y": 20, "w": 100, "h": 40, "in_viewport": true,
            "covered": false, "tag": "button#go", "text": "Go",
        ], ref: "e1")
        XCTAssertEqual(slim["ref"]?.stringValue, "e1")
        XCTAssertEqual(slim["tag"]?.stringValue, "button#go")
        XCTAssertEqual(slim["text"]?.stringValue, "Go")
        XCTAssertNil(slim["w"])
        XCTAssertNil(slim["in_viewport"])
        XCTAssertNil(slim["covered_by"])
    }

    func testJSBuildersEmbedOptionsAndRefRegistry() {
        var opts = BrowserSnapshotOptions()
        opts.selector = "#main-form"
        opts.scope = "main"
        opts.visibleOnly = true
        opts.viewportOnly = false
        opts.query = "book"

        let snapJS = BrowserSnapshotJS.buildSnapshotJS(opts)
        XCTAssertTrue(snapJS.contains("window.__macosAxRefs"))
        XCTAssertTrue(snapJS.contains("\"#main-form\""))
        XCTAssertTrue(snapJS.contains("VIEWPORT_ONLY = false"))

        let elemJS = BrowserSnapshotJS.buildElementsJS(opts)
        XCTAssertTrue(elemJS.contains("window.__macosAxRefs"))
        XCTAssertTrue(elemJS.contains("\"#main-form\""))
        XCTAssertTrue(elemJS.contains("\"book\""))
        XCTAssertTrue(elemJS.contains("INCLUDE_SELECTORS = false"))
    }
}
