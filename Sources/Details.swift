import Cocoa

/// Resolves Codex model slugs to human-friendly display names and default context windows
/// using `~/.codex/models_cache.json` when available, with a clean formatter fallback.
final class ModelCatalog {
    static let shared = ModelCatalog()

    private struct Entry {
        let displayName: String
        let contextWindow: Int?
    }

    private let cacheURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/models_cache.json")
    private var lastCheck = 0.0
    private var lastMTime: Date?
    private var entries: [String: Entry] = [:]

    private init() { reloadIfNeeded(force: true) }

    func reloadIfNeeded(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastCheck >= 10 else { return }
        lastCheck = now
        let mtime = (try? FileManager.default.attributesOfItem(atPath: cacheURL.path))?[.modificationDate] as? Date
        guard force || mtime != lastMTime else { return }
        lastMTime = mtime
        guard let data = try? Data(contentsOf: cacheURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["models"] as? [[String: Any]] else { return }
        var map: [String: Entry] = [:]
        for item in list {
            guard let slug = item["slug"] as? String, !slug.isEmpty else { continue }
            let name = (item["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.formatSlug(slug)
            let ctx = (item["context_window"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            map[slug] = Entry(displayName: name, contextWindow: ctx)
        }
        entries = map
    }

    func displayName(for slug: String) -> String {
        guard !slug.isEmpty else { return "" }
        reloadIfNeeded()
        return entries[slug]?.displayName ?? Self.formatSlug(slug)
    }

    func contextWindow(for slug: String) -> Int? {
        guard !slug.isEmpty else { return nil }
        reloadIfNeeded()
        return entries[slug]?.contextWindow
    }

    static func formatSlug(_ slug: String) -> String {
        if slug.hasPrefix("o") && slug.dropFirst().prefix(1).allSatisfy(\.isNumber) {
            return slug
        }
        return slug.split(separator: "-").map { part in
            let s = String(part)
            let lower = s.lowercased()
            if lower == "gpt" { return "GPT" }
            if lower == "codex" { return "Codex" }
            if lower == "mini" || lower == "nano" || lower == "max" || lower == "spark" {
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            if s.first?.isNumber == true { return s }
            return s.prefix(1).uppercased() + s.dropFirst()
        }.joined(separator: "-")
    }
}

struct RateWindow: Equatable {
    var label: String
    var usedPercent: Double
    var resetsAt: Double
    var customValue: String? = nil
    var hideReset: Bool = false

    static func label(forMinutes m: Int?) -> String {
        guard let m, m > 0 else { return "USAGE" }
        if m == 300 { return "5 HOURS" }
        if m == 10080 { return "WEEK" }
        if m == 43200 { return "MONTH" }
        if m < 60 { return "\(m)M" }
        if m < 1440 { return "\(m / 60) HOURS" }
        return "\(m / 1440)D"
    }
}

/// Plan usage and context window for one Codex session, extracted from its rollout JSONL.
struct Limits: Equatable {
    static let freshFor: Double = 5 * 60

    var contextLimit: Int?
    var primary: RateWindow?
    var secondary: RateWindow?

    func active(lastReply: Date?, now: Date = Date()) -> Limits {
        var out = Limits(contextLimit: contextLimit)
        guard let lastReply, now.timeIntervalSince(lastReply) <= Self.freshFor else { return out }
        let epoch = now.timeIntervalSince1970
        if let p = primary, p.resetsAt > epoch { out.primary = p }
        if let s = secondary, s.resetsAt > epoch { out.secondary = s }
        return out
    }
}

/// What we know about one Codex session, read incrementally from its rollout (.jsonl).
struct SessionDetails: Equatable {
    var sessionId = ""
    var model = ""
    var effort = ""
    var contextTokens = 0
    var lastReply: Date?
    var project = ""
    var branch = ""
    var cwd = ""
    var originator = ""
    var source = ""
    var isSubagent = false
    var limits = Limits()

    // Live turn/activity tracking derived directly from the rollout stream.
    var liveState = ""          // "idle" | "working" | "waiting" | "done"
    var liveSince: Double = 0
    var liveWorkStart: Double = 0
    var liveUpdated: Double = 0
    var liveTool = ""
    var liveToolDetail = ""     // Specific action target (e.g. "Editing Mascot.swift", "Running git status")
    var diffAdded = 0
    var diffRemoved = 0

    var modelName: String {
        model.contains(" ") ? model : ModelCatalog.shared.displayName(for: model)
    }
}

/// Reads Codex rollout transcripts incrementally (only the bytes appended since the last read).
final class TranscriptReader {
    private struct Cache {
        var offset: UInt64 = 0
        var details = SessionDetails()
        var tail = Data()
        var hasTurnDiff = false
    }

    private var cache: [String: Cache] = [:]
    private let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    func details(transcript path: String) -> SessionDetails? {
        guard !path.isEmpty else { return nil }
        if let c = cache[path],
           let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
           fileSize == c.offset {
            return c.details
        }
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var c = cache[path] ?? Cache()
        let size = (try? fh.seekToEnd()) ?? 0
        if size < c.offset { c = Cache() }
        if size > c.offset {
            try? fh.seek(toOffset: c.offset)
            let new = fh.readDataToEndOfFile()
            c.offset += UInt64(new.count)
            var lines = (c.tail + new).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            c.tail = Data(lines.removeLast())
            for line in lines where !line.isEmpty { apply(Data(line), to: &c) }
        }
        cache[path] = c
        return c.details
    }

    private func parseDate(_ str: String?) -> Date? {
        guard let str else { return nil }
        return isoFrac.date(from: str) ?? isoPlain.date(from: str)
    }

    private func apply(_ line: Data, to c: inout Cache) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return }

        let pl = obj["payload"] as? [String: Any] ?? [:]
        let lineDate = parseDate(obj["timestamp"] as? String)
        let lineEpoch = lineDate?.timeIntervalSince1970 ?? 0

        switch type {
        case "session_meta":
            if let sid = (pl["session_id"] as? String) ?? (pl["id"] as? String), !sid.isEmpty {
                c.details.sessionId = sid
            }
            if let cwd = pl["cwd"] as? String, !cwd.isEmpty {
                c.details.cwd = cwd
                if c.details.project.isEmpty {
                    c.details.project = (cwd as NSString).lastPathComponent
                }
            }
            if let orig = pl["originator"] as? String, !orig.isEmpty {
                c.details.originator = orig
            }
            if let src = pl["source"] as? String {
                c.details.source = src
            } else if let srcObj = pl["source"] as? [String: Any], srcObj["subagent"] != nil {
                c.details.isSubagent = true
            }
            if let git = pl["git"] as? [String: Any], let br = git["branch"] as? String, !br.isEmpty {
                c.details.branch = br
            }
            if c.details.liveState.isEmpty, lineEpoch > 0 {
                c.details.liveState = "idle"
                c.details.liveSince = lineEpoch
                c.details.liveWorkStart = lineEpoch
                c.details.liveUpdated = lineEpoch
            }

        case "turn_context":
            if let cwd = pl["cwd"] as? String, !cwd.isEmpty {
                c.details.cwd = cwd
                if c.details.project.isEmpty {
                    c.details.project = (cwd as NSString).lastPathComponent
                }
            }
            if let model = pl["model"] as? String, !model.isEmpty {
                c.details.model = model
                if c.details.limits.contextLimit == nil {
                    c.details.limits.contextLimit = ModelCatalog.shared.contextWindow(for: model)
                }
            }
            if let effort = pl["effort"] as? String, !effort.isEmpty {
                c.details.effort = effort
            } else if let collab = pl["collaboration_mode"] as? [String: Any],
                      let settings = collab["settings"] as? [String: Any],
                      let effort = settings["reasoning_effort"] as? String, !effort.isEmpty {
                c.details.effort = effort
            }

        case "compacted":
            c.details.contextTokens = 0
            if lineEpoch > 0 { c.details.liveUpdated = max(c.details.liveUpdated, lineEpoch) }

        case "event_msg":
            guard let pt = pl["type"] as? String else { return }
            switch pt {
            case "task_started":
                if let win = pl["model_context_window"] as? Int, win > 0 {
                    c.details.limits.contextLimit = win
                }
                let ts = lineEpoch > 0 ? lineEpoch : ((pl["started_at"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970)
                c.details.liveState = "working"
                c.details.liveSince = ts
                c.details.liveWorkStart = ts
                c.details.liveUpdated = ts
                c.details.liveTool = ""
                c.details.liveToolDetail = ""
                c.details.diffAdded = 0
                c.details.diffRemoved = 0
                c.hasTurnDiff = false

            case "turn_diff":
                if let unified = pl["unified_diff"] as? String {
                    let counts = Self.countDiffLines(unified)
                    c.hasTurnDiff = true
                    c.details.diffAdded = counts.added
                    c.details.diffRemoved = counts.removed
                    if lineEpoch > 0 { c.details.liveUpdated = max(c.details.liveUpdated, lineEpoch) }
                }

            case "patch_apply_begin":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                c.details.liveTool = "apply_patch"
                if let changes = pl["changes"] as? [String: Any], let firstPath = changes.keys.sorted().first {
                    c.details.liveToolDetail = "Editing \((firstPath as NSString).lastPathComponent)"
                } else {
                    c.details.liveToolDetail = "Editing files"
                }
                c.details.liveUpdated = max(c.details.liveUpdated, ts)

            case "exec_approval_request", "apply_patch_approval_request", "request_user_input", "elicitation_request":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                c.details.liveState = "waiting"
                c.details.liveSince = ts
                c.details.liveUpdated = ts
                if pt == "apply_patch_approval_request" {
                    c.details.liveTool = "apply_patch"
                    if let changes = pl["changes"] as? [String: Any], let firstPath = changes.keys.sorted().first {
                        c.details.liveToolDetail = "Edit \((firstPath as NSString).lastPathComponent)"
                    } else {
                        c.details.liveToolDetail = "Apply patch"
                    }
                } else if pt == "exec_approval_request" {
                    c.details.liveTool = "exec"
                    if let arr = pl["command"] as? [String], !arr.isEmpty {
                        c.details.liveToolDetail = Self.summarizeCommand(arr.joined(separator: " "), prefix: "")
                    } else if let cmd = pl["command"] as? String, !cmd.isEmpty {
                        c.details.liveToolDetail = Self.summarizeCommand(cmd, prefix: "")
                    } else {
                        c.details.liveToolDetail = "Run command"
                    }
                } else {
                    c.details.liveToolDetail = "Needs your input"
                }

            case "elicitation_abandoned":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                if c.details.liveState == "waiting" {
                    c.details.liveState = "working"
                    c.details.liveSince = ts
                    c.details.liveUpdated = ts
                }

            case "context_compacted":
                c.details.contextTokens = 0
                if lineEpoch > 0 { c.details.liveUpdated = max(c.details.liveUpdated, lineEpoch) }

            case "item_completed":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                if c.details.liveState == "working" || c.details.liveState == "waiting" {
                    c.details.liveUpdated = max(c.details.liveUpdated, ts)
                    c.details.liveTool = ""
                    c.details.liveToolDetail = ""
                }

            case "task_complete":
                let ts = lineEpoch > 0 ? lineEpoch : ((pl["completed_at"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970)
                if let started = (pl["started_at"] as? NSNumber)?.doubleValue, started > 0 {
                    c.details.liveWorkStart = started
                }
                c.details.liveState = "done"
                c.details.liveSince = ts
                c.details.liveUpdated = ts
                c.details.liveTool = ""
                c.details.liveToolDetail = ""
                c.details.lastReply = lineDate ?? Date(timeIntervalSince1970: ts)

            case "turn_aborted":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                c.details.liveState = "idle"
                c.details.liveSince = ts
                c.details.liveUpdated = ts
                c.details.liveTool = ""
                c.details.liveToolDetail = ""
                c.details.lastReply = lineDate ?? Date(timeIntervalSince1970: ts)

            case "token_count":
                if let lineDate {
                    c.details.lastReply = lineDate
                    c.details.liveUpdated = max(c.details.liveUpdated, lineDate.timeIntervalSince1970)
                }
                if let info = pl["info"] as? [String: Any] {
                    if let win = info["model_context_window"] as? Int, win > 0 {
                        c.details.limits.contextLimit = win
                    }
                    if let last = info["last_token_usage"] as? [String: Any] {
                        let total = (last["total_tokens"] as? Int) ?? 0
                        let input = (last["input_tokens"] as? Int) ?? 0
                        let ctx = total > 0 ? total : input
                        if ctx > 0 { c.details.contextTokens = ctx }
                    }
                }
                if let rl = pl["rate_limits"] as? [String: Any] {
                    func parseWindow(_ key: String) -> RateWindow? {
                        guard let w = rl[key] as? [String: Any],
                              let used = (w["used_percent"] as? NSNumber)?.doubleValue,
                              let reset = (w["resets_at"] as? NSNumber)?.doubleValue else { return nil }
                        let mins = (w["window_minutes"] as? NSNumber)?.intValue
                        return RateWindow(label: RateWindow.label(forMinutes: mins), usedPercent: used, resetsAt: reset)
                    }
                    if let p = parseWindow("primary") { c.details.limits.primary = p }
                    if let s = parseWindow("secondary") { c.details.limits.secondary = s }
                }

            default:
                break
            }

        case "response_item":
            guard let pt = pl["type"] as? String else { return }
            let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
            switch pt {
            case "custom_tool_call", "function_call", "local_shell_call", "web_search_call":
                let rawName = (pl["name"] as? String)
                    ?? (pt == "local_shell_call" ? "exec" : pt == "web_search_call" ? "web_search" : "")
                let rawInput: String = (pl["arguments"] as? String)
                    ?? (pl["input"] as? String)
                    ?? {
                        if let action = pl["action"] as? [String: Any],
                           let cmd = action["command"] as? [String] {
                            return cmd.joined(separator: " ")
                        }
                        return ""
                    }()
                let parsed = Self.describeTool(name: rawName, rawInput: rawInput)
                if c.details.liveState != "done" && c.details.liveState != "idle" {
                    c.details.liveState = "working"
                    if c.details.liveWorkStart == 0 { c.details.liveWorkStart = ts }
                    if c.details.liveSince == 0 { c.details.liveSince = ts }
                }
                c.details.liveTool = parsed.tool
                c.details.liveToolDetail = parsed.detail
                if !c.hasTurnDiff {
                    c.details.diffAdded += parsed.added
                    c.details.diffRemoved += parsed.removed
                }
                c.details.liveUpdated = max(c.details.liveUpdated, ts)
            case "custom_tool_call_output", "function_call_output":
                c.details.liveTool = ""
                c.details.liveToolDetail = ""
                c.details.liveUpdated = max(c.details.liveUpdated, ts)
            default:
                break
            }

        default:
            break
        }
    }

    // MARK: - Tool & Diff Extraction Helpers

    private static func countDiffLines(_ text: String) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("***") { continue }
            if line.hasPrefix("+") { added += 1 }
            else if line.hasPrefix("-") { removed += 1 }
        }
        return (added, removed)
    }

    static func summarizeCommand(_ cmd: String, prefix: String = "Running ") -> String {
        var cleaned = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading `cd ... && ` or `set -e; ` boilerplate so the actual command shines through.
        if let range = cleaned.range(of: "&&") {
            let head = String(cleaned[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            if head.hasPrefix("cd ") || head.hasPrefix("export ") {
                cleaned = String(cleaned[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        let tokens = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        var idx = 0
        while idx < tokens.count && tokens[idx].contains("=") && !tokens[idx].hasPrefix("-") { idx += 1 }
        guard idx < tokens.count else { return prefix.isEmpty ? "Command" : "Running command" }
        let bin = (tokens[idx] as NSString).lastPathComponent
        var summary = bin
        if idx + 1 < tokens.count {
            let arg = tokens[idx + 1]
            if !arg.hasPrefix("-") && arg != "&&" && arg != "||" && arg != "|" && arg != ";" && arg.count <= 18 {
                let shortArg = arg.contains("/") ? (arg as NSString).lastPathComponent : arg
                if !shortArg.isEmpty { summary += " \(shortArg)" }
            }
        }
        if summary.count > 24 { summary = String(summary.prefix(23)) + "…" }
        return prefix + summary
    }

    private static func firstRegexMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let r = m.range(at: 1)
        return r.location != NSNotFound ? ns.substring(with: r) : nil
    }

    private static func describeTool(name: String, rawInput: String) -> (tool: String, detail: String, added: Int, removed: Int) {
        // Parse JSON arguments when available.
        let jsonArgs: [String: Any]? = {
            guard !rawInput.isEmpty, let data = rawInput.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }()

        // Codex Desktop wraps tool calls inside `exec` JavaScript (`tools.apply_patch(...)`, `tools.exec_command(...)`, etc.).
        if name == "exec" && jsonArgs == nil && !rawInput.isEmpty {
            if rawInput.contains("apply_patch") || rawInput.contains("*** Begin Patch") {
                let file = firstRegexMatch(#"\*\*\*\s+(?:Update|Add|Delete)\s+File:\s+([^\n\\]+)"#, in: rawInput)
                    .map { ($0.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent }
                let counts = countDiffLines(rawInput.replacingOccurrences(of: "\\n", with: "\n"))
                let detail = file.map { "Editing \($0)" } ?? "Editing files"
                return ("apply_patch", detail, counts.added, counts.removed)
            }
            if let cmd = firstRegexMatch(#"cmd\s*:\s*["']([^"'\n]+)["']"#, in: rawInput) {
                return ("exec_command", summarizeCommand(cmd), 0, 0)
            }
            if let path = firstRegexMatch(#"(?:file_path|path)\s*:\s*["']([^"'\n]+)["']"#, in: rawInput) {
                let base = (path as NSString).lastPathComponent
                if rawInput.contains("read_file") { return ("read_file", "Reading \(base)", 0, 0) }
                if rawInput.contains("grep") { return ("grep_files", "Searching \(base)", 0, 0) }
            }
            if rawInput.contains("exec_command") {
                return ("exec_command", "Running command", 0, 0)
            }
        }

        switch name {
        case "apply_patch":
            let patch = (jsonArgs?["patch"] as? String) ?? (jsonArgs?["input"] as? String) ?? rawInput
            let file = firstRegexMatch(#"\*\*\*\s+(?:Update|Add|Delete)\s+File:\s+([^\n]+)"#, in: patch)
                .map { ($0.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent }
            let counts = countDiffLines(patch)
            return (name, file.map { "Editing \($0)" } ?? "Editing files", counts.added, counts.removed)

        case "Edit", "MultiEdit", "Write", "NotebookEdit":
            let path = (jsonArgs?["file_path"] as? String) ?? (jsonArgs?["path"] as? String) ?? ""
            let base = path.isEmpty ? "" : (path as NSString).lastPathComponent
            var added = 0, removed = 0
            if let oldStr = jsonArgs?["old_string"] as? String, !oldStr.isEmpty {
                removed = oldStr.split(separator: "\n", omittingEmptySubsequences: false).count
            }
            if let newStr = (jsonArgs?["new_string"] as? String) ?? (jsonArgs?["content"] as? String), !newStr.isEmpty {
                added = newStr.split(separator: "\n", omittingEmptySubsequences: false).count
            }
            let detail = base.isEmpty ? "Editing files" : "Editing \(base)"
            return (name, detail, added, removed)

        case "exec_command", "shell_command", "shell", "Bash", "local_shell":
            let cmd = (jsonArgs?["cmd"] as? String) ?? (jsonArgs?["command"] as? String) ?? rawInput
            let detail = cmd.isEmpty ? "Running command" : summarizeCommand(cmd)
            return (name, detail, 0, 0)

        case "Read", "read_file", "view_image":
            let path = (jsonArgs?["file_path"] as? String) ?? (jsonArgs?["path"] as? String) ?? ""
            let base = path.isEmpty ? "" : (path as NSString).lastPathComponent
            return (name, base.isEmpty ? "Reading files" : "Reading \(base)", 0, 0)

        case "Grep", "grep_files", "Glob", "find_by_name", "LS", "list_dir":
            let term = (jsonArgs?["pattern"] as? String) ?? (jsonArgs?["query"] as? String) ?? (jsonArgs?["path"] as? String) ?? ""
            let shortTerm = term.contains("/") ? (term as NSString).lastPathComponent : term
            let clipped = shortTerm.count > 18 ? String(shortTerm.prefix(17)) + "…" : shortTerm
            return (name, clipped.isEmpty ? "Searching code" : "Searching \(clipped)", 0, 0)

        case "web_search", "web_search_call", "WebSearch", "WebFetch":
            return (name, "Browsing web", 0, 0)

        default:
            return (name, "", 0, 0)
        }
    }
}

func compactTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: n % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(n) / 1_000_000) }
    if n >= 1000 { return "\(Int((Double(n) / 1000).rounded()))k" }
    return "\(n)"
}

enum DetailsChipAction: String {
    case cycleEffort
    case toggleQuotas
    case returnDetails
}

struct DetailsChipHit {
    let action: DetailsChipAction
    let rect: CGRect
}

struct DetailsRenderState {
    var agent: AgentKind = .codex
    var showModelQuotas: Bool = false
    var quotaSnapshot: AntigravityMonitor.UserQuotaSnapshot? = nil
    var activeModelLabel: String = ""
    var highlightedAction: DetailsChipAction? = nil
    var feedback: (text: String, isError: Bool)? = nil
}

enum DetailsRenderer {
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)

    private struct ChipSpec {
        var label: String
        var value: String
        var gaugePct: Double? = nil
        var remainingGauge: Bool = false
        var gaugeWidth: CGFloat = 32
        var joined: Bool = false
        var maxWidth: CGFloat = .greatestFiniteMagnitude
        var action: DetailsChipAction? = nil
        var accentTint: CGColor? = nil
        var labelColor: NSColor = NSColor(white: 1, alpha: 0.45)
        var valueColor: NSColor = .white
    }

    private struct LaidOutChip {
        let spec: ChipSpec
        let rect: CGRect
        let contentX: CGFloat
        let contentWidth: CGFloat
        let drawSeparatorAtX: CGFloat?
    }

    static func hitTargets(
        in bounds: CGRect,
        details d: SessionDetails?,
        limits l: Limits?,
        state: DetailsRenderState = DetailsRenderState()
    ) -> [DetailsChipHit] {
        layout(bounds: bounds, details: d, limits: l, state: state).compactMap { item in
            guard let action = item.spec.action else { return nil }
            return DetailsChipHit(action: action, rect: item.rect)
        }
    }

    static func draw(
        _ c: CGContext,
        bounds: CGRect,
        details d: SessionDetails?,
        limits l: Limits?,
        state: DetailsRenderState = DetailsRenderState()
    ) {
        if state.agent == .antigravity && state.showModelQuotas {
            let items = layout(bounds: bounds, details: d, limits: l, state: state)
            drawItems(c, bounds: bounds, items: items, state: state)
            if items.count <= 1 {
                let emptyX = (items.last?.rect.maxX ?? bounds.minX + 54) + 14
                text("No model quotas available yet", NSFont.systemFont(ofSize: 11.5), NSColor(white: 1, alpha: 0.55),
                     at: NSPoint(x: emptyX, y: bounds.midY - 7.5), maxWidth: max(0, bounds.maxX - 6 - emptyX))
            }
            return
        }

        let hasDetails = d != nil && (!d!.model.isEmpty || d!.contextTokens > 0 || !d!.project.isEmpty || l?.primary != nil)
        guard hasDetails else {
            text("No details for this session yet", NSFont.systemFont(ofSize: 12), .init(white: 1, alpha: 0.6),
                 at: NSPoint(x: bounds.minX + 54, y: bounds.midY - 8))
            return
        }

        let items = layout(bounds: bounds, details: d, limits: l, state: state)
        drawItems(c, bounds: bounds, items: items, state: state)
    }

    private static func buildSpecs(
        details d: SessionDetails?,
        limits l: Limits?,
        state: DetailsRenderState
    ) -> [ChipSpec] {
        if state.agent == .antigravity && state.showModelQuotas {
            var specs: [ChipSpec] = [
                ChipSpec(
                    label: "QUOTA LEFT",
                    value: "‹ Back",
                    action: .returnDetails,
                    accentTint: CGColor(srgbRed: 0.545, green: 0.486, blue: 1.0, alpha: 1),
                    labelColor: NSColor(srgbRed: 0.306, green: 0.902, blue: 1.0, alpha: 0.9),
                    valueColor: .white
                )
            ]
            guard let snap = state.quotaSnapshot, !snap.orderedModels.isEmpty else { return specs }
            let now = Date().timeIntervalSince1970
            let models = snap.orderedModels
            let activeBase = AntigravityMonitor.baseModelLabel(state.activeModelLabel).lowercased()

            for m in models {
                let isActive = !activeBase.isEmpty && (m.label.lowercased() == activeBase || m.id == activeBase)
                let shortName = compactQuotaModelName(m.label, totalCount: models.count)
                let resetSuffix = (m.isAvailable && m.resetTime > now && (models.count <= 3 || isActive))
                    ? " ↻\(resetIn(m.resetTime))"
                    : ""
                let labelStr = (isActive ? "• " : "") + shortName + resetSuffix
                let labelCol: NSColor = isActive
                    ? NSColor(srgbRed: 0.306, green: 0.902, blue: 1.0, alpha: 0.95)
                    : NSColor(white: 1, alpha: m.isAvailable ? 0.52 : 0.32)

                if m.isAvailable {
                    let remPct = max(0, min(100, m.remainingFraction * 100.0))
                    let valStr = "\(Int(remPct.rounded()))%"
                    let gw: CGFloat = models.count >= 5 ? 22 : 28
                    specs.append(ChipSpec(
                        label: labelStr,
                        value: valStr,
                        gaugePct: remPct / 100.0,
                        remainingGauge: true,
                        gaugeWidth: gw,
                        maxWidth: isActive ? 136 : (models.count >= 5 ? 108 : 132),
                        labelColor: labelCol,
                        valueColor: remPct < 15 ? NSColor(srgbRed: 0.96, green: 0.46, blue: 0.42, alpha: 1) : .white
                    ))
                } else {
                    let badge = compactDisabledTag(m.tagTitle)
                    specs.append(ChipSpec(
                        label: labelStr,
                        value: badge,
                        maxWidth: 84,
                        labelColor: labelCol,
                        valueColor: NSColor(white: 1, alpha: 0.42)
                    ))
                }
            }
            return specs
        }

        guard let d else { return [] }
        var specs: [ChipSpec] = []

        if !d.model.isEmpty || state.agent == .codex || state.agent == .claude {
            let modelValue = d.model.isEmpty ? (state.agent == .claude ? "Claude" : "Codex") : d.modelName
            if state.agent == .antigravity {
                let lbl = d.effort.isEmpty ? "MODEL ▾" : "MODEL · \(d.effort.uppercased()) ▾"
                specs.append(ChipSpec(
                    label: lbl,
                    value: modelValue,
                    maxWidth: 132,
                    action: .toggleQuotas,
                    labelColor: NSColor(white: 1, alpha: 0.62)
                ))
            } else {
                let lbl: String
                let lblColor: NSColor
                let tint: CGColor?
                if let fb = state.feedback {
                    lbl = fb.text
                    lblColor = fb.isError
                        ? NSColor(srgbRed: 0.96, green: 0.46, blue: 0.42, alpha: 1)
                        : NSColor(srgbRed: 0.45, green: 0.90, blue: 0.56, alpha: 1)
                    tint = fb.isError
                        ? CGColor(srgbRed: 0.91, green: 0.40, blue: 0.36, alpha: 1)
                        : CGColor(srgbRed: 0.30, green: 0.82, blue: 0.48, alpha: 1)
                } else {
                    lbl = d.effort.isEmpty ? "MODEL ↻" : "MODEL · \(d.effort.uppercased()) ↻"
                    lblColor = NSColor(white: 1, alpha: 0.62)
                    tint = nil
                }
                specs.append(ChipSpec(
                    label: lbl,
                    value: modelValue,
                    maxWidth: 138,
                    action: .cycleEffort,
                    accentTint: tint,
                    labelColor: lblColor
                ))
            }
        }

        if d.contextTokens > 0 {
            if let limit = l?.contextLimit ?? ModelCatalog.shared.contextWindow(for: d.model) {
                specs.append(ChipSpec(
                    label: "CONTEXT",
                    value: "\(compactTokens(d.contextTokens))/\(compactTokens(limit))",
                    gaugePct: Double(d.contextTokens) / Double(limit)
                ))
            } else {
                specs.append(ChipSpec(label: "CONTEXT", value: compactTokens(d.contextTokens)))
            }
        }

        func limitSpec(_ w: RateWindow, joined: Bool, isAgyQuota: Bool) -> ChipSpec {
            let baseLbl = w.hideReset ? w.label : "\(w.label) ↻\(resetIn(w.resetsAt))"
            let label = isAgyQuota ? "\(baseLbl) ▾" : baseLbl
            let value = w.customValue ?? "\(Int(w.usedPercent.rounded()))%"
            let bar = max(36, ceil(width(label, labelFont) - width(value, valueFont)) - 6)
            return ChipSpec(
                label: label,
                value: value,
                gaugePct: w.usedPercent / 100,
                gaugeWidth: bar,
                joined: joined,
                action: isAgyQuota ? .toggleQuotas : nil,
                labelColor: isAgyQuota ? NSColor(white: 1, alpha: 0.62) : NSColor(white: 1, alpha: 0.45)
            )
        }

        if let p = l?.primary {
            let isAgyQuota = (state.agent == .antigravity && p.label == "QUOTA")
            specs.append(limitSpec(p, joined: false, isAgyQuota: isAgyQuota))
        }
        if let s = l?.secondary {
            specs.append(limitSpec(s, joined: l?.primary != nil, isAgyQuota: false))
        }
        if !d.project.isEmpty {
            specs.append(ChipSpec(label: "PROJECT", value: d.project + (d.branch.isEmpty ? "" : " (\(d.branch))")))
        }
        return specs
    }

    private static func layout(
        bounds: CGRect,
        details d: SessionDetails?,
        limits l: Limits?,
        state: DetailsRenderState
    ) -> [LaidOutChip] {
        let specs = buildSpecs(details: d, limits: l, state: state)
        var x = bounds.minX + 54
        var first = true
        var out: [LaidOutChip] = []

        for spec in specs {
            let hPad: CGFloat = spec.action != nil ? 6 : 0
            let gap = first ? 0 : (spec.joined ? 14 : 17)
            let room = min(spec.maxWidth, bounds.maxX - 4 - x - CGFloat(gap))
            let minNeeded: CGFloat = spec.gaugePct == nil
                ? (24 + hPad * 2)
                : (spec.gaugeWidth + 6 + width(spec.value, valueFont) + hPad * 2)
            guard room > minNeeded else { continue }

            var sepX: CGFloat? = nil
            if !first {
                if spec.joined {
                    x += 14
                } else {
                    sepX = x + 8
                    x += 17
                }
            }
            first = false

            let contentX = x + hPad
            let contentRoom = max(0, room - hPad * 2)
            let vx = (spec.gaugePct == nil ? 0 : spec.gaugeWidth + 6)
            let neededW = ceil(max(width(spec.label, labelFont), vx + width(spec.value, valueFont)))
            let contentW = min(contentRoom, neededW)
            let chipRect = CGRect(
                x: x,
                y: bounds.minY + 1,
                width: contentW + hPad * 2,
                height: max(0, bounds.height - 2)
            )
            out.append(LaidOutChip(
                spec: spec,
                rect: chipRect,
                contentX: contentX,
                contentWidth: contentW,
                drawSeparatorAtX: sepX
            ))
            x = chipRect.maxX
        }
        return out
    }

    private static func drawItems(
        _ c: CGContext,
        bounds: CGRect,
        items: [LaidOutChip],
        state: DetailsRenderState
    ) {
        for item in items {
            if let sepX = item.drawSeparatorAtX {
                c.setFillColor(CGColor(gray: 1, alpha: 0.15))
                c.fill(CGRect(x: sepX, y: bounds.minY + 5, width: 1, height: bounds.height - 10))
            }
            let spec = item.spec
            if let action = spec.action {
                let pressed = (state.highlightedAction == action)
                let path = CGPath(roundedRect: item.rect, cornerWidth: 5, cornerHeight: 5, transform: nil)
                let fill: CGColor
                let stroke: CGColor
                if let tint = spec.accentTint {
                    fill = tint.copy(alpha: pressed ? 0.34 : 0.20) ?? CGColor(gray: 1, alpha: 0.14)
                    stroke = tint.copy(alpha: pressed ? 0.70 : 0.45) ?? CGColor(gray: 1, alpha: 0.25)
                } else {
                    fill = CGColor(gray: 1, alpha: pressed ? 0.22 : 0.08)
                    stroke = CGColor(gray: 1, alpha: pressed ? 0.35 : 0.15)
                }
                c.saveGState()
                c.addPath(path)
                c.setFillColor(fill)
                c.fillPath()
                c.addPath(CGPath(roundedRect: item.rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 5, cornerHeight: 5, transform: nil))
                c.setStrokeColor(stroke)
                c.setLineWidth(1)
                c.strokePath()
                c.restoreGState()
            }

            let cx = item.contentX
            let cw = item.contentWidth
            let vx = cx + (spec.gaugePct == nil ? 0 : spec.gaugeWidth + 6)
            text(spec.label, labelFont, spec.labelColor, at: NSPoint(x: cx, y: bounds.minY + 1), maxWidth: cw)
            if let pct = spec.gaugePct {
                gauge(c, x: cx, y: bounds.minY + 18, pct: pct, width: spec.gaugeWidth, remaining: spec.remainingGauge)
            }
            text(spec.value, valueFont, spec.valueColor, at: NSPoint(x: vx, y: bounds.minY + 13), maxWidth: max(0, cw - (vx - cx)))
        }
    }

    private static func compactQuotaModelName(_ label: String, totalCount: Int) -> String {
        var s = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if totalCount >= 4 {
            if s.hasPrefix("Gemini ") { s = "G" + s.dropFirst(7) }
            if s.hasPrefix("Claude ") { s = String(s.dropFirst(7)) }
        }
        return s.uppercased()
    }

    private static func compactDisabledTag(_ tag: String) -> String {
        let lower = tag.lowercased()
        if lower.contains("ultra") { return "ULTRA" }
        if lower.contains("pro") { return "PRO" }
        return tag.isEmpty ? "N/A" : tag.uppercased()
    }

    private static func width(_ s: String, _ f: NSFont) -> CGFloat {
        NSAttributedString(string: s, attributes: [.font: f]).size().width
    }

    private static func resetIn(_ epoch: Double) -> String {
        let m = Int(max(0, epoch - Date().timeIntervalSince1970) / 60)
        if m >= 24 * 60 { return "\(m / 1440)d\(m % 1440 / 60)h" }
        return m >= 60 ? "\(m / 60)h\(m % 60)m" : "\(m)m"
    }

    static func gauge(_ c: CGContext, x: CGFloat, y: CGFloat, pct: Double, width w: CGFloat = 32, remaining: Bool = false) {
        let h: CGFloat = 6
        c.setFillColor(CGColor(gray: 1, alpha: 0.18))
        c.fill(CGRect(x: x, y: y, width: w, height: h))
        let p = min(1, max(0, pct))
        let color: CGColor
        if remaining {
            color = p >= 0.40 ? CGColor(srgbRed: 0.55, green: 0.82, blue: 0.49, alpha: 1)
                : p >= 0.15 ? CGColor(srgbRed: 0.95, green: 0.76, blue: 0.31, alpha: 1)
                : CGColor(srgbRed: 0.91, green: 0.40, blue: 0.36, alpha: 1)
        } else {
            color = p < 0.6 ? CGColor(srgbRed: 0.55, green: 0.82, blue: 0.49, alpha: 1)
                : p < 0.85 ? CGColor(srgbRed: 0.95, green: 0.76, blue: 0.31, alpha: 1)
                : CGColor(srgbRed: 0.91, green: 0.40, blue: 0.36, alpha: 1)
        }
        let fillW: CGFloat = remaining && p == 0 ? 0 : max(1, w * CGFloat(p))
        if fillW > 0 {
            c.setFillColor(color)
            c.fill(CGRect(x: x, y: y, width: fillW, height: h))
        }
    }

    private static func text(_ s: String, _ f: NSFont, _ col: NSColor, at p: NSPoint, maxWidth: CGFloat = .greatestFiniteMagnitude) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: col, .paragraphStyle: para])
        if maxWidth < .greatestFiniteMagnitude {
            a.draw(
                with: NSRect(x: p.x, y: p.y, width: maxWidth, height: f.pointSize + 5),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            )
        } else {
            a.draw(at: p)
        }
    }
}
