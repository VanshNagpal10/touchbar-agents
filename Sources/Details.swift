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

    var modelName: String { ModelCatalog.shared.displayName(for: model) }
}

/// Reads Codex rollout transcripts incrementally (only the bytes appended since the last read).
final class TranscriptReader {
    private struct Cache {
        var offset: UInt64 = 0
        var details = SessionDetails()
        var tail = Data()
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

            case "exec_approval_request", "apply_patch_approval_request", "request_user_input", "elicitation_request":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                c.details.liveState = "waiting"
                c.details.liveSince = ts
                c.details.liveUpdated = ts
                if pt == "apply_patch_approval_request" { c.details.liveTool = "apply_patch" }
                else if pt == "exec_approval_request" { c.details.liveTool = "exec" }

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
                c.details.lastReply = lineDate ?? Date(timeIntervalSince1970: ts)

            case "turn_aborted":
                let ts = lineEpoch > 0 ? lineEpoch : Date().timeIntervalSince1970
                c.details.liveState = "idle"
                c.details.liveSince = ts
                c.details.liveUpdated = ts
                c.details.liveTool = ""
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
                let name = (pl["name"] as? String)
                    ?? (pt == "local_shell_call" ? "exec" : pt == "web_search_call" ? "web_search" : "")
                if c.details.liveState != "done" && c.details.liveState != "idle" {
                    c.details.liveState = "working"
                    if c.details.liveWorkStart == 0 { c.details.liveWorkStart = ts }
                    if c.details.liveSince == 0 { c.details.liveSince = ts }
                }
                c.details.liveTool = name
                c.details.liveUpdated = max(c.details.liveUpdated, ts)
            case "custom_tool_call_output", "function_call_output":
                c.details.liveTool = ""
                c.details.liveUpdated = max(c.details.liveUpdated, ts)
            default:
                break
            }

        default:
            break
        }
    }
}

func compactTokens(_ n: Int) -> String {
    if n >= 1_000_000 { return String(format: n % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(n) / 1_000_000) }
    if n >= 1000 { return "\(Int((Double(n) / 1000).rounded()))k" }
    return "\(n)"
}

enum DetailsRenderer {
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .semibold)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)

    static func draw(_ c: CGContext, bounds: CGRect, details d: SessionDetails?, limits l: Limits?) {
        var x = bounds.minX + 54
        guard let d, (!d.model.isEmpty || d.contextTokens > 0 || !d.project.isEmpty || l?.primary != nil) else {
            text("No details for this session yet", NSFont.systemFont(ofSize: 12), .init(white: 1, alpha: 0.6),
                 at: NSPoint(x: x, y: bounds.midY - 8))
            return
        }
        var first = true
        func chip(
            _ label: String,
            _ value: String,
            gauge pct: Double? = nil,
            gaugeWidth: CGFloat = 32,
            joined: Bool = false,
            maxWidth: CGFloat = .greatestFiniteMagnitude
        ) {
            let room = min(maxWidth, bounds.maxX - 4 - x - (first ? 0 : joined ? 14 : 17))
            guard room > (pct == nil ? 24 : gaugeWidth + 6 + width(value, valueFont)) else { return }
            if joined && !first {
                x += 14
            } else if !first {
                c.setFillColor(CGColor(gray: 1, alpha: 0.15))
                c.fill(CGRect(x: x + 8, y: bounds.minY + 5, width: 1, height: bounds.height - 10))
                x += 17
            }
            first = false
            let vx = x + (pct == nil ? 0 : gaugeWidth + 6)
            text(label, labelFont, NSColor(white: 1, alpha: 0.45), at: NSPoint(x: x, y: bounds.minY + 1), maxWidth: room)
            if let pct { gauge(c, x: x, y: bounds.minY + 18, pct: pct, width: gaugeWidth) }
            text(value, valueFont, .white, at: NSPoint(x: vx, y: bounds.minY + 13), maxWidth: room - (vx - x))
            x += min(room, ceil(max(width(label, labelFont), vx - x + width(value, valueFont))))
        }

        if !d.model.isEmpty {
            chip(d.effort.isEmpty ? "MODEL" : "MODEL · \(d.effort.uppercased())", d.modelName, maxWidth: 124)
        }
        if d.contextTokens > 0 {
            if let limit = l?.contextLimit ?? ModelCatalog.shared.contextWindow(for: d.model) {
                chip("CONTEXT", "\(compactTokens(d.contextTokens))/\(compactTokens(limit))",
                     gauge: Double(d.contextTokens) / Double(limit))
            } else {
                chip("CONTEXT", compactTokens(d.contextTokens))
            }
        }

        func limit(_ w: RateWindow, joined: Bool) {
            let label = "\(w.label) ↻\(resetIn(w.resetsAt))"
            let value = "\(Int(w.usedPercent.rounded()))%"
            let bar = max(44, ceil(width(label, labelFont) - width(value, valueFont)) - 6)
            chip(label, value, gauge: w.usedPercent / 100, gaugeWidth: bar, joined: joined)
        }
        if let p = l?.primary { limit(p, joined: false) }
        if let s = l?.secondary { limit(s, joined: l?.primary != nil) }
        if !d.project.isEmpty { chip("PROJECT", d.project + (d.branch.isEmpty ? "" : " (\(d.branch))")) }
    }

    private static func width(_ s: String, _ f: NSFont) -> CGFloat {
        NSAttributedString(string: s, attributes: [.font: f]).size().width
    }

    private static func resetIn(_ epoch: Double) -> String {
        let m = Int(max(0, epoch - Date().timeIntervalSince1970) / 60)
        if m >= 24 * 60 { return "\(m / 1440)d\(m % 1440 / 60)h" }
        return m >= 60 ? "\(m / 60)h\(m % 60)m" : "\(m)m"
    }

    static func gauge(_ c: CGContext, x: CGFloat, y: CGFloat, pct: Double, width w: CGFloat = 32) {
        let h: CGFloat = 6
        c.setFillColor(CGColor(gray: 1, alpha: 0.18))
        c.fill(CGRect(x: x, y: y, width: w, height: h))
        let p = min(1, max(0, pct))
        let color: CGColor = p < 0.6 ? CGColor(srgbRed: 0.55, green: 0.82, blue: 0.49, alpha: 1)
            : p < 0.85 ? CGColor(srgbRed: 0.95, green: 0.76, blue: 0.31, alpha: 1)
            : CGColor(srgbRed: 0.91, green: 0.40, blue: 0.36, alpha: 1)
        c.setFillColor(color)
        c.fill(CGRect(x: x, y: y, width: max(1, w * CGFloat(p)), height: h))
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
