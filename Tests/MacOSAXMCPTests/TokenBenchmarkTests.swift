import XCTest
@testable import MacOSAXMCP

/// Quantitative end-to-end token benchmark modeling a 10-step Ctrip-style car rental workflow:
/// Baseline (pre-optimization: full elements+text, 20 turns) vs Optimized (snapshot+fold_lists+diff+batch, 6 turns).
final class TokenBenchmarkTests: XCTestCase {

    // MARK: - Realistic Page Builders

    /// Generates a baseline `mode="elements"` + `mode="text"` payload matching `e2e_car_rental_benchmark.html`.
    private func buildBaselineObservation(city: String, dateRange: String, carCount: Int, drawerOpen: Bool) -> String {
        var elements: [JSONValue] = []
        // 34 header nav links
        for i in 1...34 {
            elements.append([
                "tag": "a", "selector": .string("body > header > nav:nth-of-type(1) > a:nth-of-type(\(i))"),
                "visible": true, "text": .string("频道导航项\(i)"),
                "href": .string("https://car.ctrip.com/channel/nav-\(i)?from=header_menu&locale=zh-CN"),
            ])
        }
        // 54 hidden city modal buttons (baseline did not filter hidden elements)
        for i in 1...54 {
            elements.append([
                "tag": "button", "selector": .string("#city-modal > div.modal-card > div.grid-cities > button:nth-of-type(\(i))"),
                "visible": false, "text": .string("机场城市选项\(i)国际机场"), "type": "button",
            ])
        }
        // 62 hidden calendar buttons
        for i in 1...62 {
            elements.append([
                "tag": "button", "selector": .string("#date-modal > div.modal-card > div.grid-dates > button:nth-of-type(\(i))"),
                "visible": false, "text": .string("12月\(i)日"), "type": "button",
            ])
        }
        // Search & filter controls
        elements.append(["tag": "input", "selector": "#city-input", "visible": true, "type": "text", "aria-label": "取车城市", "value": .string(city)])
        elements.append(["tag": "button", "selector": "#open-city-btn", "visible": true, "text": "切换城市", "type": "button"])
        elements.append(["tag": "button", "selector": "#open-date-btn", "visible": true, "text": .string(dateRange), "type": "button"])
        elements.append(["tag": "button", "selector": "#search-btn", "visible": true, "text": "去选车", "type": "button"])
        for (idx, f) in ["SUV", "轿车", "自动挡", "免费取消", "重置筛选"].enumerated() {
            elements.append(["tag": "button", "selector": .string("main > section.filter-bar > button:nth-of-type(\(idx + 1))"), "visible": true, "text": .string(f)])
        }
        // Car cards book buttons
        for i in 1...carCount {
            elements.append([
                "tag": "button",
                "selector": .string("#car-list > div.car-card:nth-of-type(\(i)) > div.car-action > button.book-btn"),
                "visible": .bool(i <= 6), "offscreen": .bool(i > 6), "text": "预订", "type": "button",
            ])
        }
        // 45 footer SEO links
        for i in 1...45 {
            elements.append([
                "tag": "a", "selector": .string("body > footer > div.seo-links > a:nth-of-type(\(i))"),
                "visible": false, "offscreen": true, "text": .string("城市\(i)租车价格查询"),
                "href": .string("https://car.ctrip.com/seo/city-\(i)-car-rental-price-guide?utm_source=footer"),
            ])
        }

        let elemPayload: JSONValue = [
            "ok": true,
            "tab": ["tab_id": "TAB_1", "title": .string("携程租车 - \(city)"), "url": "https://car.ctrip.com/list?city=sha&pickup=2026-12-10&return=2026-12-12&from=home_search_bar"],
            "mode": "elements", "frame": "main",
            "title": .string("携程租车 - \(city)"),
            "url": "https://car.ctrip.com/list?city=sha&pickup=2026-12-10&return=2026-12-12&from=home_search_bar",
            "ready_state": "complete",
            "element_count": .int(elements.count),
            "elements": .array(elements),
        ]

        // Full visible innerText from `mode="text"`
        var textLines = ["酒店 机票 火车票 旅游 门票 攻略 租车 接送机 包车游 游轮 商旅 金融 礼品卡 会员中心 企业服务 客服中心"]
        textLines.append("携程租车 - \(city) 取车城市 \(city) \(dateRange) 去选车 共找到 \(carCount) 款车型")
        for i in 1...carCount {
            textLines.append("SUV 丰田RAV4荣放 #\(i) 自动 5座 2.0L 一嗨租车 4.9分 免费取消 闪租免押 满油取还 ¥\(260 + i)/天 预订")
        }
        if drawerOpen {
            textLines.append("车型详情 SUV 丰田RAV4荣放 #1 自动 5座 2.0L ¥261/天 取车门店：T2航站楼P2停车楼 确认下单")
        }
        for i in 1...45 { textLines.append("城市\(i)租车价格查询") }
        let textPayload: JSONValue = [
            "ok": true, "mode": "text", "content": .string(textLines.joined(separator: "\n")),
        ]

        return elemPayload.compactString() + "\n" + textPayload.compactString()
    }

    private func buildOptimizedEntries(city: String, dateRange: String, carCount: Int, carPrefix: String, drawerOpen: Bool) -> [BrowserSnapshotEntry] {
        var entries: [BrowserSnapshotEntry] = [
            BrowserSnapshotEntry(kind: .interactive, ref: "e1", role: "input", label: "取车城市", value: city),
            BrowserSnapshotEntry(kind: .interactive, ref: "e2", role: "btn", label: "切换城市"),
            BrowserSnapshotEntry(kind: .interactive, ref: "e3", role: "btn", label: dateRange),
            BrowserSnapshotEntry(kind: .interactive, ref: "e4", role: "btn", label: "去选车"),
            BrowserSnapshotEntry(kind: .text, label: "共找到 \(carCount) 款车型"),
            BrowserSnapshotEntry(kind: .interactive, ref: "e5", role: "btn", label: "SUV"),
            BrowserSnapshotEntry(kind: .interactive, ref: "e6", role: "btn", label: "轿车"),
            BrowserSnapshotEntry(kind: .interactive, ref: "e7", role: "btn", label: "免费取消"),
        ]
        for i in 1...carCount {
            entries.append(BrowserSnapshotEntry(
                kind: .item,
                parts: ["\(carPrefix) #\(i)", "自动 5座", "一嗨租车 4.9分", "¥\(180 + i)/天"],
                children: [BrowserSnapshotEntry(kind: .interactive, ref: "e\(10 + i)", role: "btn", label: "预订")]
            ))
        }
        if drawerOpen {
            entries.append(BrowserSnapshotEntry(kind: .heading, level: 2, label: "车型详情: \(carPrefix) #1"))
            entries.append(BrowserSnapshotEntry(kind: .text, label: "取车门店：T2航站楼P2停车楼 | ¥181/天"))
            entries.append(BrowserSnapshotEntry(kind: .interactive, ref: "e99", role: "btn", label: "确认下单"))
        }
        return entries
    }

    /// Computes cumulative O(N^2) context characters across a multi-turn agent conversation:
    /// at turn k, the model re-reads all outputs from turns 0...k.
    private func cumulativeContextChars(_ turnPayloads: [String]) -> Int {
        var running = 0
        var total = 0
        for p in turnPayloads {
            running += p.count
            total += running
        }
        return total
    }

    private func estTokens(_ chars: Int) -> Int {
        // Mixed CJK + JSON averages ~3.0 characters per token
        max(1, Int((Double(chars) / 3.0).rounded()))
    }

    // MARK: - Benchmark Test

    func testTenStepCarRentalWorkflowCompressionRatio() {
        // --- 1. Baseline: 10 steps = 20 turns (read + action per step, full elements + text) ---
        var baselineTurns: [String] = []
        let actionAck = #"{"ok":true,"tab_id":"TAB_1","x":420,"y":310,"frame":"main","element":{"found":true,"tag":"button.filter-btn","text":"SUV","w":72,"h":32,"in_viewport":true,"covered":false},"page":{"title":"携程租车 - 上海浦东国际机场","url":"https://car.ctrip.com/list?city=sha&pickup=2026-12-10&return=2026-12-12&from=home_search_bar"}}"#

        let baseFirst = buildBaselineObservation(city: "上海浦东国际机场", dateRange: "2026-12-10 10:00", carCount: 50, drawerOpen: false)
        // 10 read turns + 10 action turns
        let baselineStates: [(String, String, Int, Bool)] = [
            ("上海浦东国际机场", "2026-12-10 10:00", 50, false), // 1. initial read
            ("上海浦东国际机场", "2026-12-10 10:00", 50, false), // 2. after open city modal
            ("北京首都机场", "2026-12-10 10:00", 50, false),     // 3. after pick city
            ("北京首都机场", "2026-12-10 10:00", 50, false),     // 4. after open date modal
            ("北京首都机场", "2026-12-15 10:00", 50, false),     // 5. after pick date
            ("北京首都机场", "2026-12-15 10:00", 50, false),     // 6. after click search
            ("北京首都机场", "2026-12-15 10:00", 20, false),     // 7. after filter SUV
            ("北京首都机场", "2026-12-15 10:00", 14, false),     // 8. after filter free cancel
            ("北京首都机场", "2026-12-15 10:00", 14, false),     // 9. after scroll
            ("北京首都机场", "2026-12-15 10:00", 14, true),      // 10. after click book (drawer)
        ]
        for (city, date, count, drawer) in baselineStates {
            baselineTurns.append(buildBaselineObservation(city: city, dateRange: date, carCount: count, drawerOpen: drawer))
            baselineTurns.append(actionAck)
        }

        // --- 2. Optimized: 6 turns (snapshot + fold_lists + batch + return_diff) ---
        var optTurns: [String] = []
        let url = "https://car.ctrip.com/list?city=sha"
        let opts = BrowserSnapshotOptions(foldLists: true, listLimit: 10, listOffset: 0)

        // Turn 1: initial compact snapshot (50 cards auto-folded to 10)
        let s1 = BrowserSnapshotFormatter.format(
            title: "携程租车 - 上海浦东国际机场",
            entries: buildOptimizedEntries(city: "上海浦东国际机场", dateRange: "2026-12-10 10:00", carCount: 50, carPrefix: "大众朗逸", drawerOpen: false),
            options: opts
        )
        let rec1 = SnapshotRecord(url: url, title: "携程租车 - 上海浦东国际机场", text: s1.text)
        let optFirstPayload = JSONValue.object(["ok": true, "tab_id": "TAB_1", "mode": "snapshot", "snapshot": .string(s1.text), "element_count": .int(s1.elementCount)]).compactString()
        optTurns.append(optFirstPayload)

        // Turn 2: browser_batch (open city -> pick Beijing -> open date -> pick 12/15 -> search) + return_diff
        let s2 = BrowserSnapshotFormatter.format(
            title: "携程租车 - 北京首都机场",
            entries: buildOptimizedEntries(city: "北京首都机场", dateRange: "2026-12-15 10:00", carCount: 50, carPrefix: "大众朗逸", drawerOpen: false),
            options: opts
        )
        let rec2 = SnapshotRecord(url: url, title: "携程租车 - 北京首都机场", text: s2.text)
        let d2 = SnapshotDiff.computeDiff(previous: rec1, current: rec2)
        optTurns.append(JSONValue.object(["ok": true, "completed_steps": 5, "diff_kind": .string(d2.kind.rawValue), "diff": .string(d2.text)]).compactString())

        // Turn 3: click SUV filter + return_diff
        let s3 = BrowserSnapshotFormatter.format(
            title: "携程租车 - 北京首都机场",
            entries: buildOptimizedEntries(city: "北京首都机场", dateRange: "2026-12-15 10:00", carCount: 20, carPrefix: "SUV 丰田RAV4", drawerOpen: false),
            options: opts
        )
        let rec3 = SnapshotRecord(url: url, title: "携程租车 - 北京首都机场", text: s3.text)
        let d3 = SnapshotDiff.computeDiff(previous: rec2, current: rec3)
        optTurns.append(JSONValue.object(["ok": true, "diff_kind": .string(d3.kind.rawValue), "diff": .string(d3.text)]).compactString())

        // Turn 4: click free-cancel filter + return_diff
        let s4 = BrowserSnapshotFormatter.format(
            title: "携程租车 - 北京首都机场",
            entries: buildOptimizedEntries(city: "北京首都机场", dateRange: "2026-12-15 10:00", carCount: 14, carPrefix: "SUV 丰田RAV4", drawerOpen: false),
            options: opts
        )
        let rec4 = SnapshotRecord(url: url, title: "携程租车 - 北京首都机场", text: s4.text)
        let d4 = SnapshotDiff.computeDiff(previous: rec3, current: rec4)
        optTurns.append(JSONValue.object(["ok": true, "diff_kind": .string(d4.kind.rawValue), "diff": .string(d4.text)]).compactString())

        // Turn 5: paginate list_offset=10 (4 remaining items)
        let page2Opts = BrowserSnapshotOptions(foldLists: true, listLimit: 10, listOffset: 10)
        let s5 = BrowserSnapshotFormatter.format(
            title: "携程租车 - 北京首都机场",
            entries: buildOptimizedEntries(city: "北京首都机场", dateRange: "2026-12-15 10:00", carCount: 14, carPrefix: "SUV 丰田RAV4", drawerOpen: false),
            options: page2Opts
        )
        let rec5 = SnapshotRecord(url: url, title: "携程租车 - 北京首都机场", text: s5.text)
        let d5 = SnapshotDiff.computeDiff(previous: rec4, current: rec5)
        optTurns.append(JSONValue.object(["ok": true, "diff_kind": .string(d5.kind.rawValue), "diff": .string(d5.text)]).compactString())

        // Turn 6: click Book -> drawer opens (only 3 added lines in diff)
        let s6 = BrowserSnapshotFormatter.format(
            title: "携程租车 - 北京首都机场",
            entries: buildOptimizedEntries(city: "北京首都机场", dateRange: "2026-12-15 10:00", carCount: 14, carPrefix: "SUV 丰田RAV4", drawerOpen: true),
            options: page2Opts
        )
        let rec6 = SnapshotRecord(url: url, title: "携程租车 - 北京首都机场", text: s6.text)
        let d6 = SnapshotDiff.computeDiff(previous: rec5, current: rec6)
        optTurns.append(JSONValue.object(["ok": true, "diff_kind": .string(d6.kind.rawValue), "diff": .string(d6.text)]).compactString())

        // --- 3. Metrics & Assertions ---
        let singleObsRatio = Double(baseFirst.count) / Double(max(optFirstPayload.count, 1))
        let baseTotalPayload = baselineTurns.reduce(0) { $0 + $1.count }
        let optTotalPayload = optTurns.reduce(0) { $0 + $1.count }
        let baseCumulative = cumulativeContextChars(baselineTurns)
        let optCumulative = cumulativeContextChars(optTurns)
        let cumulativeRatio = Double(baseCumulative) / Double(max(optCumulative, 1))

        let report = """
        \n=== Token Benchmark: 10-Step Car Rental Workflow ===
        | Metric                    | Baseline (20 turns) | Optimized (6 turns) | Compression |
        |---------------------------|---------------------|---------------------|-------------|
        | First observation (chars) | \(baseFirst.count) | \(optFirstPayload.count) | \(String(format: "%.1fx", singleObsRatio)) |
        | Raw tool outputs (chars)  | \(baseTotalPayload) | \(optTotalPayload) | \(String(format: "%.1fx", Double(baseTotalPayload) / Double(max(optTotalPayload, 1)))) |
        | Cumulative context (chars)| \(baseCumulative) | \(optCumulative) | \(String(format: "%.1fx", cumulativeRatio)) |
        | Est. cumulative tokens    | \(estTokens(baseCumulative)) | \(estTokens(optCumulative)) | \(String(format: "%.1fx", cumulativeRatio)) |
        ====================================================\n
        """
        print(report)

        XCTAssertEqual(d2.kind, .diff, "city/date update should produce a compact diff")
        XCTAssertEqual(d6.kind, .diff, "opening booking drawer should produce a compact diff")
        XCTAssertGreaterThanOrEqual(singleObsRatio, 15.0, "single observation compression should be >= 15x (got \(singleObsRatio)x)")
        XCTAssertGreaterThanOrEqual(cumulativeRatio, 80.0, "cumulative multi-turn token compression should be >= 80x (got \(cumulativeRatio)x)")
    }
}
