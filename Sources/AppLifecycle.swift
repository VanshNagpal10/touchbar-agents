import Cocoa
import Foundation
import ServiceManagement

/// Handles single-instance coordination, disk-image relocation, and Applications installation.
enum AppLaunchCoordinator {
    static let showBarNotification = Notification.Name("com.touchbaragents.showBar")
    static let appName = "TouchBar Agents.app"
    static let bundleIds = ["com.touchbaragents.app", "com.touchbarcodex.app"]

    static var isInApplicationsFolder: Bool {
        let p = Bundle.main.bundleURL.standardizedFileURL.path
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        return p.hasPrefix("/Applications/") || p.hasPrefix(userApps + "/")
    }

    static var isRunningFromReadOnlyVolume: Bool {
        let p = Bundle.main.bundleURL.standardizedFileURL.path
        return p.hasPrefix("/Volumes/") && !FileManager.default.isWritableFile(atPath: p)
    }

    /// Ensures only one instance runs. Returns `false` if this process should terminate immediately
    /// (because an identical active instance was woken or the user relocated from a DMG).
    @discardableResult
    static func prepareOnLaunch() -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let myURL = Bundle.main.bundleURL.standardizedFileURL

        for bid in bundleIds {
            for running in NSRunningApplication.runningApplications(withBundleIdentifier: bid) where running.processIdentifier != me {
                if running.bundleURL?.standardizedFileURL == myURL {
                    DistributedNotificationCenter.default().postNotificationName(
                        showBarNotification,
                        object: nil,
                        userInfo: nil,
                        deliverImmediately: true
                    )
                    return false
                }
                running.terminate()
                let deadline = Date().addingTimeInterval(0.6)
                while !running.isTerminated && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if !running.isTerminated {
                    running.forceTerminate()
                }
            }
        }

        if isRunningFromReadOnlyVolume {
            let moved = promptAndMoveToApplications(ifFromDiskImage: true)
            if moved { return false }
        }
        return true
    }

    @discardableResult
    static func promptAndMoveToApplications(ifFromDiskImage: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = ifFromDiskImage
            ? "Move TouchBar Agents to Applications?"
            : "Install TouchBar Agents in Applications?"
        alert.informativeText = "Moving TouchBar Agents to your Applications folder lets you relaunch it anytime from Spotlight and enables reliable Start at Login."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: ifFromDiskImage ? "Open Anyway" : "Cancel")
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        return installBundleToApplicationsAndRelaunch()
    }

    @discardableResult
    static func installBundleToApplicationsAndRelaunch() -> Bool {
        let fm = FileManager.default
        let srcURL = Bundle.main.bundleURL.standardizedFileURL
        let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let userApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let targetDir = fm.isWritableFile(atPath: systemApps.path) ? systemApps : userApps
        let destURL = targetDir.appendingPathComponent(appName, isDirectory: true)

        if srcURL == destURL.standardizedFileURL { return false }

        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let staging = targetDir.appendingPathComponent(".\(appName).staging-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            try fm.copyItem(at: srcURL, to: staging)

            // Strip any inherited quarantine bit on the copied bundle so macOS trusts our local install.
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-dr", "com.apple.quarantine", staging.path]
            try? xattr.run()
            xattr.waitUntilExit()

            if fm.fileExists(atPath: destURL.path) {
                _ = try? fm.replaceItemAt(destURL, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destURL)
            }

            let cfg = NSWorkspace.OpenConfiguration()
            cfg.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: destURL, configuration: cfg) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return true
        } catch {
            let err = NSAlert()
            err.messageText = "Could not move TouchBar Agents"
            err.informativeText = error.localizedDescription
            err.alertStyle = .warning
            err.runModal()
            return false
        }
    }
}

/// Manages native macOS Start-at-Login registration and migrates legacy LaunchAgents.
enum LaunchAtLoginManager {
    private static let agentLabel = "com.touchbaragents.app"
    private static let legacyLabel = "com.touchbarcodex.app"

    private static func plistURL(label: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        if #available(macOS 13.0, *) {
            if SMAppService.mainApp.status == .enabled { return true }
        }
        return FileManager.default.fileExists(atPath: plistURL(label: agentLabel).path)
    }

    static func setEnabled(_ enabled: Bool) throws {
        if #available(macOS 13.0, *) {
            removeLegacyPlist(label: agentLabel)
            removeLegacyPlist(label: legacyLabel)
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            return
        }

        // macOS 11-12 fallback: write LaunchAgent pointing to current bundle executable
        removeLegacyPlist(label: legacyLabel)
        let url = plistURL(label: agentLabel)
        if enabled {
            guard let exe = Bundle.main.executablePath else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": agentLabel,
                "ProgramArguments": [exe],
                "RunAtLoad": true,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: url, options: .atomic)
            loadPlist(at: url)
        } else {
            removeLegacyPlist(label: agentLabel)
        }
    }

    /// Migrates old repo `install.sh --login` LaunchAgents once the app runs from `/Applications`.
    static func migrateLegacyLaunchAgentsIfNeeded() {
        removeLegacyPlist(label: legacyLabel)
        guard #available(macOS 13.0, *), AppLaunchCoordinator.isInApplicationsFolder else { return }
        let url = plistURL(label: agentLabel)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        removeLegacyPlist(label: agentLabel)
        if SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
    }

    private static func loadPlist(at url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["load", url.path]
        try? p.run()
        p.waitUntilExit()
    }

    private static func removeLegacyPlist(label: String) {
        let url = plistURL(label: label)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["unload", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        try? FileManager.default.removeItem(at: url)
    }
}

/// Installs and keeps Codex + Claude Code CLI hooks in sync directly from the app bundle.
final class AgentHookInstaller {
    struct SyncReport {
        var codexStatus: String
        var claudeStatus: String
        var antigravityStatus: String
        var trustedCount: Int
        var errorMessage: String?

        var summaryLine: String {
            "Codex: \(codexStatus)  ·  Claude: \(claudeStatus)  ·  Antigravity: \(antigravityStatus)"
        }
    }

    static let shared = AgentHookInstaller()

    private let homeDir: URL
    private let resourceHooksDir: URL?
    private let codexBinaryOverride: String?
    private let queue = DispatchQueue(label: "com.touchbaragents.hooks-setup", qos: .utility)

    init(
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser,
        resourceHooksDir: URL? = nil,
        codexBinaryOverride: String? = nil
    ) {
        self.homeDir = homeDir
        self.resourceHooksDir = resourceHooksDir
        self.codexBinaryOverride = codexBinaryOverride
    }

    func syncOnLaunchIfNeeded() {
        queue.async { [weak self] in
            _ = self?.syncAll(forceSetupMissingTools: false)
        }
    }

    func syncAll(forceSetupMissingTools: Bool) -> SyncReport {
        let fm = FileManager.default
        let codexDir = homeDir.appendingPathComponent(".codex", isDirectory: true)
        let claudeDir = homeDir.appendingPathComponent(".claude", isDirectory: true)
        let agyDir = homeDir.appendingPathComponent(".gemini/antigravity", isDirectory: true)

        let codexPresent = fm.fileExists(atPath: codexDir.path)
            || findCodexBinary() != nil
            || fm.fileExists(atPath: "/Applications/ChatGPT.app")
            || fm.fileExists(atPath: "/Applications/Codex.app")
        let claudePresent = fm.fileExists(atPath: claudeDir.path)
            || fm.fileExists(atPath: "/Applications/Claude.app")
            || findExecutable(named: "claude", extraPaths: [
                homeDir.appendingPathComponent(".local/bin/claude").path,
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
            ]) != nil
        let agyPresent = fm.fileExists(atPath: agyDir.path)
            || fm.fileExists(atPath: "/Applications/Antigravity.app")

        var codexStatus = "Not installed"
        var trustedCount = 0
        var claudeStatus = "Not installed"
        let agyStatus = agyPresent ? "Ready (no hooks needed)" : "Not installed"
        var errors: [String] = []

        if codexPresent || forceSetupMissingTools {
            do {
                let (changed, trusted) = try syncCodexHooks()
                trustedCount = trusted
                codexStatus = changed ? "Installed ✓" : "Up to date ✓"
            } catch {
                codexStatus = "Failed"
                errors.append("Codex: \(error.localizedDescription)")
            }
        }

        if claudePresent || forceSetupMissingTools {
            do {
                let changed = try syncClaudeHooks()
                claudeStatus = changed ? "Installed ✓" : "Up to date ✓"
            } catch {
                claudeStatus = "Failed"
                errors.append("Claude: \(error.localizedDescription)")
            }
        }

        return SyncReport(
            codexStatus: codexStatus,
            claudeStatus: claudeStatus,
            antigravityStatus: agyStatus,
            trustedCount: trustedCount,
            errorMessage: errors.isEmpty ? nil : errors.joined(separator: "\n")
        )
    }

    // MARK: - Codex Hooks

    @discardableResult
    func syncCodexHooks() throws -> (changed: Bool, trusted: Int) {
        let fm = FileManager.default
        let codexDir = homeDir.appendingPathComponent(".codex", isDirectory: true)
        let hookDir = codexDir.appendingPathComponent("codexbar", isDirectory: true)
        try fm.createDirectory(at: hookDir, withIntermediateDirectories: true)

        var anyChanged = false
        if let src = resolveBundledHook(named: "codexbar-hook.sh") {
            let dst = hookDir.appendingPathComponent("codexbar-hook.sh")
            if try syncScriptIfNeeded(from: src, to: dst) {
                anyChanged = true
            }
        }

        let hooksFile = codexDir.appendingPathComponent("hooks.json")
        let existingObj = readJSONObject(at: hooksFile)
        let (merged, jsonChanged) = Self.mergeCodexHooks(existingObj)
        if jsonChanged || !fm.fileExists(atPath: hooksFile.path) {
            try writeJSONObject(merged, to: hooksFile, backupExtension: "codexbar-backup")
            anyChanged = true
        }

        var trusted = 0
        if let bin = findCodexBinary() {
            trusted = trustUntrustedCodexHooks(codexBinary: bin)
            if trusted > 0 { anyChanged = true }
        }
        return (anyChanged, trusted)
    }

    static func mergeCodexHooks(_ root: [String: Any]) -> (merged: [String: Any], changed: Bool) {
        let wanted: [(event: String, state: String, timeout: Int)] = [
            ("SessionStart", "idle", 5),
            ("UserPromptSubmit", "working", 5),
            ("PreToolUse", "working", 5),
            ("PostToolUse", "working", 5),
            ("PermissionRequest", "waiting-prompt", 60),
            ("PreCompact", "working Compacting", 5),
            ("PostCompact", "working", 5),
            ("Stop", "done", 5),
            ("Interrupt", "idle", 5),
            ("SessionEnd", "end", 5),
        ]
        let specs = wanted.map { HookSpec(event: $0.event, state: $0.state, matcher: nil, timeout: $0.timeout) }
        return mergeHooksJSON(
            root: root,
            specs: specs,
            needle: "codexbar-hook",
            commandPrefix: "\"$HOME/.codex/codexbar/codexbar-hook.sh\" ",
            defaultStatusLine: nil
        )
    }

    // MARK: - Claude Code Hooks

    @discardableResult
    func syncClaudeHooks() throws -> Bool {
        let fm = FileManager.default
        let claudeDir = homeDir.appendingPathComponent(".claude", isDirectory: true)
        let hookDir = claudeDir.appendingPathComponent("claudebar", isDirectory: true)
        try fm.createDirectory(at: hookDir, withIntermediateDirectories: true)

        var anyChanged = false
        for name in ["claudebar-hook.sh", "claudebar-statusline.sh"] {
            if let src = resolveBundledHook(named: name) {
                let dst = hookDir.appendingPathComponent(name)
                if try syncScriptIfNeeded(from: src, to: dst) {
                    anyChanged = true
                }
            }
        }

        let settingsFile = claudeDir.appendingPathComponent("settings.json")
        let existingObj = readJSONObject(at: settingsFile)
        let (merged, jsonChanged) = Self.mergeClaudeHooks(existingObj)
        if jsonChanged || !fm.fileExists(atPath: settingsFile.path) {
            try writeJSONObject(merged, to: settingsFile, backupExtension: "claudebar-backup")
            anyChanged = true
        }
        return anyChanged
    }

    static func mergeClaudeHooks(_ root: [String: Any]) -> (merged: [String: Any], changed: Bool) {
        let wanted: [(event: String, state: String, matcher: String?, timeout: Int)] = [
            ("SessionStart", "idle", nil, 5),
            ("UserPromptSubmit", "working", nil, 5),
            ("PreToolUse", "working", "*", 5),
            ("PostToolUse", "working", "*", 5),
            ("PermissionRequest", "waiting-prompt", "*", 60),
            ("PreCompact", "working Compacting", nil, 5),
            ("Stop", "done", nil, 5),
            ("SessionEnd", "end", nil, 5),
        ]
        let specs = wanted.map { HookSpec(event: $0.event, state: $0.state, matcher: $0.matcher, timeout: $0.timeout) }
        return mergeHooksJSON(
            root: root,
            specs: specs,
            needle: "claudebar-hook",
            commandPrefix: "\"$HOME/.claude/claudebar/claudebar-hook.sh\" ",
            defaultStatusLine: "\"$HOME/.claude/claudebar/claudebar-statusline.sh\""
        )
    }

    // MARK: - Shared Merging & IO Helpers

    private struct HookSpec {
        let event: String
        let state: String
        let matcher: String?
        let timeout: Int
    }

    private static func mergeHooksJSON(
        root: [String: Any],
        specs: [HookSpec],
        needle: String,
        commandPrefix: String,
        defaultStatusLine: String?
    ) -> (merged: [String: Any], changed: Bool) {
        var out = root
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        var changed = (root["hooks"] == nil)

        for spec in specs {
            let expectedCmd = commandPrefix + spec.state
            let existingGroups = (hooks[spec.event] as? [[String: Any]]) ?? []
            let preserved = existingGroups.filter { grp in
                let list = (grp["hooks"] as? [[String: Any]]) ?? []
                return !list.contains { ($0["command"] as? String)?.contains(needle) == true }
            }
            var targetEntry: [String: Any] = [
                "hooks": [[
                    "type": "command",
                    "command": expectedCmd,
                    "timeout": spec.timeout,
                ]],
            ]
            if let matcher = spec.matcher {
                targetEntry["matcher"] = matcher
            }

            let matchedCount = existingGroups.count - preserved.count
            let alreadyExact = matchedCount == 1 && existingGroups.contains { grp in
                guard let list = grp["hooks"] as? [[String: Any]], list.count == 1 else { return false }
                let h = list[0]
                return (h["type"] as? String) == "command"
                    && (h["command"] as? String) == expectedCmd
                    && (h["timeout"] as? NSNumber)?.intValue == spec.timeout
                    && (grp["matcher"] as? String) == spec.matcher
            }
            if !alreadyExact {
                changed = true
            }
            hooks[spec.event] = preserved + [targetEntry]
        }

        out["hooks"] = hooks
        if let defaultStatusLine, out["statusLine"] == nil {
            out["statusLine"] = [
                "type": "command",
                "command": defaultStatusLine,
            ]
            changed = true
        }
        return (out, changed)
    }

    private func resolveBundledHook(named name: String) -> URL? {
        let fm = FileManager.default
        if let dir = resourceHooksDir {
            let u = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: u.path) { return u }
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("hooks/\(name)"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
        }
        // Fallback for local builds launched directly from workspace
        let dev = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("hooks/\(name)")
        if fm.fileExists(atPath: dev.path) { return dev }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("hooks/\(name)")
        return fm.fileExists(atPath: cwd.path) ? cwd : nil
    }

    private func syncScriptIfNeeded(from src: URL, to dst: URL) throws -> Bool {
        let fm = FileManager.default
        let srcData = try Data(contentsOf: src)
        let oldData = try? Data(contentsOf: dst)
        var changed = false
        if oldData != srcData {
            try srcData.write(to: dst, options: .atomic)
            changed = true
        }
        let attrs = try? fm.attributesOfItem(atPath: dst.path)
        let mode = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        if (mode & 0o111) != 0o111 {
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: dst.path)
            changed = true
        }
        return changed
    }

    private func readJSONObject(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func writeJSONObject(_ obj: [String: Any], to url: URL, backupExtension: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let backup = URL(fileURLWithPath: url.path + "." + backupExtension)
            try? fm.removeItem(at: backup)
            try? fm.copyItem(at: url, to: backup)
        }
        var data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    private func findCodexBinary() -> String? {
        if let codexBinaryOverride, FileManager.default.isExecutableFile(atPath: codexBinaryOverride) {
            return codexBinaryOverride
        }
        return findExecutable(named: "codex", extraPaths: [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            homeDir.appendingPathComponent(".local/bin/codex").path,
        ])
    }

    private func findExecutable(named name: String, extraPaths: [String]) -> String? {
        let fm = FileManager.default
        for p in extraPaths where fm.isExecutableFile(atPath: p) { return p }
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { String($0) + "/" + name }
        for p in pathDirs where fm.isExecutableFile(atPath: p) { return p }
        return nil
    }

    /// Marks any `codexbar-hook` hashes reported by `codex app-server` as trusted in `~/.codex/config.toml`.
    private func trustUntrustedCodexHooks(codexBinary: String) -> Int {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codexBinary)
        proc.arguments = ["app-server"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = homeDir.path
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return 0
        }

        let sema = DispatchSemaphore(value: 0)
        var edits: [[String: Any]] = []
        var sawList = false

        DispatchQueue.global(qos: .utility).async {
            defer { sema.signal() }
            func send(_ obj: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
                var line = data
                line.append(0x0A)
                stdinPipe.fileHandleForWriting.write(line)
            }

            send([
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": ["name": "touchbar-agents", "version": "1.1.0"],
                    "capabilities": ["experimentalApi": true],
                ],
            ])

            let outHandle = stdoutPipe.fileHandleForReading
            var buf = Data()
            var seenKeys = Set<String>()
            var sentBatch = false

            while proc.isRunning {
                let chunk = outHandle.availableData
                if chunk.isEmpty { break }
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let lineData = Data(buf[..<nl])
                    buf.removeSubrange(...nl)
                    guard let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          let rid = (msg["id"] as? NSNumber)?.intValue else { continue }
                    if rid == 1 {
                        send(["jsonrpc": "2.0", "method": "initialized"])
                        send(["jsonrpc": "2.0", "id": 2, "method": "hooks/list", "params": [:]])
                    } else if rid == 2 {
                        sawList = true
                        let groups = ((msg["result"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
                        for grp in groups {
                            for h in (grp["hooks"] as? [[String: Any]]) ?? [] {
                                let cmd = (h["command"] as? String) ?? ""
                                let status = (h["trustStatus"] as? String) ?? ""
                                guard cmd.contains("codexbar-hook"),
                                      status != "trusted",
                                      let key = h["key"] as? String,
                                      let hash = h["currentHash"] as? String,
                                      !key.isEmpty,
                                      !seenKeys.contains(key) else { continue }
                                seenKeys.insert(key)
                                edits.append([
                                    "keyPath": "hooks.state.\"\(key)\"",
                                    "value": ["enabled": true, "trusted_hash": hash],
                                    "mergeStrategy": "upsert",
                                ])
                            }
                        }
                        if edits.isEmpty {
                            return
                        }
                        sentBatch = true
                        send([
                            "jsonrpc": "2.0",
                            "id": 3,
                            "method": "config/batchWrite",
                            "params": ["edits": edits],
                        ])
                    } else if rid == 3 && sentBatch {
                        return
                    }
                }
            }
        }

        _ = sema.wait(timeout: .now() + 4.0)
        if proc.isRunning { proc.terminate() }
        return sawList ? edits.count : 0
    }
}
