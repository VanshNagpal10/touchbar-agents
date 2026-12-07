import Cocoa
import QuartzCore
import SQLite3
import UserNotifications

// MARK: - Private Touch Bar API (same DFR calls used by Pock / MTMR / Touchbar Claude)

enum PrivateTouchBar {
    private static let dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_NOW)

    static func setControlStripPresence(_ id: NSTouchBarItem.Identifier, _ on: Bool) {
        guard let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return }
        typealias F = @convention(c) (CFString, Bool) -> Void
        unsafeBitCast(sym, to: F.self)(id.rawValue as CFString, on)
    }

    static func showCloseBox(_ on: Bool) {
        guard let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return }
        typealias F = @convention(c) (Bool) -> Void
        unsafeBitCast(sym, to: F.self)(on)
    }

    static func addSystemTrayItem(_ item: NSTouchBarItem) {
        let sel = NSSelectorFromString("addSystemTrayItem:")
        guard let m = class_getClassMethod(NSTouchBarItem.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBarItem) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBarItem.self, sel, item)
    }

    static func present(_ bar: NSTouchBar, trayId: NSTouchBarItem.Identifier) {
        let sel = NSSelectorFromString("presentSystemModalTouchBar:systemTrayItemIdentifier:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar, NSString) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar, trayId.rawValue as NSString)
    }

    static func minimize(_ bar: NSTouchBar) {
        let sel = NSSelectorFromString("minimizeSystemModalTouchBar:")
        guard let m = class_getClassMethod(NSTouchBar.self, sel) else { return }
        typealias F = @convention(c) (AnyClass, Selector, NSTouchBar) -> Void
        unsafeBitCast(method_getImplementation(m), to: F.self)(NSTouchBar.self, sel, bar)
    }
}

// MARK: - Status model (combines Codex hooks + live rollout/SQLite monitoring)

final class StatusModel {
    struct Session {
        var id: String
        var state: String
        var since: Double
        var workStart: Double
        var updated: Double
        var tool: String
        var toolDetail: String = ""
        var diffAdded: Int = 0
        var diffRemoved: Int = 0
    }

    private struct RolloutCandidate {
        var id: String
        var path: String
        var cwd: String
        var branch: String
        var model: String
        var effort: String
        var originator: String
        var source: String
    }

    static let codexHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    static let dir = codexHome.appendingPathComponent("codexbar/sessions")
    static let doneHold: Double = 60
    static let staleWorking: Double = 20 * 60
    static let sessionWindow: Double = 12 * 3600
    static let effortCycle = ["low", "medium", "high", "xhigh"]
    static let availableAlertSounds = ["Auto", "Glass", "Tink", "Pop", "Ping", "Purr", "Submarine"]

    enum AgentPreference: String { case auto, codex, antigravity, claude }

    private(set) var mood: Mood = .idle
    private(set) var activeAgent: AgentKind = .codex
    private(set) var animStart = CACurrentMediaTime()
    private(set) var needsAttention = false
    private(set) var sessions: [Session] = []
    private var codexSessions: [Session] = []
    private let agy = AntigravityMonitor()
    private let claude = ClaudeMonitor()
    private var lastPoll = 0.0
    private var lastDiscovery = 0.0
    private var lastSqliteSignature = ""
    private var candidates: [String: RolloutCandidate] = [:]
    private var rolloutDetails: [String: (path: String, details: SessionDetails)] = [:]
    private var cachedCodexHistory: [(id: String, title: String, project: String, cwd: String, updatedAt: Double)] = []
    private var preview: (mood: Mood, until: Double)?
    private var toast: (text: String, until: Double)?
    var onMoodChange: ((Mood) -> Void)?

    // Codex config & interactive effort state
    private var codexConfigCheck = 0.0
    private var codexConfigMTime: Date?
    private var codexConfiguredModel = ""
    private var codexConfiguredEffort = ""
    private var optimisticCodexModel: (value: String, until: Double)?
    private var optimisticCodexEffort: (value: String, until: Double)?
    private var codexWriteSeq = 0
    private var codexModelsLastFetch = 0.0
    private var codexModelsInFlight = false
    private let codexConfigQueue = DispatchQueue(label: "com.touchbaragents.codex-config")
    private(set) var detailsFeedback: (target: DetailsChipAction, text: String, until: Double, isError: Bool)?

    // Background alert tracking & debouncing
    private let wallLaunchTime = Date().timeIntervalSince1970
    private var alertInitialized = false
    private var prevSessionStates: [String: (state: String, since: Double, lastSeen: Double)] = [:]
    private var alertedEpisodes: [String: Double] = [:]
    private var lastAlertByAgentState: [String: Double] = [:]
    private var activeAlertSound: NSSound?

    var agentPreference: AgentPreference {
        get { AgentPreference(rawValue: UserDefaults.standard.string(forKey: "agentPreference") ?? "auto") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "agentPreference") }
    }

    var alertSoundEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "alertSoundEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "alertSoundEnabled") }
    }

    var alertBannerEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "alertBannerEnabled") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "alertBannerEnabled") }
    }

    var alertOnDone: Bool {
        get { UserDefaults.standard.object(forKey: "alertOnDone") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "alertOnDone") }
    }

    var alertOnWaiting: Bool {
        get { UserDefaults.standard.object(forKey: "alertOnWaiting") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "alertOnWaiting") }
    }

    var alertSoundName: String {
        get { UserDefaults.standard.string(forKey: "alertSoundName") ?? "Auto" }
        set { UserDefaults.standard.set(newValue, forKey: "alertSoundName") }
    }

    func showToast(_ text: String, duration: Double = 2.0) {
        toast = (text, CACurrentMediaTime() + duration)
    }

    func tick() {
        let now = CACurrentMediaTime()
        guard now - lastPoll >= 0.4 else { return }
        lastPoll = now

        refreshCodexConfigIfNeeded(now: now)
        refreshRolloutCandidatesIfNeeded(now: now)
        agy.tick()
        claude.tick()

        let hookSessions = Self.readHookSessions()
        var byId: [String: Session] = [:]
        for s in hookSessions { byId[s.id] = s }

        let wallNow = Date().timeIntervalSince1970
        var latestRolloutDetails: [String: (path: String, details: SessionDetails)] = [:]

        for (cid, cand) in candidates {
            guard let info = reader.details(transcript: cand.path) else { continue }
            if info.isSubagent { continue }
            let sid = info.sessionId.isEmpty ? cid : info.sessionId
            latestRolloutDetails[sid] = (cand.path, info)

            guard !info.liveState.isEmpty, info.liveUpdated > 0, wallNow - info.liveUpdated <= Self.sessionWindow else {
                continue
            }
            let rSess = Session(
                id: sid,
                state: info.liveState,
                since: info.liveSince > 0 ? info.liveSince : info.liveUpdated,
                workStart: info.liveWorkStart > 0 ? info.liveWorkStart : info.liveUpdated,
                updated: info.liveUpdated,
                tool: info.liveTool,
                toolDetail: info.liveToolDetail,
                diffAdded: info.diffAdded,
                diffRemoved: info.diffRemoved
            )
            if var existing = byId[sid] {
                if rSess.updated > existing.updated + 0.8 {
                    byId[sid] = rSess
                } else {
                    if existing.toolDetail.isEmpty { existing.toolDetail = info.liveToolDetail }
                    existing.diffAdded = max(existing.diffAdded, info.diffAdded)
                    existing.diffRemoved = max(existing.diffRemoved, info.diffRemoved)
                    byId[sid] = existing
                }
            } else {
                byId[sid] = rSess
            }
        }
        rolloutDetails = latestRolloutDetails
        codexSessions = Array(byId.values)

        let agySess: [Session] = agy.conversations.map { c in
            Session(
                id: c.id,
                state: c.status,
                since: c.since,
                workStart: c.workStart,
                updated: c.updated,
                tool: c.tool,
                toolDetail: c.toolDetail,
                diffAdded: c.diffAdded,
                diffRemoved: c.diffRemoved
            )
        }

        let claudeSess: [Session] = claude.sessions.map { c in
            Session(
                id: c.id,
                state: c.state,
                since: c.since,
                workStart: c.workStart,
                updated: c.updated,
                tool: c.tool,
                toolDetail: c.toolDetail,
                diffAdded: c.diffAdded,
                diffRemoved: c.diffRemoved
            )
        }

        let candidatesByAgent: [(AgentKind, Mood, [Session])] = [
            (.codex, Self.computeMood(for: codexSessions), codexSessions),
            (.antigravity, Self.computeMood(for: agySess), agySess),
            (.claude, Self.computeMood(for: claudeSess), claudeSess),
        ]

        let chosen: AgentKind
        switch agentPreference {
        case .codex:
            chosen = .codex
        case .antigravity:
            chosen = .antigravity
        case .claude:
            chosen = .claude
        case .auto:
            let waitingAgents = candidatesByAgent.filter { $0.1 == .waiting }
            let workingAgents = candidatesByAgent.filter { $0.1 == .working }
            if let topWait = waitingAgents.max(by: { ($0.2.map(\.updated).max() ?? 0) < ($1.2.map(\.updated).max() ?? 0) }) {
                chosen = topWait.0
            } else if let topWork = workingAgents.max(by: { ($0.2.map(\.updated).max() ?? 0) < ($1.2.map(\.updated).max() ?? 0) }) {
                chosen = topWork.0
            } else {
                let front = NSWorkspace.shared.frontmostApplication
                let bid = front?.bundleIdentifier ?? ""
                if bid == "com.google.antigravity" {
                    chosen = .antigravity
                } else if bid == "com.openai.codex" {
                    chosen = .codex
                } else if bid == "com.anthropic.claudefordesktop" ||
                            (front != nil && !claudeSess.isEmpty &&
                             claude.focusTargetApp(for: nil)?.processIdentifier == front?.processIdentifier) {
                    chosen = .claude
                } else if let latest = candidatesByAgent.max(by: { ($0.2.map(\.updated).max() ?? 0) < ($1.2.map(\.updated).max() ?? 0) }),
                          (latest.2.map(\.updated).max() ?? 0) > 0 {
                    chosen = latest.0
                } else {
                    chosen = .codex
                }
            }
        }

        if chosen != activeAgent {
            activeAgent = chosen
            animStart = CACurrentMediaTime()
            detailCache = nil
        }
        switch activeAgent {
        case .antigravity: sessions = agySess
        case .claude: sessions = claudeSess
        case .codex: sessions = codexSessions
        }

        evaluateAlerts(
            codex: codexSessions,
            antigravity: agySess,
            claude: claudeSess,
            now: now,
            wallNow: wallNow
        )

        var m = computeMood()
        if let p = preview {
            if now < p.until { m = p.mood } else { preview = nil }
        }
        setMood(m)
        if needsAttention && isActiveAgentFrontmost() {
            needsAttention = false
        }
    }

    func clearAttention() {
        needsAttention = false
    }

    func startPreview(_ m: Mood) {
        preview = (m, CACurrentMediaTime() + (m == .done ? 20 : 12))
        mood = m == .idle ? .working : .idle
        lastPoll = 0
        tick()
    }

    private func setMood(_ m: Mood) {
        guard m != mood else { return }
        mood = m
        animStart = CACurrentMediaTime()
        if m == .waiting || m == .done {
            needsAttention = !isActiveAgentFrontmost()
        } else {
            needsAttention = false
        }
        onMoodChange?(m)
    }

    private static func readHookSessions() -> [Session] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        let now = Date().timeIntervalSince1970
        var out: [Session] = []
        for f in files where !f.hasPrefix(".") {
            let url = dir.appendingPathComponent(f)
            guard let s = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let lines = s.components(separatedBy: "\n")
            let first = (lines.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = first.split(separator: " ", maxSplits: 4).map(String.init)
            guard parts.count >= 4, let since = Double(parts[1]), let ws = Double(parts[2]), let up = Double(parts[3]) else { continue }
            if now - up > sessionWindow { try? fm.removeItem(at: url); continue }
            let detail = lines.count > 1 ? lines[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            out.append(Session(id: f, state: parts[0], since: since, workStart: ws, updated: up, tool: parts.count > 4 ? parts[4] : "", toolDetail: detail))
        }
        return out
    }

    private func refreshRolloutCandidatesIfNeeded(now: Double) {
        let fm = FileManager.default
        let dbURL = Self.codexHome.appendingPathComponent("state_5.sqlite")
        let walURL = Self.codexHome.appendingPathComponent("state_5.sqlite-wal")
        let locksDir = Self.codexHome.appendingPathComponent("thread-writer-locks")

        let mtimeStr: (String) -> String = { p in
            guard let attrs = try? fm.attributesOfItem(atPath: p) else { return "0" }
            let d = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return "\(Int(d)):\(sz)"
        }
        let sig = "\(mtimeStr(dbURL.path))|\(mtimeStr(walURL.path))|\(mtimeStr(locksDir.path))"
        guard sig != lastSqliteSignature || now - lastDiscovery >= 2.0 else { return }
        lastSqliteSignature = sig
        lastDiscovery = now

        var found: [String: RolloutCandidate] = [:]

        // 1. Read active/recent threads and currently open locked threads from state_5.sqlite
        var db: OpaquePointer?
        if sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
            defer { sqlite3_close(db) }
            let cutoff = Int64(Date().timeIntervalSince1970 - Self.sessionWindow)
            let sql = """
            SELECT id, rollout_path, cwd, git_branch, model, reasoning_effort, originator, source
            FROM threads
            WHERE archived = 0 AND rollout_path != '' AND source NOT LIKE '%subagent%' AND updated_at >= ?
            ORDER BY updated_at DESC LIMIT 16
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                sqlite3_bind_int64(stmt, 1, cutoff)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let cand = Self.candidate(from: stmt)
                    if !cand.id.isEmpty, fm.fileExists(atPath: cand.path) {
                        found[cand.id] = cand
                    }
                }
                sqlite3_finalize(stmt)
            }

            if let locks = try? fm.contentsOfDirectory(atPath: locksDir.path) {
                for name in locks where name.hasSuffix(".lock") && !name.hasPrefix(".") {
                    let tid = String(name.dropLast(5))
                    guard found[tid] == nil else { continue }
                    let q = """
                    SELECT id, rollout_path, cwd, git_branch, model, reasoning_effort, originator, source
                    FROM threads WHERE id = ? AND rollout_path != '' AND source NOT LIKE '%subagent%' LIMIT 1
                    """
                    var lstmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, q, -1, &lstmt, nil) == SQLITE_OK, let lstmt {
                        sqlite3_bind_text(lstmt, 1, tid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                        if sqlite3_step(lstmt) == SQLITE_ROW {
                            let cand = Self.candidate(from: lstmt)
                            if !cand.id.isEmpty, fm.fileExists(atPath: cand.path) {
                                found[cand.id] = cand
                            }
                        }
                        sqlite3_finalize(lstmt)
                    }
                }
            }

            let hSql = """
            SELECT id, COALESCE(NULLIF(name, ''), NULLIF(title, ''), NULLIF(first_user_message, ''), preview, ''), cwd, updated_at
            FROM threads
            WHERE archived = 0 AND source NOT LIKE '%subagent%'
            ORDER BY updated_at DESC
            LIMIT 12
            """
            var hstmt: OpaquePointer?
            if sqlite3_prepare_v2(db, hSql, -1, &hstmt, nil) == SQLITE_OK, let hstmt {
                var historyRows: [(id: String, title: String, project: String, cwd: String, updatedAt: Double)] = []
                while sqlite3_step(hstmt) == SQLITE_ROW {
                    let str: (Int32) -> String = { idx in
                        guard let p = sqlite3_column_text(hstmt, idx) else { return "" }
                        return String(cString: p)
                    }
                    let id = str(0)
                    guard !id.isEmpty else { continue }
                    let rawTitle = str(1)
                    let cwd = str(2)
                    let updatedAt = Double(sqlite3_column_int64(hstmt, 3))
                    let project = cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent
                    let fallback = project.isEmpty ? "Codex Thread" : "\(project) thread"
                    let title = RecentChat.cleanTitle(rawTitle, fallback: fallback)
                    historyRows.append((id: id, title: title, project: project, cwd: cwd, updatedAt: updatedAt))
                }
                sqlite3_finalize(hstmt)
                cachedCodexHistory = historyRows
            }
        }

        // 2. Also pick up newly created rollout files in today/yesterday folders before SQLite commits
        let sessionsRoot = Self.codexHome.appendingPathComponent("sessions")
        let cal = Calendar.current
        let wallCutoff = Date().addingTimeInterval(-Self.sessionWindow)
        for dayOffset in 0...1 {
            guard let date = cal.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            guard let y = comps.year, let m = comps.month, let d = comps.day else { continue }
            let dayDir = sessionsRoot.appendingPathComponent(String(format: "%04d/%02d/%02d", y, m, d))
            guard let files = try? fm.contentsOfDirectory(atPath: dayDir.path) else { continue }
            for file in files where file.hasSuffix(".jsonl") {
                let full = dayDir.appendingPathComponent(file).path
                if found.values.contains(where: { $0.path == full }) { continue }
                guard let attrs = try? fm.attributesOfItem(atPath: full),
                      let mod = attrs[.modificationDate] as? Date, mod >= wallCutoff else { continue }
                let sid = Self.extractSessionId(fromFilename: file)
                if found[sid] == nil {
                    found[sid] = RolloutCandidate(id: sid, path: full, cwd: "", branch: "", model: "", effort: "", originator: "", source: "")
                }
            }
        }

        candidates = found
    }

    private static func candidate(from stmt: OpaquePointer) -> RolloutCandidate {
        let str: (Int32) -> String = { idx in
            guard let p = sqlite3_column_text(stmt, idx) else { return "" }
            return String(cString: p)
        }
        return RolloutCandidate(
            id: str(0),
            path: str(1),
            cwd: str(2),
            branch: str(3),
            model: str(4),
            effort: str(5),
            originator: str(6),
            source: str(7)
        )
    }

    private static func extractSessionId(fromFilename name: String) -> String {
        let stem = name.hasSuffix(".jsonl") ? String(name.dropLast(6)) : name
        // Format: rollout-YYYY-MM-DDTHH-MM-SS-<uuid>
        if stem.count > 36 {
            let suffix = String(stem.suffix(36))
            if suffix.split(separator: "-").count == 5 { return suffix }
        }
        return stem
    }

    var working: [Session] {
        let now = Date().timeIntervalSince1970
        return sessions.filter { $0.state == "working" && now - $0.updated < Self.staleWorking }
    }
    var waiting: [Session] { sessions.filter { $0.state == "waiting" } }
    var done: [Session] {
        let now = Date().timeIntervalSince1970
        return sessions.filter { $0.state == "done" && now - $0.since < Self.doneHold }
    }

    private func computeMood() -> Mood {
        Self.computeMood(for: sessions)
    }

    private static func computeMood(for list: [Session]) -> Mood {
        let now = Date().timeIntervalSince1970
        if list.contains(where: { $0.state == "waiting" }) { return .waiting }
        if list.contains(where: { $0.state == "working" && now - $0.updated < staleWorking }) { return .working }
        if list.contains(where: { $0.state == "done" && now - $0.since < doneHold }) { return .done }
        return .idle
    }

    // MARK: Details (shown when you hold the pet or pick Show Session Details)

    private let reader = TranscriptReader()
    private var rolloutCache: [String: String] = [:]
    private var detailCache: (at: Double, sid: String?, details: SessionDetails?, limits: Limits?)?

    var focusSession: Session? {
        let group: [Session]
        switch mood {
        case .waiting: group = waiting
        case .working: group = working
        case .done: group = done
        case .idle: group = sessions
        }
        return (group.isEmpty ? sessions : group).max { $0.updated < $1.updated }
    }

    func detailInfo() -> (SessionDetails?, Limits?) {
        let now = CACurrentMediaTime()
        if activeAgent == .claude {
            let sid = focusSession?.id ?? claude.sessions.max(by: { $0.updated < $1.updated })?.id
            if let c = detailCache, now - c.at < 0.8, c.sid == sid { return (c.details, c.limits) }
            let cs = claude.sessions.first(where: { $0.id == sid }) ?? claude.sessions.max(by: { $0.updated < $1.updated })
            let (resolvedModel, resolvedEffort) = claude.effectiveModelAndEffort(for: cs)
            var d: SessionDetails?
            if let cs {
                var info = SessionDetails()
                info.sessionId = cs.id
                info.model = resolvedModel.isEmpty ? "Claude" : resolvedModel
                info.effort = resolvedEffort
                info.contextTokens = cs.contextTokens
                info.lastReply = cs.lastReply
                info.project = cs.project
                info.branch = cs.branch
                info.cwd = cs.cwd
                info.limits = cs.limits
                d = info
            } else if !resolvedModel.isEmpty || !resolvedEffort.isEmpty {
                var info = SessionDetails()
                info.model = resolvedModel.isEmpty ? "Claude" : resolvedModel
                info.effort = resolvedEffort
                d = info
            }
            let l = d?.limits
            detailCache = (now, sid, d, l)
            return (d, l)
        }

        if activeAgent == .antigravity {
            let sid = focusSession?.id ?? agy.conversations.first?.id
            if let c = detailCache, now - c.at < 0.8, c.sid == sid { return (c.details, c.limits) }
            let conv = agy.conversations.first(where: { $0.id == sid }) ?? agy.conversations.first
            let q = agy.currentQuota()
            var d = SessionDetails()
            var l = Limits()
            if let conv {
                d.sessionId = conv.id
                d.model = conv.modelLabel.isEmpty ? "Gemini 4" : conv.modelLabel
                d.effort = q.planName.isEmpty ? "AGY" : q.planName
                d.contextTokens = conv.contextTokens
                d.project = conv.project
                d.cwd = conv.cwd
                l.contextLimit = conv.contextLimit
            } else if !q.planName.isEmpty || !q.orderedModels.isEmpty {
                d.model = "Antigravity"
                d.effort = q.planName.isEmpty ? "AGY" : q.planName
            }
            if let mq = AntigravityMonitor.quotaForModel(slug: conv?.modelSlug ?? "", label: conv?.modelLabel ?? "", in: q) {
                let usedPct = max(0, min(100, (1.0 - mq.remainingFraction) * 100.0))
                l.primary = RateWindow(
                    label: "QUOTA",
                    usedPercent: usedPct,
                    resetsAt: mq.resetTime,
                    hideReset: mq.resetTime <= Date().timeIntervalSince1970
                )
            }
            if q.monthlyPromptCredits > 0 || q.promptCredits > 0 {
                let total = max(1, q.monthlyPromptCredits)
                let usedPct = max(0, min(100, Double(total - q.promptCredits) / Double(total) * 100.0))
                l.secondary = RateWindow(
                    label: "CREDITS",
                    usedPercent: usedPct,
                    resetsAt: 0,
                    customValue: "\(q.promptCredits)p/\(q.flowCredits)f",
                    hideReset: true
                )
            }
            d.limits = l
            detailCache = (now, sid, d, l)
            return (d, l)
        }

        refreshCodexConfigIfNeeded(now: now)
        let sid = focusSession?.id ?? rolloutDetails.max(by: { $0.value.details.liveUpdated < $1.value.details.liveUpdated })?.key
        if let c = detailCache, now - c.at < 0.8, c.sid == sid { return (c.details, c.limits) }

        var d: SessionDetails?
        if let sid {
            let meta = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
            let lines = (try? String(contentsOf: meta, encoding: .utf8))?.components(separatedBy: "\n") ?? []
            var transcriptPath = lines.first ?? ""
            if transcriptPath.isEmpty {
                transcriptPath = rolloutDetails[sid]?.path ?? candidates[sid]?.path ?? findRolloutPath(sessionId: sid) ?? ""
            }
            var info = reader.details(transcript: transcriptPath) ?? rolloutDetails[sid]?.details ?? SessionDetails()
            if let cand = candidates[sid] {
                if info.project.isEmpty && !cand.cwd.isEmpty { info.project = (cand.cwd as NSString).lastPathComponent }
                if info.branch.isEmpty && !cand.branch.isEmpty { info.branch = cand.branch }
                if info.model.isEmpty && !cand.model.isEmpty { info.model = cand.model }
                if info.effort.isEmpty && !cand.effort.isEmpty { info.effort = cand.effort }
                if info.originator.isEmpty && !cand.originator.isEmpty { info.originator = cand.originator }
                if info.source.isEmpty && !cand.source.isEmpty { info.source = cand.source }
            }
            if lines.count > 1, !lines[1].isEmpty, info.project.isEmpty {
                info.project = (lines[1] as NSString).lastPathComponent
            }
            if lines.count > 4, !lines[4].isEmpty { info.project = lines[4] }
            if lines.count > 5, !lines[5].isEmpty { info.branch = lines[5] }
            if lines.count > 6, !lines[6].isEmpty, info.model.isEmpty { info.model = lines[6] }
            info.model = effectiveCodexModel(sessionModel: info.model, lastReply: info.lastReply, now: now)
            info.effort = effectiveCodexEffort(sessionEffort: info.effort, lastReply: info.lastReply, now: now)
            d = info
        } else if !codexConfiguredModel.isEmpty || !codexConfiguredEffort.isEmpty || optimisticCodexModel != nil || optimisticCodexEffort != nil {
            var info = SessionDetails()
            let resolvedModel = effectiveCodexModel(sessionModel: "", lastReply: nil, now: now)
            info.model = resolvedModel.isEmpty ? "Codex" : resolvedModel
            info.effort = effectiveCodexEffort(sessionEffort: "", lastReply: nil, now: now)
            d = info
        }
        let l = d?.limits.active(lastReply: d?.lastReply)
        detailCache = (now, sid, d, l)
        return (d, l)
    }

    func detailsRenderState(
        showingModelPicker: Bool = false,
        showingQuotas: Bool = false,
        highlightedAction: DetailsChipAction? = nil
    ) -> DetailsRenderState {
        let now = CACurrentMediaTime()
        let activeFeedback: DetailsFeedback? = {
            guard let fb = detailsFeedback, now < fb.until else { return nil }
            return DetailsFeedback(target: fb.target, text: fb.text, isError: fb.isError)
        }()
        let agySnap: AntigravityMonitor.UserQuotaSnapshot? = activeAgent == .antigravity ? agy.currentQuota() : nil
        let currentDetails = detailInfo().0
        let activeLabel: String = activeAgent == .antigravity ? (currentDetails?.model ?? "") : ""

        var modelOptions: [DetailsModelOption] = []
        if showingModelPicker && (activeAgent == .codex || activeAgent == .claude) {
            if activeAgent == .codex {
                let activeSlug = currentDetails?.model ?? codexConfiguredModel
                let catalogModels = ModelCatalog.shared.availableModels()
                modelOptions = catalogModels.map {
                    DetailsModelOption(id: $0.slug, label: $0.displayName, isActive: $0.slug == activeSlug)
                }
                if !activeSlug.isEmpty && activeSlug != "Codex" && !modelOptions.contains(where: { $0.id == activeSlug }) {
                    modelOptions.insert(
                        DetailsModelOption(id: activeSlug, label: ModelCatalog.shared.displayName(for: activeSlug), isActive: true),
                        at: 0
                    )
                }
            } else {
                let activeModel = currentDetails?.model ?? ""
                modelOptions = claude.availableModelOptions(activeModel: activeModel).map {
                    DetailsModelOption(id: $0.id, label: $0.label, isActive: $0.isActive)
                }
            }
        }

        return DetailsRenderState(
            agent: activeAgent,
            showModelPicker: showingModelPicker && (activeAgent == .codex || activeAgent == .claude),
            showModelQuotas: activeAgent == .antigravity && showingQuotas,
            availableModels: modelOptions,
            quotaSnapshot: agySnap,
            activeModelLabel: activeLabel,
            highlightedAction: highlightedAction,
            feedback: activeFeedback
        )
    }

    func refreshAntigravityQuotas() {
        agy.refreshQuotaNow()
        detailCache = nil
    }

    func refreshCodexModelsIfNeeded(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard !codexModelsInFlight, force || now - codexModelsLastFetch >= 300 else { return }
        codexModelsInFlight = true
        codexModelsLastFetch = now
        codexConfigQueue.async { [weak self] in
            let models = Self.fetchCodexServerModels()
            DispatchQueue.main.async {
                guard let self else { return }
                self.codexModelsInFlight = false
                if !models.isEmpty {
                    ModelCatalog.shared.updateFromServerModels(models)
                    self.detailCache = nil
                }
            }
        }
    }

    // MARK: Interactive Model & Effort Switching (Codex & Claude Code)

    func selectActiveAgentModel(_ modelId: String) {
        let now = CACurrentMediaTime()
        if activeAgent == .claude {
            let pretty = ClaudeMonitor.prettyModel(modelId)
            detailCache = nil
            detailsFeedback = (.toggleModelPicker, "SAVING…", now + 1.5, false)
            showToast("Claude model: \(pretty)")
            claude.selectModel(modelId) { [weak self] result in
                guard let self else { return }
                self.detailCache = nil
                switch result {
                case .success:
                    self.detailsFeedback = (.toggleModelPicker, "SAVED ✓", CACurrentMediaTime() + 1.4, false)
                case .failure:
                    self.detailsFeedback = (.toggleModelPicker, "SAVE FAILED", CACurrentMediaTime() + 2.0, true)
                    self.showToast("Failed to save Claude model")
                }
            }
            return
        }

        if activeAgent == .codex {
            refreshCodexConfigIfNeeded(now: now, force: true)
            let display = ModelCatalog.shared.displayName(for: modelId)
            optimisticCodexModel = (modelId, now + 8.0)

            var edits: [[String: Any]] = [[
                "keyPath": "model",
                "mergeStrategy": "replace",
                "value": modelId,
            ]]
            var adjustedEffort: String? = nil
            let curEffort = (detailInfo().0?.effort ?? codexConfiguredEffort).lowercased()
            let supported = ModelCatalog.shared.supportedEfforts(for: modelId)
            if !curEffort.isEmpty && !supported.isEmpty && !supported.contains(curEffort) {
                let fallback = ModelCatalog.shared.defaultEffort(for: modelId)
                let chosen = supported.contains(fallback) ? fallback : (supported.first ?? "medium")
                adjustedEffort = chosen
                optimisticCodexEffort = (chosen, now + 8.0)
                edits.append([
                    "keyPath": "model_reasoning_effort",
                    "mergeStrategy": "replace",
                    "value": chosen,
                ])
            }

            codexWriteSeq += 1
            let seq = codexWriteSeq
            detailCache = nil
            detailsFeedback = (.toggleModelPicker, "SAVING…", now + 1.5, false)
            showToast("Codex model: \(display)")
            writeCodexConfigEdits(edits, seq: seq, successFeedback: (.toggleModelPicker, "SAVED ✓"), failureToast: "Failed to update Codex model", clearEffortOnFinish: adjustedEffort != nil)
        }
    }

    func cycleActiveAgentEffort() {
        let now = CACurrentMediaTime()
        if activeAgent == .claude {
            let cur = detailInfo().0?.effort ?? claude.configuredEffort
            let normalized = cur.lowercased()
            let next: String = {
                if let idx = Self.effortCycle.firstIndex(of: normalized) {
                    return Self.effortCycle[(idx + 1) % Self.effortCycle.count]
                }
                return normalized == "low" ? "medium" : "low"
            }()
            detailCache = nil
            detailsFeedback = (.cycleEffort, "SAVING…", now + 1.5, false)
            showToast("Claude effort: \(next)")
            claude.cycleEffort(currentEffort: cur) { [weak self] result in
                guard let self else { return }
                self.detailCache = nil
                switch result {
                case .success:
                    self.detailsFeedback = (.cycleEffort, "SAVED ✓", CACurrentMediaTime() + 1.4, false)
                case .failure:
                    self.detailsFeedback = (.cycleEffort, "SAVE FAILED", CACurrentMediaTime() + 2.0, true)
                    self.showToast("Failed to save Claude effort")
                }
            }
            return
        }

        if activeAgent == .codex {
            refreshCodexConfigIfNeeded(now: now, force: true)
            let d = detailInfo().0
            let modelSlug = d?.model ?? codexConfiguredModel
            let cycle = ModelCatalog.shared.supportedEfforts(for: modelSlug, allowed: Self.effortCycle)
            let cur = (d?.effort ?? codexConfiguredEffort).lowercased()
            let next: String
            if let idx = cycle.firstIndex(of: cur) {
                next = cycle[(idx + 1) % cycle.count]
            } else {
                next = cur == "low" && cycle.count > 1 ? cycle[1] : (cycle.first ?? "medium")
            }
            optimisticCodexEffort = (next, now + 8.0)
            codexWriteSeq += 1
            let seq = codexWriteSeq
            detailCache = nil
            detailsFeedback = (.cycleEffort, "SAVING…", now + 1.5, false)
            showToast("Reasoning effort: \(next)")
            let edits: [[String: Any]] = [[
                "keyPath": "model_reasoning_effort",
                "mergeStrategy": "replace",
                "value": next,
            ]]
            writeCodexConfigEdits(edits, seq: seq, successFeedback: (.cycleEffort, "SAVED ✓"), failureToast: "Failed to update Codex effort", clearEffortOnFinish: true)
        }
    }

    private func effectiveCodexModel(sessionModel: String, lastReply: Date?, now: Double) -> String {
        if let opt = optimisticCodexModel, now < opt.until {
            return opt.value
        }
        if let mtime = codexConfigMTime, !codexConfiguredModel.isEmpty,
           lastReply == nil || mtime >= lastReply! {
            return codexConfiguredModel
        }
        return sessionModel.isEmpty ? codexConfiguredModel : sessionModel
    }

    private func effectiveCodexEffort(sessionEffort: String, lastReply: Date?, now: Double) -> String {
        if let opt = optimisticCodexEffort, now < opt.until {
            return opt.value
        }
        if let mtime = codexConfigMTime, !codexConfiguredEffort.isEmpty,
           lastReply == nil || mtime >= lastReply! {
            return codexConfiguredEffort
        }
        return sessionEffort.isEmpty ? codexConfiguredEffort : sessionEffort
    }

    private func refreshCodexConfigIfNeeded(now: Double, force: Bool = false) {
        guard force || now - codexConfigCheck >= 1.0 else { return }
        codexConfigCheck = now
        let url = Self.codexHome.appendingPathComponent("config.toml")
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard force || mtime != codexConfigMTime else { return }
        codexConfigMTime = mtime
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return }
        var model = ""
        var effort = ""
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") { break }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard key == "model" || key == "model_reasoning_effort" else { continue }
            var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let commentIdx = val.firstIndex(of: "#") {
                val = String(val[..<commentIdx]).trimmingCharacters(in: .whitespaces)
            }
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                val = String(val.dropFirst().dropLast())
            }
            if key == "model" { model = val }
            else if key == "model_reasoning_effort" { effort = val }
        }
        codexConfiguredModel = model
        codexConfiguredEffort = effort
    }

    private static func codexExecutablePath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.npm-global/bin/codex",
            "\(home)/.cargo/bin/codex",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func writeCodexConfigEdits(
        _ edits: [[String: Any]],
        seq: Int,
        successFeedback: (target: DetailsChipAction, text: String),
        failureToast: String,
        clearEffortOnFinish: Bool
    ) {
        codexConfigQueue.async { [weak self] in
            let res = Self.runCodexAppServerRPC(
                method: "config/batchWrite",
                params: ["edits": edits, "reloadUserConfig": true]
            )
            let ok = (res != nil && res?["error"] == nil && res?["result"] != nil)
            DispatchQueue.main.async {
                guard let self, seq == self.codexWriteSeq else { return }
                self.optimisticCodexModel = nil
                if clearEffortOnFinish { self.optimisticCodexEffort = nil }
                self.refreshCodexConfigIfNeeded(now: CACurrentMediaTime(), force: true)
                self.detailCache = nil
                if ok {
                    self.detailsFeedback = (successFeedback.target, successFeedback.text, CACurrentMediaTime() + 1.4, false)
                } else {
                    self.detailsFeedback = (successFeedback.target, "SAVE FAILED", CACurrentMediaTime() + 2.0, true)
                    self.showToast(failureToast)
                }
            }
        }
    }

    private static func fetchCodexServerModels() -> [ModelCatalog.CodexModelOption] {
        guard let res = runCodexAppServerRPC(method: "model/list", params: ["includeHidden": false]),
              res["error"] == nil,
              let result = res["result"] as? [String: Any],
              let list = result["data"] as? [[String: Any]] else { return [] }
        var out: [ModelCatalog.CodexModelOption] = []
        for (idx, item) in list.enumerated() {
            if (item["hidden"] as? Bool) == true { continue }
            guard let slug = (item["model"] as? String) ?? (item["id"] as? String), !slug.isEmpty else { continue }
            let display = (item["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ModelCatalog.formatSlug(slug)
            let defEff = (item["defaultReasoningEffort"] as? String) ?? "medium"
            let rawEffs = (item["supportedReasoningEfforts"] as? [[String: Any]] ?? [])
                .compactMap { $0["reasoningEffort"] as? String }
            let isDefault = (item["isDefault"] as? Bool) ?? false
            out.append(ModelCatalog.CodexModelOption(
                slug: slug,
                displayName: display,
                contextWindow: nil,
                defaultEffort: defEff,
                supportedEfforts: rawEffs,
                priority: idx,
                isDefault: isDefault
            ))
        }
        return out
    }

    private static func runCodexAppServerRPC(method: String, params: [String: Any]) -> [String: Any]? {
        guard let bin = codexExecutablePath() else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["app-server"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let lineLock = NSLock()
        var buffered = Data()
        var parsedResponses: [Int: [String: Any]] = [:]
        let sem = DispatchSemaphore(value: 0)

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                sem.signal()
                return
            }
            lineLock.lock()
            buffered.append(chunk)
            while let nl = buffered.firstIndex(of: 0x0A) {
                let lineData = buffered.subdata(in: buffered.startIndex..<nl)
                buffered.removeSubrange(buffered.startIndex...nl)
                if !lineData.isEmpty,
                   let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let rid = obj["id"] as? Int {
                    parsedResponses[rid] = obj
                    sem.signal()
                }
            }
            lineLock.unlock()
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }

        defer {
            outPipe.fileHandleForReading.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }

        func send(_ obj: [String: Any]) -> Bool {
            guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
            data.append(0x0A)
            do {
                try inPipe.fileHandleForWriting.write(contentsOf: data)
                return true
            } catch {
                return false
            }
        }

        func waitResponse(id: Int, timeout: TimeInterval = 5.0) -> [String: Any]? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                lineLock.lock()
                let hit = parsedResponses.removeValue(forKey: id)
                lineLock.unlock()
                if let hit { return hit }
                if !proc.isRunning { break }
                _ = sem.wait(timeout: .now() + 0.2)
            }
            lineLock.lock()
            let hit = parsedResponses.removeValue(forKey: id)
            lineLock.unlock()
            return hit
        }

        let initReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "clientInfo": ["name": "touchbar-agents", "version": "1.0"],
                "capabilities": ["experimentalApi": true],
            ],
        ]
        guard send(initReq), let initRes = waitResponse(id: 1), initRes["error"] == nil else { return nil }
        guard send(["jsonrpc": "2.0", "method": "initialized"]) else { return nil }

        let rpcReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "method": method,
            "params": params,
        ]
        guard send(rpcReq) else { return nil }
        return waitResponse(id: 2)
    }

    private func findRolloutPath(sessionId: String) -> String? {
        if let cached = rolloutCache[sessionId], FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        guard sessionId != "default" else { return nil }
        let fm = FileManager.default
        let sessionsRoot = Self.codexHome.appendingPathComponent("sessions")
        let cal = Calendar.current
        for dayOffset in 0...2 {
            guard let date = cal.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            guard let y = comps.year, let m = comps.month, let d = comps.day else { continue }
            let dayDir = sessionsRoot.appendingPathComponent(String(format: "%04d/%02d/%02d", y, m, d))
            guard let files = try? fm.contentsOfDirectory(atPath: dayDir.path) else { continue }
            if let hit = files.first(where: { $0.hasSuffix("-\(sessionId).jsonl") }) {
                let full = dayDir.appendingPathComponent(hit).path
                rolloutCache[sessionId] = full
                return full
            }
        }
        return nil
    }

    // MARK: Background Alerts (Sound Chime & Notification Banner)

    private func evaluateAlerts(
        codex: [Session],
        antigravity: [Session],
        claude: [Session],
        now: Double,
        wallNow: Double
    ) {
        let grouped: [(AgentKind, [Session])] = [
            (.codex, codex),
            (.antigravity, antigravity),
            (.claude, claude),
        ]

        if !alertInitialized {
            for (agent, list) in grouped {
                for s in list {
                    let key = "\(agent.rawValue):\(s.id)"
                    prevSessionStates[key] = (s.state, s.since, now)
                    if s.state == "done" || s.state == "waiting" {
                        let epKey = "\(key):\(s.state):\(Int(s.since.rounded()))"
                        alertedEpisodes[epKey] = now
                    }
                }
            }
            alertInitialized = true
            return
        }

        for (agent, list) in grouped {
            for s in list {
                let key = "\(agent.rawValue):\(s.id)"
                let prev = prevSessionStates[key]
                prevSessionStates[key] = (s.state, s.since, now)

                let targetMood: Mood
                let isFreshTransition: Bool
                if s.state == "waiting" {
                    guard wallNow - s.updated < Self.staleWorking else { continue }
                    targetMood = .waiting
                    if let prev {
                        isFreshTransition = (prev.state != "waiting")
                    } else {
                        isFreshTransition = (s.since >= wallLaunchTime - 1.0)
                    }
                } else if s.state == "done" {
                    guard wallNow - s.since < Self.doneHold else { continue }
                    targetMood = .done
                    if let prev {
                        isFreshTransition = (prev.state == "working" || prev.state == "waiting")
                    } else {
                        isFreshTransition = (s.since >= wallLaunchTime && s.workStart > 0)
                    }
                } else {
                    continue
                }

                guard isFreshTransition else { continue }

                let epKey = "\(key):\(s.state):\(Int(s.since.rounded()))"
                guard alertedEpisodes[epKey] == nil else { continue }

                let cooldownKey = "\(agent.rawValue):\(s.state)"
                if let last = lastAlertByAgentState[cooldownKey], now - last < 3.0 {
                    alertedEpisodes[epKey] = now
                    continue
                }

                // Mark episode handled regardless of focus so focusing later never replays it.
                alertedEpisodes[epKey] = now
                guard !isAgentFrontmost(agent, sessionId: s.id) else { continue }

                lastAlertByAgentState[cooldownKey] = now
                dispatchAlert(agent: agent, mood: targetMood, session: s)
            }
        }

        // Prune expired tracking entries so long-running sessions stay lightweight.
        prevSessionStates = prevSessionStates.filter { now - $0.value.lastSeen < 120.0 }
        alertedEpisodes = alertedEpisodes.filter { now - $0.value < 600.0 }
    }

    private func dispatchAlert(agent: AgentKind, mood: Mood, session: Session) {
        if mood == .done && !alertOnDone { return }
        if mood == .waiting && !alertOnWaiting { return }

        if alertSoundEnabled {
            let chosen = Self.resolvedSoundName(setting: alertSoundName, mood: mood)
            playAlertSound(named: chosen)
        }
        if alertBannerEnabled {
            postBanner(agent: agent, mood: mood, session: session)
        }
    }

    static func resolvedSoundName(setting: String, mood: Mood) -> String {
        if setting == "Auto" || setting.isEmpty {
            return mood == .waiting ? "Tink" : "Glass"
        }
        return setting
    }

    func playAlertSound(named name: String) {
        activeAlertSound?.stop()
        if let snd = NSSound(named: NSSound.Name(name)) {
            snd.volume = 0.45
            snd.play()
            activeAlertSound = snd
        }
    }

    static var canUseUserNotifications: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    func requestNotificationPermission(completion: ((Bool) -> Void)? = nil) {
        guard Self.canUseUserNotifications else {
            completion?(false)
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { completion?(granted) }
        }
    }

    private func postBanner(agent: AgentKind, mood: Mood, session: Session) {
        guard Self.canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            let ok = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            guard ok else { return }

            let agentName: String = switch agent {
            case .codex: "Codex"
            case .antigravity: "Antigravity"
            case .claude: "Claude Code"
            }
            let content = UNMutableNotificationContent()
            content.title = "\(agentName) · \(mood == .waiting ? "Needs you" : "Done!")"
            let proj = self.projectName(for: agent, sessionId: session.id)
            let detailText: String
            if mood == .waiting {
                detailText = !session.toolDetail.isEmpty ? session.toolDetail : "Waiting for your permission"
            } else if session.workStart > 0 && session.since > session.workStart {
                detailText = "Finished in \(Self.duration(session.since - session.workStart))"
            } else {
                detailText = "Finished task"
            }
            content.body = proj.isEmpty ? detailText : "\(proj) — \(detailText)"
            content.sound = nil
            content.userInfo = ["agent": agent.rawValue, "sessionId": session.id]

            let reqId = "touchbar-\(agent.rawValue)-\(session.id)-\(Int(session.since))"
            let req = UNNotificationRequest(identifier: reqId, content: content, trigger: nil)
            center.add(req, withCompletionHandler: nil)
        }
    }

    private func projectName(for agent: AgentKind, sessionId: String) -> String {
        switch agent {
        case .antigravity:
            return agy.conversations.first(where: { $0.id == sessionId })?.project ?? ""
        case .claude:
            return claude.sessions.first(where: { $0.id == sessionId })?.project ?? ""
        case .codex:
            if let p = rolloutDetails[sessionId]?.details.project, !p.isEmpty { return p }
            if let cwd = candidates[sessionId]?.cwd, !cwd.isEmpty { return (cwd as NSString).lastPathComponent }
            return ""
        }
    }

    // MARK: Jump to the session (tap)

    private func isActiveAgentFrontmost() -> Bool {
        isAgentFrontmost(activeAgent, sessionId: focusSession?.id)
    }

    private func isAgentFrontmost(_ agent: AgentKind, sessionId: String? = nil) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        if let target = focusTargetApp(for: agent, sessionId: sessionId) {
            return front.processIdentifier == target.processIdentifier || front.bundleIdentifier == target.bundleIdentifier
        }
        switch agent {
        case .antigravity: return front.bundleIdentifier == "com.google.antigravity"
        case .claude: return front.bundleIdentifier == "com.anthropic.claudefordesktop"
        case .codex: return front.bundleIdentifier == "com.openai.codex"
        }
    }

    private func focusTargetApp(for agent: AgentKind? = nil, sessionId: String? = nil) -> NSRunningApplication? {
        let resolvedAgent = agent ?? activeAgent
        let resolvedSid = sessionId ?? (resolvedAgent == activeAgent ? focusSession?.id : nil)
        if resolvedAgent == .antigravity {
            return NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").first
        }
        if resolvedAgent == .claude {
            return claude.focusTargetApp(for: resolvedSid)
        }
        var target: NSRunningApplication?
        let sid = resolvedSid
        if let sid {
            let meta = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
            let lines = (try? String(contentsOf: meta, encoding: .utf8))?.components(separatedBy: "\n") ?? []
            let pids = (lines.count > 3 ? lines[3] : "").split(separator: " ").compactMap { pid_t($0) }
            if let live = pids.first(where: { kill($0, 0) == 0 }) { target = Self.guiApp(above: live) }
            if target == nil, lines.count > 2, !lines[2].isEmpty {
                target = NSRunningApplication.runningApplications(withBundleIdentifier: lines[2]).first
            }
        }

        if target == nil, let sid {
            let orig = (rolloutDetails[sid]?.details.originator ?? candidates[sid]?.originator ?? "").lowercased()
            let src = (rolloutDetails[sid]?.details.source ?? candidates[sid]?.source ?? "").lowercased()
            if orig.contains("codex desktop") || orig.contains("chatgpt") {
                target = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first
            } else if orig.contains("cursor") {
                target = NSRunningApplication.runningApplications(withBundleIdentifier: "com.todesktop.230313mzl4w4u92").first
            } else if orig.contains("vs code") || orig.contains("vscode") {
                target = NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.VSCode").first
            } else if src == "cli" || orig.contains("cli") {
                let terms = ["com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "org.alacritty", "com.apple.Terminal"]
                target = terms.compactMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }.first
            } else {
                // Codex Desktop can resume threads originally created by IDE extensions (`source == "vscode"`).
                let lockPath = Self.codexHome.appendingPathComponent("thread-writer-locks/\(sid).lock").path
                if FileManager.default.fileExists(atPath: lockPath) {
                    target = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first
                }
            }
        }

        return target ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first
    }

    func activateFocusApp() {
        activateApp(for: activeAgent, sessionId: focusSession?.id)
    }

    func activateApp(for agent: AgentKind, sessionId: String? = nil) {
        let target = focusTargetApp(for: agent, sessionId: sessionId)
        if #available(macOS 14.0, *) {
            target?.activate(options: [.activateAllWindows])
        } else {
            target?.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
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

    // MARK: Interactive Approvals & Idle Quick Actions

    func respondToApproval(_ action: String) {
        if preview != nil {
            preview = nil
            lastPoll = 0
            tick()
            showToast(action == "allow" ? "Allowed (preview)" : action == "deny" ? "Denied (preview)" : "Opened App")
            return
        }

        let targetSession = waiting.sorted(by: { $0.updated > $1.updated }).first ?? focusSession

        if activeAgent == .antigravity {
            agy.respondToInteraction(action: action, conversationId: targetSession?.id) { [weak self] _, toast in
                guard let self else { return }
                self.showToast(toast)
                self.lastPoll = 0
                self.tick()
            }
            return
        }

        let barBase = activeAgent == .claude ? ClaudeMonitor.barDir : Self.dir.deletingLastPathComponent()
        let pendingDir = barBase.appendingPathComponent("pending")
        let decisionDir = barBase.appendingPathComponent("decisions")
        let fm = FileManager.default

        // Resolve hook-backed PermissionRequest IPC if a pending request file exists.
        var resolvedSid: String?
        if let sid = targetSession?.id, fm.fileExists(atPath: pendingDir.appendingPathComponent(sid).path) {
            resolvedSid = sid
        } else if let pendingFiles = try? fm.contentsOfDirectory(atPath: pendingDir.path),
                  let first = pendingFiles.first(where: { !$0.hasPrefix(".") && !$0.hasSuffix(".tmp") }) {
            resolvedSid = first
        }

        if let sid = resolvedSid {
            try? fm.createDirectory(at: decisionDir, withIntermediateDirectories: true)
            let dest = decisionDir.appendingPathComponent(sid)
            let tmp = decisionDir.appendingPathComponent(".\(sid).tmp")
            let value = (action == "allow" || action == "deny") ? action : "open"
            try? value.write(to: tmp, atomically: true, encoding: .utf8)
            _ = try? fm.replaceItemAt(dest, withItemAt: tmp)
            if action == "allow" {
                showToast("Approved tool call")
            } else if action == "deny" {
                showToast("Denied tool call")
            } else {
                activateFocusApp()
            }
            lastPoll = 0
            tick()
            return
        }

        // Fallback for desktop rollout approvals (no hook IPC): bring the active app forward,
        // and click the matching Allow/Deny AX button on Codex Desktop if Accessibility is granted.
        activateFocusApp()
        if action == "allow" || action == "deny" {
            let allow = (action == "allow")
            if activeAgent == .codex {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    _ = Self.clickDesktopApprovalButton(allow: allow)
                }
                showToast(allow ? "Focusing Codex to allow…" : "Focusing Codex to deny…")
            } else {
                showToast(allow ? "Focusing Claude to allow…" : "Focusing Claude to deny…")
            }
        }
    }

    private static func clickDesktopApprovalButton(allow: Bool) -> Bool {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first else {
            return false
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else { return false }
        let win = winRef as! AXUIElement
        let wanted: Set<String> = allow ? ["allow", "approve", "yes", "run", "accept"] : ["deny", "decline", "reject", "cancel"]
        return findAndPressButton(in: win, matching: wanted, depth: 0)
    }

    private static func findAndPressButton(in el: AXUIElement, matching titles: Set<String>, depth: Int) -> Bool {
        guard depth < 14 else { return false }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        if let role = roleRef as? String, role == (kAXButtonRole as String) {
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &titleRef)
            let title = (titleRef as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if titles.contains(title) || titles.contains(where: { title.hasPrefix($0 + " ") }) {
                return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
            }
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return false }
        for child in children {
            if findAndPressButton(in: child, matching: titles, depth: depth + 1) { return true }
        }
        return false
    }

    func lastProjectInfo() -> (name: String, path: String)? {
        if activeAgent == .claude {
            if let sid = focusSession?.id,
               let cs = claude.sessions.first(where: { $0.id == sid && !$0.cwd.isEmpty }) {
                return (cs.project.isEmpty ? (cs.cwd as NSString).lastPathComponent : cs.project, cs.cwd)
            }
            if let cs = claude.sessions.filter({ !$0.cwd.isEmpty }).max(by: { $0.updated < $1.updated }) {
                return (cs.project.isEmpty ? (cs.cwd as NSString).lastPathComponent : cs.project, cs.cwd)
            }
            return nil
        }

        if activeAgent == .antigravity {
            if let sid = focusSession?.id,
               let conv = agy.conversations.first(where: { $0.id == sid && !$0.cwd.isEmpty }) {
                return (conv.project, conv.cwd)
            }
            if let conv = agy.conversations.first(where: { !$0.cwd.isEmpty }) {
                return (conv.project, conv.cwd)
            }
            return nil
        }
        if let sid = focusSession?.id {
            if let d = rolloutDetails[sid]?.details, !d.cwd.isEmpty {
                let name = d.project.isEmpty ? (d.cwd as NSString).lastPathComponent : d.project
                return (name, d.cwd)
            }
            if let c = candidates[sid], !c.cwd.isEmpty {
                return ((c.cwd as NSString).lastPathComponent, c.cwd)
            }
            let meta = Self.dir.deletingLastPathComponent().appendingPathComponent("meta/\(sid)")
            let lines = (try? String(contentsOf: meta, encoding: .utf8))?.components(separatedBy: "\n") ?? []
            if lines.count > 1, !lines[1].isEmpty {
                let cwd = lines[1]
                let name = (lines.count > 4 && !lines[4].isEmpty) ? lines[4] : (cwd as NSString).lastPathComponent
                return (name, cwd)
            }
        }
        if let latest = rolloutDetails.values.max(by: { $0.details.liveUpdated < $1.details.liveUpdated })?.details,
           !latest.cwd.isEmpty {
            let name = latest.project.isEmpty ? (latest.cwd as NSString).lastPathComponent : latest.project
            return (name, latest.cwd)
        }
        if let anyCand = candidates.values.first(where: { !$0.cwd.isEmpty }) {
            return ((anyCand.cwd as NSString).lastPathComponent, anyCand.cwd)
        }
        return nil
    }

    func openNewCodexThread() {
        if activeAgent == .claude {
            claude.openNewSession()
            showToast("Opening new Claude session")
            return
        }

        if activeAgent == .antigravity {
            agy.createNewConversation()
            showToast("Opening new Antigravity chat")
            return
        }
        if let url = URL(string: "codex://threads/new"), NSWorkspace.shared.open(url) {
            showToast("Opening new Codex thread")
            return
        }
        activateFocusApp()
        showToast("Focused Codex")
    }

    func activePresets() -> [AgentPreset] {
        PresetStore.shared.presets(for: activeAgent, activeSessionId: focusSession?.id)
    }

    func recentChats(limit: Int = 8) -> [RecentChat] {
        let activeSid = focusSession?.id
        switch activeAgent {
        case .antigravity:
            return agy.recentChats(activeId: activeSid, limit: limit)
        case .claude:
            return claude.recentChats(activeId: activeSid, limit: limit)
        case .codex:
            if cachedCodexHistory.isEmpty {
                refreshRolloutCandidatesIfNeeded(now: CACurrentMediaTime())
            }
            let liveById = Dictionary(codexSessions.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.updated >= b.updated ? a : b })
            return cachedCodexHistory.prefix(limit).map { row in
                let live = liveById[row.id]
                let state = live?.state ?? ""
                return RecentChat(
                    id: row.id,
                    agent: .codex,
                    title: row.title,
                    exactMatchTitle: "",
                    project: row.project,
                    cwd: row.cwd,
                    projectId: "",
                    updatedAt: max(row.updatedAt, live?.updated ?? 0),
                    liveState: state,
                    isCurrent: row.id == activeSid
                )
            }
        }
    }

    func openChat(_ chat: RecentChat) {
        switch chat.agent {
        case .antigravity:
            agy.openConversation(chat)
        case .claude:
            claude.openChat(chat)
        case .codex:
            var comps = URLComponents()
            comps.scheme = "codex"
            comps.host = "threads"
            comps.path = "/\(chat.id)"
            if let url = comps.url, NSWorkspace.shared.open(url) {
                showToast("Opened \(chat.title)")
                return
            }
            activateApp(for: .codex, sessionId: chat.id)
        }
        showToast("Opened \(chat.title)")
    }

    func launchPreset(_ preset: AgentPreset) {
        if let rawURL = preset.deepLinkURL, !rawURL.isEmpty, let url = URL(string: rawURL) {
            if NSWorkspace.shared.open(url) {
                showToast("Opened \(preset.title)")
                return
            }
        }
        switch activeAgent {
        case .antigravity:
            agy.openPreset(prompt: preset.prompt)
        case .claude:
            claude.openPreset(prompt: preset.prompt)
        case .codex:
            var comps = URLComponents()
            comps.scheme = "codex"
            comps.host = "threads"
            comps.path = "/new"
            var items: [URLQueryItem] = []
            if !preset.prompt.isEmpty {
                items.append(URLQueryItem(name: "prompt", value: preset.prompt))
            }
            if let cwd = lastProjectInfo()?.path, !cwd.isEmpty {
                items.append(URLQueryItem(name: "path", value: cwd))
            }
            if !items.isEmpty { comps.queryItems = items }
            if let url = comps.url, NSWorkspace.shared.open(url) {
                break
            }
            activateFocusApp()
        }
        showToast("Launched \(preset.title)")
    }

    func openLastProject() {
        guard let proj = lastProjectInfo() else {
            activateFocusApp()
            return
        }
        let targetBundle = preferredEditorBundleId()
        let folderURL = URL(fileURLWithPath: proj.path)
        if let bundle = targetBundle,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.open([folderURL], withApplicationAt: appURL, configuration: cfg) { _, _ in }
        } else {
            NSWorkspace.shared.open(folderURL)
        }
        showToast("Opened \(proj.name)")
    }

    private func preferredEditorBundleId() -> String? {
        let cfgURL = Self.codexHome.appendingPathComponent("config.toml")
        if let raw = try? String(contentsOf: cfgURL, encoding: .utf8) {
            var inPrefs = false
            for line in raw.components(separatedBy: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("[") {
                    inPrefs = (t == "[desktop.open-in-target-preferences]")
                    continue
                }
                if inPrefs, t.hasPrefix("global") {
                    let lower = t.lowercased()
                    if lower.contains("cursor") { return "com.todesktop.230313mzl4w4u92" }
                    if lower.contains("vscode") || lower.contains("code") { return "com.microsoft.VSCode" }
                    if lower.contains("xcode") { return "com.apple.dt.Xcode" }
                    if lower.contains("zed") { return "dev.zed.Zed" }
                }
            }
        }
        for bid in ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed"] {
            if !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty {
                return bid
            }
        }
        return nil
    }

    // MARK: Text for the bar

    func scene() -> Scene {
        let t = CACurrentMediaTime() - animStart
        let now = Date().timeIntervalSince1970
        let isPreview = preview != nil
        let activeToast = (toast != nil && CACurrentMediaTime() < toast!.until) ? toast!.text : nil

        switch mood {
        case .idle:
            var actions = [SceneAction(id: "new_thread", title: "+ New", style: .neutral)]
            if let proj = lastProjectInfo() {
                actions.append(SceneAction(id: "open_project", title: "Open \(proj.name)", style: .neutral, maxWidth: 104))
            }
            actions.append(SceneAction(id: "toggle_presets", title: "Presets", style: .neutral))
            actions.append(SceneAction(id: "toggle_history", title: activeAgent == .codex ? "Threads" : "Chats", style: .neutral))
            return Scene(
                mood: .idle,
                t: t,
                title: "Ready",
                subtitle: activeToast ?? "Waiting for your prompt",
                agent: activeAgent,
                actions: actions
            )

        case .waiting:
            let n = waiting.count
            let w = waiting.sorted { $0.updated > $1.updated }
            let detail = w.first?.toolDetail ?? ""
            let sub: String
            if let activeToast {
                sub = activeToast
            } else if n > 1 {
                sub = "\(n) sessions need permission"
            } else if !detail.isEmpty {
                sub = detail
            } else {
                switch activeAgent {
                case .antigravity: sub = "Antigravity is waiting"
                case .claude: sub = "Claude is asking for permission"
                case .codex: sub = "Codex is asking for permission"
                }
            }
            let actions: [SceneAction]
            if activeAgent == .antigravity,
               let sid = w.first?.id,
               let pending = agy.conversations.first(where: { $0.id == sid })?.pendingInteraction,
               !pending.canInlineApprove {
                let isQuestionOrForm = (pending.kind == "askQuestion" || pending.kind == "elicitation")
                actions = [
                    SceneAction(id: "open", title: isQuestionOrForm ? "Open to Answer" : "Open", style: .approve),
                    SceneAction(id: "deny", title: isQuestionOrForm ? "✕ Skip" : "✕ Deny", style: .deny),
                ]
            } else {
                actions = [
                    SceneAction(id: "allow", title: "✓ Allow", style: .approve),
                    SceneAction(id: "deny", title: "✕ Deny", style: .deny),
                    SceneAction(id: "open", title: "Open", style: .neutral),
                ]
            }
            return Scene(mood: .waiting, t: t, title: "Needs you", subtitle: sub, agent: activeAgent, actions: actions, attentionPulse: needsAttention)

        case .working:
            let dots = String(repeating: ".", count: Int(t * 2.5) % 4)
            let w = working.sorted { $0.updated > $1.updated }
            var sub: String
            var addLines = 0
            var remLines = 0
            if let s = w.first, !isPreview {
                let actionLabel = s.toolDetail.isEmpty ? Self.label(for: s.tool) : s.toolDetail
                sub = "\(actionLabel) · \(Self.duration(now - s.workStart))"
                if w.count > 1 { sub += " · \(w.count) sessions" }
                addLines = s.diffAdded
                remLines = s.diffRemoved
            } else {
                sub = "Editing Mascot.swift · \(Self.duration(t))"
                addLines = 18
                remLines = 4
            }
            let seed = Int(working.first?.workStart ?? 0) % SpinnerVerbs.all.count
            let verb = SpinnerVerbs.all[(seed + Int(t / 3.2) * 11) % SpinnerVerbs.all.count]
            return Scene(mood: .working, t: t, title: verb + dots, subtitle: sub, agent: activeAgent, diffAdded: addLines, diffRemoved: remLines)

        case .done:
            var sub = activeToast ?? "All finished"
            var addLines = 0
            var remLines = 0
            if let s = done.max(by: { $0.since < $1.since }), !isPreview {
                if activeToast == nil, s.workStart > 0, s.since > s.workStart {
                    sub = "Finished in \(Self.duration(s.since - s.workStart))"
                }
                addLines = s.diffAdded
                remLines = s.diffRemoved
            }
            return Scene(mood: .done, t: t, title: "Done!", subtitle: sub, agent: activeAgent, diffAdded: addLines, diffRemoved: remLines, attentionPulse: needsAttention)
        }
    }

    static func label(for tool: String) -> String {
        switch tool {
        case "":
            return "Thinking"
        case "Bash", "BashOutput", "KillShell", "exec", "exec_command", "shell", "shell_command", "local_shell", "write_stdin":
            return "Running a command"
        case "Edit", "MultiEdit", "Write", "NotebookEdit", "apply_patch":
            return "Editing files"
        case "Read", "read_file", "view_image":
            return "Reading files"
        case "Grep", "Glob", "LS", "grep_files", "list_dir", "find_by_name":
            return "Searching the code"
        case "WebFetch", "WebSearch", "web_search", "web_search_call":
            return "Browsing the web"
        case "Task", "Agent", "spawn_agent", "send_input", "wait", "resume_agent":
            return "Running a subagent"
        case "TodoWrite", "update_plan":
            return "Planning"
        case "Compacting":
            return "Compacting context"
        case "js", "js_repl":
            return "Running script"
        default:
            return tool.hasPrefix("mcp__") ? "Using a tool" : tool
        }
    }

    static func duration(_ s: Double) -> String {
        let s = Int(max(0, s))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

// MARK: - Spinner verbs

enum SpinnerVerbs {
    static let all = [
        "Forging", "Herding", "Stewing", "Brewing", "Ideating", "Crafting", "Codexing",
        "Hustling", "Whirring", "Thinking", "Patching", "Doodling", "Noodling", "Hatching",
        "Shipping", "Churning", "Wiring",   "Puttering", "Tinkering", "Moseying", "Conjuring",
        "Mustering", "Wrangling", "Pondering", "Crunching", "Cogitating", "Compiling", "Simmering",
    ]
}

// MARK: - Views

final class MascotView: NSView, NSGestureRecognizerDelegate {
    let model: StatusModel
    let compact: Bool
    var onTap: (() -> Void)?
    var onLongPress: (() -> Void)?
    var onAction: ((String) -> Void)?
    private var swallowTap = false
    private var highlightedActionId: String?
    private var highlightedDetailsAction: DetailsChipAction?
    var showingModelPicker = false
    var showingQuotas = false
    var detailsUntil: Double = 0
    var presetsUntil: Double = 0
    var historyUntil: Double = 0
    private var presetsStripAgent: AgentKind?
    private var presetsStrip: PresetsStripView?
    private var historyStripAgent: AgentKind?
    private var historyStrip: HistoryStripView?
    var showingDetails: Bool { !compact && CACurrentMediaTime() < detailsUntil }
    var showingPresets: Bool { !compact && CACurrentMediaTime() < presetsUntil }
    var showingHistory: Bool { !compact && CACurrentMediaTime() < historyUntil }

    func toggleDetails() {
        if showingDetails {
            detailsUntil = 0
            showingModelPicker = false
            showingQuotas = false
        } else {
            presetsUntil = 0
            historyUntil = 0
            syncPresetsVisibility()
            syncHistoryVisibility()
            showingModelPicker = false
            showingQuotas = false
            detailsUntil = CACurrentMediaTime() + 15
            if model.activeAgent == .antigravity {
                model.refreshAntigravityQuotas()
            } else if model.activeAgent == .codex {
                model.refreshCodexModelsIfNeeded()
            }
        }
    }

    func openPresets(duration: Double = 20) {
        guard !compact else { return }
        detailsUntil = 0
        historyUntil = 0
        showingModelPicker = false
        showingQuotas = false
        presetsUntil = CACurrentMediaTime() + duration
        syncHistoryVisibility()
        syncPresetsVisibility(resetScroll: true)
        needsDisplay = true
    }

    func togglePresets() {
        if showingPresets {
            presetsUntil = 0
            syncPresetsVisibility()
            needsDisplay = true
        } else {
            openPresets()
        }
    }

    func openHistory(duration: Double = 20) {
        guard !compact else { return }
        detailsUntil = 0
        presetsUntil = 0
        showingModelPicker = false
        showingQuotas = false
        historyUntil = CACurrentMediaTime() + duration
        syncPresetsVisibility()
        syncHistoryVisibility(resetScroll: true)
        needsDisplay = true
    }

    func toggleHistory() {
        if showingHistory {
            historyUntil = 0
            syncHistoryVisibility()
            needsDisplay = true
        } else {
            openHistory()
        }
    }

    func closeOverlays() {
        detailsUntil = 0
        presetsUntil = 0
        historyUntil = 0
        showingModelPicker = false
        showingQuotas = false
        syncPresetsVisibility()
        syncHistoryVisibility()
    }

    private func syncPresetsVisibility(resetScroll: Bool = false) {
        guard !compact else { return }
        if showingPresets {
            let strip: PresetsStripView
            if let existing = presetsStrip {
                strip = existing
            } else {
                let s = PresetsStripView(frame: NSRect(x: 54, y: 0, width: max(0, bounds.width - 54), height: bounds.height))
                s.autoresizingMask = [.width, .height]
                s.onBack = { [weak self] in
                    self?.presetsUntil = 0
                    self?.syncPresetsVisibility()
                    self?.needsDisplay = true
                }
                s.onSelectPreset = { [weak self] preset in
                    guard let self else { return }
                    self.model.clearAttention()
                    self.model.launchPreset(preset)
                    self.presetsUntil = 0
                    self.syncPresetsVisibility()
                    self.needsDisplay = true
                }
                addSubview(s)
                presetsStrip = s
                strip = s
            }
            let agentChanged = (presetsStripAgent != model.activeAgent)
            presetsStripAgent = model.activeAgent
            strip.frame = NSRect(x: 54, y: 0, width: max(0, bounds.width - 54), height: bounds.height)
            strip.isHidden = false
            strip.update(presets: model.activePresets(), resetScroll: resetScroll || agentChanged)
        } else if let strip = presetsStrip, !strip.isHidden {
            strip.isHidden = true
        }
    }

    private func syncHistoryVisibility(resetScroll: Bool = false) {
        guard !compact else { return }
        if showingHistory {
            let strip: HistoryStripView
            if let existing = historyStrip {
                strip = existing
            } else {
                let s = HistoryStripView(frame: NSRect(x: 54, y: 0, width: max(0, bounds.width - 54), height: bounds.height))
                s.autoresizingMask = [.width, .height]
                s.onBack = { [weak self] in
                    self?.historyUntil = 0
                    self?.syncHistoryVisibility()
                    self?.needsDisplay = true
                }
                s.onSelectChat = { [weak self] chat in
                    guard let self else { return }
                    self.model.clearAttention()
                    self.model.openChat(chat)
                    self.historyUntil = 0
                    self.syncHistoryVisibility()
                    self.needsDisplay = true
                }
                addSubview(s)
                historyStrip = s
                strip = s
            }
            let agentChanged = (historyStripAgent != model.activeAgent)
            historyStripAgent = model.activeAgent
            strip.frame = NSRect(x: 54, y: 0, width: max(0, bounds.width - 54), height: bounds.height)
            strip.isHidden = false
            strip.update(chats: model.recentChats(limit: 8), agent: model.activeAgent, resetScroll: resetScroll || agentChanged)
        } else if let strip = historyStrip, !strip.isHidden {
            strip.isHidden = true
        }
    }

    init(model: StatusModel, compact: Bool) {
        self.model = model
        self.compact = compact
        super.init(frame: NSRect(x: 0, y: 0, width: compact ? 46 : MascotView.fullWidth, height: 30))
        wantsLayer = true
        allowedTouchTypes = .direct
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = .direct
        tap.delegate = self
        addGestureRecognizer(tap)
        let hold = NSPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.allowedTouchTypes = .direct
        hold.minimumPressDuration = 0.4
        hold.delegate = self
        addGestureRecognizer(hold)
    }
    required init?(coder: NSCoder) { fatalError() }

    static let fullWidth: CGFloat = 604
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: compact ? 46 : Self.fullWidth, height: 30) }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        if (showingPresets || showingHistory), let touch = event.touches(matching: .began, in: self).first {
            if touch.location(in: self).x >= 50 { return false }
        }
        return true
    }

    override func touchesBegan(with event: NSEvent) {
        if !compact, let touch = event.touches(matching: .began, in: self).first {
            let pt = touch.location(in: self)
            if showingPresets || showingHistory {
                super.touchesBegan(with: event)
                return
            }
            if showingDetails {
                if pt.x >= 50 {
                    let (d, l) = model.detailInfo()
                    let state = model.detailsRenderState(showingModelPicker: showingModelPicker, showingQuotas: showingQuotas)
                    highlightedDetailsAction = DetailsRenderer.hitTargets(in: bounds, details: d, limits: l, state: state)
                        .first(where: { $0.rect.insetBy(dx: -3, dy: -2).contains(pt) })?.action
                    if highlightedDetailsAction != nil { needsDisplay = true }
                }
            } else {
                let sc = model.scene()
                highlightedActionId = Renderer.layoutButtons(for: sc, in: bounds)
                    .first(where: { $0.rect.insetBy(dx: -3, dy: -2).contains(pt) })?.action.id
                if highlightedActionId != nil { needsDisplay = true }
            }
        }
        super.touchesBegan(with: event)
    }

    override func touchesEnded(with event: NSEvent) {
        if highlightedActionId != nil || highlightedDetailsAction != nil {
            highlightedActionId = nil
            highlightedDetailsAction = nil
            needsDisplay = true
        }
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        if highlightedActionId != nil || highlightedDetailsAction != nil {
            highlightedActionId = nil
            highlightedDetailsAction = nil
            needsDisplay = true
        }
        super.touchesCancelled(with: event)
    }

    @objc private func tapped(_ g: NSClickGestureRecognizer) {
        if swallowTap { swallowTap = false; return }
        let pt = g.location(in: self)
        if !compact && (showingPresets || showingHistory) {
            if pt.x < 50 { onTap?() }
            return
        }
        if !compact && showingDetails {
            guard pt.x >= 50 else {
                onTap?()
                return
            }
            let (d, l) = model.detailInfo()
            let state = model.detailsRenderState(showingModelPicker: showingModelPicker, showingQuotas: showingQuotas)
            if let hit = DetailsRenderer.hitTargets(in: bounds, details: d, limits: l, state: state)
                .first(where: { $0.rect.insetBy(dx: -3, dy: -2).contains(pt) }) {
                highlightedDetailsAction = hit.action
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                    self?.highlightedDetailsAction = nil
                    self?.needsDisplay = true
                }
                detailsUntil = CACurrentMediaTime() + 15
                switch hit.action {
                case .toggleModelPicker:
                    showingModelPicker.toggle()
                    showingQuotas = false
                    if showingModelPicker && model.activeAgent == .codex {
                        model.refreshCodexModelsIfNeeded()
                    }
                case .selectModel(let modelId):
                    model.selectActiveAgentModel(modelId)
                    showingModelPicker = false
                case .cycleEffort:
                    model.cycleActiveAgentEffort()
                case .toggleQuotas:
                    showingQuotas.toggle()
                    showingModelPicker = false
                    if showingQuotas { model.refreshAntigravityQuotas() }
                case .returnDetails:
                    showingModelPicker = false
                    showingQuotas = false
                }
                needsDisplay = true
                return
            }
            detailsUntil = 0
            showingModelPicker = false
            showingQuotas = false
            needsDisplay = true
            return
        }
        if !compact {
            let sc = model.scene()
            for (action, rect) in Renderer.layoutButtons(for: sc, in: bounds) {
                if rect.insetBy(dx: -3, dy: -2).contains(pt) {
                    highlightedActionId = action.id
                    needsDisplay = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                        self?.highlightedActionId = nil
                        self?.needsDisplay = true
                    }
                    onAction?(action.id)
                    return
                }
            }
        }
        onTap?()
    }

    @objc private func held(_ g: NSPressGestureRecognizer) {
        guard g.state == .began else { return }
        swallowTap = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.swallowTap = false }
        onLongPress?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        if presetsUntil > 0 && !showingPresets { presetsUntil = 0 }
        if historyUntil > 0 && !showingHistory { historyUntil = 0 }
        syncPresetsVisibility()
        syncHistoryVisibility()
        if showingPresets || showingHistory {
            Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height), scene: model.scene(), compact: true)
            return
        }
        if showingDetails {
            if model.activeAgent != .antigravity && showingQuotas { showingQuotas = false }
            if model.activeAgent == .antigravity && showingModelPicker { showingModelPicker = false }
            Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height), scene: model.scene(), compact: true)
            let (d, l) = model.detailInfo()
            let state = model.detailsRenderState(
                showingModelPicker: showingModelPicker,
                showingQuotas: showingQuotas,
                highlightedAction: highlightedDetailsAction
            )
            DetailsRenderer.draw(c, bounds: bounds, details: d, limits: l, state: state)
        } else {
            if showingModelPicker { showingModelPicker = false }
            if showingQuotas { showingQuotas = false }
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: compact, highlightedActionId: highlightedActionId)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let model = StatusModel()
    let trayId = NSTouchBarItem.Identifier("com.touchbaragents.tray")
    let mainId = NSTouchBarItem.Identifier("com.touchbaragents.main")
    var bar: NSTouchBar!
    var trayView: MascotView!
    var fullView: MascotView!
    var statusItem: NSStatusItem!
    var timer: Timer?
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let agentMenu = NSMenu()
    let petMenu = NSMenu()
    let alertsMenu = NSMenu()
    let soundChoiceMenu = NSMenu()
    let alertsMenuItem = NSMenuItem(title: "Alerts", action: nil, keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Start at Login", action: nil, keyEquivalent: "")
    let moveAppsItem = NSMenuItem(title: "Move to Applications…", action: nil, keyEquivalent: "")
    private var showBarObserver: NSObjectProtocol?
    private var lastRenderedIconKey: String = ""

    var keepShowing: Bool {
        get { UserDefaults.standard.object(forKey: "keepShowing") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepShowing") }
    }
    let keepItem = NSMenuItem(title: "Keep on Touch Bar", action: nil, keyEquivalent: "")
    private var steppedAside = false
    private var lastScreenshotCheck = 0.0
    private static let screenshotApps: Set<String> = ["com.apple.screencaptureui", "com.apple.screencapture", "com.apple.Screenshot"]

    private static func screenshotOnScreen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { w in
            let name = (w[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            if name.contains("screencapture") || name == "screenshot" { return true }
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return screenshotApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
        }
    }

    private func checkScreenshot() {
        let now = CACurrentMediaTime()
        guard now - lastScreenshotCheck > 0.4 else { return }
        lastScreenshotCheck = now
        let on = Self.screenshotOnScreen()
        if on, !steppedAside {
            steppedAside = true
            PrivateTouchBar.minimize(bar)
        } else if !on, steppedAside {
            steppedAside = false
            if keepShowing { showBar() }
        }
    }

    var autoShow: Bool {
        get { UserDefaults.standard.object(forKey: "autoShow") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoShow") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        signal(SIGPIPE, SIG_IGN)
        guard AppLaunchCoordinator.prepareOnLaunch() else {
            NSApp.terminate(nil)
            return
        }
        LaunchAtLoginManager.migrateLegacyLaunchAgentsIfNeeded()
        AgentHookInstaller.shared.syncOnLaunchIfNeeded()

        showBarObserver = DistributedNotificationCenter.default().addObserver(
            forName: AppLaunchCoordinator.showBarNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.model.clearAttention()
            self?.showBar()
        }

        if StatusModel.canUseUserNotifications {
            UNUserNotificationCenter.current().delegate = self
            if model.alertBannerEnabled {
                model.requestNotificationPermission()
            }
        }
        let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
        Renderer.workingTitleWidth = SpinnerVerbs.all
            .map { NSAttributedString(string: $0 + "...", attributes: [.font: titleFont]).size().width }
            .max() ?? 82
        fullView = MascotView(model: model, compact: false)
        fullView.widthAnchor.constraint(equalToConstant: MascotView.fullWidth).isActive = true
        trayView = MascotView(model: model, compact: true)
        trayView.widthAnchor.constraint(equalToConstant: 46).isActive = true
        trayView.onTap = { [weak self] in
            self?.model.clearAttention()
            self?.showBar()
        }
        trayView.onLongPress = { [weak self] in
            self?.model.clearAttention()
            self?.showDetailsBar()
        }
        fullView.onTap = { [weak self] in
            self?.model.clearAttention()
            self?.model.activateFocusApp()
        }
        fullView.onLongPress = { [weak self] in
            self?.model.clearAttention()
            self?.fullView.toggleDetails()
        }
        fullView.onAction = { [weak self] id in
            guard let self else { return }
            self.model.clearAttention()
            switch id {
            case "allow", "deny", "open":
                self.model.respondToApproval(id)
            case "new_thread":
                self.model.openNewCodexThread()
            case "open_project":
                self.model.openLastProject()
            case "toggle_presets":
                self.fullView.togglePresets()
            case "toggle_history":
                self.fullView.toggleHistory()
            case "toggle_details":
                self.fullView.toggleDetails()
            default:
                break
            }
            self.fullView.needsDisplay = true
        }

        bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [mainId]

        let tray = NSCustomTouchBarItem(identifier: trayId)
        tray.view = trayView
        PrivateTouchBar.addSystemTrayItem(tray)
        PrivateTouchBar.setControlStripPresence(trayId, true)
        PrivateTouchBar.showCloseBox(false)

        setupMenuBar()

        model.onMoodChange = { [weak self] m in
            guard let self else { return }
            if m == .working || m == .waiting {
                self.fullView.presetsUntil = 0
                self.fullView.historyUntil = 0
            }
            guard !self.steppedAside else { return }
            if self.keepShowing || (self.autoShow && m != .idle) { self.showBar() }
        }
        model.tick()
        showBar()

        timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.frame() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func frame() {
        model.tick()
        checkScreenshot()
        let iconKey = "\(model.activeAgent.rawValue):\(PetStore.shared.activePet.id)"
        if iconKey != lastRenderedIconKey {
            lastRenderedIconKey = iconKey
            statusItem.button?.image = Self.menuIcon(agent: model.activeAgent)
        }
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc func showBar() { PrivateTouchBar.present(bar, trayId: trayId) }
    @objc func hideBar() { PrivateTouchBar.minimize(bar) }
    @objc func showDetailsBar() {
        showBar()
        fullView.closeOverlays()
        fullView.detailsUntil = CACurrentMediaTime() + 15
        if model.activeAgent == .antigravity {
            model.refreshAntigravityQuotas()
        } else if model.activeAgent == .codex {
            model.refreshCodexModelsIfNeeded()
        }
        fullView.needsDisplay = true
    }

    @objc func showPresetsBar() {
        showBar()
        fullView.openPresets()
    }

    @objc func showHistoryBar() {
        showBar()
        fullView.openHistory()
    }

    @objc func editCustomPresets() {
        PresetStore.shared.openCustomPresetsFile()
    }

    @objc private func toggleKeep(_ sender: NSMenuItem) {
        keepShowing.toggle()
        sender.state = keepShowing ? .on : .off
        if keepShowing { showBar() }
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier id: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard id == mainId else { return nil }
        let item = NSCustomTouchBarItem(identifier: id)
        item.view = fullView
        return item
    }

    // MARK: Menu bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        lastRenderedIconKey = "\(model.activeAgent.rawValue):\(PetStore.shared.activePet.id)"
        statusItem.button?.image = Self.menuIcon(agent: model.activeAgent)
        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show on Touch Bar", action: #selector(showBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Session Details (15s)", action: #selector(showDetailsBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Presets & Workflows (20s)", action: #selector(showPresetsBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Switch Chat / Thread (20s)", action: #selector(showHistoryBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Edit Custom Presets…", action: #selector(editCustomPresets), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Hide from Touch Bar", action: #selector(hideBar), keyEquivalent: "").target = self
        keepItem.action = #selector(toggleKeep(_:))
        keepItem.target = self
        keepItem.state = keepShowing ? .on : .off
        menu.addItem(keepItem)
        let auto = menu.addItem(withTitle: "Pop up when status changes", action: #selector(toggleAuto(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = autoShow ? .on : .off
        menu.addItem(alertsMenuItem)
        menu.setSubmenu(alertsMenu, for: alertsMenuItem)
        rebuildAlertsMenu()
        menu.addItem(.separator())

        let agentItem = menu.addItem(withTitle: "Agent", action: nil, keyEquivalent: "")
        menu.setSubmenu(agentMenu, for: agentItem)
        rebuildAgentMenu()

        let petItem = menu.addItem(withTitle: "Pet", action: nil, keyEquivalent: "")
        menu.setSubmenu(petMenu, for: petItem)
        rebuildPetMenu()

        let previewMenu = NSMenu()
        for (title, m) in [("Idle", Mood.idle), ("Working", .working), ("Needs you", .waiting), ("Done", .done)] {
            let it = previewMenu.addItem(withTitle: title, action: #selector(preview(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
        }
        let p = menu.addItem(withTitle: "Preview animation", action: nil, keyEquivalent: "")
        menu.setSubmenu(previewMenu, for: p)
        menu.addItem(.separator())

        loginItem.action = #selector(toggleStartAtLogin(_:))
        loginItem.target = self
        loginItem.state = LaunchAtLoginManager.isEnabled ? .on : .off
        menu.addItem(loginItem)

        let hooksItem = menu.addItem(withTitle: "Setup / Repair Agent Hooks…", action: #selector(setupAgentHooks(_:)), keyEquivalent: "")
        hooksItem.target = self

        moveAppsItem.action = #selector(moveToApplications(_:))
        moveAppsItem.target = self
        moveAppsItem.isHidden = AppLaunchCoordinator.isInApplicationsFolder
        menu.addItem(moveAppsItem)

        menu.addItem(.separator())
        let versionStr = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.1.0"
        let versionItem = menu.addItem(withTitle: "TouchBar Agents v\(versionStr)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(withTitle: "Quit TouchBar Agents", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    private func rebuildPetMenu() {
        petMenu.removeAllItems()
        PetStore.shared.refreshIfNeeded(force: true)
        let codexPet = PetStore.shared.codexSelectedPet
        let overrideId = PetStore.shared.overridePetId

        let follow = petMenu.addItem(withTitle: "Follow Codex (\(codexPet.name))", action: #selector(selectPet(_:)), keyEquivalent: "")
        follow.target = self
        follow.representedObject = ""
        follow.state = (overrideId == nil || overrideId?.isEmpty == true) ? .on : .off

        petMenu.addItem(.separator())
        for pet in PetStore.shared.catalog {
            let title = pet.isCustom ? "\(pet.name) (Custom)" : pet.name
            let it = petMenu.addItem(withTitle: title, action: #selector(selectPet(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = pet.id
            it.state = (overrideId == pet.id) ? .on : .off
        }
    }

    private func rebuildAgentMenu() {
        agentMenu.removeAllItems()
        let activeName: String = switch model.activeAgent {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .claude: "Claude Code"
        }
        let pref = model.agentPreference
        let options: [(String, StatusModel.AgentPreference)] = [
            ("Auto (\(activeName))", .auto),
            ("Codex", .codex),
            ("Antigravity", .antigravity),
            ("Claude Code", .claude),
        ]
        for (title, val) in options {
            let it = agentMenu.addItem(withTitle: title, action: #selector(selectAgent(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = val.rawValue
            it.state = (pref == val) ? .on : .off
        }
    }

    private func rebuildAlertsMenu() {
        alertsMenu.removeAllItems()
        soundChoiceMenu.removeAllItems()

        var modes: [String] = []
        if model.alertSoundEnabled { modes.append("Sound") }
        if model.alertBannerEnabled { modes.append("Banner") }
        alertsMenuItem.title = modes.isEmpty ? "Alerts (Off)" : "Alerts (\(modes.joined(separator: " + ")))"

        let soundItem = alertsMenu.addItem(withTitle: "Sound Chime", action: #selector(toggleAlertSound(_:)), keyEquivalent: "")
        soundItem.target = self
        soundItem.state = model.alertSoundEnabled ? .on : .off

        let bannerItem = alertsMenu.addItem(withTitle: "Notification Banner", action: #selector(toggleAlertBanner(_:)), keyEquivalent: "")
        bannerItem.target = self
        bannerItem.state = model.alertBannerEnabled ? .on : .off

        alertsMenu.addItem(.separator())

        let doneItem = alertsMenu.addItem(withTitle: "Chime on Done! (Green)", action: #selector(toggleAlertOnDone(_:)), keyEquivalent: "")
        doneItem.target = self
        doneItem.state = model.alertOnDone ? .on : .off

        let waitItem = alertsMenu.addItem(withTitle: "Chime on Needs you (Red)", action: #selector(toggleAlertOnWaiting(_:)), keyEquivalent: "")
        waitItem.target = self
        waitItem.state = model.alertOnWaiting ? .on : .off

        alertsMenu.addItem(.separator())

        for snd in StatusModel.availableAlertSounds {
            let label = snd == "Auto" ? "Auto (Glass / Tink)" : snd
            let it = soundChoiceMenu.addItem(withTitle: label, action: #selector(selectAlertSound(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = snd
            it.state = (model.alertSoundName == snd) ? .on : .off
        }
        let soundPicker = alertsMenu.addItem(withTitle: "Chime Sound", action: nil, keyEquivalent: "")
        alertsMenu.setSubmenu(soundChoiceMenu, for: soundPicker)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let s = model.scene()
        let mascot: String = switch model.activeAgent {
        case .antigravity: "Antigravity"
        case .claude: "Claude"
        case .codex: PetStore.shared.activePet.name
        }
        statusLine.title = "\(mascot) · \(s.title.trimmingCharacters(in: CharacterSet(charactersIn: "."))) — \(s.subtitle)"
        loginItem.state = LaunchAtLoginManager.isEnabled ? .on : .off
        moveAppsItem.isHidden = AppLaunchCoordinator.isInApplicationsFolder
        rebuildAlertsMenu()
        rebuildAgentMenu()
        rebuildPetMenu()
    }

    @objc private func toggleStartAtLogin(_ sender: NSMenuItem) {
        let target = !LaunchAtLoginManager.isEnabled
        do {
            try LaunchAtLoginManager.setEnabled(target)
            sender.state = LaunchAtLoginManager.isEnabled ? .on : .off
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not update Start at Login"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func setupAgentHooks(_ sender: Any?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let report = AgentHookInstaller.shared.syncAll(forceSetupMissingTools: true)
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = report.errorMessage == nil ? "Agent Hooks Ready" : "Agent Hook Setup Incomplete"
                var body = "Codex CLI: \(report.codexStatus)\nClaude Code: \(report.claudeStatus)\nAntigravity: \(report.antigravityStatus)"
                if report.trustedCount > 0 {
                    body += "\n\nTrusted \(report.trustedCount) Codex hook entry(s)."
                }
                if let err = report.errorMessage {
                    body += "\n\nDetails:\n\(err)"
                    alert.alertStyle = .warning
                } else {
                    alert.alertStyle = .informational
                }
                alert.informativeText = body
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func moveToApplications(_ sender: Any?) {
        AppLaunchCoordinator.promptAndMoveToApplications(ifFromDiskImage: false)
    }

    @objc private func toggleAlertSound(_ sender: NSMenuItem) {
        model.alertSoundEnabled.toggle()
        if model.alertSoundEnabled {
            model.playAlertSound(named: StatusModel.resolvedSoundName(setting: model.alertSoundName, mood: .done))
        }
        rebuildAlertsMenu()
    }

    @objc private func toggleAlertBanner(_ sender: NSMenuItem) {
        model.alertBannerEnabled.toggle()
        if model.alertBannerEnabled {
            model.requestNotificationPermission { [weak self] granted in
                guard let self else { return }
                if !granted {
                    self.model.showToast("Allow notifications in System Settings")
                }
            }
        }
        rebuildAlertsMenu()
    }

    @objc private func toggleAlertOnDone(_ sender: NSMenuItem) {
        model.alertOnDone.toggle()
        rebuildAlertsMenu()
    }

    @objc private func toggleAlertOnWaiting(_ sender: NSMenuItem) {
        model.alertOnWaiting.toggle()
        rebuildAlertsMenu()
    }

    @objc private func selectAlertSound(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        model.alertSoundName = name
        model.playAlertSound(named: StatusModel.resolvedSoundName(setting: name, mood: .done))
        rebuildAlertsMenu()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if #available(macOS 11.0, *) {
            completionHandler([.banner, .list])
        } else {
            completionHandler([.alert])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let rawAgent = info["agent"] as? String,
           let agent = AgentKind(rawValue: rawAgent) {
            let sid = info["sessionId"] as? String
            model.clearAttention()
            model.activateApp(for: agent, sessionId: sid)
        }
        completionHandler()
    }

    @objc private func selectAgent(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pref = StatusModel.AgentPreference(rawValue: raw) else { return }
        model.agentPreference = pref
        model.tick()
        lastRenderedIconKey = "\(model.activeAgent.rawValue):\(PetStore.shared.activePet.id)"
        statusItem.button?.image = Self.menuIcon(agent: model.activeAgent)
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc private func selectPet(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        PetStore.shared.overridePetId = id.isEmpty ? nil : id
        lastRenderedIconKey = "\(model.activeAgent.rawValue):\(PetStore.shared.activePet.id)"
        statusItem.button?.image = Self.menuIcon(agent: model.activeAgent)
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc private func toggleAuto(_ sender: NSMenuItem) {
        autoShow.toggle()
        sender.state = autoShow ? .on : .off
    }

    @objc private func preview(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mood(rawValue: raw) else { return }
        showBar()
        model.startPreview(m)
    }

    private static func menuIcon(agent: AgentKind) -> NSImage {
        let img = NSImage(size: NSSize(width: 24, height: 18), flipped: true) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            Renderer.draw(c, bounds: r, scene: Scene(mood: .idle, t: 0, title: "", subtitle: "", agent: agent), compact: true)
            return true
        }
        return img
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
