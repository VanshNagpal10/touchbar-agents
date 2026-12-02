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
    static let defaultSettingsURL = claudeHome.appendingPathComponent("settings.json")
    static let defaultHistoryURL = claudeHome.appendingPathComponent("history.jsonl")
    static let effortCycle = ["low", "medium", "high", "xhigh"]
    static let modelAliases: [(id: String, label: String)] = [
        ("opus", "Opus"),
        ("sonnet", "Sonnet"),
        ("haiku", "Haiku"),
    ]

    private struct HistoryEntry {
        let id: String
        let title: String
        let project: String
        let cwd: String
        let updatedAt: Double
    }

    private let settingsURL: URL
    private let historyURL: URL
    private(set) var sessions: [SessionState] = []

    init(
        settingsURL: URL = ClaudeMonitor.defaultSettingsURL,
        historyURL: URL = ClaudeMonitor.defaultHistoryURL
    ) {
        self.settingsURL = settingsURL
        self.historyURL = historyURL
    }
    private(set) var configuredModel = ""
    private(set) var configuredEffort = ""
    private(set) var settingsMTime: Date?
    private var lastPoll = 0.0
    private var lastSettingsCheck = 0.0
    private var lastHistoryCheck = 0.0
    private var historySignature = ""
    private var cachedHistory: [HistoryEntry] = []
    private var optimisticModel: (value: String, until: Double)?
    private var optimisticEffort: (value: String, until: Double)?
    private var writeSeq = 0
    private var modelWriteSeq = 0
    private let settingsQueue = DispatchQueue(label: "com.touchbaragents.claude-settings")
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

        refreshSettingsIfNeeded(now: now)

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
        let statusMeta = readStatusMeta(sessionId: st.id, lastReply: st.lastReply, model: st.model)
        if st.model.isEmpty, !statusMeta.model.isEmpty { st.model = statusMeta.model }
        if st.effort.isEmpty, !statusMeta.effort.isEmpty { st.effort = statusMeta.effort }
        st.limits = statusMeta.limits
    }

    func refreshSettingsIfNeeded(now: Double = CACurrentMediaTime(), force: Bool = false) {
        guard force || now - lastSettingsCheck >= 1.0 else { return }
        lastSettingsCheck = now
        let mtime = (try? FileManager.default.attributesOfItem(atPath: settingsURL.path))?[.modificationDate] as? Date
        guard force || mtime != settingsMTime else { return }
        settingsMTime = mtime
        guard let data = try? Data(contentsOf: settingsURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        configuredModel = (obj["model"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        configuredEffort = (obj["effortLevel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func effectiveModelAndEffort(for session: SessionState?) -> (model: String, effort: String) {
        let now = CACurrentMediaTime()
        refreshSettingsIfNeeded(now: now)

        let rawModel: String
        if let optM = optimisticModel, now < optM.until {
            rawModel = optM.value
        } else if let mtime = settingsMTime, !configuredModel.isEmpty,
                  session?.lastReply == nil || mtime >= session!.lastReply! {
            rawModel = configuredModel
        } else if let sm = session?.model, !sm.isEmpty {
            rawModel = sm
        } else {
            rawModel = configuredModel
        }
        let model = rawModel.isEmpty ? "" : Self.prettyModel(rawModel)

        let effort: String
        if let opt = optimisticEffort, now < opt.until {
            effort = opt.value
        } else if let mtime = settingsMTime, !configuredEffort.isEmpty,
                  session?.lastReply == nil || mtime >= session!.lastReply! {
            effort = configuredEffort
        } else if let se = session?.effort, !se.isEmpty {
            effort = se
        } else {
            effort = configuredEffort
        }
        return (model, effort)
    }

    func availableModelOptions(activeModel: String) -> [(id: String, label: String, isActive: Bool)] {
        refreshSettingsIfNeeded(now: CACurrentMediaTime())
        let activeLower = activeModel.lowercased()
        let configLower = (optimisticModel.flatMap { CACurrentMediaTime() < $0.until ? $0.value : nil } ?? configuredModel).lowercased()
        var out: [(id: String, label: String, isActive: Bool)] = []
        var matchedAny = false

        for item in Self.modelAliases {
            let isMatch = configLower == item.id || activeLower.contains(item.id)
            if isMatch { matchedAny = true }
            out.append((id: item.id, label: item.label, isActive: isMatch))
        }
        if !matchedAny, !activeModel.isEmpty {
            out.insert((id: configLower.isEmpty ? activeModel : configLower, label: Self.prettyModel(activeModel), isActive: true), at: 0)
        }
        return out
    }

    func selectModel(_ modelId: String, completion: @escaping (Result<String, Error>) -> Void) {
        let now = CACurrentMediaTime()
        optimisticModel = (modelId, now + 6.0)
        modelWriteSeq += 1
        let seq = modelWriteSeq
        writeSettingsKey("model", value: modelId) { [weak self] result in
            guard let self, seq == self.modelWriteSeq else { return }
            self.optimisticModel = nil
            self.refreshSettingsIfNeeded(now: CACurrentMediaTime(), force: true)
            completion(result)
        }
    }

    func cycleEffort(currentEffort: String, completion: @escaping (Result<String, Error>) -> Void) {
        refreshSettingsIfNeeded(now: CACurrentMediaTime(), force: true)
        let cur = (!currentEffort.isEmpty ? currentEffort : configuredEffort).lowercased()
        let next: String
        if let idx = Self.effortCycle.firstIndex(of: cur) {
            next = Self.effortCycle[(idx + 1) % Self.effortCycle.count]
        } else {
            next = cur == "low" ? "medium" : "low"
        }

        optimisticEffort = (next, CACurrentMediaTime() + 6.0)
        writeSeq += 1
        let seq = writeSeq
        writeSettingsKey("effortLevel", value: next) { [weak self] result in
            guard let self, seq == self.writeSeq else { return }
            self.optimisticEffort = nil
            self.refreshSettingsIfNeeded(now: CACurrentMediaTime(), force: true)
            completion(result)
        }
    }

    private func writeSettingsKey(_ key: String, value: String, completion: @escaping (Result<String, Error>) -> Void) {
        let url = settingsURL
        settingsQueue.async {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                var obj: [String: Any] = [:]
                if fm.fileExists(atPath: url.path) {
                    let existing = try Data(contentsOf: url)
                    guard let parsed = try JSONSerialization.jsonObject(with: existing) as? [String: Any] else {
                        throw NSError(domain: "ClaudeSettings", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid settings.json"])
                    }
                    obj = parsed
                }
                obj[key] = value
                var outData = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                outData.append(0x0A)
                try outData.write(to: url, options: .atomic)
                DispatchQueue.main.async { completion(.success(value)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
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
        if let eff = (obj["perTurnEffort"] as? String) ?? (obj["effort"] as? String), !eff.isEmpty {
            info.effort = eff
        }
        guard type == "assistant", let msg = obj["message"] as? [String: Any],
              let model = msg["model"] as? String, model != "<synthetic>" else { return }
        info.model = model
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

    private func readStatusMeta(sessionId: String, lastReply: Date?, model: String) -> (limits: Limits, model: String, effort: String) {
        var l = Limits()
        var statusModel = ""
        var statusEffort = ""
        let url = Self.statusDir.appendingPathComponent("\(sessionId).json")
        guard let saved = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              let data = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (l, statusModel, statusEffort) }

        if let mObj = o["model"] as? [String: Any] {
            statusModel = (mObj["display_name"] as? String) ?? (mObj["id"] as? String) ?? ""
        } else if let mStr = o["model"] as? String {
            statusModel = mStr
        }
        if let eObj = o["effort"] as? [String: Any], let lvl = eObj["level"] as? String {
            statusEffort = lvl
        } else if let eStr = o["effort"] as? String {
            statusEffort = eStr
        }

        guard let reply = lastReply, saved > reply.addingTimeInterval(-10) else {
            return (l, statusModel, statusEffort)
        }

        let effectiveModel = model.isEmpty ? statusModel : model
        if let w = o["context_window"] as? [String: Any], !(w["current_usage"] is NSNull),
           let id = (o["model"] as? [String: Any])?["id"] as? String,
           !effectiveModel.isEmpty,
           Self.baseModel(id) == Self.baseModel(effectiveModel) {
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
        return (l, statusModel, statusEffort)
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
        openSession(prompt: nil)
    }

    func openPreset(prompt: String) {
        openSession(prompt: prompt.isEmpty ? nil : prompt)
    }

    func recentChats(activeId: String?, limit: Int = 8) -> [RecentChat] {
        refreshHistoryIfNeeded()
        var merged: [String: RecentChat] = [:]

        for h in cachedHistory {
            merged[h.id] = RecentChat(
                id: h.id,
                agent: .claude,
                title: h.title,
                exactMatchTitle: "",
                project: h.project,
                cwd: h.cwd,
                projectId: "",
                updatedAt: h.updatedAt,
                liveState: "",
                isCurrent: h.id == activeId
            )
        }

        for s in sessions {
            if Self.isInternalProbePath(s.cwd), !merged.isEmpty { continue }
            let proj = s.project.isEmpty ? (s.cwd as NSString).lastPathComponent : s.project
            let existing = merged[s.id]
            let fallbackTitle = proj.isEmpty ? "Claude Session" : "\(proj) session"
            let title = existing?.title ?? (s.toolDetail.isEmpty ? fallbackTitle : s.toolDetail)
            merged[s.id] = RecentChat(
                id: s.id,
                agent: .claude,
                title: title,
                exactMatchTitle: "",
                project: existing?.project.isEmpty == false ? existing!.project : proj,
                cwd: existing?.cwd.isEmpty == false ? existing!.cwd : s.cwd,
                projectId: "",
                updatedAt: max(existing?.updatedAt ?? 0, s.updated),
                liveState: s.state,
                isCurrent: s.id == activeId
            )
        }

        return merged.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(limit)
            .map { $0 }
    }

    func openChat(_ chat: RecentChat) {
        if chat.id.hasPrefix("local_") {
            var comps = URLComponents()
            comps.scheme = "claude"
            comps.host = "code"
            comps.path = "/continue"
            comps.queryItems = [URLQueryItem(name: "session", value: chat.id)]
            if let url = comps.url, NSWorkspace.shared.open(url) {
                return
            }
        }

        if let live = sessions.first(where: { $0.id == chat.id }),
           live.pids.contains(where: { kill($0, 0) == 0 }),
           let app = focusTargetApp(for: chat.id) {
            activateApplication(app)
            return
        }

        let cmd = "claude --resume \(Self.shellSingleQuote(chat.id))"
        launchInTerminal(cwd: chat.cwd, command: cmd, fallbackTarget: focusTargetApp(for: chat.id))
    }

    private func refreshHistoryIfNeeded(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastHistoryCheck >= 1.5 else { return }
        lastHistoryCheck = now

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: historyURL.path) else {
            cachedHistory = []
            historySignature = ""
            return
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let sig = "\(Int(mtime)):\(size)"
        guard force || sig != historySignature else { return }
        historySignature = sig

        guard let fh = FileHandle(forReadingAtPath: historyURL.path) else { return }
        defer { try? fh.close() }
        let maxRead: UInt64 = 262_144
        let start = size > maxRead ? size - maxRead : 0
        try? fh.seek(toOffset: start)
        let data = fh.readDataToEndOfFile()
        guard var text = String(data: data, encoding: .utf8) else { return }
        if start > 0, let firstNL = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNL)...])
        }

        var grouped: [String: HistoryEntry] = [:]
        var fallbackGrouped: [String: HistoryEntry] = [:]

        for rawLine in text.split(separator: "\n") where !rawLine.isEmpty {
            guard let lineData = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let sid = obj["sessionId"] as? String, !sid.isEmpty else { continue }
            let cwd = (obj["project"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let project = cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent
            let rawTs = (obj["timestamp"] as? NSNumber)?.doubleValue ?? 0
            let updatedAt = rawTs > 1_000_000_000_000 ? rawTs / 1000.0 : rawTs
            let display = RecentChat.cleanTitle(obj["display"] as? String ?? "", fallback: "")

            let targetDict = Self.isInternalProbePath(cwd) ? fallbackGrouped : grouped
            let prev = targetDict[sid]
            let isInformative = Self.isInformativePrompt(display)
            let bestTitle: String
            if isInformative {
                bestTitle = display
            } else if let prevTitle = prev?.title, Self.isInformativePrompt(prevTitle) {
                bestTitle = prevTitle
            } else if !display.isEmpty {
                bestTitle = display
            } else if let prevTitle = prev?.title, !prevTitle.isEmpty {
                bestTitle = prevTitle
            } else {
                bestTitle = project.isEmpty ? "Claude Session" : "\(project) session"
            }

            let entry = HistoryEntry(
                id: sid,
                title: bestTitle,
                project: project,
                cwd: cwd,
                updatedAt: max(prev?.updatedAt ?? 0, updatedAt)
            )
            if Self.isInternalProbePath(cwd) {
                fallbackGrouped[sid] = entry
            } else {
                grouped[sid] = entry
            }
        }

        let source = grouped.isEmpty ? fallbackGrouped : grouped
        cachedHistory = source.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    private static func isInternalProbePath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasPrefix("/private/var/folders/")
            || lower.hasPrefix("/tmp/")
            || lower.contains("claude-probe")
            || lower.contains("t3code-claude-title")
    }

    private static func isInformativePrompt(_ text: String) -> Bool {
        guard text.count >= 3 else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == ".." || trimmed == "." { return false }
        if trimmed.hasPrefix("/") && !trimmed.contains(" ") { return false }
        return true
    }

    private static func shellSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func openSession(prompt: String?) {
        let target = focusTargetApp(for: nil)
        let cwd = sessions.max(by: { $0.updated < $1.updated })?.cwd ?? ""
        if let desktop = NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop").first,
           target?.bundleIdentifier == desktop.bundleIdentifier {
            var comps = URLComponents()
            comps.scheme = "claude"
            comps.host = "code"
            comps.path = "/new"
            var items: [URLQueryItem] = []
            if let prompt, !prompt.isEmpty {
                items.append(URLQueryItem(name: "prompt", value: prompt))
            }
            if !cwd.isEmpty {
                items.append(URLQueryItem(name: "folder", value: cwd))
            }
            if !items.isEmpty { comps.queryItems = items }
            if let url = comps.url, NSWorkspace.shared.open(url) {
                return
            }
            activateApplication(desktop)
            return
        }
        let claudeInvocation: String = {
            guard let prompt, !prompt.isEmpty else { return "claude" }
            return "claude " + Self.shellSingleQuote(prompt)
        }()
        launchInTerminal(cwd: cwd, command: claudeInvocation, fallbackTarget: target)
    }

    private func launchInTerminal(cwd: String, command: String, fallbackTarget: NSRunningApplication?) {
        let cmd = cwd.isEmpty ? command : "cd \(Self.shellSingleQuote(cwd)) && \(command)"
        let script = """
        tell application "Terminal"
            activate
            do script "\(cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))"
        end tell
        """
        if let appleScript = NSAppleScript(source: script) {
            var err: NSDictionary?
            appleScript.executeAndReturnError(&err)
            if err == nil { return }
        }
        if let fallbackTarget {
            activateApplication(fallbackTarget)
        }
    }

    private func activateApplication(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            app.activate(options: [.activateAllWindows])
        } else {
            app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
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
        if id.lowercased().hasPrefix("glm-") {
            return "GLM " + id.dropFirst(4)
        }
        return ModelCatalog.formatSlug(id)
    }
}
