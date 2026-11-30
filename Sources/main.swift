import Cocoa
import QuartzCore
import SQLite3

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

    private(set) var mood: Mood = .idle
    private(set) var animStart = CACurrentMediaTime()
    private(set) var sessions: [Session] = []
    private var lastPoll = 0.0
    private var lastDiscovery = 0.0
    private var lastSqliteSignature = ""
    private var candidates: [String: RolloutCandidate] = [:]
    private var rolloutDetails: [String: (path: String, details: SessionDetails)] = [:]
    private var preview: (mood: Mood, until: Double)?
    var onMoodChange: ((Mood) -> Void)?

    func tick() {
        let now = CACurrentMediaTime()
        guard now - lastPoll >= 0.4 else { return }
        lastPoll = now

        refreshRolloutCandidatesIfNeeded(now: now)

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
                tool: info.liveTool
            )
            if let existing = byId[sid] {
                if rSess.updated > existing.updated + 0.8 {
                    byId[sid] = rSess
                }
            } else {
                byId[sid] = rSess
            }
        }
        rolloutDetails = latestRolloutDetails
        sessions = Array(byId.values)

        var m = computeMood()
        if let p = preview {
            if now < p.until { m = p.mood } else { preview = nil }
        }
        setMood(m)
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
            let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 4).map(String.init)
            guard parts.count >= 4, let since = Double(parts[1]), let ws = Double(parts[2]), let up = Double(parts[3]) else { continue }
            if now - up > sessionWindow { try? fm.removeItem(at: url); continue }
            out.append(Session(id: f, state: parts[0], since: since, workStart: ws, updated: up, tool: parts.count > 4 ? parts[4] : ""))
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
        if !waiting.isEmpty { return .waiting }
        if !working.isEmpty { return .working }
        if !done.isEmpty { return .done }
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
            d = info
        }
        let l = d?.limits.active(lastReply: d?.lastReply)
        detailCache = (now, sid, d, l)
        return (d, l)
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

    // MARK: Jump to the session (tap)

    func activateFocusApp() {
        var target: NSRunningApplication?
        let sid = focusSession?.id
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

        if target == nil {
            target = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first
        }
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

    // MARK: Text for the bar

    func scene() -> Scene {
        let t = CACurrentMediaTime() - animStart
        let now = Date().timeIntervalSince1970
        let isPreview = preview != nil
        switch mood {
        case .idle:
            return Scene(mood: .idle, t: t, title: "Ready", subtitle: "Waiting for your prompt")
        case .waiting:
            let n = waiting.count
            return Scene(
                mood: .waiting,
                t: t,
                title: "Needs you",
                subtitle: n > 1 ? "\(n) sessions are asking for permission" : "Codex is asking for permission"
            )
        case .working:
            let dots = String(repeating: ".", count: Int(t * 2.5) % 4)
            let w = working.sorted { $0.updated > $1.updated }
            var sub: String
            if let s = w.first, !isPreview {
                sub = "\(Self.label(for: s.tool)) · \(Self.duration(now - s.workStart))"
                if w.count > 1 { sub += " · \(w.count) sessions" }
            } else {
                sub = "Editing files · \(Self.duration(t))"
            }
            let seed = Int(working.first?.workStart ?? 0) % SpinnerVerbs.all.count
            let verb = SpinnerVerbs.all[(seed + Int(t / 3.2) * 11) % SpinnerVerbs.all.count]
            return Scene(mood: .working, t: t, title: verb + dots, subtitle: sub)
        case .done:
            var sub = "All finished"
            if let s = done.max(by: { $0.since < $1.since }), !isPreview, s.workStart > 0, s.since > s.workStart {
                sub = "Finished in \(Self.duration(s.since - s.workStart))"
            }
            return Scene(mood: .done, t: t, title: "Done!", subtitle: sub)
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

final class MascotView: NSView {
    let model: StatusModel
    let compact: Bool
    var onTap: (() -> Void)?
    var onLongPress: (() -> Void)?
    private var swallowTap = false
    var detailsUntil: Double = 0
    var showingDetails: Bool { !compact && CACurrentMediaTime() < detailsUntil }
    func toggleDetails() { detailsUntil = showingDetails ? 0 : CACurrentMediaTime() + 15 }

    init(model: StatusModel, compact: Bool) {
        self.model = model
        self.compact = compact
        super.init(frame: NSRect(x: 0, y: 0, width: compact ? 46 : MascotView.fullWidth, height: 30))
        wantsLayer = true
        let tap = NSClickGestureRecognizer(target: self, action: #selector(tapped))
        tap.allowedTouchTypes = .direct
        addGestureRecognizer(tap)
        let hold = NSPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.allowedTouchTypes = .direct
        hold.minimumPressDuration = 0.4
        addGestureRecognizer(hold)
    }
    required init?(coder: NSCoder) { fatalError() }

    static let fullWidth: CGFloat = 660
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: compact ? 46 : Self.fullWidth, height: 30) }

    @objc private func tapped() {
        if swallowTap { swallowTap = false; return }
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
        if showingDetails {
            Renderer.draw(c, bounds: NSRect(x: 0, y: 0, width: 46, height: bounds.height), scene: model.scene(), compact: true)
            let (d, l) = model.detailInfo()
            DetailsRenderer.draw(c, bounds: bounds, details: d, limits: l)
        } else {
            Renderer.draw(c, bounds: bounds, scene: model.scene(), compact: compact)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate, NSMenuDelegate {
    let model = StatusModel()
    let trayId = NSTouchBarItem.Identifier("com.touchbarcodex.tray")
    let mainId = NSTouchBarItem.Identifier("com.touchbarcodex.main")
    var bar: NSTouchBar!
    var trayView: MascotView!
    var fullView: MascotView!
    var statusItem: NSStatusItem!
    var timer: Timer?
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let petMenu = NSMenu()
    private var lastRenderedPetId: String = ""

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
        let titleFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
        Renderer.workingTitleWidth = SpinnerVerbs.all
            .map { NSAttributedString(string: $0 + "...", attributes: [.font: titleFont]).size().width }
            .max() ?? 82
        fullView = MascotView(model: model, compact: false)
        fullView.widthAnchor.constraint(equalToConstant: MascotView.fullWidth).isActive = true
        trayView = MascotView(model: model, compact: true)
        trayView.widthAnchor.constraint(equalToConstant: 46).isActive = true
        trayView.onTap = { [weak self] in self?.showBar() }
        trayView.onLongPress = { [weak self] in self?.showDetailsBar() }
        fullView.onTap = { [weak self] in self?.model.activateFocusApp() }
        fullView.onLongPress = { [weak self] in self?.fullView.toggleDetails() }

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
            guard let self, !self.steppedAside else { return }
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
        let activeId = PetStore.shared.activePet.id
        if activeId != lastRenderedPetId {
            lastRenderedPetId = activeId
            statusItem.button?.image = Self.menuIcon()
        }
        fullView.needsDisplay = true
        trayView.needsDisplay = true
    }

    @objc func showBar() { PrivateTouchBar.present(bar, trayId: trayId) }
    @objc func hideBar() { PrivateTouchBar.minimize(bar) }
    @objc func showDetailsBar() {
        showBar()
        fullView.detailsUntil = CACurrentMediaTime() + 15
        fullView.needsDisplay = true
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
        lastRenderedPetId = PetStore.shared.activePet.id
        statusItem.button?.image = Self.menuIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show on Touch Bar", action: #selector(showBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show Session Details (15s)", action: #selector(showDetailsBar), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Hide from Touch Bar", action: #selector(hideBar), keyEquivalent: "").target = self
        keepItem.action = #selector(toggleKeep(_:))
        keepItem.target = self
        keepItem.state = keepShowing ? .on : .off
        menu.addItem(keepItem)
        let auto = menu.addItem(withTitle: "Pop up when status changes", action: #selector(toggleAuto(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = autoShow ? .on : .off
        menu.addItem(.separator())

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
        menu.addItem(withTitle: "Quit Touchbar Codex", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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

    func menuWillOpen(_ menu: NSMenu) {
        let s = model.scene()
        let pet = PetStore.shared.activePet.name
        statusLine.title = "\(pet) · \(s.title.trimmingCharacters(in: CharacterSet(charactersIn: "."))) — \(s.subtitle)"
        rebuildPetMenu()
    }

    @objc private func selectPet(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        PetStore.shared.overridePetId = id.isEmpty ? nil : id
        lastRenderedPetId = PetStore.shared.activePet.id
        statusItem.button?.image = Self.menuIcon()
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

    private static func menuIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 24, height: 18), flipped: true) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            Renderer.draw(c, bounds: r, scene: Scene(mood: .idle, t: 0, title: "", subtitle: ""), compact: true)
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
