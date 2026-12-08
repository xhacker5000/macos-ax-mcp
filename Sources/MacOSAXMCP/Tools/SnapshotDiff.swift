import Foundation

// MARK: - Snapshot Record & Diff Types

struct SnapshotRecord {
    let url: String
    let title: String
    let lines: [String]
    let timestamp: Date

    init(url: String, title: String, lines: [String], timestamp: Date = Date()) {
        self.url = url
        self.title = title
        self.lines = lines
        self.timestamp = timestamp
    }

    init(url: String, title: String, text: String, timestamp: Date = Date()) {
        let splitLines = text.isEmpty ? [] : text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        self.init(url: url, title: title, lines: splitLines, timestamp: timestamp)
    }
}

enum SnapshotDiffKind: String {
    case full
    case diff
    case unchanged
}

struct DiffResult {
    let kind: SnapshotDiffKind
    let text: String
    let addedCount: Int
    let removedCount: Int
    let changedCount: Int
}

// MARK: - Thread-Safe Per-(Tab, Frame) Snapshot Cache

final class SnapshotCache: @unchecked Sendable {
    static let shared = SnapshotCache()

    struct Key: Hashable {
        let tabId: String
        let frameKey: String
    }

    private let lock = NSLock()
    private var records: [Key: SnapshotRecord] = [:]

    func get(tabId: String, frameKey: String) -> SnapshotRecord? {
        lock.lock()
        defer { lock.unlock() }
        return records[Key(tabId: tabId, frameKey: frameKey)]
    }

    func set(_ record: SnapshotRecord, tabId: String, frameKey: String) {
        lock.lock()
        records[Key(tabId: tabId, frameKey: frameKey)] = record
        lock.unlock()
    }

    func clear(tabId: String) {
        lock.lock()
        records = records.filter { $0.key.tabId != tabId }
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        records.removeAll()
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }
}

// MARK: - Pure Swift Incremental Diff Engine

enum SnapshotDiff {
    /// Threshold above which a diff falls back to returning the full snapshot.
    static let fullFallbackThreshold: Double = 0.60
    /// Above this many removed lines, collapse them into a single summary count line.
    static let maxVerboseRemovedLines: Int = 8

    static func urlSubstantiallyChanged(_ oldURL: String, _ newURL: String) -> Bool {
        if oldURL == newURL { return false }
        guard !oldURL.isEmpty, !newURL.isEmpty else { return oldURL != newURL }
        guard let a = URLComponents(string: oldURL), let b = URLComponents(string: newURL) else {
            return oldURL != newURL
        }
        let normPath: (String) -> String = { p in
            p.count > 1 && p.hasSuffix("/") ? String(p.dropLast()) : p
        }
        return a.scheme?.lowercased() != b.scheme?.lowercased()
            || a.host?.lowercased() != b.host?.lowercased()
            || a.port != b.port
            || normPath(a.path) != normPath(b.path)
    }

    /// Extracts leading `[eN]` ref token if present on a snapshot line.
    static func extractRef(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[e"), let close = trimmed.firstIndex(of: "]") else { return nil }
        let ref = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        return ref.dropFirst().allSatisfy(\.isNumber) && ref.count >= 2 ? ref : nil
    }

    /// Normalizes ephemeral `[eN]` ref numbers to `[e]` so ref renumbering after an insertion
    /// does not falsely look like a full-page rewrite.
    static func stripRefs(_ line: String) -> String {
        guard line.contains("[e") else { return line }
        var out = ""
        out.reserveCapacity(line.count)
        var i = line.startIndex
        while i < line.endIndex {
            if line[i] == "[" {
                let next = line.index(after: i)
                if next < line.endIndex && line[next] == "e" {
                    var j = line.index(after: next)
                    let digitStart = j
                    while j < line.endIndex && line[j].isNumber {
                        j = line.index(after: j)
                    }
                    if j > digitStart && j < line.endIndex && line[j] == "]" {
                        out.append("[e]")
                        i = line.index(after: j)
                        continue
                    }
                }
            }
            out.append(line[i])
            i = line.index(after: i)
        }
        return out
    }

    static func computeDiff(previous: SnapshotRecord?, current: SnapshotRecord) -> DiffResult {
        let fullText = current.lines.joined(separator: "\n")
        guard let previous else {
            return DiffResult(kind: .full, text: fullText, addedCount: current.lines.count, removedCount: 0, changedCount: 0)
        }
        if urlSubstantiallyChanged(previous.url, current.url) {
            return DiffResult(kind: .full, text: fullText, addedCount: current.lines.count, removedCount: previous.lines.count, changedCount: 0)
        }
        let prevNorm = previous.lines.map(stripRefs)
        let currNorm = current.lines.map(stripRefs)
        if prevNorm == currNorm && previous.title == current.title {
            return DiffResult(kind: .unchanged, text: "(unchanged)", addedCount: 0, removedCount: 0, changedCount: 0)
        }

        let prev = previous.lines
        let curr = current.lines

        var changed: [(String, String)] = []
        var added: [String] = []
        var removed: [String] = []

        if prev.count * curr.count <= 250_000 {
            let ops = lcsDiff(prev, curr, prevNorm: prevNorm, currNorm: currNorm)
            var i = 0
            while i < ops.count {
                switch ops[i] {
                case .equal:
                    i += 1
                case .delete, .insert:
                    var delBlock: [String] = []
                    var insBlock: [String] = []
                    while i < ops.count {
                        if case .delete(let s) = ops[i] { delBlock.append(s); i += 1 }
                        else if case .insert(let s) = ops[i] { insBlock.append(s); i += 1 }
                        else { break }
                    }
                    pairBlock(deleted: delBlock, inserted: insBlock, changed: &changed, removed: &removed, added: &added)
                }
            }
        } else {
            // Linear fallback for very large snapshots
            let prevSet = Set(prevNorm)
            let currSet = Set(currNorm)
            let delBlock = zip(prev, prevNorm).compactMap { currSet.contains($0.1) ? nil : $0.0 }
            let insBlock = zip(curr, currNorm).compactMap { prevSet.contains($0.1) ? nil : $0.0 }
            pairBlock(deleted: delBlock, inserted: insBlock, changed: &changed, removed: &removed, added: &added)
        }

        let denom = max(prev.count, curr.count, 1)
        let changeUnits = changed.count + added.count + removed.count
        let ratio = Double(changeUnits) / Double(denom)
        if ratio > fullFallbackThreshold {
            return DiffResult(kind: .full, text: fullText, addedCount: added.count, removedCount: removed.count, changedCount: changed.count)
        }

        var outLines: [String] = []
        for (oldLine, newLine) in changed {
            outLines.append("~ \(oldLine) -> \(newLine)")
        }
        for line in added {
            outLines.append("+ \(line)")
        }
        if removed.count > maxVerboseRemovedLines {
            outLines.append("- (\(removed.count) lines removed)")
        } else {
            for line in removed {
                outLines.append("- \(line)")
            }
        }

        if outLines.isEmpty {
            return DiffResult(kind: .unchanged, text: "(unchanged)", addedCount: 0, removedCount: 0, changedCount: 0)
        }
        return DiffResult(
            kind: .diff,
            text: outLines.joined(separator: "\n"),
            addedCount: added.count,
            removedCount: removed.count,
            changedCount: changed.count
        )
    }

    private enum EditOp {
        case equal(String)
        case delete(String)
        case insert(String)
    }

    private static func lcsDiff(_ a: [String], _ b: [String], prevNorm: [String], currNorm: [String]) -> [EditOp] {
        let n = a.count
        let m = b.count
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if prevNorm[i] == currNorm[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }
        var ops: [EditOp] = []
        ops.reserveCapacity(n + m)
        var i = 0, j = 0
        while i < n && j < m {
            if prevNorm[i] == currNorm[j] {
                ops.append(.equal(b[j]))
                i += 1; j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                ops.append(.delete(a[i]))
                i += 1
            } else {
                ops.append(.insert(b[j]))
                j += 1
            }
        }
        while i < n { ops.append(.delete(a[i])); i += 1 }
        while j < m { ops.append(.insert(b[j])); j += 1 }
        return ops
    }

    private static func pairBlock(deleted: [String], inserted: [String],
                                  changed: inout [(String, String)],
                                  removed: inout [String],
                                  added: inout [String]) {
        if deleted.isEmpty { added.append(contentsOf: inserted); return }
        if inserted.isEmpty { removed.append(contentsOf: deleted); return }

        var insByRef: [String: Int] = [:]
        for (idx, line) in inserted.enumerated() {
            if let ref = extractRef(line), insByRef[ref] == nil {
                insByRef[ref] = idx
            }
        }

        var usedDel = Set<Int>()
        var usedIns = Set<Int>()

        // 1. Pair lines sharing the same leading [eN] ref
        for (dIdx, dLine) in deleted.enumerated() {
            if let ref = extractRef(dLine), let iIdx = insByRef[ref], !usedIns.contains(iIdx) {
                changed.append((dLine, inserted[iIdx]))
                usedDel.insert(dIdx)
                usedIns.insert(iIdx)
            }
        }

        let remDel = deleted.enumerated().filter { !usedDel.contains($0.offset) }.map(\.element)
        let remIns = inserted.enumerated().filter { !usedIns.contains($0.offset) }.map(\.element)

        // 2. Single-line in-place replacement (e.g., price or status text updated at same position)
        if remDel.count == 1 && remIns.count == 1 {
            changed.append((remDel[0], remIns[0]))
            return
        }

        removed.append(contentsOf: remDel)
        added.append(contentsOf: remIns)
    }

    // MARK: - Live Browser Settle & Capture Helpers

    static let settleJS = #"""
    new Promise((resolve) => {
      const quietMs = __QUIET__, maxMs = __MAX__;
      let done = false;
      let quietTimer = null;
      let obs = null;
      const finish = () => {
        if (done) return;
        done = true;
        if (quietTimer) clearTimeout(quietTimer);
        if (obs) { try { obs.disconnect(); } catch (_) {} }
        resolve(true);
      };
      const bump = () => {
        if (quietTimer) clearTimeout(quietTimer);
        quietTimer = setTimeout(finish, quietMs);
      };
      setTimeout(finish, maxMs);
      try {
        obs = new MutationObserver(bump);
        const target = document.documentElement || document.body;
        if (target) obs.observe(target, { childList: true, subtree: true, attributes: true, characterData: true });
      } catch (_) {}
      bump();
    })
    """#

    /// Waits briefly for DOM mutations to settle (default 120ms quiet window, 500ms cap).
    /// Safely handles mid-navigation context destruction by falling back to `waitForLoad`.
    static func waitSettle(_ ctx: FrameContext, quietMs: Int = 120, maxMs: Int = 500) {
        let js = settleJS
            .replacingOccurrences(of: "__QUIET__", with: String(quietMs))
            .replacingOccurrences(of: "__MAX__", with: String(maxMs))
        do {
            _ = try ctx.eval(js, timeout: Double(maxMs) / 1000.0 + 2.0)
        } catch {
            // Likely navigating or execution context destroyed; wait briefly for new document.
            _ = BrowserActions.waitForLoad(ctx.pageSession, timeoutMs: 2000)
        }
    }

    struct SnapshotCapture {
        let title: String
        let url: String
        let readyState: String
        let formatted: BrowserSnapshotFormatter.Result
        let diff: DiffResult?
        let scroll: JSONValue?
    }

    static func captureSnapshot(tabId: String, ctx: FrameContext, options: BrowserSnapshotOptions,
                                diff: Bool, cache: SnapshotCache = .shared) throws -> SnapshotCapture {
        let meta = try ctx.eval("({title: document.title, url: location.href, readyState: document.readyState})")
        let pageTitle = meta["title"]?.stringValue ?? ""
        let pageURL = meta["url"]?.stringValue ?? ""
        let readyState = meta["readyState"]?.stringValue ?? "complete"

        let raw = try ctx.eval(BrowserSnapshotJS.buildSnapshotJS(options))
        if raw["root_missing"]?.boolValue == true {
            throw ToolError(code: ErrorCode.elementNotFound, detail: "Selector matched nothing: \(options.selector ?? "(document)")")
        }
        let entries = (raw["entries"]?.arrayValue ?? []).compactMap(BrowserSnapshotEntry.fromJSON)
        let formatted = BrowserSnapshotFormatter.format(title: pageTitle, entries: entries, options: options)

        let frameKey = ctx.frameId ?? "main"
        let currentRecord = SnapshotRecord(url: pageURL, title: pageTitle, text: formatted.text)
        let previousRecord = cache.get(tabId: tabId, frameKey: frameKey)
        cache.set(currentRecord, tabId: tabId, frameKey: frameKey)

        let diffResult = diff ? computeDiff(previous: previousRecord, current: currentRecord) : nil
        return SnapshotCapture(
            title: pageTitle,
            url: pageURL,
            readyState: readyState,
            formatted: formatted,
            diff: diffResult,
            scroll: raw["scroll"]
        )
    }

    /// Runs a short DOM settle and attaches compact incremental diff (or full snapshot on navigation/large change)
    /// to an action tool's output dictionary. Never throws so a completed action is not masked.
    static func attachActionDiff(to out: inout [String: JSONValue], tabId: String, ctx: FrameContext,
                                 quietMs: Int = 120, maxMs: Int = 500, mode: String = "diff") {
        guard mode != "none" else { return }
        waitSettle(ctx, quietMs: quietMs, maxMs: maxMs)
        let opts = BrowserSnapshotOptions()
        let wantDiff = (mode == "diff")
        guard let cap = try? captureSnapshot(tabId: tabId, ctx: ctx, options: opts, diff: wantDiff) else { return }
        if let d = cap.diff {
            out["diff_kind"] = .string(d.kind.rawValue)
            switch d.kind {
            case .full:
                out["snapshot"] = .string(d.text)
            case .diff, .unchanged:
                out["diff"] = .string(d.text)
            }
        } else {
            out["diff_kind"] = "full"
            out["snapshot"] = .string(cap.formatted.text)
        }
    }
}
