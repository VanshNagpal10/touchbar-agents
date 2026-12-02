import Cocoa
import QuartzCore

/// Monitors local Claude Code sessions via `~/.claude/claudebar/` hooks & statusline JSON,
/// `~/.claude/sessions/*.json`, and incremental `.jsonl` project transcripts.
final class ClaudeMonitor {
    struct SessionState {
        var id: String = ""
        var state: String = ""          // "idle" | "working" | "waiting" | "done"
        var since: Double = 0
        var workStart: Double = 0
        var updated: Double = 0
        var tool: String = ""
        var toolDetail: String = ""
        var diffAdded: Int = 0
        var diffRemoved: Int = 0
        var model: String = ""
        var effort: String = ""
        var contextTokens: Int = 0
        var lastReply: Date?
        var project: String = ""
        var branch: String = ""
        var cwd: String = ""
        var bundleId: String = ""
        var pids: [pid_t] = []
        var limits = Limits()
    }

    static let claudeHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    static let barDir = claudeHome.appendingPathComponent("claudebar")
    static let sessionsDir = barDir.appendingPathComponent("sessions")
    static let metaDir = barDir.appendingPathComponent("meta")
    static let statusDir = barDir.appendingPathComponent("status")
    static let cliSessionsDir = claudeHome.appendingPathComponent("sessions")

    private(set) var sessions: [SessionState] = []
    private var lastPoll = 0.0
    private var transcriptOffsets: [String: UInt64] = [:]
    private var transcriptTails: [String: Data] = [:]
    private var transcriptCache: [String: TranscriptInfo] = [:]

    private struct TranscriptInfo {
        var model = ""
        var effort = ""
        var contextTokens = 0
        var lastReply: Date?
        var toolDetail = ""
        var diffAdded = 0
        var diffRemoved = 0
    }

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

    func tick() {
        let now = CACurrentMediaTime()
        guard now - lastPoll >= 0.4 else { return }
        lastPoll = now

        let fm = FileManager.default
        let wallNow = Date().timeIntervalSince1970
        var byId: [String: SessionState] = [:]

        // 1. Read hook-written session files (`~/.claude/claudebar/sessions/<id>`)
        if let files = try? fm.contentsOfDirectory(atPath: Self.sessionsDir.path) {
            for f in files where !f.hasPrefix(".") {
                let url = Self.sessionsDir.appendingPathComponent(f)
                guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let lines = raw.components(separatedBy: "\n")
                let first = (lines.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = first.split(separator: " ", maxSplits: 4).map(String.init)
                guard parts.count >= 4,
                      let since = Double(parts[1]),
                      let ws = Double(parts[2]),
                      let up = Double(parts[3]) else { continue }
                if wallNow - up > 12 * 3600 {
                    try? fm.removeItem(at: url)
                    continue
                }
                var st = SessionState(
                    id: f,
                    state: parts[0],
                    since: since,
                    workStart: ws,
                    updated: up,
                    tool: parts.count > 4 ? parts[4] : "",
                    toolDetail: lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                )
                enrichFromMetaAndTranscript(&st)
                byId[f] = st
            }
        }

        // 2. Fallback: pick up live PID-tracked Claude sessions (`~/.claude/sessions/*.json`) if hooks didn't write
        if let pidFiles = try? fm.contentsOfDirectory(atPath: Self.cliSessionsDir.path) {
            for f in pidFiles where f.hasSuffix(".json") {
                let url = Self.cliSessionsDir.appendingPathComponent(f)
                guard let data = try? Data(contentsOf: url),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let sid = obj["sessionId"] as? String, !sid.isEmpty else { continue }
                if let pid = obj["pid"] as? Int, pid > 0, kill(pid_t(pid), 0) != 0 { continue }
                if byId[sid] != nil { continue }

                let cwd = obj["cwd"] as? String ?? ""
                let startedMs = (obj["startedAt"] as? NSNumber)?.doubleValue ?? 0
                let started = startedMs > 1_000_000_000_000 ? startedMs / 1000.0 : startedMs
                var st = SessionState(
                    id: sid,
                    state: "idle",
                    since: started > 0 ? started : wallNow,
                    workStart: started,
                    updated: started > 0 ? started : wallNow,
                    project: cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent,
                    cwd: cwd,
                    pids: (obj["pid"] as? Int).map { [pid_t($0)] } ?? []
                )
                enrichFromMetaAndTranscript(&st)
                if let r = st.lastReply { st.updated = max(st.updated, r.timeIntervalSince1970) }
                byId[sid] = st
            }
        }

        sessions = Array(byId.values)
    }

    private func enrichFromMetaAndTranscript(_ st: inout SessionState) {
        let metaURL = Self.metaDir.appendingPathComponent(st.id)
        let lines = (try? String(contentsOf: metaURL, encoding: .utf8))?.components(separatedBy: "\n") ?? []
        var transcriptPath = lines.first ?? ""
        if lines.count > 1, !lines[1].isEmpty, st.cwd.isEmpty { st.cwd = lines[1] }
        if lines.count > 2, !lines[2].isEmpty { st.bundleId = lines[2] }
        if lines.count > 3, !lines[3].isEmpty {
            st.pids = lines[3].split(separator: " ").compactMap { pid_t($0) }
        }
        if lines.count > 4, !lines[4].isEmpty { st.project = lines[4] }
        if lines.count > 5, !lines[5].isEmpty { st.branch = lines[5] }
        if st.project.isEmpty && !st.cwd.isEmpty {
            st.project = (st.cwd as NSString).lastPathComponent
        }

        if transcriptPath.isEmpty && !st.cwd.isEmpty {
            transcriptPath = Self.defaultTranscriptPath(cwd: st.cwd, sessionId: st.id)
        }
        if !transcriptPath.isEmpty, let info = readTranscript(path: transcriptPath) {
            st.model = info.model
            st.effort = info.effort
            st.contextTokens = info.contextTokens
            st.lastReply = info.lastReply
            if st.toolDetail.isEmpty { st.toolDetail = info.toolDetail }
            st.diffAdded = info.diffAdded
            st.diffRemoved = info.diffRemoved
        }
        st.limits = readStatusLimits(sessionId: st.id, lastReply: st.lastReply, model: st.model)
    }

    private static func defaultTranscriptPath(cwd: String, sessionId: String) -> String {
        let encoded = cwd.replacingOccurrences(of: "/", with: "-")
        let cand = claudeHome.appendingPathComponent("projects/\(encoded)/\(sessionId).jsonl").path
        return FileManager.default.fileExists(atPath: cand) ? cand : ""
    }

    private func readTranscript(path: String) -> TranscriptInfo? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var info = transcriptCache[path] ?? TranscriptInfo()
        let size = (try? fh.seekToEnd()) ?? 0
        var offset = transcriptOffsets[path] ?? 0
        if size < offset {
            offset = 0
            info = TranscriptInfo()
            transcriptTails[path] = Data()
        }
        if size > offset {
            try? fh.seek(toOffset: offset)
            let chunk = fh.readDataToEndOfFile()
            offset += UInt64(chunk.count)
            let prevTail = transcriptTails[path] ?? Data()
            var lines = (prevTail + chunk).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            transcriptTails[path] = Data(lines.removeLast())
            for line in lines where !line.isEmpty { applyTranscriptLine(Data(line), to: &info) }
            transcriptOffsets[path] = offset
            transcriptCache[path] = info
        }
        return info
    }

    private func applyTranscriptLine(_ line: Data, to info: inout TranscriptInfo) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if (obj["isSidechain"] as? Bool) == true { return }
        let type = obj["type"] as? String ?? ""
        if obj["subtype"] as? String == "compact_boundary" {
            info.contextTokens = 0
        }
        if type == "user" {
            // Reset per-turn diff/tool counters on genuine user messages (not tool results)
            if let msg = obj["message"] as? [String: Any], msg["content"] is String {
                info.diffAdded = 0
                info.diffRemoved = 0
                info.toolDetail = ""
            }
            return
        }
        guard type == "assistant", let msg = obj["message"] as? [String: Any],
              let model = msg["model"] as? String, model != "<synthetic>" else { return }
        info.model = model
        info.effort = obj["effort"] as? String ?? info.effort
        if let ts = obj["timestamp"] as? String {
            info.lastReply = isoFrac.date(from: ts) ?? isoPlain.date(from: ts)
        }
        if let u = msg["usage"] as? [String: Any] {
            let n = { (k: String) in (u[k] as? Int) ?? 0 }
            let ctx = n("input_tokens") + n("cache_read_input_tokens") + n("cache_creation_input_tokens")
            if ctx > 0 { info.contextTokens = ctx }
        }
        if let blocks = msg["content"] as? [[String: Any]] {
            for blk in blocks where (blk["type"] as? String) == "tool_use" {
                let name = blk["name"] as? String ?? ""
                let input = blk["input"] as? [String: Any] ?? [:]
                switch name {
                case "Edit", "MultiEdit", "Write", "NotebookEdit":
                    let p = (input["file_path"] as? String) ?? (input["path"] as? String) ?? ""
                    info.toolDetail = p.isEmpty ? "Editing files" : "Editing \((p as NSString).lastPathComponent)"
                    if let old = input["old_string"] as? String, !old.isEmpty {
                        info.diffRemoved += old.split(separator: "\n", omittingEmptySubsequences: false).count
                    }
                    if let rep = (input["new_string"] as? String) ?? (input["content"] as? String), !rep.isEmpty {
                        info.diffAdded += rep.split(separator: "\n", omittingEmptySubsequences: false).count
                    }
                case "Read":
                    let p = (input["file_path"] as? String) ?? ""
                    info.toolDetail = p.isEmpty ? "Reading files" : "Reading \((p as NSString).lastPathComponent)"
                case "Bash":
                    let cmd = (input["command"] as? String) ?? ""
                    info.toolDetail = cmd.isEmpty ? "Running command" : TranscriptReader.summarizeCommand(cmd)
                case "Grep", "Glob":
                    let pat = (input["pattern"] as? String) ?? ""
                    info.toolDetail = pat.isEmpty ? "Searching code" : "Searching \(pat.prefix(16))"
                default:
                    break
                }
            }
        }
    }

    private func readStatusLimits(sessionId: String, lastReply: Date?, model: String) -> Limits {
        var l = Limits()
        let url = Self.statusDir.appendingPathComponent("\(sessionId).json")
        guard let reply = lastReply,
              let saved = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              saved > reply.addingTimeInterval(-10),
              let data = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return l }

        if let w = o["context_window"] as? [String: Any], !(w["current_usage"] is NSNull),
           let id = (o["model"] as? [String: Any])?["id"] as? String,
           Self.baseModel(id) == Self.baseModel(model) {
            l.contextLimit = (w["context_window_size"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        }
        if saved >= reply, Date().timeIntervalSince(reply) <= Limits.freshFor,
           let rl = o["rate_limits"] as? [String: Any] {
            func parseWin(_ key: String, label: String) -> RateWindow? {
                guard let w = rl[key] as? [String: Any],
                      let used = (w["used_percentage"] as? NSNumber)?.doubleValue,
                      let reset = (w["resets_at"] as? NSNumber)?.doubleValue,
                      reset > Date().timeIntervalSince1970 else { return nil }
                return RateWindow(label: label, usedPercent: used, resetsAt: reset)
            }
            l.primary = parseWin("five_hour", label: "5 HOURS")
            l.secondary = parseWin("seven_day", label: "WEEK")
        }
        return l
    }

    func focusTargetApp(for sessionId: String?) -> NSRunningApplication? {
        let s = sessions.first(where: { $0.id == sessionId }) ?? sessions.max(by: { $0.updated < $1.updated })
        if let s {
            if let livePid = s.pids.first(where: { kill($0, 0) == 0 }),
               let gui = Self.guiApp(above: livePid) {
                return gui
            }
            if !s.bundleId.isEmpty,
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: s.bundleId).first {
                return app
            }
        }
        let candidates = [
            "com.anthropic.claudefordesktop",
            "com.googlecode.iterm2",
            "com.mitchellh.ghostty",
            "dev.warp.Warp-Stable",
            "net.kovidgoyal.kitty",
            "org.alacritty",
            "com.microsoft.VSCode",
            "com.todesktop.230313mzl4w4u92",
            "com.apple.Terminal",
        ]
        return candidates.compactMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }.first
    }

    func openNewSession() {
        let target = focusTargetApp(for: nil)
        if let desktop = NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").first,
           target?.bundleIdentifier == desktop.bundleIdentifier {
            if #available(macOS 14.0, *) {
                desktop.activate(options: [.activateAllWindows])
            } else {
                desktop.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
            }
            return
        }
        // Launch `claude` in Terminal (cd'd to the latest Claude project if available)
        let cwd = sessions.max(by: { $0.updated < $1.updated })?.cwd ?? ""
        let escapedCwd = cwd.replacingOccurrences(of: "'", with: "'\\''")
        let cmd = cwd.isEmpty ? "claude" : "cd '\(escapedCwd)' && claude"
        let script = """
        tell application "Terminal"
            activate
            do script "\(cmd.replacingOccurrences(of: "\"", with: "\\\""))"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var err: NSDictionary?
            appleScript.executeAndReturnError(&err)
            if err == nil { return }
        }
        if let target {
            if #available(macOS 14.0, *) {
                target.activate(options: [.activateAllWindows])
            } else {
                target.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
            }
        }
    }

    private static func guiApp(above pid: pid_t) -> NSRunningApplication? {
        var p = pid
        for _ in 0..<20 where p > 1 {
            if let app = NSRunningApplication(processIdentifier: p), app.activationPolicy == .regular { return app }
            p = parentPid(p)
        }
        return nil
    }

    private static func parentPid(_ pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    static func baseModel(_ id: String) -> String {
        id.replacingOccurrences(of: "[1m]", with: "")
            .replacingOccurrences(of: "[-@][0-9]{8}$", with: "", options: .regularExpression)
    }

    static func prettyModel(_ id: String) -> String {
        guard !id.isEmpty else { return "" }
        if id.hasPrefix("claude-") {
            let parts = baseModel(id).dropFirst(7).split(separator: "-").map(String.init)
            let isNum: (String) -> Bool = { p in p.allSatisfy { $0.isNumber || $0 == "." } }
            guard let family = parts.first(where: { !isNum($0) }) else { return id }
            let ver = parts.filter { isNum($0) && $0.count <= 3 }.joined(separator: ".")
            return family.prefix(1).uppercased() + family.dropFirst() + (ver.isEmpty ? "" : " " + ver)
        }
        return ModelCatalog.formatSlug(id)
    }
}
