import AppKit
import Foundation

/// Live-browser tools over CDP: tabs, DOM, console, JS, dialog-free file upload.
enum BrowserTools {
    static let tabParam = Schema.string("Tab selector: tab_id from browser_list_tabs, 'active' (tab shown in Chrome's front window), "
        + "or a case-insensitive substring of the tab title or URL.")

    static var definitions: [ToolDefinition] { [listTabs, readPage, console, eval, upload] }

    // MARK: Tab resolution

    struct Tab {
        let id: String
        let title: String
        let url: String
    }

    static func pageTabs(includeInternal: Bool = false) throws -> [Tab] {
        let r = try CDPClient.shared.send("Target.getTargets")
        return (r["targetInfos"]?.arrayValue ?? []).compactMap { t in
            guard t["type"]?.stringValue == "page", let id = t["targetId"]?.stringValue else { return nil }
            let url = t["url"]?.stringValue ?? ""
            if !includeInternal && (url.hasPrefix("chrome://") || url.hasPrefix("devtools://") || url.hasPrefix("chrome-extension://")
                                    || url.hasPrefix("chrome-untrusted://")) { return nil }
            return Tab(id: id, title: t["title"]?.stringValue ?? "", url: url)
        }
    }

    /// Front Chrome window as seen by Accessibility: its title ("<tab> - Google Chrome - <profile>") and frame.
    static func frontWindow() -> (title: String, frame: CGRect?)? {
        guard AX.isTrusted(), let chrome = AppLocator.find("com.google.Chrome") else { return nil }
        let app = AX.application(pid: chrome.processIdentifier)
        guard let w = AX.element(app, "AXFocusedWindow") ?? AX.element(app, "AXMainWindow"),
              let title = AX.title(w), !title.isEmpty else { return nil }
        let tabTitle = title.range(of: " - Google Chrome", options: .backwards).map { String(title[..<$0.lowerBound]) } ?? title
        return (tabTitle, AX.frame(w))
    }

    /// The tab shown in Chrome's front window. Title match first; when several tabs share the title, the CDP
    /// window bounds are compared with the AX window frame.
    static func activeTab(in tabs: [Tab]) -> Tab? {
        guard let front = frontWindow() else { return nil }
        let byTitle = tabs.filter { $0.title == front.title }
        if byTitle.count <= 1 { return byTitle.first }
        guard let frame = front.frame else { return nil }
        let hits = byTitle.filter { t in
            guard let w = try? CDPClient.shared.send("Browser.getWindowForTarget", ["targetId": .string(t.id)], timeout: 5),
                  let b = w["bounds"], let l = b["left"]?.intValue, let tp = b["top"]?.intValue,
                  let wd = b["width"]?.intValue, let h = b["height"]?.intValue else { return false }
            return abs(Double(l) - frame.minX) <= 2 && abs(Double(tp) - frame.minY) <= 2
                && abs(Double(wd) - frame.width) <= 2 && abs(Double(h) - frame.height) <= 2
        }
        return hits.count == 1 ? hits[0] : nil
    }

    static func resolve(_ selector: String) throws -> Tab {
        let tabs = try pageTabs(includeInternal: true)
        if let exact = tabs.first(where: { $0.id == selector }) { return exact }
        if selector.lowercased() == "active" {
            guard let t = activeTab(in: tabs) else {
                throw ToolError(code: ErrorCode.tabNotFound,
                                detail: "Cannot determine the active tab (needs Accessibility trust, a focused Chrome window, and a unique match)")
            }
            return t
        }
        let q = selector.lowercased()
        let matches = tabs.filter { $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) }
        guard !matches.isEmpty else {
            throw ToolError(code: ErrorCode.tabNotFound, detail: "No tab matches '\(selector)'. Use browser_list_tabs.")
        }
        guard matches.count == 1 else {
            throw ToolError(code: ErrorCode.tabAmbiguous, detail: "'\(selector)' matches \(matches.count) tabs; pass a tab_id.",
                            extra: ["matches": .array(matches.prefix(20).map(tabJSON))])
        }
        return matches[0]
    }

    static func tabJSON(_ t: Tab) -> JSONValue {
        ["tab_id": .string(t.id), "title": .string(t.title), "url": .string(t.url)]
    }

    static func truncate(_ s: String, _ max: Int) -> (String, Bool) {
        s.count > max ? (String(s.prefix(max)), true) : (s, false)
    }

    // MARK: browser_list_tabs

    static func compactTabURL(_ raw: String, maxLen: Int = 100) -> String {
        guard !raw.isEmpty else { return raw }
        if raw.count <= maxLen { return raw }
        if var comps = URLComponents(string: raw), (comps.query != nil || comps.fragment != nil) {
            comps.query = nil
            comps.fragment = nil
            if let stripped = comps.string {
                let s = stripped + "?…"
                return s.count > maxLen ? String(s.prefix(maxLen - 1)) + "…" : s
            }
        }
        return String(raw.prefix(maxLen - 1)) + "…"
    }

    static let listTabs = ToolDefinition(
        name: "browser_list_tabs",
        description: "List tabs open in the user's running Chrome (all windows and profiles) via CDP. "
            + "Pass query or active_only=true to keep output minimal when many tabs are open. "
            + "compact=true (default) shortens long titles/URLs and omits window_id.",
        inputSchema: Schema.object([
            "include_internal": Schema.bool("Include chrome://, devtools:// and extension pages.", defaultValue: false),
            "query": Schema.string("Optional case-insensitive substring filter on tab title or URL."),
            "active_only": Schema.bool("Return only the active tab in Chrome's front window.", defaultValue: false),
            "compact": Schema.bool("Shorten long titles/URLs and omit window_id to save tokens.", defaultValue: true),
            "limit": Schema.int("Max tabs to return.", defaultValue: 50, min: 1, max: 500),
        ]),
        handler: { args in
            let includeInternal = try args.bool("include_internal", default: false)
            let query = try args.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let activeOnly = try args.bool("active_only", default: false)
            let compact = try args.bool("compact", default: true)
            let limit = try args.int("limit", default: 50, range: 1...500)
            var tabs = try pageTabs(includeInternal: includeInternal)
            let active = activeTab(in: tabs)?.id
            if activeOnly {
                tabs = tabs.filter { $0.id == active }
            } else if let query, !query.isEmpty {
                tabs = tabs.filter { $0.title.lowercased().contains(query) || $0.url.lowercased().contains(query) }
            }
            let totalMatching = tabs.count
            if tabs.count > limit {
                // Keep active tab first if present, then up to limit
                if let active, let idx = tabs.firstIndex(where: { $0.id == active }), idx >= limit {
                    var head = Array(tabs.prefix(limit - 1))
                    head.insert(tabs[idx], at: 0)
                    tabs = head
                } else {
                    tabs = Array(tabs.prefix(limit))
                }
            }
            var items: [JSONValue] = []
            for t in tabs {
                let title = compact && t.title.count > 80 ? String(t.title.prefix(79)) + "…" : t.title
                let url = compact ? compactTabURL(t.url, maxLen: 100) : t.url
                var o: [String: JSONValue] = ["tab_id": .string(t.id), "title": .string(title), "url": .string(url)]
                if !compact,
                   let w = try? CDPClient.shared.send("Browser.getWindowForTarget", ["targetId": .string(t.id)], timeout: 5),
                   let wid = w["windowId"]?.intValue {
                    o["window_id"] = .int(wid)
                }
                if t.id == active { o["is_active_in_front_window"] = true }
                items.append(.object(o))
            }
            var out: [String: JSONValue] = ["ok": true, "count": .int(items.count), "tabs": .array(items)]
            if totalMatching > items.count { out["total_matching"] = .int(totalMatching) }
            return .object(out)
        }
    )

    // MARK: browser_read_page

    static let readPage = ToolDefinition(
        name: "browser_read_page",
        description: "Read a tab's live DOM. Recommended: mode=snapshot returns a compact semantic outline with short element "
            + "refs ([e1], [e2]...) usable directly in browser_click/type/hover/scroll/drag/upload_file. "
            + "mode=elements: interactive elements with refs; mode=text: visible text; mode=html: serialized HTML; "
            + "mode=frames: list iframes (pass one as 'frame' to read inside it, cross-origin included).",
        inputSchema: Schema.object([
            "tab": tabParam,
            "mode": Schema.string("Output mode (snapshot recommended).", enumValues: ["snapshot", "text", "elements", "frames", "html"], defaultValue: "snapshot"),
            "selector": Schema.string("Optional CSS selector to scope snapshot/elements/text/html to one subtree."),
            "query": Schema.string("Optional case-insensitive substring filter on text/aria-label/placeholder/role for snapshot/elements."),
            "scope": Schema.string("Content scope when selector is omitted: auto (prefer <main>), main (skip header/nav/footer), or all.", enumValues: ["auto", "main", "all"], defaultValue: "auto"),
            "visible_only": Schema.bool("Exclude display:none, visibility:hidden and zero-size elements (snapshot/elements).", defaultValue: true),
            "viewport_only": Schema.bool("Only include elements intersecting the current viewport; set false for full page (snapshot/elements).", defaultValue: true),
            "include_urls": Schema.bool("Include href URLs in mode=snapshot (omitted by default to save tokens).", defaultValue: false),
            "include_selectors": Schema.bool("Include CSS selector strings in mode=elements (omitted by default; use ref instead).", defaultValue: false),
            "fold_lists": Schema.bool("For mode=snapshot: fold repeating card/list containers (>=3 similar items) into compact numbered rows with pagination.", defaultValue: true),
            "list_limit": Schema.int("Max rows shown per folded list (mode=snapshot).", defaultValue: 10, min: 1, max: 100),
            "list_offset": Schema.int("Pagination offset for folded lists (mode=snapshot).", defaultValue: 0, min: 0, max: 10000),
            "diff": Schema.bool("For mode=snapshot: return only incremental changes since the last snapshot of this tab/frame.", defaultValue: false),
            "max_chars": Schema.int("Truncate snapshot/text/html output.", defaultValue: 8000, min: 1000, max: 1_000_000),
            "max_elements": Schema.int("Max interactive elements for mode=snapshot/elements.", defaultValue: 80, min: 10, max: 2000),
            "frame": Frames.frameParam,
        ], required: ["tab"]),
        handler: { args in
            let tab = try resolve(try args.requiredString("tab"))
            let mode = try args.enumeration("mode", allowed: ["snapshot", "text", "elements", "frames", "html"], default: "snapshot")
            let selector = try args.string("selector")
            let query = try args.string("query")
            let scope = try args.enumeration("scope", allowed: ["auto", "main", "all"], default: "auto")
            let visibleOnly = try args.bool("visible_only", default: true)
            let viewportOnly = try args.bool("viewport_only", default: true)
            let includeURLs = try args.bool("include_urls", default: false)
            let includeSelectors = try args.bool("include_selectors", default: false)
            let foldLists = try args.bool("fold_lists", default: true)
            let listLimit = try args.int("list_limit", default: 10, range: 1...100)
            let listOffset = try args.int("list_offset", default: 0, range: 0...10000)
            let wantDiff = try args.bool("diff", default: false)
            let maxChars = try args.int("max_chars", default: 8000, range: 1000...1_000_000)
            let maxElements = try args.int("max_elements", default: 80, range: 10...2000)
            if mode == "frames" {
                let frames = try Frames.list(pageSession: try CDPClient.shared.session(for: tab.id))
                return ["ok": true, "tab_id": .string(tab.id), "mode": "frames", "count": .int(frames.count), "frames": Frames.json(frames)]
            }
            let ctx = try Frames.context(tab: tab, frame: try args.string("frame"))

            var out: [String: JSONValue] = ["ok": true, "tab_id": .string(tab.id), "mode": .string(mode)]
            if ctx.frameId != nil { out["frame"] = ctx.json }

            let opts = BrowserSnapshotOptions(
                scope: scope, selector: selector, query: query,
                visibleOnly: visibleOnly, viewportOnly: viewportOnly,
                includeURLs: includeURLs, includeSelectors: includeSelectors,
                foldLists: foldLists, listLimit: listLimit, listOffset: listOffset,
                maxChars: maxChars, maxElements: maxElements
            )

            switch mode {
            case "snapshot":
                let cap = try SnapshotDiff.captureSnapshot(tabId: tab.id, ctx: ctx, options: opts, diff: wantDiff)
                if !cap.title.isEmpty { out["title"] = .string(cap.title) }
                if !cap.url.isEmpty { out["url"] = .string(includeURLs ? cap.url : BrowserRefs.compactURL(cap.url)) }
                if cap.readyState != "complete" { out["ready_state"] = .string(cap.readyState) }
                if let d = cap.diff {
                    out["diff_kind"] = .string(d.kind.rawValue)
                    switch d.kind {
                    case .full:
                        out["snapshot"] = .string(d.text)
                    case .diff, .unchanged:
                        out["diff"] = .string(d.text)
                    }
                } else {
                    out["snapshot"] = .string(cap.formatted.text)
                }
                out["element_count"] = .int(cap.formatted.elementCount)
                if cap.formatted.truncated {
                    out["truncated"] = true
                    out["total_chars"] = .int(cap.formatted.totalChars)
                }
                if let scroll = cap.scroll, scroll != .null {
                    out["scroll"] = scroll
                }
            case "elements":
                let meta = try ctx.eval("({title: document.title, url: location.href, readyState: document.readyState})")
                let pageTitle = meta["title"]?.stringValue ?? ""
                let pageURL = meta["url"]?.stringValue ?? ""
                if !pageTitle.isEmpty { out["title"] = .string(pageTitle) }
                if !pageURL.isEmpty { out["url"] = .string(includeURLs ? pageURL : BrowserRefs.compactURL(pageURL)) }
                if let rs = meta["readyState"]?.stringValue, rs != "complete" { out["ready_state"] = .string(rs) }
                let raw = try ctx.eval(BrowserSnapshotJS.buildElementsJS(opts))
                if raw["root_missing"]?.boolValue == true {
                    throw ToolError(code: ErrorCode.elementNotFound, detail: "Selector matched nothing: \(selector ?? "(document)")")
                }
                let elems = raw["elements"] ?? .array([])
                out["elements"] = elems
                out["element_count"] = .int(elems.arrayValue?.count ?? 0)
            default:
                let meta = try ctx.eval("({title: document.title, url: location.href, readyState: document.readyState})")
                let pageTitle = meta["title"]?.stringValue ?? ""
                let pageURL = meta["url"]?.stringValue ?? ""
                if !pageTitle.isEmpty { out["title"] = .string(pageTitle) }
                if !pageURL.isEmpty { out["url"] = .string(includeURLs ? pageURL : BrowserRefs.compactURL(pageURL)) }
                if let rs = meta["readyState"]?.stringValue, rs != "complete" { out["ready_state"] = .string(rs) }
                let target = selector.map { "document.querySelector(\(JSONValue.string($0).compactString()))" } ?? (mode == "html" ? "document.documentElement" : "document.body")
                let prop = mode == "html" ? "outerHTML" : "innerText"
                let v = try ctx.eval("(() => { const el = \(target); return el ? el.\(prop) : null })()")
                guard let s = v.stringValue else {
                    throw ToolError(code: ErrorCode.elementNotFound, detail: "Selector matched nothing: \(selector ?? "(document)")")
                }
                let (t, cut) = truncate(s, maxChars)
                out["content"] = .string(t)
                out["total_chars"] = .int(s.count)
                out["truncated"] = .bool(cut)
            }
            return .object(out)
        }
    )

    // MARK: browser_console

    static let console = ToolDefinition(
        name: "browser_console",
        description: "Console messages, uncaught exceptions and browser log entries (network errors, violations) for a tab. "
            + "The first call attaches and replays what Chrome still buffers; later calls also include everything logged since. "
            + "Pass after_seq (the last seq you saw) to get only new entries.",
        inputSchema: Schema.object([
            "tab": tabParam,
            "after_seq": Schema.int("Only entries with seq greater than this.", defaultValue: 0, min: 0, max: Int(Int32.max)),
            "levels": Schema.string("Comma-separated level filter, e.g. 'error,warning'. Empty = all."),
            "max_entries": Schema.int("Return at most this many (newest).", defaultValue: 200, min: 1, max: 1000),
            "include_extensions": Schema.bool("Include messages emitted by browser-extension content scripts.", defaultValue: false),
        ], required: ["tab"]),
        handler: { args in
            let tab = try resolve(try args.requiredString("tab"))
            let after = try args.int("after_seq", default: 0, range: 0...Int(Int32.max))
            let maxEntries = try args.int("max_entries", default: 200, range: 1...1000)
            let levels = Set((try args.string("levels") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
            let includeExtensions = try args.bool("include_extensions", default: false)
            let sid = try CDPClient.shared.session(for: tab.id)
            var entries = CDPClient.shared.consoleEntries(session: sid, afterSeq: after)
            let extensionCount = entries.filter { $0.url?.hasPrefix("chrome-extension://") == true }.count
            if !includeExtensions { entries = entries.filter { $0.url?.hasPrefix("chrome-extension://") != true } }
            if !levels.isEmpty { entries = entries.filter { levels.contains($0.level.lowercased()) } }
            let total = entries.count
            if entries.count > maxEntries { entries = Array(entries.suffix(maxEntries)) }
            return [
                "ok": true, "tab": tabJSON(tab), "count": .int(entries.count), "total_matching": .int(total),
                "extension_entries_hidden": .int(includeExtensions ? 0 : extensionCount),
                "last_seq": .int(entries.last?.seq ?? after), "entries": .array(entries.map(\.json)),
            ]
        }
    )

    // MARK: browser_eval

    static let eval = ToolDefinition(
        name: "browser_eval",
        description: "Evaluate a JavaScript expression in a tab (page context, promises awaited) and return its JSON value.",
        inputSchema: Schema.object([
            "tab": tabParam,
            "expression": Schema.string("JavaScript expression, e.g. 'document.title' or '[...document.links].length'."),
            "timeout_ms": Schema.int("Evaluation timeout.", defaultValue: 15000, min: 100, max: 120000),
            "frame": Frames.frameParam,
        ], required: ["tab", "expression"]),
        handler: { args in
            let tab = try resolve(try args.requiredString("tab"))
            let expression = try args.requiredString("expression")
            let timeout = try args.int("timeout_ms", default: 15000, range: 100...120000)
            let ctx = try Frames.context(tab: tab, frame: try args.string("frame"))
            let value = try ctx.eval(expression, timeout: Double(timeout) / 1000)
            var out: [String: JSONValue] = ["ok": true, "tab_id": .string(tab.id), "value": value]
            if ctx.frameId != nil { out["frame"] = ctx.json }
            return .object(out)
        }
    )

    // MARK: browser_upload_file

    static let findInputJS = #"""
    (() => {
      const ref = __REF__, want = __SEL__;
      __RESOLVE_REF_HELPER__
      if (ref) {
        const res = resolveRef(ref);
        if (res.status !== 'ok') return null;
        return (res.el instanceof HTMLInputElement && res.el.type === 'file') ? res.el : null;
      }
      const hits = [];
      const walk = (root) => {
        for (const el of root.querySelectorAll(want || 'input[type=file]')) hits.push(el);
        for (const h of root.querySelectorAll('*')) if (h.shadowRoot) walk(h.shadowRoot);
      };
      walk(document);
      return hits.filter(e => e instanceof HTMLInputElement && e.type === 'file')[0] || null;
    })()
    """#

    static let checkRefInputJS = #"""
    (() => {
      const ref = __REF__;
      __RESOLVE_REF_HELPER__
      const res = resolveRef(ref);
      if (res.status !== 'ok') return { status: res.status };
      return { status: (res.el instanceof HTMLInputElement && res.el.type === 'file') ? 'ok' : 'not_file_input', tag: res.el.tagName.toLowerCase() };
    })()
    """#

    static let upload = ToolDefinition(
        name: "browser_upload_file",
        description: "Attach a local file to an <input type=file> in a tab WITHOUT opening the native file dialog "
            + "(DOM.setFileInputFiles). Works in the background and for multi-GB files; fires input/change events.",
        inputSchema: Schema.object([
            "tab": tabParam,
            "file_path": Schema.string("Absolute local path ('~' expanded)."),
            "ref": BrowserRefs.refParam,
            "selector": Schema.string("CSS selector of the file input (default: first input[type=file], shadow DOM included)."),
            "frame": Frames.frameParam,
            "confirm_user_tab": BrowserActions.confirmParam,
        ], required: ["tab", "file_path"]),
        handler: { args in
            let tab = try resolve(try args.requiredString("tab"))
            try BrowserActions.guardOwned(tab, args)
            let file = try FileValidation.validate(try args.requiredString("file_path"))
            let ref = try args.string("ref")
            let selector = try args.string("selector")
            let ctx = try Frames.context(tab: tab, frame: try args.string("frame"))
            let sid = ctx.session
            let js = findInputJS
                .replacingOccurrences(of: "__REF__", with: ref.map { JSONValue.string($0).compactString() } ?? "null")
                .replacingOccurrences(of: "__SEL__", with: selector.map { JSONValue.string($0).compactString() } ?? "null")
                .replacingOccurrences(of: "__RESOLVE_REF_HELPER__", with: BrowserRefs.resolveHelperJS)
            var evalParams: [String: JSONValue] = ["expression": .string(js), "returnByValue": false]
            if let cid = ctx.contextId { evalParams["contextId"] = .int(cid) }
            let r = try CDPClient.shared.send("Runtime.evaluate", .object(evalParams), session: sid)
            guard let objectID = r["result"]?["objectId"]?.stringValue else {
                if let ref {
                    let diagJS = checkRefInputJS
                        .replacingOccurrences(of: "__REF__", with: JSONValue.string(ref).compactString())
                        .replacingOccurrences(of: "__RESOLVE_REF_HELPER__", with: BrowserRefs.resolveHelperJS)
                    let diag = try? ctx.eval(diagJS)
                    let status = diag?["status"]?.stringValue
                    if status == "not_file_input" {
                        throw ToolError.invalid("Element ref '\(ref)' (<\(diag?["tag"]?.stringValue ?? "unknown")>) is not an <input type=file>")
                    }
                    throw BrowserRefs.refError(ref: ref, reason: status)
                }
                throw ToolError(code: ErrorCode.elementNotFound, detail: "No <input type=file> found\(selector.map { " for '\($0)'" } ?? "")")
            }
            _ = try CDPClient.shared.send("DOM.setFileInputFiles", ["files": [.string(file.path)], "objectId": .string(objectID)], session: sid)
            let check = try CDPClient.shared.send("Runtime.callFunctionOn", [
                "objectId": .string(objectID), "returnByValue": true,
                "functionDeclaration": "function() { return [...this.files].map(f => ({name: f.name, size: f.size, type: f.type})) }",
            ], session: sid)
            _ = try? CDPClient.shared.send("Runtime.releaseObject", ["objectId": .string(objectID)], session: sid)
            let files = check["result"]?["value"] ?? .array([])
            let ok = files.arrayValue?.first?["size"]?.intValue == file.sizeBytes
            guard ok else {
                throw ToolError(code: ErrorCode.actionFailed, detail: "Input did not report the file after setFileInputFiles",
                                extra: ["input_files": files])
            }
            var out: [String: JSONValue] = ["ok": true, "tab_id": .string(tab.id), "selected_path": .string(file.path),
                                            "file_size_bytes": .int(file.sizeBytes), "input_files": files]
            if ctx.frameId != nil { out["frame"] = ctx.json }
            return .object(out)
        }
    )
}
