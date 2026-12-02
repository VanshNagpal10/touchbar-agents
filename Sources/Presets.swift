import Cocoa
import QuartzCore

enum PresetCategory: String {
    case slash
    case quick
    case skill
    case custom
}

struct AgentPreset: Equatable {
    let id: String
    let title: String
    let prompt: String
    let deepLinkURL: String?
    let category: PresetCategory
}

/// Discovers and caches built-in slash workflows, local agent skills, and user-defined presets
/// across Codex, Antigravity, and Claude Code.
final class PresetStore {
    static let shared = PresetStore()

    static let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/touchbar-agents")
    static let customPresetsURL = configDir.appendingPathComponent("presets.json")

    private struct CustomPresetEntry {
        let title: String
        let prompt: String
        let url: String?
        let agent: String
    }

    private var customMTime: Date?
    private var lastCustomCheck = 0.0
    private var cachedCustom: [CustomPresetEntry] = []

    private var skillsLastScan: [AgentKind: Double] = [:]
    private var cachedSkills: [AgentKind: [AgentPreset]] = [:]

    private static let hiddenAgySkills: Set<String> = [
        "swarm_monitor", "swarm_narrator", "swarm_pane", "native_swarm",
        "credentials", "permissioned-github",
    ]

    private init() {}

    func presets(for agent: AgentKind, activeSessionId: String? = nil) -> [AgentPreset] {
        var out: [AgentPreset] = []
        var seenTitles: Set<String> = []

        func appendUnique(_ item: AgentPreset) {
            let key = item.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, !seenTitles.contains(key) else { return }
            seenTitles.insert(key)
            out.append(item)
        }

        // 1. Built-in slash commands & quick actions per agent
        switch agent {
        case .antigravity:
            let slashCmds = ["/plan", "/boost", "/grill-me", "/goal", "/teamwork", "/browser", "/schedule", "/compact"]
            for cmd in slashCmds {
                appendUnique(AgentPreset(
                    id: "agy-slash-\(cmd)",
                    title: cmd,
                    prompt: "\(cmd) ",
                    deepLinkURL: nil,
                    category: .slash
                ))
            }
            appendUnique(AgentPreset(
                id: "agy-quick-review",
                title: "Review",
                prompt: "Review my uncommitted changes and highlight bugs, edge cases, or missing tests.",
                deepLinkURL: nil,
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "agy-quick-tests",
                title: "Fix Tests",
                prompt: "Run the test suite, diagnose any failing tests, and fix them.",
                deepLinkURL: nil,
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "agy-quick-explain",
                title: "Explain",
                prompt: "Explain the architecture, key entry points, and data flow of this project.",
                deepLinkURL: nil,
                category: .quick
            ))

        case .codex:
            let reviewLink: String? = {
                if let sid = activeSessionId, sid.split(separator: "-").count == 5 {
                    return "codex://threads/\(sid)?view=review"
                }
                return nil
            }()
            appendUnique(AgentPreset(
                id: "codex-quick-review-diff",
                title: "Review",
                prompt: "$review-agent Review uncommitted changes for bugs, edge cases, and regressions.",
                deepLinkURL: reviewLink,
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "codex-quick-tests",
                title: "Fix Tests",
                prompt: "Run the test suite, diagnose any failures, and fix them cleanly.",
                deepLinkURL: nil,
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "codex-quick-explain",
                title: "Explain",
                prompt: "Explain the architecture, key modules, and execution flow in this workspace.",
                deepLinkURL: nil,
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "codex-quick-skills",
                title: "Skills",
                prompt: "",
                deepLinkURL: "codex://skills",
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "codex-quick-new",
                title: "New Thread",
                prompt: "",
                deepLinkURL: "codex://threads/new",
                category: .quick
            ))

        case .claude:
            for cmd in ["/plan", "/review", "/compact", "/init", "/doctor"] {
                appendUnique(AgentPreset(
                    id: "claude-slash-\(cmd)",
                    title: cmd,
                    prompt: cmd,
                    deepLinkURL: nil,
                    category: .slash
                ))
            }
            appendUnique(AgentPreset(
                id: "claude-quick-tests",
                title: "Fix Tests",
                prompt: "Run the test suite, diagnose any failures, and fix them.",
                deepLinkURL: nil,
                category: .quick
            ))
            appendUnique(AgentPreset(
                id: "claude-quick-explain",
                title: "Explain",
                prompt: "Explain the architecture and key files of this project.",
                deepLinkURL: nil,
                category: .quick
            ))
        }

        // 2. User-defined custom presets (~/.config/touchbar-agents/presets.json)
        for c in customPresets(for: agent) {
            appendUnique(AgentPreset(
                id: "custom-\(c.title.lowercased())",
                title: c.title,
                prompt: c.prompt,
                deepLinkURL: c.url,
                category: .custom
            ))
        }

        // 3. Discovered local skills / plugins / workflows
        for sk in discoveredSkills(for: agent) {
            appendUnique(sk)
        }

        return out
    }

    func openCustomPresetsFile() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.customPresetsURL.path) {
            try? fm.createDirectory(at: Self.configDir, withIntermediateDirectories: true)
            let template = """
            {
              "presets": [
                {
                  "title": "Security Audit",
                  "prompt": "Audit recent changes for security vulnerabilities, injection risks, and auth edge cases.",
                  "agent": "all"
                },
                {
                  "title": "PR Summary",
                  "prompt": "Summarize git diff against main into a crisp PR description with test plan.",
                  "agent": "all"
                }
              ]
            }
            """
            try? template.write(to: Self.customPresetsURL, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(Self.customPresetsURL)
    }

    // MARK: - Custom Presets Loading

    private func customPresets(for agent: AgentKind) -> [CustomPresetEntry] {
        let now = CACurrentMediaTime()
        if now - lastCustomCheck >= 1.5 {
            lastCustomCheck = now
            let mtime = (try? FileManager.default.attributesOfItem(atPath: Self.customPresetsURL.path))?[.modificationDate] as? Date
            if mtime != customMTime {
                customMTime = mtime
                if let data = try? Data(contentsOf: Self.customPresetsURL),
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let list = root["presets"] as? [[String: Any]] {
                    cachedCustom = list.compactMap { item in
                        guard let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !title.isEmpty else { return nil }
                        let prompt = (item["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let url = (item["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !prompt.isEmpty || (url?.isEmpty == false) else { return nil }
                        let ag = (item["agent"] as? String ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        return CustomPresetEntry(title: title, prompt: prompt, url: url, agent: ag)
                    }
                } else {
                    cachedCustom = []
                }
            }
        }
        return cachedCustom.filter { entry in
            entry.agent == "all" || entry.agent.isEmpty || entry.agent == agent.rawValue
        }
    }

    // MARK: - Local Skill & Workflow Discovery

    private func discoveredSkills(for agent: AgentKind) -> [AgentPreset] {
        let now = CACurrentMediaTime()
        if let last = skillsLastScan[agent], now - last < 15.0, let cached = cachedSkills[agent] {
            return cached
        }
        skillsLastScan[agent] = now
        let result: [AgentPreset]
        switch agent {
        case .antigravity: result = scanAntigravitySkills()
        case .codex: result = scanCodexSkills()
        case .claude: result = scanClaudeSkills()
        }
        cachedSkills[agent] = result
        return result
    }

    private func scanAntigravitySkills() -> [AgentPreset] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var out: [AgentPreset] = []

        // Global user workflows (~/.gemini/antigravity/global_workflows/*.md)
        let wfDir = home.appendingPathComponent(".gemini/antigravity/global_workflows")
        if let files = try? fm.contentsOfDirectory(atPath: wfDir.path) {
            for f in files.sorted() where f.hasSuffix(".md") && !f.hasPrefix(".") {
                let stem = String(f.dropLast(3))
                out.append(AgentPreset(
                    id: "agy-wf-\(stem)",
                    title: "/\(stem)",
                    prompt: "/\(stem) ",
                    deepLinkURL: nil,
                    category: .skill
                ))
            }
        }

        // Builtin skills (~/.gemini/antigravity/builtin/skills/*/SKILL.md)
        let builtinDir = home.appendingPathComponent(".gemini/antigravity/builtin/skills")
        for skillName in scanSkillNames(in: builtinDir) where !Self.hiddenAgySkills.contains(skillName) {
            out.append(AgentPreset(
                id: "agy-builtin-\(skillName)",
                title: skillName,
                prompt: "Use the \(skillName) skill: ",
                deepLinkURL: nil,
                category: .skill
            ))
        }

        // Installed plugin skills (~/.gemini/config/plugins/*/skills/**/SKILL.md)
        let pluginsDir = home.appendingPathComponent(".gemini/config/plugins")
        if let plugins = try? fm.contentsOfDirectory(atPath: pluginsDir.path) {
            for p in plugins.sorted() where !p.hasPrefix(".") {
                let skillsDir = pluginsDir.appendingPathComponent(p).appendingPathComponent("skills")
                for skillName in scanSkillNames(in: skillsDir) {
                    if out.count >= 28 { break }
                    out.append(AgentPreset(
                        id: "agy-plugin-\(skillName)",
                        title: skillName,
                        prompt: "Use the \(skillName) skill: ",
                        deepLinkURL: nil,
                        category: .skill
                    ))
                }
                if out.count >= 28 { break }
            }
        }
        return out
    }

    private func scanCodexSkills() -> [AgentPreset] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let skillsRoot = home.appendingPathComponent(".codex/skills")
        let priorityOrder = ["review-agent", "skill-creator", "skill-installer", "openai-docs", "imagegen"]
        let sysNames = scanSkillNames(in: skillsRoot.appendingPathComponent(".system")).sorted { a, b in
            let ia = priorityOrder.firstIndex(of: a) ?? Int.max
            let ib = priorityOrder.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : a < b
        }
        var names: [String] = []
        names.append(contentsOf: scanSkillNames(in: skillsRoot))
        names.append(contentsOf: sysNames)

        var out: [AgentPreset] = []
        var seen: Set<String> = []
        for name in names where !seen.contains(name) {
            seen.insert(name)
            out.append(AgentPreset(
                id: "codex-skill-\(name)",
                title: "$\(name)",
                prompt: "$\(name) ",
                deepLinkURL: nil,
                category: .skill
            ))
        }
        return out
    }

    private func scanClaudeSkills() -> [AgentPreset] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let claudeDir = home.appendingPathComponent(".claude")
        var out: [AgentPreset] = []

        // ~/.claude/commands/*.md -> /<command>
        let cmdsDir = claudeDir.appendingPathComponent("commands")
        if let files = try? fm.contentsOfDirectory(atPath: cmdsDir.path) {
            for f in files.sorted() where f.hasSuffix(".md") && !f.hasPrefix(".") {
                let stem = String(f.dropLast(3))
                out.append(AgentPreset(
                    id: "claude-cmd-\(stem)",
                    title: "/\(stem)",
                    prompt: "/\(stem)",
                    deepLinkURL: nil,
                    category: .skill
                ))
            }
        }

        // ~/.claude/skills/*/SKILL.md
        for name in scanSkillNames(in: claudeDir.appendingPathComponent("skills")) {
            out.append(AgentPreset(
                id: "claude-skill-\(name)",
                title: "/\(name)",
                prompt: "/\(name) ",
                deepLinkURL: nil,
                category: .skill
            ))
        }

        // Installed Claude plugin skills from ~/.claude/plugins/installed_plugins.json
        let installedURL = claudeDir.appendingPathComponent("plugins/installed_plugins.json")
        if let data = try? Data(contentsOf: installedURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let plugins = root["plugins"] as? [String: Any] {
            for (_, val) in plugins.sorted(by: { $0.key < $1.key }) {
                guard let entries = val as? [[String: Any]] else { continue }
                for entry in entries {
                    guard let installPath = entry["installPath"] as? String, !installPath.isEmpty else { continue }
                    let sdir = URL(fileURLWithPath: installPath).appendingPathComponent("skills")
                    for name in scanSkillNames(in: sdir) {
                        if out.count >= 24 { break }
                        out.append(AgentPreset(
                            id: "claude-plugin-\(name)",
                            title: "/\(name)",
                            prompt: "/\(name) ",
                            deepLinkURL: nil,
                            category: .skill
                        ))
                    }
                }
            }
        }
        return out
    }

    private func scanSkillNames(in dir: URL) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var names: [String] = []
        for entry in entries.sorted() where !entry.hasPrefix(".") {
            let sub = dir.appendingPathComponent(entry)
            let skillMD = sub.appendingPathComponent("SKILL.md")
            if fm.fileExists(atPath: skillMD.path) {
                let parsed = parseSkillFrontmatterName(at: skillMD) ?? entry
                names.append(parsed)
            }
        }
        return names
    }

    private func parseSkillFrontmatterName(at url: URL) -> String? {
        guard let fh = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? fh.close() }
        let chunk = fh.readData(ofLength: 1024)
        guard let text = String(data: chunk, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        for line in lines.dropFirst().prefix(25) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            if trimmed.hasPrefix("name:") {
                var val = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    val = String(val.dropFirst().dropLast())
                }
                return val.isEmpty ? nil : val
            }
        }
        return nil
    }
}

// MARK: - Scrollable Touch Bar Presets Strip

final class PresetPillView: NSView {
    let preset: AgentPreset
    var onSelect: ((AgentPreset) -> Void)?
    private var pressed = false

    private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    init(preset: AgentPreset) {
        self.preset = preset
        let w = Self.preferredWidth(for: preset)
        super.init(frame: NSRect(x: 0, y: 2, width: w, height: 26))
        wantsLayer = true
        allowedTouchTypes = .direct
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked))
        click.allowedTouchTypes = .direct
        addGestureRecognizer(click)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: frame.width, height: 26) }

    static func preferredWidth(for preset: AgentPreset) -> CGFloat {
        let textW = ceil(NSAttributedString(string: preset.title, attributes: [.font: titleFont]).size().width)
        return min(156, max(48, textW + 22))
    }

    override func touchesBegan(with event: NSEvent) {
        pressed = true
        needsDisplay = true
        super.touchesBegan(with: event)
    }

    override func touchesEnded(with event: NSEvent) {
        if pressed {
            pressed = false
            needsDisplay = true
        }
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        if pressed {
            pressed = false
            needsDisplay = true
        }
        super.touchesCancelled(with: event)
    }

    @objc private func clicked() {
        pressed = true
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.pressed = false
            self?.needsDisplay = true
        }
        onSelect?(preset)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        let fill: CGColor
        let titleColor: NSColor
        switch preset.category {
        case .slash:
            fill = pressed
                ? CGColor(srgbRed: 0.220, green: 0.245, blue: 0.355, alpha: 1)
                : CGColor(srgbRed: 0.145, green: 0.162, blue: 0.235, alpha: 1)
            titleColor = NSColor(srgbRed: 0.84, green: 0.90, blue: 1.0, alpha: 1)
        case .quick:
            fill = pressed
                ? CGColor(srgbRed: 0.245, green: 0.255, blue: 0.295, alpha: 1)
                : CGColor(srgbRed: 0.160, green: 0.165, blue: 0.192, alpha: 1)
            titleColor = .white
        case .custom:
            fill = pressed
                ? CGColor(srgbRed: 0.165, green: 0.315, blue: 0.265, alpha: 1)
                : CGColor(srgbRed: 0.115, green: 0.225, blue: 0.188, alpha: 1)
            titleColor = NSColor(srgbRed: 0.78, green: 0.98, blue: 0.88, alpha: 1)
        case .skill:
            fill = pressed
                ? CGColor(srgbRed: 0.235, green: 0.235, blue: 0.285, alpha: 1)
                : CGColor(srgbRed: 0.150, green: 0.152, blue: 0.184, alpha: 1)
            titleColor = NSColor(white: 0.92, alpha: 1)
        }

        let path = CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        c.saveGState()
        c.addPath(path)
        c.setFillColor(fill)
        c.fillPath()
        c.restoreGState()

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        para.alignment = .center
        let attr = NSAttributedString(string: preset.title, attributes: [
            .font: Self.titleFont,
            .foregroundColor: titleColor,
            .paragraphStyle: para,
        ])
        let sz = attr.size()
        let tr = CGRect(
            x: 8,
            y: bounds.midY - sz.height / 2 - 0.5,
            width: max(0, bounds.width - 16),
            height: sz.height
        )
        attr.draw(with: tr, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

final class PresetsBackButtonView: NSView {
    var onBack: (() -> Void)?
    private var pressed = false
    private static let titleFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        allowedTouchTypes = .direct
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked))
        click.allowedTouchTypes = .direct
        addGestureRecognizer(click)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func touchesBegan(with event: NSEvent) {
        pressed = true
        needsDisplay = true
        super.touchesBegan(with: event)
    }

    override func touchesEnded(with event: NSEvent) {
        if pressed { pressed = false; needsDisplay = true }
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        if pressed { pressed = false; needsDisplay = true }
        super.touchesCancelled(with: event)
    }

    @objc private func clicked() {
        onBack?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        let fill = pressed
            ? CGColor(srgbRed: 0.235, green: 0.215, blue: 0.365, alpha: 1)
            : CGColor(srgbRed: 0.165, green: 0.150, blue: 0.265, alpha: 1)
        let path = CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        c.saveGState()
        c.addPath(path)
        c.setFillColor(fill)
        c.fillPath()
        c.restoreGState()

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attr = NSAttributedString(string: "‹ Back", attributes: [
            .font: Self.titleFont,
            .foregroundColor: NSColor.white,
            .paragraphStyle: para,
        ])
        let sz = attr.size()
        attr.draw(with: CGRect(x: 4, y: bounds.midY - sz.height / 2 - 0.5, width: max(0, bounds.width - 8), height: sz.height),
                  options: [.usesLineFragmentOrigin])
    }
}

final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

enum TouchBarStripScrollHelper {
    static func configure(_ scrollView: NSScrollView, documentView: NSView) {
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.allowedTouchTypes = .direct
        scrollView.documentView = documentView
        scrollView.wantsLayer = true
    }

    static func applyEdgeFadeMask(to scrollView: NSScrollView) {
        guard scrollView.bounds.width > 24 else { return }
        let mask = CAGradientLayer()
        mask.frame = scrollView.bounds
        mask.colors = [
            CGColor(gray: 0, alpha: 0),
            CGColor(gray: 0, alpha: 1),
            CGColor(gray: 0, alpha: 1),
            CGColor(gray: 0, alpha: 0),
        ]
        let leftEdge = 2.0 / Double(scrollView.bounds.width)
        let rightEdge = 10.0 / Double(scrollView.bounds.width)
        mask.locations = [0, NSNumber(value: leftEdge), NSNumber(value: 1.0 - rightEdge), 1]
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        scrollView.layer?.mask = mask
    }
}

final class PresetsStripView: NSView {
    let backButton = PresetsBackButtonView(frame: NSRect(x: 0, y: 2, width: 62, height: 26))
    let scrollView = NSScrollView(frame: .zero)
    private let docView = FlippedDocumentView(frame: .zero)
    private var currentSignature = ""
    var onBack: (() -> Void)?
    var onSelectPreset: ((AgentPreset) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(backButton)
        backButton.onBack = { [weak self] in self?.onBack?() }

        TouchBarStripScrollHelper.configure(scrollView, documentView: docView)
        scrollView.frame = NSRect(x: 68, y: 0, width: max(0, frameRect.width - 68), height: frameRect.height)
        addSubview(scrollView)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        backButton.frame = NSRect(x: 0, y: 2, width: 62, height: max(0, bounds.height - 4))
        scrollView.frame = NSRect(x: 68, y: 0, width: max(0, bounds.width - 68), height: bounds.height)
        TouchBarStripScrollHelper.applyEdgeFadeMask(to: scrollView)
    }

    func update(presets: [AgentPreset], resetScroll: Bool) {
        let sig = presets.map { "\($0.id):\($0.title):\($0.category.rawValue)" }.joined(separator: "|")
        if sig != currentSignature {
            currentSignature = sig
            docView.subviews.forEach { $0.removeFromSuperview() }
            var x: CGFloat = 2
            let gap: CGFloat = 6
            for preset in presets {
                let pill = PresetPillView(preset: preset)
                pill.frame = NSRect(x: x, y: 2, width: pill.frame.width, height: max(0, bounds.height - 4))
                pill.onSelect = { [weak self] p in self?.onSelectPreset?(p) }
                docView.addSubview(pill)
                x += pill.frame.width + gap
            }
            let totalW = max(scrollView.bounds.width, x + 4)
            docView.frame = NSRect(x: 0, y: 0, width: totalW, height: bounds.height)
        }
        if resetScroll {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}
