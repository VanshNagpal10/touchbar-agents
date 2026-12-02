import Cocoa
import QuartzCore
import SQLite3

/// Discovers Antigravity's local Language Server (`~/.gemini/antigravity/daemon/hub_*.json`),
/// reads live conversation state (`conversation_summaries.db` + `transcript.jsonl`),
/// and polls `GetUserStatus` for plan, model quota, and credit limits.
final class AntigravityMonitor {
    struct HubConfig {
        let port: Int
        let csrfToken: String
    }

    struct QuotaInfo: Equatable {
        var remainingFraction: Double = 1.0
        var resetTime: Double = 0
    }

    struct ModelQuota: Equatable {
        var id: String
        var label: String
        var remainingFraction: Double
        var resetTime: Double
        var isAvailable: Bool
        var tagTitle: String
    }

    struct UserQuotaSnapshot: Equatable {
        var planName: String = ""
        var promptCredits: Int = 0
        var monthlyPromptCredits: Int = 0
        var flowCredits: Int = 0
        var monthlyFlowCredits: Int = 0
        var modelQuotas: [String: QuotaInfo] = [:] // keyed by normalized label
        var orderedModels: [ModelQuota] = []
    }

    struct ConversationState {
        var id: String = ""
        var title: String = ""
        var status: String = ""         // "idle" | "working" | "waiting" | "done"
        var since: Double = 0
        var workStart: Double = 0
        var updated: Double = 0
        var tool: String = ""
        var toolDetail: String = ""
        var diffAdded: Int = 0
        var diffRemoved: Int = 0
        var modelSlug: String = ""
        var modelLabel: String = ""
        var contextTokens: Int = 0
        var contextLimit: Int = 1_000_000
        var project: String = ""
        var projectId: String = ""
        var cwd: String = ""
    }

    private struct DbChatEntry {
        let id: String
        let title: String
        let exactTitle: String
        let project: String
        let cwd: String
        let projectId: String
        let updatedAt: Double
    }

    static let agyHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity")
    private let homeDir: URL

    init(homeDir: URL = AntigravityMonitor.agyHome) {
        self.homeDir = homeDir
    }

    private let lock = NSLock()
    private var lastHubCheck = 0.0
    private var cachedHub: HubConfig?
    private var lastQuotaFetch = 0.0
    private var quotaInFlight = false
    private var quotaSnapshot = UserQuotaSnapshot()

    private var lastDbSignature = ""
    private var lastDbCheck = 0.0
    private(set) var conversations: [ConversationState] = []
    private var cachedChatHistory: [DbChatEntry] = []
    private var fallbackTitleCache: [String: String] = [:]
    private var transcriptOffsets: [String: UInt64] = [:]
    private var transcriptCache: [String: ConversationState] = [:]
    private var transcriptTails: [String: Data] = [:]
    private var lastDoneById: [String: Double] = [:]
    private var prevStatusById: [String: String] = [:]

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

    private let rpcSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 3.0
        return URLSession(configuration: cfg)
    }()

    func currentQuota() -> UserQuotaSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return quotaSnapshot
    }

    func refreshQuotaNow(minAge: Double = 2.0) {
        let now = CACurrentMediaTime()
        if cachedHub == nil {
            lastHubCheck = 0
            refreshHubIfNeeded(now: now)
        }
        fetchQuotaIfNeeded(now: now, minInterval: minAge)
    }

    func tick() {
        let now = CACurrentMediaTime()
        refreshHubIfNeeded(now: now)
        fetchQuotaIfNeeded(now: now)
        refreshConversationsIfNeeded(now: now)
    }

    // MARK: - Hub Discovery & Language Server RPC

    private func refreshHubIfNeeded(now: Double) {
        guard now - lastHubCheck >= 5.0 else { return }
        lastHubCheck = now
        let daemonDir = homeDir.appendingPathComponent("daemon")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: daemonDir.path) else { return }
        let hubFiles = files.filter { $0.hasPrefix("hub_") && $0.hasSuffix(".json") }
        var best: (Date, HubConfig)?
        for f in hubFiles {
            let url = daemonDir.appendingPathComponent(f)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let port = obj["httpPort"] as? Int,
                  let token = obj["csrfToken"] as? String else { continue }
            if let pid = obj["pid"] as? Int, pid > 0, kill(pid_t(pid), 0) != 0 { continue }
            if best == nil || mtime > best!.0 {
                best = (mtime, HubConfig(port: port, csrfToken: token))
            }
        }
        cachedHub = best?.1
    }

    private func fetchQuotaIfNeeded(now: Double, minInterval: Double = 15.0) {
        guard let hub = cachedHub else { return }
        lock.lock()
        let inFlight = quotaInFlight
        let elapsed = now - lastQuotaFetch
        if inFlight || elapsed < minInterval {
            lock.unlock()
            return
        }
        lastQuotaFetch = now
        quotaInFlight = true
        lock.unlock()

        guard let url = URL(string: "http://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/GetUserStatus") else {
            lock.lock()
            quotaInFlight = false
            lock.unlock()
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(hub.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = Data("{}".utf8)

        rpcSession.dataTask(with: req) { [weak self] data, _, _ in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.quotaInFlight = false
                self.lock.unlock()
            }
            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let us = root["userStatus"] as? [String: Any] else { return }

            var snap = UserQuotaSnapshot()
            if let ps = us["planStatus"] as? [String: Any] {
                if let pi = ps["planInfo"] as? [String: Any] {
                    snap.planName = pi["planName"] as? String ?? ""
                    snap.monthlyPromptCredits = (pi["monthlyPromptCredits"] as? NSNumber)?.intValue ?? 0
                    snap.monthlyFlowCredits = (pi["monthlyFlowCredits"] as? NSNumber)?.intValue ?? 0
                }
                snap.promptCredits = (ps["availablePromptCredits"] as? NSNumber)?.intValue ?? 0
                snap.flowCredits = (ps["availableFlowCredits"] as? NSNumber)?.intValue ?? 0
            }
            if let mcd = us["cascadeModelConfigData"] as? [String: Any],
               let models = mcd["clientModelConfigs"] as? [[String: Any]] {
                var groupNames: [String: String] = [:]
                if let grouped = mcd["groupedModels"] as? [String: [String: Any]] {
                    for (gk, gObj) in grouped {
                        if let dn = gObj["displayName"] as? String, !dn.isEmpty {
                            groupNames[gk] = dn
                        }
                    }
                }

                var availableModels: [ModelQuota] = []
                var unavailableModels: [ModelQuota] = []

                for m in models {
                    guard let label = (m["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !label.isEmpty else { continue }
                    let modelId = (m["modelId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let disabled = (m["disabled"] as? Bool) ?? false
                    let tagTitle = (m["tagTitle"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let qi = m["quotaInfo"] as? [String: Any]
                    let remNum = qi?["remainingFraction"] as? NSNumber
                    let resetEpoch = (qi?["resetTime"] as? String).flatMap { self.parseDate($0)?.timeIntervalSince1970 } ?? 0
                    let hasQuota = !disabled && (remNum != nil || resetEpoch > 0)
                    let rem = hasQuota ? max(0.0, min(1.0, remNum?.doubleValue ?? 0.0)) : 0.0

                    let groupedDisplay = groupNames.first(where: { modelId == $0.key || modelId.hasPrefix($0.key + "-") })?.value
                    let baseLabel = groupedDisplay ?? Self.baseModelLabel(label)
                    let baseKey = baseLabel.lowercased()

                    if hasQuota {
                        let qInfo = QuotaInfo(remainingFraction: rem, resetTime: resetEpoch)
                        snap.modelQuotas[label.lowercased()] = qInfo
                        if snap.modelQuotas[baseKey] == nil { snap.modelQuotas[baseKey] = qInfo }
                        if !modelId.isEmpty { snap.modelQuotas[modelId.lowercased()] = qInfo }
                    }

                    let candidateList = hasQuota ? availableModels : unavailableModels
                    let isDuplicateSamePool = candidateList.contains {
                        $0.id == baseKey &&
                        $0.isAvailable == hasQuota &&
                        abs($0.remainingFraction - rem) < 0.001 &&
                        abs($0.resetTime - resetEpoch) < 2.0
                    }
                    if !isDuplicateSamePool {
                        let alreadyHasBase = candidateList.contains { $0.id == baseKey }
                        let display = alreadyHasBase ? label : baseLabel
                        let item = ModelQuota(
                            id: alreadyHasBase ? label.lowercased() : baseKey,
                            label: display,
                            remainingFraction: rem,
                            resetTime: resetEpoch,
                            isAvailable: hasQuota,
                            tagTitle: tagTitle
                        )
                        if hasQuota { availableModels.append(item) } else { unavailableModels.append(item) }
                    }
                }
                snap.orderedModels = availableModels + unavailableModels
            }
            self.lock.lock()
            self.quotaSnapshot = snap
            self.lock.unlock()
        }.resume()
    }

    func createNewConversation() {
        openPreset(prompt: "")
    }

    func openPreset(prompt: String) {
        // `antigravity://open` (with optional `?prompt=`) triggers `deepLinkListener` -> `goToHome`
        // pre-filled with the command or prompt, and brings Antigravity forward.
        var comps = URLComponents()
        comps.scheme = "antigravity"
        comps.host = "open"
        if !prompt.isEmpty {
            comps.queryItems = [URLQueryItem(name: "prompt", value: prompt)]
        }
        if let url = comps.url, NSWorkspace.shared.open(url) {
            return
        }
        focusApp()
    }

    func focusApp() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").first {
            if #available(macOS 14.0, *) {
                app.activate(options: [.activateAllWindows])
            } else {
                app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
            }
        }
    }

    func recentChats(activeId: String?, limit: Int = 8) -> [RecentChat] {
        let now = CACurrentMediaTime()
        if cachedChatHistory.isEmpty || now - lastDbCheck >= 1.5 {
            refreshConversationsIfNeeded(now: now)
        }
        let statusById = Dictionary(conversations.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
        return cachedChatHistory.prefix(limit).map { item in
            let state = statusById[item.id] ?? ""
            return RecentChat(
                id: item.id,
                agent: .antigravity,
                title: item.title,
                exactMatchTitle: item.exactTitle,
                project: item.project,
                cwd: item.cwd,
                projectId: item.projectId,
                updatedAt: item.updatedAt,
                liveState: state,
                isCurrent: item.id == activeId
            )
        }
    }

    func openConversation(_ chat: RecentChat) {
        focusApp()
        if !chat.exactMatchTitle.isEmpty, Self.pressConversationRowAX(matchingTitle: chat.exactMatchTitle) {
            return
        }
        if !chat.projectId.isEmpty {
            var comps = URLComponents()
            comps.scheme = "antigravity"
            comps.host = "open"
            comps.queryItems = [URLQueryItem(name: "project", value: chat.projectId)]
            if let url = comps.url, NSWorkspace.shared.open(url) {
                if !chat.exactMatchTitle.isEmpty && AXIsProcessTrusted() {
                    let targetTitle = chat.exactMatchTitle
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
                        _ = Self.pressConversationRowAX(matchingTitle: targetTitle)
                    }
                }
                return
            }
        }
    }

    private static func pressConversationRowAX(matchingTitle rawTitle: String) -> Bool {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").first else {
            return false
        }
        let wanted = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return false }

        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return false }

        let targetRoles: Set<String> = [
            kAXButtonRole as String,
            "AXLink",
            kAXRowRole as String,
            "AXTabButton",
        ]
        for win in wins {
            if let match = findAXElement(in: win, matchingTitle: wanted, allowedRoles: targetRoles, depth: 0) {
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                if AXUIElementPerformAction(match, kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    private static func findAXElement(
        in el: AXUIElement,
        matchingTitle wanted: String,
        allowedRoles: Set<String>,
        depth: Int
    ) -> AXUIElement? {
        guard depth < 16 else { return nil }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? ""
        if allowedRoles.contains(role) {
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                var valRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, attr as CFString, &valRef) == .success,
                   let str = (valRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !str.isEmpty,
                   (str == wanted || str.hasPrefix(wanted + "\n") || str.hasPrefix(wanted + " ·")) {
                    return el
                }
            }
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return nil }
        for child in children {
            if let found = findAXElement(in: child, matchingTitle: wanted, allowedRoles: allowedRoles, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    // MARK: - SQLite + Transcript Reading

    private func refreshConversationsIfNeeded(now: Double) {
        let fm = FileManager.default
        let dbURL = homeDir.appendingPathComponent("conversation_summaries.db")
        let walURL = homeDir.appendingPathComponent("conversation_summaries.db-wal")
        let mtimeStr: (String) -> String = { p in
            guard let attrs = try? fm.attributesOfItem(atPath: p) else { return "0" }
            let d = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return "\(Int(d)):\(sz)"
        }
        let sig = "\(mtimeStr(dbURL.path))|\(mtimeStr(walURL.path))"
        guard sig != lastDbSignature || now - lastDbCheck >= 1.5 else { return }
        lastDbSignature = sig
        lastDbCheck = now

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { return }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT conversation_id, title, preview, project_id, status, not_fully_idle, workspace_uris, step_count, last_modified_time
        FROM conversation_summaries
        WHERE killed = 0
        ORDER BY last_modified_time DESC
        LIMIT 14
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        let wallNow = Date().timeIntervalSince1970
        var list: [ConversationState] = []
        var history: [DbChatEntry] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let str: (Int32) -> String = { idx in
                guard let p = sqlite3_column_text(stmt, idx) else { return "" }
                return String(cString: p)
            }
            let cid = str(0)
            guard !cid.isEmpty else { continue }
            let title = str(1)
            let preview = str(2)
            let projectId = str(3)
            let rawStatus = str(4)
            let notIdle = sqlite3_column_int(stmt, 5) != 0
            let urisJson = str(6)
            let stepCount = Int(sqlite3_column_int(stmt, 7))
            let modEpoch = parseSqliteTimestamp(str(8)) ?? 0

            let cwd = parseFirstWorkspacePath(urisJson) ?? ""
            let project = cwd.isEmpty ? "" : (cwd as NSString).lastPathComponent

            if !title.isEmpty || !preview.isEmpty || stepCount > 0 {
                let rawDisplay = !title.isEmpty ? title : (!preview.isEmpty ? preview : cachedFallbackTitle(for: cid, stepCount: stepCount))
                history.append(DbChatEntry(
                    id: cid,
                    title: RecentChat.cleanTitle(rawDisplay, fallback: "Recent Chat"),
                    exactTitle: title.trimmingCharacters(in: .whitespacesAndNewlines),
                    project: project,
                    cwd: cwd,
                    projectId: projectId,
                    updatedAt: modEpoch,
                    ))
            }

            // Only keep conversations active within the last 12 hours for live bar mood
            if modEpoch > 0 && wallNow - modEpoch > 12 * 3600 { continue }
            guard list.count < 8 else { continue }

            var st = readTranscript(conversationId: cid)
            st.id = cid
            if st.title.isEmpty { st.title = title }
            if !cwd.isEmpty {
                st.cwd = cwd
                st.project = project
            }
            st.projectId = projectId

            let isRunning = rawStatus.contains("RUNNING") || notIdle
            let isWaiting = rawStatus.contains("WAITING")
            let prev = prevStatusById[cid] ?? ""

            if isWaiting {
                st.status = "waiting"
                if st.since == 0 { st.since = wallNow }
                st.updated = max(st.updated, modEpoch > 0 ? modEpoch : wallNow)
            } else if isRunning {
                st.status = "working"
                if st.workStart == 0 { st.workStart = modEpoch > 0 ? modEpoch : wallNow }
                if st.since == 0 { st.since = st.workStart }
                st.updated = max(st.updated, wallNow)
            } else {
                if prev == "working" || prev == "waiting" {
                    lastDoneById[cid] = wallNow
                }
                if let doneAt = lastDoneById[cid], wallNow - doneAt < 60 {
                    st.status = "done"
                    st.since = doneAt
                    st.updated = max(st.updated, doneAt)
                } else {
                    st.status = "idle"
                    if st.updated == 0 { st.updated = modEpoch }
                }
                st.tool = ""
                st.toolDetail = ""
            }
            prevStatusById[cid] = st.status
            list.append(st)
        }
        conversations = list
        cachedChatHistory = history
    }

    private func cachedFallbackTitle(for conversationId: String, stepCount: Int) -> String {
        if let cached = fallbackTitleCache[conversationId] { return cached }
        var derived = ""
        let taskURL = homeDir.appendingPathComponent("brain/\(conversationId)/task.md")
        if let fh = FileHandle(forReadingAtPath: taskURL.path) {
            let chunk = fh.readData(ofLength: 512)
            try? fh.close()
            if let text = String(data: chunk, encoding: .utf8) {
                for line in text.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    let cleaned = trimmed.replacingOccurrences(of: #"^[#*\-\s]+"#, with: "", options: .regularExpression)
                    if !cleaned.isEmpty {
                        derived = cleaned
                        break
                    }
                }
            }
        }
        if derived.isEmpty {
            derived = stepCount > 0 ? "Chat (\(stepCount) steps)" : "Recent Chat"
        }
        fallbackTitleCache[conversationId] = derived
        return derived
    }

    private func readTranscript(conversationId: String) -> ConversationState {
        let path = homeDir
            .appendingPathComponent("brain/\(conversationId)/.system_generated/logs/transcript.jsonl").path
        var st = transcriptCache[conversationId] ?? ConversationState()
        guard let fh = FileHandle(forReadingAtPath: path) else { return st }
        defer { try? fh.close() }

        let size = (try? fh.seekToEnd()) ?? 0
        var offset = transcriptOffsets[conversationId] ?? 0
        if size < offset {
            offset = 0
            st = ConversationState()
            transcriptTails[conversationId] = Data()
        }
        if size > offset {
            try? fh.seek(toOffset: offset)
            let chunk = fh.readDataToEndOfFile()
            offset += UInt64(chunk.count)
            let prevTail = transcriptTails[conversationId] ?? Data()
            var lines = (prevTail + chunk).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            transcriptTails[conversationId] = Data(lines.removeLast())
            for line in lines where !line.isEmpty {
                applyTranscriptLine(Data(line), to: &st)
            }
            transcriptOffsets[conversationId] = offset
            transcriptCache[conversationId] = st
        }
        return st
    }

    private func applyTranscriptLine(_ line: Data, to st: inout ConversationState) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let type = obj["type"] as? String ?? ""
        let ts = (obj["created_at"] as? String).flatMap { parseDate($0)?.timeIntervalSince1970 } ?? 0
        if ts > 0 { st.updated = max(st.updated, ts) }

        if type == "USER_INPUT" {
            if ts > 0 {
                st.workStart = ts
                st.since = ts
            }
            st.diffAdded = 0
            st.diffRemoved = 0
            st.tool = ""
            st.toolDetail = ""
            return
        }

        if let model = obj["model"] as? String, !model.isEmpty {
            st.modelSlug = model
            st.modelLabel = Self.formatModelSlug(model)
            st.contextLimit = model.contains("gemini") ? 1_000_000 : 200_000
        }
        let inTok = (obj["input_tokens"] as? Int) ?? 0
        let cacheTok = (obj["cache_read_tokens"] as? Int) ?? 0
        if inTok + cacheTok > 0 {
            st.contextTokens = inTok + cacheTok
        }

        if let rawToolCalls = obj["tool_calls"] {
            if let arr = rawToolCalls as? [[String: Any]], let last = arr.last {
                applyToolCall(last, to: &st)
            } else if let str = rawToolCalls as? String {
                extractToolFromText(str, to: &st)
            }
        }
    }

    private func applyToolCall(_ call: [String: Any], to st: inout ConversationState) {
        let name = call["name"] as? String ?? ""
        st.tool = name
        let args = call["args"] as? [String: Any] ?? [:]
        switch name {
        case "read_file", "view_file", "view_file_outline", "view_code_item":
            let p = (args["Path"] as? String) ?? (args["AbsolutePath"] as? String) ?? ""
            st.toolDetail = p.isEmpty ? "Reading files" : "Reading \((p as NSString).lastPathComponent)"
        case "edit_file", "write_file", "replace_file_content", "multi_replace_file_content", "write_to_file":
            let p = (args["Path"] as? String) ?? (args["TargetFile"] as? String) ?? ""
            st.toolDetail = p.isEmpty ? "Editing files" : "Editing \((p as NSString).lastPathComponent)"
            if let rep = (args["Replacement"] as? String) ?? (args["ReplacementContent"] as? String) ?? (args["Content"] as? String) ?? (args["CodeContent"] as? String) {
                st.diffAdded += rep.split(separator: "\n", omittingEmptySubsequences: false).count
            }
            if let tgt = (args["Target"] as? String) ?? (args["TargetContent"] as? String) {
                st.diffRemoved += tgt.split(separator: "\n", omittingEmptySubsequences: false).count
            }
        case "run_command":
            let sum = (args["toolSummary"] as? String) ?? ""
            let cmd = (args["CommandLine"] as? String) ?? ""
            if !sum.isEmpty {
                st.toolDetail = sum
            } else if !cmd.isEmpty {
                st.toolDetail = TranscriptReader.summarizeCommand(cmd)
            } else {
                st.toolDetail = "Running command"
            }
        case "grep_search", "find_by_name", "list_dir":
            let q = (args["Query"] as? String) ?? (args["Pattern"] as? String) ?? ""
            st.toolDetail = q.isEmpty ? "Searching code" : "Searching \(q.prefix(16))"
        case "search_web":
            st.toolDetail = "Searching web"
        case "invoke_subagent":
            st.toolDetail = "Running subagent"
        default:
            if !name.isEmpty { st.toolDetail = name }
        }
    }

    private func extractToolFromText(_ str: String, to st: inout ConversationState) {
        // `tool_calls` in transcript.jsonl is sometimes serialized as a Python repr string
        let patterns: [(String, String)] = [
            ("edit_file", "Editing"), ("replace_file_content", "Editing"), ("write_file", "Editing"), ("write_to_file", "Editing"),
            ("read_file", "Reading"), ("view_file", "Reading"),
            ("run_command", "Running"), ("grep_search", "Searching"), ("invoke_subagent", "Running subagent"),
        ]
        for (tok, label) in patterns where str.contains(tok) {
            st.tool = tok
            if label == "Editing" || label == "Reading" {
                if let r = str.range(of: #"/(?:[^/'"\s]+/)*([^/'"\s]+\.[A-Za-z0-9]+)"#, options: .regularExpression) {
                    let base = (String(str[r]) as NSString).lastPathComponent
                    st.toolDetail = "\(label) \(base)"
                    return
                }
            }
            st.toolDetail = label
            return
        }
    }

    // MARK: - Helpers

    private func parseDate(_ s: String) -> Date? {
        isoFrac.date(from: s) ?? isoPlain.date(from: s)
    }

    private func parseSqliteTimestamp(_ s: String) -> Double? {
        // Format: "2026-12-01 15:59:47.172509+00:00"
        let trimmed = s.replacingOccurrences(of: " ", with: "T")
        return parseDate(trimmed)?.timeIntervalSince1970
    }

    private func parseFirstWorkspacePath(_ jsonStr: String) -> String? {
        guard let data = jsonStr.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
              let first = arr.first,
              let url = URL(string: first) else { return nil }
        return url.path
    }

    static func baseModelLabel(_ label: String) -> String {
        let suffixes = [" (low)", " (medium)", " (high)", " (xhigh)", " (extra high)", " (minimal)", " (max)"]
        let lower = label.lowercased()
        for suf in suffixes where lower.hasSuffix(suf) {
            return String(label.dropLast(suf.count)).trimmingCharacters(in: .whitespaces)
        }
        return label
    }

    static func quotaForModel(slug: String, label: String, in snap: UserQuotaSnapshot) -> QuotaInfo? {
        let keys = [
            label.lowercased(),
            baseModelLabel(label).lowercased(),
            slug.lowercased(),
        ]
        for k in keys where !k.isEmpty {
            if let q = snap.modelQuotas[k] { return q }
        }
        return snap.modelQuotas.values.first
    }

    static func formatModelSlug(_ slug: String) -> String {
        if slug.hasPrefix("claude-") {
            let pretty = ClaudeMonitor.prettyModel(slug)
            return pretty.hasPrefix("Claude") ? pretty : "Claude \(pretty)"
        }
        let parts = slug.split(separator: "-").map(String.init)
        guard !parts.isEmpty else { return slug }
        if parts.count >= 4 && parts[0] == "gemini" {
            let ver = parts[1]
            let family = parts[2].prefix(1).uppercased() + parts[2].dropFirst()
            let rawTier = parts[3].lowercased()
            let tier = rawTier == "xhigh" ? "XHigh" : (parts[3].prefix(1).uppercased() + parts[3].dropFirst())
            return "Gemini \(ver) \(family) (\(tier))"
        }
        return parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
