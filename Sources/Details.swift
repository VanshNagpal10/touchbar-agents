import Cocoa

/// Resolves Codex model slugs to human-friendly display names and default context windows
/// using `~/.codex/models_cache.json` when available, with a clean formatter fallback.
final class ModelCatalog {
    static let shared = ModelCatalog()

    struct CodexModelOption: Equatable {
        let slug: String
        let displayName: String
        let contextWindow: Int?
        let defaultEffort: String
        let supportedEfforts: [String]
        let priority: Int
        let isDefault: Bool
    }

    private struct Entry {
        let displayName: String
        let contextWindow: Int?
        let defaultEffort: String
        let supportedEfforts: [String]
        let visibleInPicker: Bool
        let priority: Int
    }

    private let cacheURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/models_cache.json")
    private let lock = NSLock()
    private var lastCheck = 0.0
    private var lastMTime: Date?
    private var entries: [String: Entry] = [:]
    private var serverModels: [CodexModelOption] = []

    private init() { reloadIfNeeded(force: true) }

    func reloadIfNeeded(force: Bool = false) {
        let now = CACurrentMediaTime()
        lock.lock()
        let skipTime = !force && now - lastCheck < 10
        let prevMTime = lastMTime
        lock.unlock()
        guard !skipTime else { return }

        let mtime = (try? FileManager.default.attributesOfItem(atPath: cacheURL.path))?[.modificationDate] as? Date
        guard force || mtime != prevMTime else {
            lock.lock(); lastCheck = now; lock.unlock()
            return
        }

        guard let data = try? Data(contentsOf: cacheURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["models"] as? [[String: Any]] else {
            lock.lock(); lastCheck = now; lastMTime = mtime; lock.unlock()
            return
        }

        var map: [String: Entry] = [:]
        for item in list {
            guard let slug = item["slug"] as? String, !slug.isEmpty else { continue }
            let name = (item["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.formatSlug(slug)
            let ctx = (item["context_window"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let defEff = (item["default_reasoning_level"] as? String) ?? "medium"
            let rawLevels = (item["supported_reasoning_levels"] as? [[String: Any]] ?? [])
                .compactMap { $0["effort"] as? String }
            let vis = (item["visibility"] as? String ?? "list") == "list"
            let prio = (item["priority"] as? Int) ?? 999
            map[slug] = Entry(
                displayName: name,
                contextWindow: ctx,
                defaultEffort: defEff,
                supportedEfforts: rawLevels,
                visibleInPicker: vis,
                priority: prio
            )
        }
        lock.lock()
        lastCheck = now
        lastMTime = mtime
        entries = map
        lock.unlock()
    }

    func updateFromServerModels(_ items: [CodexModelOption]) {
        guard !items.isEmpty else { return }
        lock.lock()
        serverModels = items
        for item in items {
            let prev = entries[item.slug]
            entries[item.slug] = Entry(
                displayName: item.displayName,
                contextWindow: prev?.contextWindow ?? item.contextWindow,
                defaultEffort: item.defaultEffort,
                supportedEfforts: item.supportedEfforts.isEmpty ? (prev?.supportedEfforts ?? []) : item.supportedEfforts,
                visibleInPicker: true,
                priority: item.priority
            )
        }
        lock.unlock()
    }

    func availableModels() -> [CodexModelOption] {
        reloadIfNeeded()
        lock.lock()
        let srv = serverModels
        let map = entries
        lock.unlock()
        if !srv.isEmpty { return srv }
        return map
            .filter { $0.value.visibleInPicker }
            .sorted {
                if $0.value.priority != $1.value.priority { return $0.value.priority < $1.value.priority }
                return $0.value.displayName < $1.value.displayName
            }
            .map {
                CodexModelOption(
                    slug: $0.key,
                    displayName: $0.value.displayName,
                    contextWindow: $0.value.contextWindow,
                    defaultEffort: $0.value.defaultEffort,
                    supportedEfforts: $0.value.supportedEfforts,
                    priority: $0.value.priority,
                    isDefault: false
                )
            }
    }

    func supportedEfforts(for slug: String, allowed: [String] = ["low", "medium", "high", "xhigh"]) -> [String] {
        reloadIfNeeded()
        lock.lock()
        let e = entries[slug]
        lock.unlock()
        guard let supported = e?.supportedEfforts, !supported.isEmpty else { return allowed }
        let filtered = allowed.filter { supported.contains($0) }
        return filtered.isEmpty ? allowed : filtered
    }

    func defaultEffort(for slug: String) -> String {
        reloadIfNeeded()
        lock.lock()
        let e = entries[slug]
        lock.unlock()
        return e?.defaultEffort ?? "medium"
    }

    func displayName(for slug: String) -> String {
        guard !slug.isEmpty else { return "" }
        reloadIfNeeded()
        lock.lock()
        let name = entries[slug]?.displayName
        lock.unlock()
        return name ?? Self.formatSlug(slug)
    }

    func contextWindow(for slug: String) -> Int? {
        guard !slug.isEmpty else { return nil }
        reloadIfNeeded()
        lock.lock()
        let ctx = entries[slug]?.contextWindow
        lock.unlock()
        return ctx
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

enum DetailsChipAction: Equatable {
    case toggleModelPicker
    case selectModel(String)
    case cycleEffort
    case toggleQuotas
    case returnDetails
}

struct DetailsChipHit {
    let action: DetailsChipAction
    let rect: CGRect
}

struct DetailsModelOption: Equatable {
    let id: String
    let label: String
    let isActive: Bool
}

struct DetailsFeedback: Equatable {
    let target: DetailsChipAction
    let text: String
    let isError: Bool
}

struct DetailsRenderState {
    var agent: AgentKind = .codex
    var showModelPicker: Bool = false
    var showModelQuotas: Bool = false
    var availableModels: [DetailsModelOption] = []
    var quotaSnapshot: AntigravityMonitor.UserQuotaSnapshot? = nil
    var activeModelLabel: String = ""
    var highlightedAction: DetailsChipAction? = nil
    var feedback: DetailsFeedback? = nil
}

enum DetailsRenderer {
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    private static let buttonFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    private enum ButtonTone {
        case standard
        case back
        case activeModel
        case success
        case error

        func fill(pressed: Bool) -> CGColor {
            switch self {
            case .standard:
                return pressed
                    ? CGColor(srgbRed: 0.245, green: 0.255, blue: 0.295, alpha: 1)
                    : CGColor(srgbRed: 0.160, green: 0.165, blue: 0.192, alpha: 1)
            case .back:
                return pressed
                    ? CGColor(srgbRed: 0.235, green: 0.215, blue: 0.365, alpha: 1)
                    : CGColor(srgbRed: 0.165, green: 0.150, blue: 0.265, alpha: 1)
            case .activeModel:
                return pressed
                    ? CGColor(srgbRed: 0.190, green: 0.305, blue: 0.455, alpha: 1)
                    : CGColor(srgbRed: 0.140, green: 0.225, blue: 0.340, alpha: 1)
            case .success:
                return pressed
                    ? CGColor(srgbRed: 0.145, green: 0.350, blue: 0.230, alpha: 1)
                    : CGColor(srgbRed: 0.105, green: 0.265, blue: 0.172, alpha: 1)
            case .error:
                return pressed
                    ? CGColor(srgbRed: 0.380, green: 0.165, blue: 0.175, alpha: 1)
                    : CGColor(srgbRed: 0.280, green: 0.125, blue: 0.135, alpha: 1)
            }
        }
    }

    private struct ChipSpec {
        var label: String
        var value: String
        var singleLine: Bool = false
        var gaugePct: Double? = nil
        var remainingGauge: Bool = false
        var gaugeWidth: CGFloat = 32
        var joined: Bool = false
        var maxWidth: CGFloat = .greatestFiniteMagnitude
        var action: DetailsChipAction? = nil
        var buttonTone: ButtonTone = .standard
        var labelColor: NSColor = NSColor(white: 1, alpha: 0.48)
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
        if state.showModelPicker && (state.agent == .codex || state.agent == .claude) {
            let items = layout(bounds: bounds, details: d, limits: l, state: state)
            drawItems(c, bounds: bounds, items: items, state: state)
            if items.count <= 1 {
                let emptyX = (items.last?.rect.maxX ?? bounds.minX + 54) + 12
                text("No models available yet", NSFont.systemFont(ofSize: 11.5), NSColor(white: 1, alpha: 0.55),
                     at: NSPoint(x: emptyX, y: bounds.midY - 7.5), maxWidth: max(0, bounds.maxX - 6 - emptyX))
            }
            return
        }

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
        if state.showModelPicker && (state.agent == .codex || state.agent == .claude) {
            var specs: [ChipSpec] = [
                ChipSpec(
                    label: "",
                    value: "‹ Back",
                    singleLine: true,
                    action: .returnDetails,
                    buttonTone: .back,
                    valueColor: .white
                )
            ]
            for m in state.availableModels {
                let title = m.isActive ? "• \(m.label)" : m.label
                specs.append(ChipSpec(
                    label: "",
                    value: title,
                    singleLine: true,
                    maxWidth: 148,
                    action: .selectModel(m.id),
                    buttonTone: m.isActive ? .activeModel : .standard,
                    valueColor: .white
                ))
            }
            return specs
        }

        if state.agent == .antigravity && state.showModelQuotas {
            var specs: [ChipSpec] = [
                ChipSpec(
                    label: "QUOTA LEFT",
                    value: "‹ Back",
                    action: .returnDetails,
                    buttonTone: .back,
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
                    maxWidth: 172,
                    action: .toggleQuotas,
                    buttonTone: .standard,
                    labelColor: NSColor(white: 1, alpha: 0.60)
                ))
            } else {
                let modelFeedback = (state.feedback?.target == .toggleModelPicker) ? state.feedback : nil
                let modelLbl: String
                let modelLblCol: NSColor
                let modelTone: ButtonTone
                if let fb = modelFeedback {
                    modelLbl = fb.text
                    modelLblCol = fb.isError
                        ? NSColor(srgbRed: 0.96, green: 0.56, blue: 0.52, alpha: 1)
                        : NSColor(srgbRed: 0.52, green: 0.92, blue: 0.62, alpha: 1)
                    modelTone = fb.isError ? .error : .success
                } else {
                    modelLbl = "MODEL ▾"
                    modelLblCol = NSColor(white: 1, alpha: 0.60)
                    modelTone = .standard
                }
                specs.append(ChipSpec(
                    label: modelLbl,
                    value: modelValue,
                    maxWidth: 132,
                    action: .toggleModelPicker,
                    buttonTone: modelTone,
                    labelColor: modelLblCol
                ))

                let effortFeedback = (state.feedback?.target == .cycleEffort) ? state.feedback : nil
                let effLbl: String
                let effLblCol: NSColor
                let effTone: ButtonTone
                if let fb = effortFeedback {
                    effLbl = fb.text
                    effLblCol = fb.isError
                        ? NSColor(srgbRed: 0.96, green: 0.56, blue: 0.52, alpha: 1)
                        : NSColor(srgbRed: 0.52, green: 0.92, blue: 0.62, alpha: 1)
                    effTone = fb.isError ? .error : .success
                } else {
                    effLbl = "EFFORT ↻"
                    effLblCol = NSColor(white: 1, alpha: 0.60)
                    effTone = .standard
                }
                specs.append(ChipSpec(
                    label: effLbl,
                    value: formatEffortDisplay(d.effort),
                    maxWidth: effortFeedback != nil ? 96 : 86,
                    action: .cycleEffort,
                    buttonTone: effTone,
                    labelColor: effLblCol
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
                buttonTone: .standard,
                labelColor: isAgyQuota ? NSColor(white: 1, alpha: 0.60) : NSColor(white: 1, alpha: 0.45)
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
        var prevIsButton = false
        var first = true
        var out: [LaidOutChip] = []

        for spec in specs {
            let isButton = (spec.action != nil)
            let hPad: CGFloat = isButton ? (spec.singleLine ? 12 : 10) : 0
            let gap: CGFloat
            let showSep: Bool
            if first {
                gap = 0
                showSep = false
            } else if isButton && prevIsButton {
                gap = 6
                showSep = false
            } else if spec.joined {
                gap = 12
                showSep = false
            } else {
                gap = 15
                showSep = true
            }

            let room = min(spec.maxWidth, bounds.maxX - 4 - x - gap)
            let valFont = spec.singleLine ? buttonFont : valueFont
            let minNeeded: CGFloat = spec.gaugePct == nil
                ? (22 + hPad * 2)
                : (spec.gaugeWidth + 6 + width(spec.value, valFont) + hPad * 2)
            guard room > minNeeded else { continue }

            var sepX: CGFloat? = nil
            if !first {
                if showSep { sepX = x + 7 }
                x += gap
            }
            first = false
            prevIsButton = isButton

            let contentX = x + hPad
            let contentRoom = max(0, room - hPad * 2)
            let vx = (spec.gaugePct == nil ? 0 : spec.gaugeWidth + 6)
            let lblW = spec.singleLine ? 0 : width(spec.label, labelFont)
            let neededW = ceil(max(lblW, vx + width(spec.value, valFont)))
            let contentW = min(contentRoom, neededW)
            let btnY: CGFloat = spec.singleLine ? bounds.minY + 2 : bounds.minY + 1
            let btnH: CGFloat = spec.singleLine ? max(0, bounds.height - 4) : max(0, bounds.height - 2)
            let chipRect = CGRect(
                x: x,
                y: btnY,
                width: contentW + hPad * 2,
                height: btnH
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
                let path = CGPath(roundedRect: item.rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                c.saveGState()
                c.addPath(path)
                c.setFillColor(spec.buttonTone.fill(pressed: pressed))
                c.fillPath()
                c.restoreGState()
            }

            let cx = item.contentX
            let cw = item.contentWidth
            if spec.singleLine {
                let h = buttonFont.pointSize + 4
                let y = item.rect.midY - h / 2 - 0.5
                text(spec.value, buttonFont, spec.valueColor, at: NSPoint(x: cx, y: y), maxWidth: cw)
            } else {
                let vx = cx + (spec.gaugePct == nil ? 0 : spec.gaugeWidth + 6)
                let labelY = spec.action != nil ? bounds.minY + 2 : bounds.minY + 1
                let valueY = spec.action != nil ? bounds.minY + 13.5 : bounds.minY + 13
                let gaugeY = spec.action != nil ? bounds.minY + 18.5 : bounds.minY + 18
                text(spec.label, labelFont, spec.labelColor, at: NSPoint(x: cx, y: labelY), maxWidth: cw)
                if let pct = spec.gaugePct {
                    gauge(c, x: cx, y: gaugeY, pct: pct, width: spec.gaugeWidth, remaining: spec.remainingGauge)
                }
                text(spec.value, valueFont, spec.valueColor, at: NSPoint(x: vx, y: valueY), maxWidth: max(0, cw - (vx - cx)))
            }
        }
    }

    private static func formatEffortDisplay(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "": return "Default"
        case "xhigh": return "XHigh"
        case "medium": return "Med"
        default: return lower.prefix(1).uppercased() + lower.dropFirst()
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
