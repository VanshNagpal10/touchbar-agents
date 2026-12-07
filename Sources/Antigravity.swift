import Cocoa
import QuartzCore
import SQLite3

/// Discovers Antigravity's local Language Server (`~/.gemini/antigravity/daemon/hub_*.json`),
/// reads live conversation state (`conversation_summaries.db` + `transcript.jsonl`),
/// and polls `GetUserStatus` for plan, model quota, and credit limits.
final class AntigravityMonitor {
    struct HubConfig: Equatable {
        let port: Int
        let csrfToken: String
    }

    struct PendingInteraction: Equatable {
        let hub: HubConfig
        let cascadeId: String
        let trajectoryId: String
        let stepIndex: Int
        let kind: String            // "permission" | "askQuestion" | "elicitation" | "runCommand" | ...
        let action: String
        let target: String
        let toolDetail: String
        let canInlineApprove: Bool
    }

    struct LiveTrajectorySummary {
        let cascadeId: String
        let hub: HubConfig
        let trajectoryId: String
        let status: String
        let notFullyIdle: Bool
        let killed: Bool
        let lastModifiedTime: Double
        let parentCascadeIds: [String]
        let waitingStep: PendingInteraction?

        var isActivelyWorking: Bool {
            !killed && (
                status == "CASCADE_RUN_STATUS_RUNNING"
                || status == "CASCADE_RUN_STATUS_BUSY"
                || status == "CASCADE_RUN_STATUS_CANCELING"
                || notFullyIdle
            )
        }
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
        var pendingInteraction: PendingInteraction?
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
    private var liveHubs: [HubConfig] = []
    private var lastQuotaFetch = 0.0
    private var quotaInFlight = false
    private var quotaSnapshot = UserQuotaSnapshot()

    private var lastTrajectoriesFetch = 0.0
    private var trajectoriesInFlight = false
    private var trajectoriesLastSuccess = 0.0
    private var trajectoriesLastWallSuccess = 0.0
    private var liveTrajectories: [String: LiveTrajectorySummary] = [:]
    private var needsTrajectorySync = false
    private var optimisticallyResolvedSteps: [String: Double] = [:]
    private var optimisticWorkingUntil: [String: Double] = [:]
    private var optimisticIdleUntil: [String: Double] = [:]

    private var lastDbSignature = ""
    private var lastDbCheck = 0.0
    private(set) var conversations: [ConversationState] = []
    private var cachedChatHistory: [DbChatEntry] = []
    private var fallbackTitleCache: [String: String] = [:]
    private var transcriptOffsets: [String: UInt64] = [:]
    private var transcriptCache: [String: ConversationState] = [:]
    private var transcriptTails: [String: Data] = [:]
    private var lastDoneById: [String: Double] = [:]
    private var waitingSinceById: [String: Double] = [:]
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
        fetchTrajectoriesIfNeeded(now: now)
        refreshConversationsIfNeeded(now: now)
    }

    // MARK: - Hub Discovery & Language Server RPC

    private func makeRpcRequest(hub: HubConfig, method: String, body: Data = Data("{}".utf8), timeout: TimeInterval = 3.0) -> URLRequest? {
        guard let url = URL(string: "http://127.0.0.1:\(hub.port)/exa.language_server_pb.LanguageServerService/\(method)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(hub.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = body
        return req
    }

    private func invalidateHubCache() {
        lock.lock()
        lastHubCheck = 0
        lock.unlock()
    }

    private func refreshHubIfNeeded(now: Double) {
        lock.lock()
        let due = liveHubs.isEmpty ? (now - lastHubCheck >= 2.0) : (now - lastHubCheck >= 4.0)
        if due { lastHubCheck = now }
        lock.unlock()
        guard due else { return }

        let daemonDir = homeDir.appendingPathComponent("daemon")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: daemonDir.path) else { return }
        let hubFiles = files.filter { $0.hasPrefix("hub_") && $0.hasSuffix(".json") }
        var discovered: [(Date, HubConfig)] = []
        for f in hubFiles {
            let url = daemonDir.appendingPathComponent(f)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let port = obj["httpPort"] as? Int,
                  let token = obj["csrfToken"] as? String else { continue }
            if let pid = obj["pid"] as? Int, pid > 0, kill(pid_t(pid), 0) != 0 { continue }
            discovered.append((mtime, HubConfig(port: port, csrfToken: token)))
        }
        discovered.sort { $0.0 > $1.0 }
        lock.lock()
        liveHubs = discovered.map(\.1)
        cachedHub = discovered.first?.1
        if discovered.isEmpty {
            liveTrajectories = [:]
            trajectoriesLastSuccess = 0
        }
        lock.unlock()
    }

    private func fetchTrajectoriesIfNeeded(now: Double, minInterval: Double = 0.75) {
        lock.lock()
        let hubs = liveHubs
        let inFlight = trajectoriesInFlight
        let elapsed = now - lastTrajectoriesFetch
        if hubs.isEmpty || inFlight || elapsed < minInterval {
            lock.unlock()
            return
        }
        lastTrajectoriesFetch = now
        trajectoriesInFlight = true
        lock.unlock()

        let group = DispatchGroup()
        let mergedLock = NSLock()
        var merged: [String: LiveTrajectorySummary] = [:]
        var anySuccess = false

        for hub in hubs {
            guard let req = makeRpcRequest(hub: hub, method: "GetAllCascadeTrajectories") else { continue }
            group.enter()
            rpcSession.dataTask(with: req) { [weak self] data, response, error in
                defer { group.leave() }
                guard let self,
                      error == nil,
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let summaries = root["trajectorySummaries"] as? [String: [String: Any]] else {
                    if let http = response as? HTTPURLResponse, http.statusCode >= 400 || error != nil {
                        self?.invalidateHubCache()
                    }
                    return
                }
                let parsed = self.parseTrajectorySummaries(summaries, from: hub)
                mergedLock.lock()
                anySuccess = true
                for (cid, entry) in parsed {
                    if let existing = merged[cid] {
                        if (entry.waitingStep != nil && existing.waitingStep == nil)
                            || entry.lastModifiedTime > existing.lastModifiedTime {
                            merged[cid] = entry
                        }
                    } else {
                        merged[cid] = entry
                    }
                }
                mergedLock.unlock()
            }.resume()
        }

        group.notify(queue: .global(qos: .userInitiated)) { [weak self] in
            guard let self else { return }
            let mono = CACurrentMediaTime()
            let wall = Date().timeIntervalSince1970
            self.lock.lock()
            self.trajectoriesInFlight = false
            if anySuccess {
                self.liveTrajectories = merged
                self.trajectoriesLastSuccess = mono
                self.trajectoriesLastWallSuccess = wall
                self.needsTrajectorySync = true
            }
            self.lock.unlock()
        }
    }

    func ingestTrajectorySummaries(_ summaries: [String: [String: Any]], from hub: HubConfig = HubConfig(port: 0, csrfToken: "")) {
        let parsed = parseTrajectorySummaries(summaries, from: hub)
        let mono = CACurrentMediaTime()
        let wall = Date().timeIntervalSince1970
        lock.lock()
        liveTrajectories = parsed
        trajectoriesLastSuccess = mono
        trajectoriesLastWallSuccess = wall
        needsTrajectorySync = true
        lock.unlock()
    }

    private func parseTrajectorySummaries(_ summaries: [String: [String: Any]], from hub: HubConfig) -> [String: LiveTrajectorySummary] {
        var out: [String: LiveTrajectorySummary] = [:]
        for (cid, raw) in summaries {
            let tid = (raw["trajectoryId"] as? String) ?? ""
            let status = (raw["status"] as? String) ?? ""
            let notFullyIdle = (raw["notFullyIdle"] as? Bool) ?? false
            let killed = (raw["killed"] as? Bool) ?? false
            let modTime = (raw["lastModifiedTime"] as? String).flatMap { parseDate($0)?.timeIntervalSince1970 } ?? 0

            var parentIds: [String] = []
            if let refs = raw["parentReferences"] as? [[String: Any]] {
                for r in refs {
                    if let pcid = r["conversationId"] as? String, !pcid.isEmpty {
                        parentIds.append(pcid)
                    }
                }
            }

            let rawWaiting = raw["waitingSteps"] as? [[String: Any]] ?? []
            var firstWaiting: PendingInteraction?
            if !killed && !rawWaiting.isEmpty {
                let sortedWaiting = rawWaiting.sorted { a, b in
                    let ia = (a["stepIndex"] as? NSNumber)?.intValue ?? Int.max
                    let ib = (b["stepIndex"] as? NSNumber)?.intValue ?? Int.max
                    return ia < ib
                }
                for w in sortedWaiting {
                    if let parsed = Self.parseWaitingStep(w, cascadeId: cid, fallbackTrajectoryId: tid, hub: hub) {
                        firstWaiting = parsed
                        break
                    }
                }
            }

            out[cid] = LiveTrajectorySummary(
                cascadeId: cid,
                hub: hub,
                trajectoryId: tid,
                status: status,
                notFullyIdle: notFullyIdle,
                killed: killed,
                lastModifiedTime: modTime,
                parentCascadeIds: parentIds,
                waitingStep: firstWaiting
            )
        }
        return out
    }

    static func parseWaitingStep(
        _ rawEntry: [String: Any],
        cascadeId: String,
        fallbackTrajectoryId: String,
        hub: HubConfig
    ) -> PendingInteraction? {
        let step = (rawEntry["step"] as? [String: Any]) ?? rawEntry
        let outerIdx = (rawEntry["stepIndex"] as? NSNumber)?.intValue

        let meta = step["metadata"] as? [String: Any]
        let srcInfo = meta?["sourceTrajectoryStepInfo"] as? [String: Any]
        let toolCall = meta?["toolCall"] as? [String: Any]
        let toolName = (toolCall?["name"] as? String) ?? ""

        let ownerCascade = ((srcInfo?["cascadeId"] as? String).flatMap { $0.isEmpty ? nil : $0 }) ?? cascadeId
        let tid = ((srcInfo?["trajectoryId"] as? String).flatMap { $0.isEmpty ? nil : $0 }) ?? fallbackTrajectoryId
        let stepIdx = (srcInfo?["stepIndex"] as? NSNumber)?.intValue ?? outerIdx ?? -1
        guard stepIdx >= 0, !ownerCascade.isEmpty, !tid.isEmpty else { return nil }

        let req = (step["requestedInteraction"] as? [String: Any]) ?? [:]
        if let perm = req["permission"] as? [String: Any] {
            let res = perm["resource"] as? [String: Any]
            let action = (res?["action"] as? String) ?? ""
            let target = (res?["target"] as? String) ?? ""
            let desc = ((perm["actionDescription"] as? String) ?? (perm["reason"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isSensitive = action == "custom" && (target.hasPrefix("computer_confirm:") || target.hasPrefix("computer.control_app:"))
            let detail: String
            if action == "command" && !target.isEmpty {
                detail = TranscriptReader.summarizeCommand(target, prefix: "Run ")
            } else if !desc.isEmpty {
                detail = desc
            } else if !target.isEmpty {
                let isFileLike = target.hasPrefix("/") || target.hasPrefix("file://")
                detail = isFileLike ? "Allow \((target as NSString).lastPathComponent)" : "Allow \(target)"
            } else if !action.isEmpty {
                detail = "Permission: \(action)"
            } else {
                detail = toolName.isEmpty ? "Needs permission" : "Allow \(toolName)"
            }
            return PendingInteraction(
                hub: hub,
                cascadeId: ownerCascade,
                trajectoryId: tid,
                stepIndex: stepIdx,
                kind: "permission",
                action: action,
                target: target,
                toolDetail: detail,
                canInlineApprove: !isSensitive
            )
        }

        if let ask = req["askQuestion"] as? [String: Any] {
            let qs = ask["questions"] as? [[String: Any]] ?? []
            let firstQ = ((qs.first?["question"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = firstQ.isEmpty ? "Agent has a question" : "Answer: \(firstQ)"
            return PendingInteraction(
                hub: hub,
                cascadeId: ownerCascade,
                trajectoryId: tid,
                stepIndex: stepIdx,
                kind: "askQuestion",
                action: "ask_question",
                target: firstQ,
                toolDetail: detail,
                canInlineApprove: false
            )
        }

        if let elic = req["elicitation"] as? [String: Any] {
            let srv = (elic["serverName"] as? String) ?? "MCP"
            return PendingInteraction(
                hub: hub,
                cascadeId: ownerCascade,
                trajectoryId: tid,
                stepIndex: stepIdx,
                kind: "elicitation",
                action: "elicitation",
                target: srv,
                toolDetail: "Input for \(srv)",
                canInlineApprove: false
            )
        }

        if let fp = req["filePermission"] as? [String: Any] {
            let uri = (fp["absolutePathUri"] as? String) ?? ""
            let base = uri.isEmpty ? "file access" : (uri as NSString).lastPathComponent
            return PendingInteraction(
                hub: hub,
                cascadeId: ownerCascade,
                trajectoryId: tid,
                stepIndex: stepIdx,
                kind: "filePermission",
                action: "file_permission",
                target: uri,
                toolDetail: "Allow \(base)",
                canInlineApprove: true
            )
        }

        if let rc = req["runCommand"] as? [String: Any] {
            let cmd = (rc["commandLine"] as? String) ?? ""
            let detail = cmd.isEmpty ? "Run command" : TranscriptReader.summarizeCommand(cmd, prefix: "Run ")
            return PendingInteraction(
                hub: hub,
                cascadeId: ownerCascade,
                trajectoryId: tid,
                stepIndex: stepIdx,
                kind: "runCommand",
                action: "command",
                target: cmd,
                toolDetail: detail,
                canInlineApprove: true
            )
        }

        let confirmKeys = [
            "openBrowserUrl", "mcp", "readUrlContent", "sendCommandInput",
            "browserAction", "openBrowserSetup", "confirmBrowserSetup",
            "clickBrowserPixel", "captureBrowserScreenshot",
            "executeBrowserJavascript", "runExtensionCode", "deploy",
        ]
        for key in confirmKeys where req[key] != nil {
            let sub = req[key] as? [String: Any]
            let target = (sub?["url"] as? String) ?? (sub?["target"] as? String) ?? ""
            let detail: String
            switch key {
            case "openBrowserUrl", "readUrlContent":
                detail = target.isEmpty ? "Allow URL access" : "Open \(URL(string: target)?.host ?? target)"
            case "mcp":
                detail = "Allow MCP tool"
            default:
                detail = toolName.isEmpty ? "Confirm action" : "Confirm \(toolName)"
            }
            return PendingInteraction(
                hub: hub,
                cascadeId: ownerCascade,
                trajectoryId: tid,
                stepIndex: stepIdx,
                kind: key,
                action: key,
                target: target,
                toolDetail: detail,
                canInlineApprove: true
            )
        }

        let fallbackDetail = toolName.isEmpty ? "Needs your input" : "Waiting: \(toolName)"
        return PendingInteraction(
            hub: hub,
            cascadeId: ownerCascade,
            trajectoryId: tid,
            stepIndex: stepIdx,
            kind: "unknown",
            action: "",
            target: "",
            toolDetail: fallbackDetail,
            canInlineApprove: false
        )
    }

    static func interactionRequestBody(for pending: PendingInteraction, allow: Bool) -> [String: Any]? {
        var interaction: [String: Any] = [
            "trajectoryId": pending.trajectoryId,
            "stepIndex": pending.stepIndex,
        ]
        switch pending.kind {
        case "permission":
            interaction["permission"] = [
                "allow": allow,
                "scope": allow ? "PERMISSION_SCOPE_ONCE" : "PERMISSION_SCOPE_UNSPECIFIED",
            ]
        case "filePermission":
            interaction["filePermission"] = [
                "allow": allow,
                "scope": allow ? "PERMISSION_SCOPE_ONCE" : "PERMISSION_SCOPE_UNSPECIFIED",
                "absolutePathUri": pending.target,
            ]
        case "askQuestion":
            guard !allow else { return nil }
            interaction["askQuestion"] = [
                "responses": [],
                "cancelled": true,
            ]
        case "elicitation":
            guard !allow else { return nil }
            interaction["elicitation"] = [
                "action": "cancel",
            ]
        case "unknown":
            return nil
        default:
            interaction[pending.kind] = [
                "confirm": allow,
            ]
        }
        return [
            "cascadeId": pending.cascadeId,
            "interaction": interaction,
        ]
    }

    func respondToInteraction(action: String, conversationId: String?, completion: @escaping (Bool, String) -> Void) {
        let targetConv: ConversationState? = {
            if let cid = conversationId,
               let exact = conversations.first(where: { $0.id == cid && $0.status == "waiting" }) {
                return exact
            }
            return conversations
                .filter { $0.status == "waiting" }
                .sorted { $0.updated > $1.updated }
                .first
        }()

        if action != "allow" && action != "deny" {
            focusApp()
            completion(true, "Opened Antigravity")
            return
        }

        let allow = (action == "allow")
        guard let pending = targetConv?.pendingInteraction,
              let bodyObj = Self.interactionRequestBody(for: pending, allow: allow),
              let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj),
              pending.hub.port > 0,
              let req = makeRpcRequest(hub: pending.hub, method: "HandleCascadeUserInteraction", body: bodyData, timeout: 4.0) else {
            focusApp()
            if targetConv?.pendingInteraction?.canInlineApprove == false {
                completion(true, "Open Antigravity to respond")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    _ = Self.clickApprovalButtonAX(allow: allow)
                }
                completion(true, allow ? "Focusing Antigravity to allow…" : "Focusing Antigravity to deny…")
            }
            return
        }

        let now = CACurrentMediaTime()
        let wallNow = Date().timeIntervalSince1970
        let rootCid = targetConv?.id ?? pending.cascadeId
        let stepKey = "\(pending.cascadeId):\(pending.stepIndex)"

        lock.lock()
        optimisticallyResolvedSteps[stepKey] = now + 4.5
        if allow {
            optimisticWorkingUntil[rootCid] = now + 3.0
        } else {
            optimisticIdleUntil[rootCid] = now + 3.0
        }
        lock.unlock()

        for i in conversations.indices where conversations[i].id == rootCid {
            conversations[i].pendingInteraction = nil
            conversations[i].status = allow ? "working" : "idle"
            conversations[i].updated = wallNow
            conversations[i].toolDetail = allow ? "" : ""
        }
        prevStatusById[rootCid] = allow ? "working" : "idle"
        if !allow {
            lastDoneById.removeValue(forKey: rootCid)
        }

        rpcSession.dataTask(with: req) { [weak self] _, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = (error == nil && code >= 200 && code < 300)
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.lock.lock()
                    self.lastTrajectoriesFetch = 0
                    self.lock.unlock()
                    self.fetchTrajectoriesIfNeeded(now: CACurrentMediaTime(), minInterval: 0)
                } else {
                    self.lock.lock()
                    self.optimisticallyResolvedSteps.removeValue(forKey: stepKey)
                    self.optimisticWorkingUntil.removeValue(forKey: rootCid)
                    self.optimisticIdleUntil.removeValue(forKey: rootCid)
                    self.lock.unlock()
                    self.invalidateHubCache()
                    self.focusApp()
                    _ = Self.clickApprovalButtonAX(allow: allow)
                    self.refreshConversationsNow()
                }
            }
        }.resume()

        completion(true, allow ? "Allowed Antigravity action" : "Denied Antigravity action")
    }

    private func refreshConversationsNow() {
        refreshConversationsIfNeeded(now: CACurrentMediaTime(), force: true)
    }

    private static func clickApprovalButtonAX(allow: Bool) -> Bool {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").first else {
            return false
        }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else { return false }
        let win = winRef as! AXUIElement
        let wanted: Set<String> = allow
            ? ["allow", "allow once", "accept", "approve", "run", "confirm", "yes"]
            : ["deny", "reject", "decline", "cancel", "skip"]
        return findAndPressAXButton(in: win, matching: wanted, depth: 0)
    }

    private static func findAndPressAXButton(in el: AXUIElement, matching titles: Set<String>, depth: Int) -> Bool {
        guard depth < 16 else { return false }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        if let role = roleRef as? String, role == (kAXButtonRole as String) {
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
                var titleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(el, attr as CFString, &titleRef)
                let title = (titleRef as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if titles.contains(title) || titles.contains(where: { title.hasPrefix($0 + " ") }) {
                    return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
                }
            }
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else { return false }
        for child in children {
            if findAndPressAXButton(in: child, matching: titles, depth: depth + 1) { return true }
        }
        return false
    }

    private func fetchQuotaIfNeeded(now: Double, minInterval: Double = 15.0) {
        lock.lock()
        let hub = cachedHub
        let inFlight = quotaInFlight
        let elapsed = now - lastQuotaFetch
        if hub == nil || inFlight || elapsed < minInterval {
            lock.unlock()
            return
        }
        lastQuotaFetch = now
        quotaInFlight = true
        lock.unlock()

        guard let hub, let req = makeRpcRequest(hub: hub, method: "GetUserStatus") else {
            lock.lock()
            quotaInFlight = false
            lock.unlock()
            return
        }

        rpcSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.quotaInFlight = false
                self.lock.unlock()
            }
            if error != nil || ((response as? HTTPURLResponse)?.statusCode ?? 200) >= 400 {
                self.invalidateHubCache()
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

    private func refreshConversationsIfNeeded(now: Double, force: Bool = false) {
        let wallNow = Date().timeIntervalSince1970

        lock.lock()
        let syncNeeded = needsTrajectorySync
        needsTrajectorySync = false
        let trajMap = liveTrajectories
        let trajLastSuccess = trajectoriesLastSuccess
        let trajWallSuccess = trajectoriesLastWallSuccess
        let hasHub = !liveHubs.isEmpty
        optimisticallyResolvedSteps = optimisticallyResolvedSteps.filter { $0.value > now }
        optimisticWorkingUntil = optimisticWorkingUntil.filter { $0.value > now }
        optimisticIdleUntil = optimisticIdleUntil.filter { $0.value > now }
        let resolvedSteps = optimisticallyResolvedSteps
        let optWork = optimisticWorkingUntil
        let optIdle = optimisticIdleUntil
        lock.unlock()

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
        guard force || syncNeeded || sig != lastDbSignature || now - lastDbCheck >= 1.5 else { return }
        lastDbSignature = sig
        lastDbCheck = now

        let trajectoriesFresh = (trajLastSuccess > 0 && now - trajLastSuccess < 6.0)
        let agyRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.antigravity").isEmpty

        let isStepResolved: (PendingInteraction?) -> Bool = { p in
            guard let p else { return true }
            return resolvedSteps["\(p.cascadeId):\(p.stepIndex)"] != nil
        }

        var childWaitingByParent: [String: PendingInteraction] = [:]
        if trajectoriesFresh {
            for (_, summary) in trajMap where !summary.killed {
                if let w = summary.waitingStep, !isStepResolved(w) {
                    for pid in summary.parentCascadeIds where childWaitingByParent[pid] == nil {
                        childWaitingByParent[pid] = w
                    }
                }
            }
        }

        var db: OpaquePointer?
        var list: [ConversationState] = []
        var history: [DbChatEntry] = []
        var seenInList: Set<String> = []
        let dbExists = fm.fileExists(atPath: dbURL.path)
        var dbReadOK = !dbExists

        if sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 150)

            let sql = """
            SELECT conversation_id, title, preview, project_id, status, not_fully_idle, workspace_uris, step_count, last_modified_time
            FROM conversation_summaries
            WHERE killed = 0
            ORDER BY last_modified_time DESC
            LIMIT 14
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }

                var stepRc: Int32 = SQLITE_OK
                while true {
                    stepRc = sqlite3_step(stmt)
                    guard stepRc == SQLITE_ROW else { break }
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
                            updatedAt: modEpoch
                        ))
                    }

                    // Keep conversations active within the last 12 hours (or actively waiting/running in LS)
                    let ls = trajectoriesFresh ? trajMap[cid] : nil
                    let directWaiting = (ls?.waitingStep).flatMap { isStepResolved($0) ? nil : $0 }
                    let pending = directWaiting ?? childWaitingByParent[cid]
                    let sqliteRecent = (modEpoch == 0 || wallNow - modEpoch <= 12 * 3600)
                    if !sqliteRecent && pending == nil && !(ls?.isActivelyWorking ?? false) { continue }
                    guard list.count < 8 else { continue }

                    var st = readTranscript(conversationId: cid)
                    st.id = cid
                    if st.title.isEmpty { st.title = title }
                    if !cwd.isEmpty {
                        st.cwd = cwd
                        st.project = project
                    }
                    st.projectId = projectId
                    seenInList.insert(cid)

                    let sqliteSaysRunning = rawStatus.contains("RUNNING") || notIdle
                    let isWaiting = (pending != nil || rawStatus.contains("WAITING")) && optIdle[cid] == nil
                    let isRunning: Bool
                    let liveConfirmedRunning: Bool
                    if isWaiting {
                        isRunning = false
                        liveConfirmedRunning = false
                    } else if optIdle[cid] != nil {
                        isRunning = false
                        liveConfirmedRunning = false
                    } else if optWork[cid] != nil {
                        isRunning = true
                        liveConfirmedRunning = true
                    } else if let ls {
                        let lsWorking = ls.isActivelyWorking
                        if lsWorking {
                            isRunning = true
                            liveConfirmedRunning = true
                        } else if sqliteSaysRunning && modEpoch > trajWallSuccess + 1.5 && wallNow - modEpoch < 20.0 {
                            isRunning = true
                            liveConfirmedRunning = true
                        } else {
                            isRunning = false
                            liveConfirmedRunning = false
                        }
                    } else if trajectoriesFresh && !trajMap.isEmpty {
                        isRunning = sqliteSaysRunning && modEpoch > 0 && wallNow - modEpoch < 20.0
                        liveConfirmedRunning = false
                    } else if !hasHub && !agyRunning {
                        isRunning = sqliteSaysRunning && modEpoch > 0 && wallNow - modEpoch < 10.0
                        liveConfirmedRunning = false
                    } else {
                        isRunning = sqliteSaysRunning && (modEpoch == 0 || wallNow - modEpoch < 180.0)
                        liveConfirmedRunning = false
                    }

                    let prev = prevStatusById[cid] ?? ""
                    if isWaiting {
                        waitingSinceById[cid] = (prev == "waiting" ? waitingSinceById[cid] : nil) ?? wallNow
                        st.status = "waiting"
                        st.since = waitingSinceById[cid] ?? wallNow
                        st.updated = max(st.updated, wallNow)
                        st.pendingInteraction = pending
                        if let detail = pending?.toolDetail, !detail.isEmpty {
                            st.toolDetail = detail
                        }
                    } else if isRunning {
                        waitingSinceById.removeValue(forKey: cid)
                        st.pendingInteraction = nil
                        st.status = "working"
                        if st.workStart == 0 { st.workStart = modEpoch > 0 ? modEpoch : wallNow }
                        if st.since == 0 { st.since = st.workStart }
                        if liveConfirmedRunning {
                            st.updated = max(st.updated, wallNow)
                        } else if modEpoch > 0 {
                            st.updated = max(st.updated, modEpoch)
                        }
                    } else {
                        waitingSinceById.removeValue(forKey: cid)
                        st.pendingInteraction = nil
                        if (prev == "working" || prev == "waiting") && optIdle[cid] == nil {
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
                dbReadOK = (stepRc == SQLITE_DONE)
            }
            if dbReadOK {
                cachedChatHistory = history
            }
        }
        if !dbReadOK {
            lastDbSignature = ""
            if list.isEmpty && !conversations.isEmpty {
                return
            }
        }

        // Synthesize active/waiting LS trajectories not yet persisted in SQLite (brand-new chats or waiting subagents)
        if trajectoriesFresh {
            for (cid, ls) in trajMap where !ls.killed && !seenInList.contains(cid) {
                let pending = ls.waitingStep.flatMap { isStepResolved($0) ? nil : $0 }
                let isChild = !ls.parentCascadeIds.isEmpty
                if isChild && pending == nil { continue }
                if isChild, ls.parentCascadeIds.contains(where: { seenInList.contains($0) }) { continue }
                guard pending != nil || ls.isActivelyWorking else { continue }

                var st = readTranscript(conversationId: cid)
                st.id = cid
                let prev = prevStatusById[cid] ?? ""
                if let pending {
                    waitingSinceById[cid] = (prev == "waiting" ? waitingSinceById[cid] : nil) ?? wallNow
                    st.status = "waiting"
                    st.since = waitingSinceById[cid] ?? wallNow
                    st.updated = wallNow
                    st.pendingInteraction = pending
                    st.toolDetail = pending.toolDetail
                } else {
                    waitingSinceById.removeValue(forKey: cid)
                    st.status = "working"
                    if st.workStart == 0 { st.workStart = ls.lastModifiedTime > 0 ? ls.lastModifiedTime : wallNow }
                    if st.since == 0 { st.since = st.workStart }
                    st.updated = wallNow
                }
                prevStatusById[cid] = st.status
                list.append(st)
            }
        }

        conversations = list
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
