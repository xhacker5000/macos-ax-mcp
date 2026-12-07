import CoreGraphics
import Foundation

/// Multi-step deterministic browser action macro (`browser_batch`).
enum BrowserBatchTool {
    static let allowedActions: Set<String> = ["click", "type", "key", "scroll", "hover", "wait", "navigate"]
    static let maxSteps = 30

    struct ParsedStep {
        let index: Int
        let action: String
        let args: Args
        let raw: JSONValue
    }

    /// Pure-Swift validation of the `steps` array so invalid batches fail fast and are unit-testable.
    static func parseSteps(_ rawValue: JSONValue?) throws -> [ParsedStep] {
        guard case .array(let arr) = rawValue else {
            throw ToolError.invalid("'steps' must be a non-empty array of step objects (1...\(maxSteps))")
        }
        guard !arr.isEmpty else {
            throw ToolError.invalid("'steps' must contain at least 1 step")
        }
        guard arr.count <= maxSteps else {
            throw ToolError.invalid("'steps' supports at most \(maxSteps) steps, got \(arr.count)")
        }

        var out: [ParsedStep] = []
        out.reserveCapacity(arr.count)
        for (idx, item) in arr.enumerated() {
            guard case .object(let dict) = item else {
                throw ToolError.invalid("steps[\(idx)] must be an object")
            }
            let stepArgs = Args(dict)
            let action = try stepArgs.requiredString("action").lowercased()
            guard allowedActions.contains(action) else {
                throw ToolError.invalid("steps[\(idx)].action '\(action)' is invalid; allowed: \(allowedActions.sorted().joined(separator: ", "))")
            }
            try validateStep(index: idx, action: action, args: stepArgs)
            out.append(ParsedStep(index: idx, action: action, args: stepArgs, raw: item))
        }
        return out
    }

    private static func validateStep(index i: Int, action: String, args: Args) throws {
        switch action {
        case "click":
            let ref = try args.string("ref")
            let sel = try args.string("selector")
            let text = try args.string("text")
            let hasTarget = ref != nil || sel != nil || text != nil || (args.raw["x"] != nil && args.raw["y"] != nil)
            if !hasTarget {
                throw ToolError.invalid("steps[\(i)] (click) requires one of 'ref', 'selector', 'text', or both 'x' and 'y'")
            }
        case "type":
            guard (try args.string("text")) != nil else {
                throw ToolError.invalid("steps[\(i)] (type) requires 'text'")
            }
        case "key":
            _ = try args.requiredString("keys")
        case "scroll":
            let dir = try args.enumeration("direction", allowed: ["down", "up", "left", "right", "top", "bottom", "into_view"], default: "down")
            let ref = try args.string("ref")
            let sel = try args.string("selector")
            if dir == "into_view" && ref == nil && sel == nil {
                throw ToolError.invalid("steps[\(i)] (scroll direction=into_view) requires 'ref' or 'selector'")
            }
        case "hover":
            let ref = try args.string("ref")
            let sel = try args.string("selector")
            let hasTarget = ref != nil || sel != nil || (args.raw["x"] != nil && args.raw["y"] != nil)
            if !hasTarget {
                throw ToolError.invalid("steps[\(i)] (hover) requires one of 'ref', 'selector', or both 'x' and 'y'")
            }
        case "wait":
            if let ms = args.raw["ms"] {
                guard let v = ms.intValue, (0...5000).contains(v) else {
                    throw ToolError.invalid("steps[\(i)] (wait) 'ms' must be an integer in 0...5000")
                }
            } else {
                let sel = try args.string("selector")
                let text = try args.string("text")
                let urlPart = try args.string("url_contains")
                let expr = try args.string("expression")
                if sel == nil && text == nil && urlPart == nil && expr == nil {
                    throw ToolError.invalid("steps[\(i)] (wait) requires 'ms' or one of 'selector', 'text', 'url_contains', 'expression'")
                }
            }
        case "navigate":
            _ = try args.requiredString("url")
        default:
            break
        }
    }

    // MARK: - Locate by visible text (for click step with `text`)

    static let locateByTextJS = #"""
    (() => {
      const want = __TEXT__.trim().toLowerCase();
      const doScroll = true;
      const INTER = 'button,a[href],[role=button],[role=link],[role=tab],[role=menuitem],[role=option],[role=checkbox],[role=radio],label,summary,input[type=submit],input[type=button]';
      const visible = (el) => {
        const cs = getComputedStyle(el);
        if (cs.display === 'none' || cs.visibility === 'hidden') return false;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      };
      const textOf = (el) => (el.innerText || el.value || el.getAttribute('aria-label') || '').trim().replace(/\s+/g, ' ');
      const candidates = [];
      const walk = (root) => {
        for (const el of root.querySelectorAll(INTER)) {
          if (!visible(el)) continue;
          const t = textOf(el);
          if (!t) continue;
          const tl = t.toLowerCase();
          if (tl === want) candidates.push({ el, score: 1 });
          else if (tl.includes(want)) candidates.push({ el, score: 2 + t.length / 1000 });
        }
        for (const h of root.querySelectorAll('*')) if (h.shadowRoot) walk(h.shadowRoot);
      };
      walk(document);
      if (!candidates.length) {
        // Fallback: any visible leaf element containing the text
        for (const el of document.querySelectorAll('span,div,p,li,td,th')) {
          if (el.children.length > 0 || !visible(el)) continue;
          const t = textOf(el);
          const tl = t.toLowerCase();
          if (tl === want) candidates.push({ el, score: 3 });
          else if (tl.includes(want)) candidates.push({ el, score: 4 + t.length / 1000 });
        }
      }
      if (!candidates.length) return { found: false };
      candidates.sort((a, b) => a.score - b.score);
      const el = candidates[0].el;
      if (doScroll) el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      const r = el.getBoundingClientRect();
      const x = r.left + r.width / 2, y = r.top + r.height / 2;
      const inViewport = x >= 0 && y >= 0 && x <= innerWidth && y <= innerHeight;
      const top = inViewport ? document.elementFromPoint(x, y) : null;
      const covered = !!top && top !== el && !el.contains(top) && !(top.shadowRoot && top.shadowRoot.contains(el)) && !top.contains(el);
      const desc = (e) => e ? e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') : null;
      return { found: true, x, y, w: r.width, h: r.height, in_viewport: inViewport, covered, covered_by: covered ? desc(top) : null,
               tag: desc(el), text: textOf(el).slice(0, 60) };
    })()
    """#

    // MARK: - Tool Definition

    static let definition = ToolDefinition(
        name: "browser_batch",
        description: "Execute a sequence of 1..30 deterministic browser actions in one round-trip (click, type, key, scroll, "
            + "hover, wait, navigate). Aborts on the first error and returns the current compact snapshot so you can recover immediately.",
        inputSchema: Schema.object([
            "tab": BrowserTools.tabParam,
            "steps": [
                "type": "array",
                "description": "Ordered list of 1..30 action objects. Each object has 'action' (click|type|key|scroll|hover|wait|navigate) plus that action's parameters.",
                "minItems": 1,
                "maxItems": .int(maxSteps),
                "items": [
                    "type": "object",
                    "properties": [
                        "action": Schema.string("Action type.", enumValues: ["click", "type", "key", "scroll", "hover", "wait", "navigate"]),
                        "ref": BrowserRefs.refParam,
                        "selector": Schema.string("CSS selector target."),
                        "text": Schema.string("Text to type (type), visible text to click (click), or text to wait for (wait)."),
                        "x": Schema.int("Viewport X coordinate.", defaultValue: 0, min: 0, max: 100_000),
                        "y": Schema.int("Viewport Y coordinate.", defaultValue: 0, min: 0, max: 100_000),
                        "double": Schema.bool("Double-click (click).", defaultValue: false),
                        "force": Schema.bool("Click even if covered (click).", defaultValue: false),
                        "clear": Schema.bool("Replace existing content (type).", defaultValue: false),
                        "press_enter": Schema.bool("Press Enter after typing (type).", defaultValue: false),
                        "keys": Schema.string("Space-separated keys (key)."),
                        "direction": Schema.string("Scroll direction (scroll).", enumValues: ["down", "up", "left", "right", "top", "bottom", "into_view"], defaultValue: "down"),
                        "amount": Schema.int("Scroll pixels (scroll).", defaultValue: 0, min: 0, max: 100_000),
                        "url": Schema.string("Destination URL or back/forward/reload (navigate)."),
                        "url_contains": Schema.string("Wait for URL substring (wait)."),
                        "expression": Schema.string("Wait for truthy JS expression (wait)."),
                        "gone": Schema.bool("Wait for element/text to disappear (wait).", defaultValue: false),
                        "visible": Schema.bool("Require visible box (wait).", defaultValue: true),
                        "timeout_ms": Schema.int("Timeout in ms (wait/navigate).", defaultValue: 10_000, min: 0, max: 120_000),
                        "ms": Schema.int("Fixed sleep in ms for wait (0..5000).", defaultValue: 0, min: 0, max: 5000),
                        "frame": Frames.frameParam,
                    ],
                    "required": ["action"],
                ],
            ],
            "frame": Frames.frameParam,
            "return_snapshot": Schema.string("Final page state to return after all steps.", enumValues: ["diff", "full", "none"], defaultValue: "diff"),
            "confirm_user_tab": BrowserActions.confirmParam,
        ], required: ["tab", "steps"]),
        handler: run
    )

    static func run(_ args: Args) throws -> JSONValue {
        // Validate steps before resolving tab so bad payloads fail fast even offline.
        let steps = try parseSteps(args.raw["steps"])
        let returnSnapshot = try args.enumeration("return_snapshot", allowed: ["diff", "full", "none"], default: "diff")
        let defaultFrame = try args.string("frame")

        let tab = try BrowserTools.resolve(try args.requiredString("tab"))
        try BrowserActions.guardOwned(tab, args)

        var completed = 0
        var lastCtx = try Frames.context(tab: tab, frame: defaultFrame)

        for (idx, step) in steps.enumerated() {
            let stepFrame = (try step.args.string("frame")) ?? defaultFrame
            let ctx = try Frames.context(tab: tab, frame: stepFrame)
            lastCtx = ctx

            do {
                try executeStep(step, tab: tab, ctx: ctx)
                completed += 1
                // Short settle between mutating steps (skip after the final step, wait, or navigate).
                if idx < steps.count - 1 && step.action != "wait" && step.action != "navigate" {
                    SnapshotDiff.waitSettle(ctx, quietMs: 80, maxMs: 250)
                }
            } catch let e as ToolError {
                var extra: [String: JSONValue] = [
                    "tab_id": .string(tab.id),
                    "completed_steps": .int(completed),
                    "failed_step_index": .int(idx),
                    "failed_step": step.raw,
                ]
                if let cap = try? SnapshotDiff.captureSnapshot(tabId: tab.id, ctx: ctx, options: BrowserSnapshotOptions(), diff: false) {
                    extra["snapshot"] = .string(cap.formatted.text)
                }
                throw ToolError(code: e.code, detail: "Step \(idx) (\(step.action)) failed: \(e.detail)", extra: extra)
            }
        }

        let sid = lastCtx.pageSession
        let info = BrowserActions.pageInfo(sid)
        var pageObj: [String: JSONValue] = [:]
        if let t = info["title"]?.stringValue, !t.isEmpty { pageObj["title"] = .string(t) }
        if let u = info["url"]?.stringValue, !u.isEmpty { pageObj["url"] = .string(BrowserRefs.compactURL(u)) }

        var out: [String: JSONValue] = [
            "ok": true,
            "tab_id": .string(tab.id),
            "completed_steps": .int(completed),
            "page": .object(pageObj),
        ]
        if lastCtx.frameId != nil { out["frame"] = lastCtx.json }
        if returnSnapshot != "none" {
            SnapshotDiff.attachActionDiff(to: &out, tabId: tab.id, ctx: lastCtx, quietMs: 120, maxMs: 500, mode: returnSnapshot)
        }
        return .object(out)
    }

    // MARK: - Step Execution

    private static func executeStep(_ step: ParsedStep, tab: BrowserTools.Tab, ctx: FrameContext) throws {
        let a = step.args
        let sid = ctx.pageSession

        switch step.action {
        case "click":
            try BrowserActions.requireVisible(sid, tab)
            let double = try a.bool("double", default: false)
            let force = try a.bool("force", default: false)
            let p: CGPoint
            let ref = try a.string("ref")
            let sel = try a.string("selector")
            if ref != nil || sel != nil || (a.raw["x"] != nil && a.raw["y"] != nil) {
                (p, _) = try BrowserActions.point(ctx, a, scroll: true, force: force)
            } else if let text = try a.string("text") {
                let js = locateByTextJS.replacingOccurrences(of: "__TEXT__", with: JSONValue.string(text).compactString())
                let loc = try ctx.eval(js)
                guard loc["found"]?.boolValue == true, let lx = CDPClient.number(loc["x"]), let ly = CDPClient.number(loc["y"]) else {
                    throw ToolError(code: ErrorCode.elementNotFound, detail: "No visible element matches text '\(text)'")
                }
                if loc["covered"]?.boolValue == true && !force {
                    throw ToolError(code: ErrorCode.elementNotVisible, detail: "Text '\(text)' is covered by \(loc["covered_by"]?.stringValue ?? "another element")")
                }
                p = try ctx.toPage(CGPoint(x: lx, y: ly))
            } else {
                throw ToolError.invalid("click requires ref, selector, text, or x/y")
            }
            try BrowserActions.mouse(sid, "mouseMoved", x: p.x, y: p.y)
            for n in 1...(double ? 2 : 1) {
                try BrowserActions.mouse(sid, "mousePressed", x: p.x, y: p.y, clickCount: n)
                try BrowserActions.mouse(sid, "mouseReleased", x: p.x, y: p.y, clickCount: n)
            }

        case "type":
            guard let text = try a.string("text") else { throw ToolError.invalid("'text' is required") }
            let ref = try a.string("ref")
            let selector = try a.string("selector")
            let clear = try a.bool("clear", default: false)
            let enter = try a.bool("press_enter", default: false)
            if enter || (clear && text.isEmpty) { try BrowserActions.requireVisible(sid, tab) }
            let js = BrowserActions.focusJS
                .replacingOccurrences(of: "__REF__", with: ref.map { JSONValue.string($0).compactString() } ?? "null")
                .replacingOccurrences(of: "__SEL__", with: selector.map { JSONValue.string($0).compactString() } ?? "null")
                .replacingOccurrences(of: "__CLEAR__", with: clear ? "true" : "false")
                .replacingOccurrences(of: "__RESOLVE_REF_HELPER__", with: BrowserRefs.resolveHelperJS)
                .replacingOccurrences(of: "__FIND_SEL_HELPER__", with: BrowserRefs.findSelectorHelperJS)
            let f = try ctx.eval(js)
            guard f["found"]?.boolValue == true else {
                if let ref { throw BrowserRefs.refError(ref: ref, reason: f["reason"]?.stringValue) }
                throw ToolError(code: ErrorCode.elementNotFound, detail: selector.map { "No element matches '\($0)'" } ?? "No focused element")
            }
            if clear && text.isEmpty { try BrowserActions.pressKey(sid, "Backspace") }
            if !text.isEmpty { _ = try CDPClient.shared.send("Input.insertText", ["text": .string(text)], session: sid) }
            if enter { try BrowserActions.pressKey(sid, "Enter") }

        case "key":
            let keys = try a.requiredString("keys").split(separator: " ").map(String.init)
            try BrowserActions.requireVisible(sid, tab)
            for k in keys { try BrowserActions.pressKey(sid, k); Poll.sleep(ms: 20) }

        case "scroll":
            let direction = try a.enumeration("direction", allowed: ["down", "up", "left", "right", "top", "bottom", "into_view"], default: "down")
            let ref = try a.string("ref")
            let selector = try a.string("selector")
            let amount = try a.int("amount", default: 0, range: 0...100_000)
            let js = BrowserExplore.scrollJS
                .replacingOccurrences(of: "__REF__", with: ref.map { JSONValue.string($0).compactString() } ?? "null")
                .replacingOccurrences(of: "__SEL__", with: selector.map { JSONValue.string($0).compactString() } ?? "null")
                .replacingOccurrences(of: "__DIR__", with: JSONValue.string(direction).compactString())
                .replacingOccurrences(of: "__AMOUNT__", with: String(amount))
                .replacingOccurrences(of: "__RESOLVE_REF_HELPER__", with: BrowserRefs.resolveHelperJS)
                .replacingOccurrences(of: "__FIND_SEL_HELPER__", with: BrowserRefs.findSelectorHelperJS)
            let r = try ctx.eval(js)
            guard r["found"]?.boolValue == true else {
                if let ref { throw BrowserRefs.refError(ref: ref, reason: r["reason"]?.stringValue) }
                throw ToolError(code: ErrorCode.elementNotFound, detail: "No element matches '\(selector ?? "")'")
            }

        case "hover":
            try BrowserActions.requireVisible(sid, tab)
            let (p, _) = try BrowserActions.point(ctx, a, scroll: true)
            try BrowserActions.mouse(sid, "mouseMoved", x: p.x, y: p.y)

        case "wait":
            if let ms = a.raw["ms"]?.intValue {
                Poll.sleep(ms: min(max(ms, 0), 5000))
                return
            }
            let selector = try a.string("selector")
            let text = try a.string("text")
            let urlPart = try a.string("url_contains")
            let expression = try a.string("expression")
            let gone = try a.bool("gone", default: false)
            let visible = try a.bool("visible", default: true)
            let timeout = try a.int("timeout_ms", default: 10_000, range: 100...120_000)
            let enc: (String?) -> String = { $0.map { JSONValue.string($0).compactString() } ?? "null" }
            let js = """
            (() => {
              const sel = \(enc(selector)), text = \(enc(text)), urlPart = \(enc(urlPart)), wantVisible = \(visible), gone = \(gone);
              const checks = [];
              let el = null;
              if (sel) {
                el = document.querySelector(sel);
                let ok = !!el;
                if (ok && wantVisible) { const r = el.getBoundingClientRect(); const cs = getComputedStyle(el);
                  ok = r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none'; }
                checks.push(gone ? !ok : ok);
              }
              if (text) { const scope = (sel && el) ? el : document.body; const has = !!scope && (scope.innerText || '').includes(text);
                checks.push(gone ? !has : has); }
              if (urlPart) checks.push(location.href.includes(urlPart));
              return { ok: checks.every(Boolean) };
            })()
            """
            let met = Poll.until(timeoutMs: timeout, intervalMs: 100) { () -> Bool? in
                guard let r = try? ctx.eval(js, timeout: 5), r["ok"]?.boolValue == true else { return nil }
                if let expression {
                    guard let v = try? ctx.eval("Boolean(\(expression))", timeout: 5), v.boolValue == true else { return nil }
                }
                return true
            } ?? false
            guard met else {
                throw ToolError(code: ErrorCode.waitTimeout, detail: "Wait condition not met within \(timeout)ms")
            }

        case "navigate":
            let url = try a.requiredString("url")
            let timeout = try a.int("timeout_ms", default: 20_000, range: 0...120_000)
            switch url.lowercased() {
            case "reload":
                _ = try CDPClient.shared.send("Page.reload", [:], session: sid)
            case "back", "forward":
                let h = try CDPClient.shared.send("Page.getNavigationHistory", [:], session: sid)
                let idx = h["currentIndex"]?.intValue ?? 0
                let entries = h["entries"]?.arrayValue ?? []
                let target = idx + (url.lowercased() == "back" ? -1 : 1)
                guard target >= 0, target < entries.count, let eid = entries[target]["id"]?.intValue else {
                    throw ToolError(code: ErrorCode.navigationFailed, detail: "No history entry to go \(url)")
                }
                _ = try CDPClient.shared.send("Page.navigateToHistoryEntry", ["entryId": .int(eid)], session: sid)
            default:
                let r = try CDPClient.shared.send("Page.navigate", ["url": .string(url)], session: sid)
                if let err = r["errorText"]?.stringValue, !err.isEmpty {
                    throw ToolError(code: ErrorCode.navigationFailed, detail: err)
                }
            }
            Poll.sleep(ms: 150)
            if timeout > 0 { _ = BrowserActions.waitForLoad(sid, timeoutMs: timeout) }

        default:
            throw ToolError.invalid("Unsupported action '\(step.action)'")
        }
    }
}
