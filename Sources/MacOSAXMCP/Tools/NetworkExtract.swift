import Foundation

// MARK: - Network Filtering & URL Compaction

enum NetworkFilter {
    static let defaultResourceTypes: Set<String> = ["xhr", "fetch", "document"]

    static func allowedTypes(resourceTypes: String?, includeStatic: Bool) -> Set<String>? {
        if let raw = resourceTypes, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
            if !parsed.isEmpty { return parsed }
        }
        return includeStatic ? nil : defaultResourceTypes
    }

    static func filter(entries: [CDPClient.NetworkEntry],
                       urlContains: String? = nil,
                       failedOnly: Bool = false,
                       resourceTypes: String? = nil,
                       includeStatic: Bool = false) -> [CDPClient.NetworkEntry] {
        let allowed = allowedTypes(resourceTypes: resourceTypes, includeStatic: includeStatic)
        let urlSub = urlContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let activeSub = (urlSub?.isEmpty == false) ? urlSub : nil

        return entries.filter { entry in
            if let allowed, !allowed.contains(entry.resourceType.lowercased()) {
                return false
            }
            if let activeSub, !entry.url.lowercased().contains(activeSub) {
                return false
            }
            if failedOnly, !(entry.failure != nil || (entry.status ?? 0) >= 400) {
                return false
            }
            return true
        }
    }

    /// Compacts long URLs (especially query-heavy API endpoints) for network listing views.
    static func compactURL(_ url: String, maxLength: Int = 220) -> String {
        guard url.count > maxLength else { return url }
        if let qIdx = url.firstIndex(of: "?") {
            let baseLen = url.distance(from: url.startIndex, to: qIdx)
            if baseLen < maxLength - 20 {
                return String(url.prefix(maxLength)) + "…"
            }
        }
        return String(url.prefix(maxLength)) + "…"
    }
}

// MARK: - Pure Swift JSON Path & Field Projection Extractor

enum JSONExtractor {
    /// Detects JS arrow/function transform expressions meant for sandboxed JS evaluation.
    static func isJSExpression(_ expr: String) -> Bool {
        let t = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains("=>") || t.hasPrefix("function ") || t.hasPrefix("function(")
    }

    static func extract(from body: String, expression: String) throws -> JSONValue {
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parse(body)
        } catch {
            throw ToolError.invalid("Response body is not valid JSON; cannot apply extract '\(expression)'")
        }
        return try extract(from: parsed, expression: expression)
    }

    private enum Token {
        case field(String)
        case index(Int)
        case slice(start: Int?, end: Int?)
        case wildcard
        case project([ProjectionField])
    }

    private struct ProjectionField {
        let alias: String
        let path: [String]
    }

    static func extract(from root: JSONValue, expression rawExpr: String) throws -> JSONValue {
        let trimmed = rawExpr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ToolError.invalid("'extract' expression cannot be empty") }

        // Shorthand comma-separated field list (e.g. "name,price,supplier")
        let expr: String
        if !trimmed.contains(".") && !trimmed.contains("[") && !trimmed.contains("{") && trimmed.contains(",") {
            expr = "{\(trimmed)}"
        } else {
            expr = trimmed
        }

        let tokens = try tokenize(expr)
        guard !tokens.isEmpty else { throw ToolError.invalid("Invalid extract expression '\(rawExpr)'") }

        var current = root
        for token in tokens {
            current = try apply(token, to: current)
        }
        return current
    }

    private static func tokenize(_ raw: String) throws -> [Token] {
        var s = raw
        if s.hasPrefix("$.") {
            s = String(s.dropFirst(2))
        } else if s == "$" {
            return []
        } else if s.hasPrefix("$[") || s.hasPrefix("${") {
            s = String(s.dropFirst(1))
        }

        var tokens: [Token] = []
        var i = s.startIndex

        while i < s.endIndex {
            let ch = s[i]
            if ch == "." {
                i = s.index(after: i)
                continue
            }
            if ch == "[" {
                guard let close = s[i...].firstIndex(of: "]") else {
                    throw ToolError.invalid("Unclosed '[' in extract expression '\(raw)'")
                }
                let inner = String(s[s.index(after: i)..<close]).trimmingCharacters(in: .whitespaces)
                if inner == "*" || inner.isEmpty {
                    tokens.append(.wildcard)
                } else if inner.contains(":") {
                    let parts = inner.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    let startStr = String(parts[0]).trimmingCharacters(in: .whitespaces)
                    let endStr = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    let startVal = startStr.isEmpty ? nil : Int(startStr)
                    let endVal = endStr.isEmpty ? nil : Int(endStr)
                    if (!startStr.isEmpty && startVal == nil) || (!endStr.isEmpty && endVal == nil) {
                        throw ToolError.invalid("Invalid slice '[\(inner)]' in extract expression")
                    }
                    tokens.append(.slice(start: startVal, end: endVal))
                } else if let idx = Int(inner) {
                    tokens.append(.index(idx))
                } else {
                    throw ToolError.invalid("Invalid array index '[\(inner)]' in extract expression")
                }
                i = s.index(after: close)
                continue
            }
            if ch == "{" {
                guard let close = s[i...].firstIndex(of: "}") else {
                    throw ToolError.invalid("Unclosed '{' in extract expression '\(raw)'")
                }
                let inner = String(s[s.index(after: i)..<close])
                let fields = try parseProjection(inner)
                tokens.append(.project(fields))
                i = s.index(after: close)
                continue
            }
            // Identifier segment up to next '.', '[', or '{'
            var j = i
            while j < s.endIndex && s[j] != "." && s[j] != "[" && s[j] != "{" {
                j = s.index(after: j)
            }
            let ident = String(s[i..<j]).trimmingCharacters(in: .whitespaces)
            if !ident.isEmpty {
                tokens.append(.field(ident))
            }
            i = j
        }
        return tokens
    }

    private static func parseProjection(_ inner: String) throws -> [ProjectionField] {
        let rawItems = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !rawItems.isEmpty else {
            throw ToolError.invalid("Empty field projection '{}' in extract expression")
        }
        var out: [ProjectionField] = []
        for item in rawItems {
            if let colon = item.firstIndex(of: ":") {
                let alias = String(item[..<colon]).trimmingCharacters(in: .whitespaces)
                let pathStr = String(item[item.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                let path = pathStr.split(separator: ".").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !alias.isEmpty, !path.isEmpty else {
                    throw ToolError.invalid("Invalid projection entry '\(item)'")
                }
                out.append(ProjectionField(alias: alias, path: path))
            } else {
                let path = item.split(separator: ".").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard let last = path.last else {
                    throw ToolError.invalid("Invalid projection entry '\(item)'")
                }
                out.append(ProjectionField(alias: last, path: path))
            }
        }
        return out
    }

    private static func apply(_ token: Token, to value: JSONValue) throws -> JSONValue {
        switch token {
        case .field(let name):
            switch value {
            case .object(let dict):
                guard let next = dict[name] else {
                    throw ToolError.invalid("Field '\(name)' not found in JSON object")
                }
                return next
            case .array(let arr):
                // Auto-map field lookup across array of objects
                return .array(arr.compactMap { el in
                    if case .object(let dict) = el { return dict[name] }
                    return nil
                })
            default:
                throw ToolError.invalid("Cannot read field '\(name)' on non-object JSON value")
            }

        case .index(let idx):
            guard case .array(let arr) = value else {
                throw ToolError.invalid("Cannot index [\(idx)] on non-array JSON value")
            }
            let resolved = idx < 0 ? arr.count + idx : idx
            guard resolved >= 0 && resolved < arr.count else {
                throw ToolError.invalid("Array index \(idx) out of bounds (count: \(arr.count))")
            }
            return arr[resolved]

        case .slice(let start, let end):
            guard case .array(let arr) = value else {
                throw ToolError.invalid("Cannot slice non-array JSON value")
            }
            let count = arr.count
            let rawStart = start ?? 0
            let rawEnd = end ?? count
            let s = max(0, min(count, rawStart < 0 ? count + rawStart : rawStart))
            let e = max(s, min(count, rawEnd < 0 ? count + rawEnd : rawEnd))
            return .array(Array(arr[s..<e]))

        case .wildcard:
            guard case .array = value else {
                throw ToolError.invalid("Cannot apply [*] on non-array JSON value")
            }
            return value

        case .project(let fields):
            switch value {
            case .object:
                return projectObject(value, fields: fields)
            case .array(let arr):
                return .array(arr.map { projectObject($0, fields: fields) })
            default:
                throw ToolError.invalid("Cannot project fields on non-object/non-array JSON value")
            }
        }
    }

    private static func projectObject(_ value: JSONValue, fields: [ProjectionField]) -> JSONValue {
        guard case .object = value else { return value }
        var out: [String: JSONValue] = [:]
        for f in fields {
            var cur: JSONValue? = value
            for seg in f.path {
                if case .object(let dict)? = cur {
                    cur = dict[seg]
                } else {
                    cur = nil
                    break
                }
            }
            if let v = cur {
                out[f.alias] = v
            }
        }
        return .object(out)
    }
}
