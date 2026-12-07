import Foundation

// MARK: - Short Element Refs (window.__macosAxRefs)

enum BrowserRefs {
    static let refParam = Schema.string("Short element ref from browser_read_page (e.g. 'e1', 'e12'). Preferred over CSS selector.")

    /// JS snippet defining `resolveRef(ref)` against `window.__macosAxRefs` (supports WeakRef and plain Elements).
    static let resolveHelperJS = #"""
      const resolveRef = (ref) => {
        const m = window.__macosAxRefs;
        if (!m || typeof m.get !== 'function' || !m.has(ref)) return { status: 'missing', el: null };
        const entry = m.get(ref);
        const el = (typeof WeakRef === 'function' && entry instanceof WeakRef) ? entry.deref() : entry;
        if (!el || !el.isConnected) return { status: 'stale', el: null };
        return { status: 'ok', el };
      };
    """#

    /// JS snippet defining `findSelector(root, sel)` that also traverses open shadow DOMs.
    static let findSelectorHelperJS = #"""
      const findSelector = (root, sel) => {
        try {
          const hit = root.querySelector(sel);
          if (hit) return hit;
        } catch (_) { return null; }
        for (const h of root.querySelectorAll('*')) {
          if (h.shadowRoot) {
            const x = findSelector(h.shadowRoot, sel);
            if (x) return x;
          }
        }
        return null;
      };
    """#

    static func refError(ref: String, reason: String?) -> ToolError {
        if reason == "stale" {
            return ToolError(
                code: ErrorCode.elementStale,
                detail: "Element ref '\(ref)' is stale (detached from DOM). Run browser_read_page(mode='snapshot') to refresh refs."
            )
        }
        return ToolError(
            code: ErrorCode.elementNotFound,
            detail: "Unknown element ref '\(ref)'. Run browser_read_page(mode='snapshot') to refresh refs."
        )
    }

    /// Truncates very long URLs so action/read responses stay token-lean.
    static func compactURL(_ url: String, maxLength: Int = 120) -> String {
        guard url.count > maxLength else { return url }
        return String(url.prefix(maxLength)) + "…"
    }

    /// Slims down a `locateJS` result to only the fields useful to an agent.
    static func compactElement(_ loc: JSONValue, ref: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = [:]
        if let ref { o["ref"] = .string(ref) }
        if let tag = loc["tag"]?.stringValue, !tag.isEmpty { o["tag"] = .string(tag) }
        if let text = loc["text"]?.stringValue, !text.isEmpty { o["text"] = .string(text) }
        if loc["covered"]?.boolValue == true, let by = loc["covered_by"]?.stringValue {
            o["covered_by"] = .string(by)
        }
        return .object(o)
    }
}

// MARK: - Snapshot Options & Entries

struct BrowserSnapshotOptions {
    var scope: String = "auto"
    var selector: String? = nil
    var query: String? = nil
    var visibleOnly: Bool = true
    var viewportOnly: Bool = true
    var includeURLs: Bool = false
    var includeSelectors: Bool = false
    var foldLists: Bool = true
    var listLimit: Int = 10
    var listOffset: Int = 0
    var maxChars: Int = 8000
    var maxElements: Int = 80
}

struct BrowserSnapshotEntry {
    enum Kind: String {
        case heading
        case interactive
        case text
        case item
        case list
    }

    var kind: Kind
    var depth: Int = 0
    var level: Int? = nil
    var ref: String? = nil
    var role: String? = nil
    var tag: String? = nil
    var label: String? = nil
    var value: String? = nil
    var placeholder: String? = nil
    var href: String? = nil
    var flags: [String] = []
    var parts: [String] = []
    var children: [BrowserSnapshotEntry] = []
    var extraSearch: String? = nil
    var totalCount: Int? = nil
    var startOffset: Int? = nil

    static func fromJSON(_ v: JSONValue) -> BrowserSnapshotEntry? {
        guard let kindStr = v["kind"]?.stringValue, let kind = Kind(rawValue: kindStr) else { return nil }
        let depth = v["depth"]?.intValue ?? 0
        let level = v["level"]?.intValue
        let ref = v["ref"]?.stringValue
        let role = v["role"]?.stringValue
        let tag = v["tag"]?.stringValue
        let label = v["label"]?.stringValue
        let value = v["value"]?.stringValue
        let placeholder = v["placeholder"]?.stringValue
        let href = v["href"]?.stringValue
        let flags = (v["flags"]?.arrayValue ?? []).compactMap(\.stringValue)
        let parts = (v["parts"]?.arrayValue ?? []).compactMap(\.stringValue)
        let children = (v["children"]?.arrayValue ?? []).compactMap(BrowserSnapshotEntry.fromJSON)
        let extraSearch = v["search"]?.stringValue
        let totalCount = v["total"]?.intValue
        let startOffset = v["offset"]?.intValue
        return BrowserSnapshotEntry(
            kind: kind, depth: depth, level: level, ref: ref, role: role, tag: tag,
            label: label, value: value, placeholder: placeholder, href: href,
            flags: flags, parts: parts, children: children, extraSearch: extraSearch,
            totalCount: totalCount, startOffset: startOffset
        )
    }
}

// MARK: - Pure Swift Snapshot Formatter & Filter (Unit-Testable)

enum BrowserSnapshotFormatter {
    struct Result {
        let text: String
        let lineCount: Int
        let elementCount: Int
        let totalChars: Int
        let truncated: Bool
    }

    static func clean(_ s: String?, limit: Int = 120) -> String {
        guard let s else { return "" }
        let collapsed = s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    static func quoted(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\"", with: "'")
        return "\"\(escaped)\""
    }

    static func formatInteractive(_ e: BrowserSnapshotEntry, includeURLs: Bool) -> String {
        var tokens: [String] = []
        if let ref = e.ref, !ref.isEmpty { tokens.append("[\(ref)]") }
        let role = e.role ?? e.tag ?? "el"
        tokens.append(role)

        let label = clean(e.label, limit: 80)
        if !label.isEmpty { tokens.append(quoted(label)) }

        let val = clean(e.value, limit: 80)
        if !val.isEmpty && val != label {
            tokens.append("val=\(quoted(val))")
        }

        let ph = clean(e.placeholder, limit: 60)
        if !ph.isEmpty && ph != label && val.isEmpty {
            tokens.append("ph=\(quoted(ph))")
        }

        if includeURLs, let href = e.href, !href.isEmpty {
            tokens.append("href=\(quoted(BrowserRefs.compactURL(href, maxLength: 160)))")
        }

        for flag in e.flags where !flag.isEmpty {
            tokens.append(flag)
        }
        return tokens.joined(separator: " ")
    }

    static func matches(_ e: BrowserSnapshotEntry, queryLower: String, includeURLs: Bool) -> Bool {
        let fields: [String?] = [e.label, e.value, e.placeholder, e.role, e.tag, e.extraSearch, includeURLs ? e.href : nil]
        if fields.contains(where: { $0?.lowercased().contains(queryLower) == true }) { return true }
        if e.parts.contains(where: { $0.lowercased().contains(queryLower) }) { return true }
        if e.flags.contains(where: { $0.lowercased().contains(queryLower) }) { return true }
        if e.children.contains(where: { matches($0, queryLower: queryLower, includeURLs: includeURLs) }) { return true }
        return false
    }

    static func formatCompactListInteractive(_ e: BrowserSnapshotEntry, includeURLs: Bool) -> String {
        let role = e.role ?? e.tag ?? "el"
        let label = clean(e.label, limit: 40)
        if !includeURLs, (role == "btn" || role == "link"), !label.isEmpty,
           (e.value ?? "").isEmpty, e.flags.isEmpty, let ref = e.ref, !ref.isEmpty {
            return "[\(ref)] \(label)"
        }
        return formatInteractive(e, includeURLs: includeURLs)
    }

    private static func formatFoldedList(rows: [BrowserSnapshotEntry], totalOverride: Int?, preSlicedOffset: Int?,
                                         depth: Int, activeQuery: String?, options: BrowserSnapshotOptions,
                                         elementCount: inout Int, truncated: inout Bool) -> [String] {
        let filtered: [BrowserSnapshotEntry]
        if let q = activeQuery {
            filtered = rows.filter { matches($0, queryLower: q, includeURLs: options.includeURLs) }
        } else {
            filtered = rows
        }
        guard !filtered.isEmpty || (totalOverride ?? 0) > 0 else { return [] }

        let indent = String(repeating: "  ", count: min(max(depth, 0), 4))
        let limit = max(options.listLimit, 1)
        let offset: Int
        let total: Int
        let slice: [BrowserSnapshotEntry]

        if activeQuery == nil, let preOffset = preSlicedOffset {
            offset = preOffset
            total = max(totalOverride ?? filtered.count, preOffset + filtered.count)
            slice = Array(filtered.prefix(limit))
        } else {
            offset = max(options.listOffset, 0)
            total = filtered.count
            if offset >= total {
                slice = []
            } else {
                let end = min(offset + limit, total)
                slice = Array(filtered[offset..<end])
            }
        }

        guard total > 0 else { return [] }
        var out: [String] = []
        if slice.isEmpty {
            out.append("\(indent)[list: \(total) items, offset \(offset) past end]")
            return out
        }

        let startNum = offset + 1
        let endNum = offset + slice.count
        if endNum < total {
            out.append("\(indent)[list: \(total) items, showing \(startNum)..\(endNum) (use list_offset=\(endNum) for more)]")
        } else if offset > 0 {
            out.append("\(indent)[list: \(total) items, showing \(startNum)..\(endNum)]")
        } else {
            out.append("\(indent)[list: \(total) items]")
        }

        for (idx, row) in slice.enumerated() {
            var seenParts = Set<String>()
            var cleanParts: [String] = []
            for p in row.parts {
                let cp = clean(p, limit: 80)
                if !cp.isEmpty && seenParts.insert(cp).inserted {
                    cleanParts.append(cp)
                }
            }
            var childChunks: [String] = []
            for child in row.children {
                if elementCount >= options.maxElements {
                    truncated = true
                    break
                }
                childChunks.append(formatCompactListInteractive(child, includeURLs: options.includeURLs))
                elementCount += 1
            }
            let combined = cleanParts + childChunks
            guard !combined.isEmpty else { continue }
            out.append("\(indent)\(startNum + idx). \(combined.joined(separator: " | "))")
            if truncated { break }
        }
        return out
    }

    static func format(title: String?, entries: [BrowserSnapshotEntry], options: BrowserSnapshotOptions) -> Result {
        let queryLower = options.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeQuery = (queryLower?.isEmpty == false) ? queryLower : nil

        var lines: [String] = []
        var elementCount = 0
        var truncated = false
        var lastLine = ""

        let cleanTitle = clean(title, limit: 120)
        if !cleanTitle.isEmpty {
            let firstHeading = entries.first(where: { $0.kind == .heading }).map { clean($0.label, limit: 120) }
            if firstHeading != cleanTitle {
                let titleLine = "# \(cleanTitle)"
                lines.append(titleLine)
                lastLine = titleLine
            }
        }

        var idx = 0
        while idx < entries.count {
            let entry = entries[idx]

            // Handle explicit folded list containers
            if entry.kind == .list {
                idx += 1
                if options.foldLists {
                    let folded = formatFoldedList(
                        rows: entry.children,
                        totalOverride: entry.totalCount,
                        preSlicedOffset: entry.startOffset,
                        depth: entry.depth,
                        activeQuery: activeQuery,
                        options: options,
                        elementCount: &elementCount,
                        truncated: &truncated
                    )
                    for l in folded {
                        if l != lastLine { lines.append(l); lastLine = l }
                    }
                    if truncated { break }
                    continue
                } else {
                    // Unfolded: render children as regular items
                    for child in entry.children {
                        if let q = activeQuery, !matches(child, queryLower: q, includeURLs: options.includeURLs) { continue }
                        let indent = String(repeating: "  ", count: min(max(child.depth, 0), 4))
                        let cleanParts = child.parts.map { clean($0, limit: 100) }.filter { !$0.isEmpty }
                        var childChunks: [String] = []
                        for c in child.children {
                            if elementCount >= options.maxElements { truncated = true; break }
                            childChunks.append(formatInteractive(c, includeURLs: options.includeURLs))
                            elementCount += 1
                        }
                        let textPart = cleanParts.joined(separator: " | ")
                        let childPart = childChunks.joined(separator: " ")
                        let line = !textPart.isEmpty && !childPart.isEmpty ? "\(indent)- \(textPart) \(childPart)"
                            : (!textPart.isEmpty ? "\(indent)- \(textPart)" : (childPart.isEmpty ? "" : "\(indent)- \(childPart)"))
                        if !line.isEmpty && line != lastLine { lines.append(line); lastLine = line }
                        if truncated { break }
                    }
                    if truncated { break }
                    continue
                }
            }

            // Auto-fold runs of >= 3 consecutive `item` entries at the same depth when foldLists is enabled
            if options.foldLists && entry.kind == .item {
                var runEnd = idx + 1
                while runEnd < entries.count && entries[runEnd].kind == .item && entries[runEnd].depth == entry.depth {
                    runEnd += 1
                }
                if runEnd - idx >= 3 {
                    let run = Array(entries[idx..<runEnd])
                    idx = runEnd
                    let folded = formatFoldedList(
                        rows: run,
                        totalOverride: nil,
                        preSlicedOffset: nil,
                        depth: entry.depth,
                        activeQuery: activeQuery,
                        options: options,
                        elementCount: &elementCount,
                        truncated: &truncated
                    )
                    for l in folded {
                        if l != lastLine { lines.append(l); lastLine = l }
                    }
                    if truncated { break }
                    continue
                }
            }

            idx += 1
            if let q = activeQuery, !matches(entry, queryLower: q, includeURLs: options.includeURLs) {
                continue
            }

            let indent = String(repeating: "  ", count: min(max(entry.depth, 0), 4))
            var line = ""
            var addedElements = 0

            switch entry.kind {
            case .heading:
                let text = clean(entry.label, limit: 140)
                guard !text.isEmpty else { continue }
                let hashes = String(repeating: "#", count: min(max(entry.level ?? 2, 1), 6))
                line = "\(hashes) \(text)"

            case .interactive:
                if elementCount >= options.maxElements {
                    truncated = true
                    break
                }
                line = indent + formatInteractive(entry, includeURLs: options.includeURLs)
                addedElements = 1

            case .text:
                let text = clean(entry.label, limit: 200)
                guard !text.isEmpty else { continue }
                line = indent + text

            case .item:
                let cleanParts = entry.parts.map { clean($0, limit: 100) }.filter { !$0.isEmpty }
                var childChunks: [String] = []
                for child in entry.children {
                    if elementCount + addedElements >= options.maxElements {
                        truncated = true
                        break
                    }
                    childChunks.append(formatInteractive(child, includeURLs: options.includeURLs))
                    addedElements += 1
                }
                guard !cleanParts.isEmpty || !childChunks.isEmpty else { continue }
                let textPart = cleanParts.joined(separator: " | ")
                let childPart = childChunks.joined(separator: " ")
                if !textPart.isEmpty && !childPart.isEmpty {
                    line = "\(indent)- \(textPart) \(childPart)"
                } else if !textPart.isEmpty {
                    line = "\(indent)- \(textPart)"
                } else {
                    line = "\(indent)- \(childPart)"
                }

            case .list:
                break
            }

            if truncated && line.isEmpty { break }
            guard !line.isEmpty else { continue }
            if line == lastLine { continue } // deduplicate identical consecutive lines
            lines.append(line)
            lastLine = line
            elementCount += addedElements
            if truncated { break }
        }

        let joined = lines.joined(separator: "\n")
        let totalChars = joined.count
        if totalChars > options.maxChars {
            // Cut cleanly at a line boundary if possible, otherwise hard-truncate at maxChars.
            let prefix = String(joined.prefix(options.maxChars))
            let cut: String
            if let lastNL = prefix.lastIndex(of: "\n"), prefix.distance(from: prefix.startIndex, to: lastNL) > options.maxChars / 2 {
                cut = String(prefix[..<lastNL])
            } else {
                cut = prefix
            }
            let cutLines = cut.isEmpty ? 0 : cut.split(separator: "\n", omittingEmptySubsequences: false).count
            return Result(text: cut, lineCount: cutLines, elementCount: elementCount, totalChars: totalChars, truncated: true)
        }

        return Result(text: joined, lineCount: lines.count, elementCount: elementCount, totalChars: totalChars, truncated: truncated)
    }

    /// Pure-Swift filter/projection for `mode="elements"` payloads (used by tests and fallback filtering).
    static func filterElements(_ items: [JSONValue], query: String?, maxElements: Int, includeSelectors: Bool) -> [JSONValue] {
        let q = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeQ = (q?.isEmpty == false) ? q : nil

        var out: [JSONValue] = []
        out.reserveCapacity(min(items.count, maxElements))
        for item in items {
            if out.count >= maxElements { break }
            guard case .object(var obj) = item else { continue }
            if let activeQ {
                let haystack = ["text", "aria-label", "placeholder", "name", "role", "tag", "value", "type"]
                    .compactMap { obj[$0]?.stringValue }
                    .joined(separator: " ")
                    .lowercased()
                if !haystack.contains(activeQ) { continue }
            }
            if !includeSelectors {
                obj.removeValue(forKey: "selector")
            }
            out.append(.object(obj))
        }
        return out
    }
}

// MARK: - Browser-side JS Builders

enum BrowserSnapshotJS {
    private static func jsString(_ s: String?) -> String {
        s.map { JSONValue.string($0).compactString() } ?? "null"
    }

    /// Builds JS that walks the live DOM (including open shadow DOM), registers short refs in
    /// `window.__macosAxRefs`, and returns compact semantic entries for `BrowserSnapshotFormatter`.
    static func buildSnapshotJS(_ opts: BrowserSnapshotOptions) -> String {
        let hardElemCap = opts.query == nil ? max(opts.maxElements + 10, 120) : max(opts.maxElements * 5, 500)
        let hardEntryCap = opts.query == nil ? max(opts.maxElements * 4, 320) : 1500
        let hasQuery = (opts.query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        return #"""
        (() => {
          const SEL = __SEL__;
          const SCOPE = __SCOPE__;
          const VISIBLE_ONLY = __VISIBLE_ONLY__;
          const VIEWPORT_ONLY = __VIEWPORT_ONLY__;
          const INCLUDE_URLS = __INCLUDE_URLS__;
          const FOLD_LISTS = __FOLD_LISTS__;
          const LIST_LIMIT = __LIST_LIMIT__;
          const LIST_OFFSET = __LIST_OFFSET__;
          const HAS_QUERY = __HAS_QUERY__;
          const MAX_REFS = __MAX_REFS__;
          const MAX_ENTRIES = __MAX_ENTRIES__;

          __FIND_SEL_HELPER__

          const refs = new Map();
          window.__macosAxRefs = refs;
          let nextRef = 1;
          const regRef = (el) => {
            const id = 'e' + (nextRef++);
            refs.set(id, typeof WeakRef === 'function' ? new WeakRef(el) : el);
            return id;
          };

          const SKIP_TAGS = new Set(['SCRIPT','STYLE','NOSCRIPT','SVG','TEMPLATE','HEAD','META','LINK','IFRAME','CANVAS','OBJECT','EMBED']);
          const CHROME_TAGS = new Set(['HEADER','NAV','FOOTER','ASIDE']);
          const CHROME_ROLES = new Set(['banner','navigation','contentinfo','complementary']);
          const INTERACTIVE_ROLES = new Set(['button','link','tab','menuitem','checkbox','radio','switch','combobox','option','textbox','searchbox','spinbutton','slider']);
          const INTERACTIVE_SEL = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=switch],[role=combobox],[role=option],[contenteditable=""],[contenteditable=true],[onclick],[tabindex]:not([tabindex="-1"])';

          let root = null;
          let skipChrome = false;
          if (SEL) {
            root = findSelector(document, SEL);
            if (!root) return { root_missing: true };
          } else if (SCOPE === 'all') {
            root = document.body || document.documentElement;
          } else {
            const mainEl = document.querySelector('main, [role="main"]');
            if (SCOPE === 'main') {
              if (mainEl) {
                root = mainEl;
              } else {
                root = document.body || document.documentElement;
                skipChrome = true;
              }
            } else {
              // scope === 'auto': prefer <main>/[role=main] if it has meaningful content
              if (mainEl) {
                const txtLen = (mainEl.innerText || '').trim().length;
                const interCount = mainEl.querySelectorAll(INTERACTIVE_SEL).length;
                if (txtLen >= 80 || interCount >= 3) {
                  root = mainEl;
                } else {
                  root = document.body || document.documentElement;
                }
              } else {
                root = document.body || document.documentElement;
              }
            }
          }
          if (!root) return { root_missing: true };

          const vw = window.innerWidth || document.documentElement.clientWidth || 0;
          const vh = window.innerHeight || document.documentElement.clientHeight || 0;

          const isVisible = (el) => {
            const cs = getComputedStyle(el);
            if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') return false;
            const r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          };

          const isInViewport = (el) => {
            const r = el.getBoundingClientRect();
            return r.right > 0 && r.bottom > 0 && r.left < vw && r.top < vh;
          };

          const cleanText = (s, max = 140) => {
            if (!s) return '';
            const t = String(s).replace(/\s+/g, ' ').trim();
            return t.length > max ? t.slice(0, max) : t;
          };

          const isInteractive = (el) => {
            const tag = el.tagName;
            if (tag === 'BUTTON' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'SUMMARY') return true;
            if (tag === 'A' && el.hasAttribute('href')) return true;
            if (tag === 'INPUT' && (el.type || '').toLowerCase() !== 'hidden') return true;
            const role = (el.getAttribute('role') || '').toLowerCase();
            if (INTERACTIVE_ROLES.has(role)) return true;
            if (el.isContentEditable) return true;
            if (el.hasAttribute('onclick')) return true;
            const ti = el.getAttribute('tabindex');
            if (ti !== null && ti !== '' && Number(ti) >= 0) return true;
            return false;
          };

          const shortRole = (el) => {
            const tag = el.tagName.toLowerCase();
            const role = (el.getAttribute('role') || '').toLowerCase();
            if (tag === 'button' || role === 'button') return 'btn';
            if (tag === 'a' || role === 'link') return 'link';
            if (tag === 'select' || role === 'combobox') return 'select';
            if (tag === 'textarea') return 'textarea';
            if (tag === 'summary') return 'btn';
            if (role === 'tab') return 'tab';
            if (role === 'menuitem') return 'menu';
            if (role === 'checkbox' || role === 'switch') return 'chk';
            if (role === 'radio') return 'radio';
            if (role === 'option') return 'opt';
            if (tag === 'input') {
              const t = (el.type || 'text').toLowerCase();
              if (t === 'checkbox') return 'chk';
              if (t === 'radio') return 'radio';
              if (t === 'submit' || t === 'button' || t === 'reset') return 'btn';
              if (t === 'file') return 'file';
              return 'input';
            }
            if (el.isContentEditable) return 'edit';
            return role || tag;
          };

          const buildInteractive = (el, depth) => {
            if (nextRef > MAX_REFS) return null;
            const tag = el.tagName.toLowerCase();
            const role = shortRole(el);
            const aria = el.getAttribute('aria-label') || '';
            const ph = el.getAttribute('placeholder') || '';
            const nameAttr = el.getAttribute('name') || '';
            const titleAttr = el.getAttribute('title') || '';
            let text = '';
            if (tag === 'input' && (el.type === 'submit' || el.type === 'button' || el.type === 'reset')) {
              text = el.value || '';
            } else if (tag === 'input' || tag === 'textarea' || tag === 'select') {
              if (el.labels && el.labels.length > 0) text = el.labels[0].innerText || '';
            } else {
              text = el.innerText || el.textContent || '';
            }
            const label = cleanText(text || aria || ph || titleAttr || nameAttr, 80);

            let val = '';
            if (tag === 'select') {
              const opt = el.selectedOptions && el.selectedOptions[0];
              val = cleanText(opt ? (opt.text || opt.value) : el.value, 80);
            } else if ((tag === 'input' || tag === 'textarea') && el.type !== 'password' && el.type !== 'checkbox' && el.type !== 'radio' && el.type !== 'submit' && el.type !== 'button' && el.type !== 'file') {
              val = cleanText(el.value, 80);
            } else if (tag === 'input' && el.type === 'file' && el.files && el.files.length > 0) {
              val = [...el.files].map(f => f.name).join(', ').slice(0, 80);
            }

            const flags = [];
            if (el.disabled || el.getAttribute('aria-disabled') === 'true') flags.push('disabled');
            if (el.checked || el.getAttribute('aria-checked') === 'true') flags.push('checked');
            if (el.getAttribute('aria-selected') === 'true') flags.push('selected');
            if (el.getAttribute('aria-expanded') === 'true') flags.push('expanded');
            if (el.required || el.getAttribute('aria-required') === 'true') flags.push('required');

            const o = { kind: 'interactive', depth, ref: regRef(el), role, tag };
            if (label) o.label = label;
            if (val) o.value = val;
            if (ph) o.placeholder = cleanText(ph, 60);
            if (INCLUDE_URLS && tag === 'a') {
              const href = el.getAttribute('href');
              if (href && !href.startsWith('javascript:')) o.href = href.slice(0, 200);
            }
            if (flags.length) o.flags = flags;
            const searchBits = [aria, nameAttr, titleAttr, el.getAttribute('role') || ''].filter(Boolean).join(' ');
            if (searchBits) o.search = searchBits.slice(0, 120);
            return o;
          };

          const entries = [];
          const visited = new Set();

          const tryCompactItem = (el, depth) => {
            const interEls = [...el.querySelectorAll(INTERACTIVE_SEL)].filter(c => {
              if (VISIBLE_ONLY && !isVisible(c)) return false;
              if (VIEWPORT_ONLY && !isInViewport(c)) return false;
              return true;
            });
            // Only collapse simple items/rows; large nested sections should be walked normally.
            if (interEls.length > 5) return false;
            if (el.querySelector('h1,h2,h3,h4,table,form')) return false;

            const interSet = new Set(interEls);
            const parts = [];
            const tw = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
            let n;
            while ((n = tw.nextNode())) {
              const p = n.parentElement;
              if (!p || SKIP_TAGS.has(p.tagName)) continue;
              let insideInter = false;
              for (let cur = p; cur && cur !== el; cur = cur.parentElement) {
                if (interSet.has(cur)) { insideInter = true; break; }
              }
              if (insideInter) continue;
              if (VISIBLE_ONLY && !isVisible(p)) continue;
              const t = cleanText(n.nodeValue, 100);
              if (t && parts[parts.length - 1] !== t) parts.push(t);
              if (parts.length > 8) return false;
            }

            const children = [];
            for (const c of interEls) {
              if (visited.has(c)) continue;
              const built = buildInteractive(c, depth);
              if (built) {
                visited.add(c);
                children.push(built);
              }
            }
            if (!parts.length && !children.length) return true;
            entries.push({ kind: 'item', depth, parts, children });
            return true;
          };

          const extractCardItem = (el, depth) => {
            const interEls = [...el.querySelectorAll(INTERACTIVE_SEL)].filter(c => !VISIBLE_ONLY || isVisible(c)).slice(0, 4);
            const interSet = new Set(interEls);
            const parts = [];
            const seenText = new Set();
            const tw = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
            let n;
            while ((n = tw.nextNode())) {
              const p = n.parentElement;
              if (!p || SKIP_TAGS.has(p.tagName)) continue;
              let insideInter = false;
              for (let cur = p; cur && cur !== el; cur = cur.parentElement) {
                if (interSet.has(cur)) { insideInter = true; break; }
              }
              if (insideInter) continue;
              if (VISIBLE_ONLY && !isVisible(p)) continue;
              const t = cleanText(n.nodeValue, 80);
              if (t && !seenText.has(t)) {
                seenText.add(t);
                parts.push(t);
              }
              if (parts.length >= 10) break;
            }
            const children = [];
            for (const c of interEls) {
              if (visited.has(c)) continue;
              const built = buildInteractive(c, depth);
              if (built) {
                visited.add(c);
                children.push(built);
              }
            }
            return { kind: 'item', depth, parts, children };
          };

          const STATE_CLS = new Set(['active','selected','checked','disabled','hover','focus','first','last','odd','even','current','open','closed','show','hide']);
          const itemSig = (el) => {
            const tag = el.tagName;
            const role = el.getAttribute('role') || '';
            let cls = '';
            if (el.className && typeof el.className === 'string') {
              cls = el.className.trim().split(/\s+/).filter(c => c && !STATE_CLS.has(c.toLowerCase()) && !/^\d+$/.test(c)).slice(0, 2).join('.');
            }
            return tag + '|' + cls + '|' + role;
          };

          const tryFoldList = (container, depth) => {
            if (!FOLD_LISTS) return false;
            const kids = [...container.children].filter(c => {
              if (SKIP_TAGS.has(c.tagName)) return false;
              if (c.tagName === 'BR' || c.tagName === 'HR' || c.tagName === 'OPTION') return false;
              return !VISIBLE_ONLY || isVisible(c);
            });
            if (kids.length < 3) return false;
            if (VIEWPORT_ONLY && LIST_OFFSET === 0 && !isInViewport(container)) return false;

            const groups = new Map();
            for (const k of kids) {
              const s = itemSig(k);
              if (!groups.has(s)) groups.set(s, []);
              groups.get(s).push(k);
            }
            let best = null;
            for (const g of groups.values()) {
              if (!best || g.length > best.length) best = g;
            }
            if (!best || best.length < 3) return false;
            if (best.length / kids.length < 0.6) return false;

            // Avoid folding plain nav bars or tiny single-link lists without card structure unless >= 4 items
            const sample = best.slice(0, 3);
            const hasRichContent = sample.some(c => (c.innerText || '').trim().length >= 12 || c.querySelectorAll(INTERACTIVE_SEL).length >= 1);
            if (!hasRichContent) return false;
            // Avoid folding huge layout wrappers (e.g. entire page sections with forms/tables inside each)
            if (sample.some(c => c.querySelector('table,form'))) return false;

            const total = best.length;
            const offset = HAS_QUERY ? 0 : LIST_OFFSET;
            const slice = HAS_QUERY ? best.slice(0, 100) : best.slice(LIST_OFFSET, LIST_OFFSET + LIST_LIMIT);
            const rows = [];
            for (const card of slice) {
              if (nextRef > MAX_REFS) break;
              const item = extractCardItem(card, depth);
              if (item.parts.length || item.children.length) rows.push(item);
            }
            for (const card of best) visited.add(card);
            entries.push({ kind: 'list', depth, total, offset, children: rows });
            return true;
          };

          const walk = (node, depth) => {
            if (entries.length >= MAX_ENTRIES || nextRef > MAX_REFS) return;
            if (!node) return;
            if (node.nodeType === 3) {
              const t = cleanText(node.nodeValue, 200);
              if (t) {
                const p = node.parentElement;
                if (!p || ((!VISIBLE_ONLY || isVisible(p)) && (!VIEWPORT_ONLY || isInViewport(p)))) {
                  entries.push({ kind: 'text', depth, label: t });
                }
              }
              return;
            }
            if (node.nodeType !== 1 && node.nodeType !== 11) return;

            if (node.nodeType === 1) {
              const tag = node.tagName;
              if (SKIP_TAGS.has(tag)) return;
              if (visited.has(node)) return;
              const role = (node.getAttribute('role') || '').toLowerCase();
              if (skipChrome && (CHROME_TAGS.has(tag) || CHROME_ROLES.has(role))) return;

              const cs = getComputedStyle(node);
              if (VISIBLE_ONLY && (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse')) return;

              // Headings
              const hMatch = /^H([1-6])$/.exec(tag);
              if (hMatch || role === 'heading') {
                if ((!VISIBLE_ONLY || isVisible(node)) && (!VIEWPORT_ONLY || isInViewport(node))) {
                  const t = cleanText(node.innerText || node.textContent, 140);
                  if (t) entries.push({ kind: 'heading', depth, level: hMatch ? Number(hMatch[1]) : Number(node.getAttribute('aria-level') || 2), label: t });
                }
                return;
              }

              // Interactive elements
              if (isInteractive(node)) {
                if ((!VISIBLE_ONLY || isVisible(node)) && (!VIEWPORT_ONLY || isInViewport(node))) {
                  const built = buildInteractive(node, depth);
                  if (built) {
                    visited.add(node);
                    entries.push(built);
                  }
                }
                return;
              }

              // Compact list items / table rows
              if (tag === 'LI' || tag === 'TR' || role === 'listitem' || role === 'row') {
                if ((!VISIBLE_ONLY || isVisible(node)) && (!VIEWPORT_ONLY || isInViewport(node))) {
                  if (tryCompactItem(node, depth)) return;
                }
              }

              // Detect repeating card/list containers (>= 3 homogeneous direct children)
              if (tryFoldList(node, depth)) return;
            }

            const nextDepth = (node.nodeType === 1 && (node.tagName === 'SECTION' || node.tagName === 'ARTICLE' || node.tagName === 'UL' || node.tagName === 'OL' || node.tagName === 'TABLE' || node.tagName === 'FORM'))
              ? Math.min(depth + 1, 4) : depth;

            if (node.shadowRoot) {
              for (const child of node.shadowRoot.childNodes) walk(child, nextDepth);
            }
            for (const child of node.childNodes) {
              walk(child, nextDepth);
              if (entries.length >= MAX_ENTRIES || nextRef > MAX_REFS) return;
            }
          };

          walk(root, 0);
          return {
            root_missing: false,
            entries,
            ref_count: nextRef - 1,
            viewport: { width: vw, height: vh },
            scroll: { top: Math.round(window.scrollY || 0), height: Math.round((document.scrollingElement || document.documentElement).scrollHeight || 0) }
          };
        })()
        """#
            .replacingOccurrences(of: "__SEL__", with: jsString(opts.selector))
            .replacingOccurrences(of: "__SCOPE__", with: jsString(opts.scope))
            .replacingOccurrences(of: "__VISIBLE_ONLY__", with: opts.visibleOnly ? "true" : "false")
            .replacingOccurrences(of: "__VIEWPORT_ONLY__", with: opts.viewportOnly ? "true" : "false")
            .replacingOccurrences(of: "__INCLUDE_URLS__", with: opts.includeURLs ? "true" : "false")
            .replacingOccurrences(of: "__FOLD_LISTS__", with: opts.foldLists ? "true" : "false")
            .replacingOccurrences(of: "__LIST_LIMIT__", with: String(max(opts.listLimit, 1)))
            .replacingOccurrences(of: "__LIST_OFFSET__", with: String(max(opts.listOffset, 0)))
            .replacingOccurrences(of: "__HAS_QUERY__", with: hasQuery ? "true" : "false")
            .replacingOccurrences(of: "__MAX_REFS__", with: String(hardElemCap))
            .replacingOccurrences(of: "__MAX_ENTRIES__", with: String(hardEntryCap))
            .replacingOccurrences(of: "__FIND_SEL_HELPER__", with: BrowserRefs.findSelectorHelperJS)
    }

    /// Builds JS for `mode="elements"` supporting `selector`, `scope`, `visible_only`, `viewport_only`,
    /// `query`, short `ref` registration, and optional CSS `selector` emission (`include_selectors`).
    static func buildElementsJS(_ opts: BrowserSnapshotOptions) -> String {
        return #"""
        (() => {
          const MAX = __MAX__;
          const SEL = __SEL__;
          const SCOPE = __SCOPE__;
          const VISIBLE_ONLY = __VISIBLE_ONLY__;
          const VIEWPORT_ONLY = __VIEWPORT_ONLY__;
          const QUERY = __QUERY__;
          const INCLUDE_SELECTORS = __INCLUDE_SELECTORS__;

          __FIND_SEL_HELPER__

          const refs = new Map();
          window.__macosAxRefs = refs;
          let nextRef = 1;
          const regRef = (el) => {
            const id = 'e' + (nextRef++);
            refs.set(id, typeof WeakRef === 'function' ? new WeakRef(el) : el);
            return id;
          };

          const selOf = (el) => {
            if (el.id && document.querySelectorAll('#' + CSS.escape(el.id)).length === 1) return '#' + CSS.escape(el.id);
            const parts = [];
            for (let e = el; e && e.nodeType === 1 && parts.length < 5; e = e.parentElement) {
              let p = e.tagName.toLowerCase();
              if (e.id && document.querySelectorAll('#' + CSS.escape(e.id)).length === 1) { parts.unshift('#' + CSS.escape(e.id)); break; }
              const sib = e.parentElement ? [...e.parentElement.children].filter(c => c.tagName === e.tagName) : [];
              if (sib.length > 1) p += ':nth-of-type(' + (sib.indexOf(e) + 1) + ')';
              parts.unshift(p);
            }
            return parts.join(' > ');
          };

          let startRoot = null;
          if (SEL) {
            startRoot = findSelector(document, SEL);
            if (!startRoot) return { root_missing: true };
          } else if (SCOPE === 'main' || SCOPE === 'auto') {
            const mainEl = document.querySelector('main, [role="main"]');
            startRoot = mainEl || document;
          } else {
            startRoot = document;
          }

          const qLower = QUERY ? QUERY.trim().toLowerCase() : '';
          const Q = 'a[href],button,input,select,textarea,label,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=switch],[role=combobox],[contenteditable=""],[contenteditable=true],[onclick],[tabindex]:not([tabindex="-1"])';
          const out = [];

          const visitEl = (el) => {
            if (out.length >= MAX) return;
            const r = el.getBoundingClientRect();
            const cs = getComputedStyle(el);
            const visible = r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none';
            const inViewport = r.right > 0 && r.bottom > 0 && r.left < innerWidth && r.top < innerHeight;
            if (VISIBLE_ONLY && !visible) return;
            if (VIEWPORT_ONLY && !inViewport) return;

            const text = (el.innerText || el.textContent || '').trim().replace(/\s+/g, ' ');
            const tag = el.tagName.toLowerCase();

            if (qLower) {
              const hay = [
                text, tag,
                el.getAttribute('aria-label') || '',
                el.getAttribute('placeholder') || '',
                el.getAttribute('name') || '',
                el.getAttribute('role') || '',
                el.getAttribute('type') || '',
                ('value' in el && el.type !== 'password' && el.value) ? String(el.value) : ''
              ].join(' ').toLowerCase();
              if (!hay.includes(qLower)) return;
            }

            const o = { ref: regRef(el), tag };
            if (INCLUDE_SELECTORS) o.selector = selOf(el);
            if (!VISIBLE_ONLY) o.visible = visible && inViewport;
            if (visible && !inViewport) o.offscreen = true;
            if (text) o.text = text.slice(0, 80);
            for (const a of ['type', 'name', 'placeholder', 'aria-label', 'accept', 'for', 'role']) {
              const v = el.getAttribute(a); if (v) o[a] = v.slice(0, 120);
            }
            if ('value' in el && el.type !== 'password' && el.value) o.value = String(el.value).slice(0, 120);
            if (el.type === 'file') o.files = [...el.files].map(f => ({ name: f.name, size: f.size, type: f.type }));
            if (el.disabled) o.disabled = true;
            out.push(o);
          };

          const walk = (root) => {
            if (root.nodeType === 1 && root.matches && root.matches(Q)) visitEl(root);
            for (const el of root.querySelectorAll(Q)) {
              if (out.length >= MAX) return;
              visitEl(el);
            }
            for (const host of root.querySelectorAll('*')) {
              if (host.shadowRoot && out.length < MAX) walk(host.shadowRoot);
            }
          };

          walk(startRoot);
          return { root_missing: false, elements: out };
        })()
        """#
            .replacingOccurrences(of: "__MAX__", with: String(opts.maxElements))
            .replacingOccurrences(of: "__SEL__", with: jsString(opts.selector))
            .replacingOccurrences(of: "__SCOPE__", with: jsString(opts.scope))
            .replacingOccurrences(of: "__VISIBLE_ONLY__", with: opts.visibleOnly ? "true" : "false")
            .replacingOccurrences(of: "__VIEWPORT_ONLY__", with: opts.viewportOnly ? "true" : "false")
            .replacingOccurrences(of: "__QUERY__", with: jsString(opts.query))
            .replacingOccurrences(of: "__INCLUDE_SELECTORS__", with: opts.includeSelectors ? "true" : "false")
            .replacingOccurrences(of: "__FIND_SEL_HELPER__", with: BrowserRefs.findSelectorHelperJS)
    }
}
