import Cocoa
import QuartzCore

/// Represents a recent conversation, thread, or session across Codex, Antigravity, or Claude Code.
struct RecentChat: Equatable {
    let id: String
    let agent: AgentKind
    let title: String
    let exactMatchTitle: String
    let project: String
    let cwd: String
    let projectId: String
    let updatedAt: Double
    let liveState: String       // "working" | "waiting" | "done" | "idle" | ""
    let isCurrent: Bool

    static func cleanTitle(_ raw: String, fallback: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? fallback : collapsed
    }

    static func relativeAge(_ epoch: Double, now: Double = Date().timeIntervalSince1970) -> String {
        guard epoch > 0 else { return "" }
        let diff = max(0, now - epoch)
        if diff < 90 { return "now" }
        if diff < 3600 { return "\(Int(diff / 60))m" }
        if diff < 86400 { return "\(Int(diff / 3600))h" }
        let days = Int(diff / 86400)
        if days < 14 { return "\(days)d" }
        return "\(days / 7)w"
    }
}

/// Interactive Touch Bar pill rendering project/age metadata and chat title for quick session switching.
final class ChatPillView: NSView {
    let chat: RecentChat
    var onSelect: ((RecentChat) -> Void)?
    private var pressed = false

    private static let metaFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
    private static let titleFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)

    init(chat: RecentChat) {
        self.chat = chat
        let w = Self.preferredWidth(for: chat)
        super.init(frame: NSRect(x: 0, y: 1, width: w, height: 28))
        wantsLayer = true
        allowedTouchTypes = .direct
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked))
        click.allowedTouchTypes = .direct
        addGestureRecognizer(click)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: frame.width, height: 28) }

    private static func metaString(for chat: RecentChat) -> String {
        let proj = chat.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let age = RecentChat.relativeAge(chat.updatedAt)
        switch (proj.isEmpty, age.isEmpty) {
        case (false, false): return "\(proj) · \(age)"
        case (false, true):  return proj
        case (true, false):  return age
        case (true, true):   return chat.agent.rawValue.capitalized
        }
    }

    private static func hasDot(for chat: RecentChat) -> Bool {
        chat.isCurrent || chat.liveState == "waiting" || chat.liveState == "working" || chat.liveState == "done"
    }

    static func preferredWidth(for chat: RecentChat) -> CGFloat {
        let meta = metaString(for: chat)
        let dotSpace: CGFloat = hasDot(for: chat) ? 9 : 0
        let metaW = ceil(NSAttributedString(string: meta, attributes: [.font: metaFont]).size().width) + dotSpace
        let titleW = ceil(NSAttributedString(string: chat.title, attributes: [.font: titleFont]).size().width)
        return min(142, max(88, max(metaW, titleW) + 18))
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
        onSelect?(chat)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }

        let fill: CGColor
        if chat.liveState == "waiting" {
            fill = pressed
                ? CGColor(srgbRed: 0.340, green: 0.140, blue: 0.155, alpha: 1)
                : CGColor(srgbRed: 0.255, green: 0.112, blue: 0.125, alpha: 1)
        } else if chat.isCurrent || chat.liveState == "working" {
            fill = pressed
                ? CGColor(srgbRed: 0.220, green: 0.275, blue: 0.405, alpha: 1)
                : CGColor(srgbRed: 0.155, green: 0.198, blue: 0.295, alpha: 1)
        } else {
            fill = pressed
                ? CGColor(srgbRed: 0.245, green: 0.252, blue: 0.295, alpha: 1)
                : CGColor(srgbRed: 0.155, green: 0.160, blue: 0.188, alpha: 1)
        }

        let path = CGPath(roundedRect: bounds, cornerWidth: 6, cornerHeight: 6, transform: nil)
        c.saveGState()
        c.addPath(path)
        c.setFillColor(fill)
        c.fillPath()
        c.restoreGState()

        let hPad: CGFloat = 9
        var metaX = bounds.minX + hPad
        let topY: CGFloat = 3.5

        if Self.hasDot(for: chat) {
            let dotColor: CGColor
            switch chat.liveState {
            case "waiting": dotColor = CGColor(srgbRed: 0.98, green: 0.44, blue: 0.44, alpha: 1)
            case "working": dotColor = CGColor(srgbRed: 0.31, green: 0.90, blue: 1.00, alpha: 1)
            case "done":    dotColor = CGColor(srgbRed: 0.30, green: 0.87, blue: 0.50, alpha: 1)
            default:        dotColor = CGColor(srgbRed: 0.56, green: 0.72, blue: 1.00, alpha: 1)
            }
            c.saveGState()
            c.setFillColor(dotColor)
            c.fillEllipse(in: CGRect(x: metaX, y: topY + 2.5, width: 4.5, height: 4.5))
            c.restoreGState()
            metaX += 8
        }

        let metaPara = NSMutableParagraphStyle()
        metaPara.lineBreakMode = .byTruncatingTail
        let metaColor: NSColor = (chat.isCurrent || chat.liveState == "working")
            ? NSColor(srgbRed: 0.68, green: 0.82, blue: 1.0, alpha: 1)
            : (chat.liveState == "waiting"
                ? NSColor(srgbRed: 1.0, green: 0.72, blue: 0.72, alpha: 1)
                : NSColor(white: 0.68, alpha: 1))
        let metaAttr = NSAttributedString(string: Self.metaString(for: chat), attributes: [
            .font: Self.metaFont,
            .foregroundColor: metaColor,
            .paragraphStyle: metaPara,
        ])
        let metaSize = metaAttr.size()
        metaAttr.draw(
            with: CGRect(x: metaX, y: topY, width: max(0, bounds.maxX - hPad - metaX), height: metaSize.height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )

        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byTruncatingTail
        let titleAttr = NSAttributedString(string: chat.title, attributes: [
            .font: Self.titleFont,
            .foregroundColor: NSColor.white,
            .paragraphStyle: titlePara,
        ])
        let titleSize = titleAttr.size()
        titleAttr.draw(
            with: CGRect(x: bounds.minX + hPad, y: bounds.maxY - titleSize.height - 3.0, width: max(0, bounds.width - hPad * 2), height: titleSize.height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
    }
}

/// Native scrollable Touch Bar strip displaying the user's recent chats/threads across agents.
final class HistoryStripView: NSView {
    let backButton = PresetsBackButtonView(frame: NSRect(x: 0, y: 2, width: 62, height: 26))
    let scrollView = NSScrollView(frame: .zero)
    private let docView = FlippedDocumentView(frame: .zero)
    private let emptyLabel = NSTextField(labelWithString: "No recent chats found")
    private var currentSignature = ""
    var onBack: (() -> Void)?
    var onSelectChat: ((RecentChat) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(backButton)
        backButton.onBack = { [weak self] in self?.onBack?() }

        TouchBarStripScrollHelper.configure(scrollView, documentView: docView)
        scrollView.frame = NSRect(x: 68, y: 0, width: max(0, frameRect.width - 68), height: frameRect.height)
        addSubview(scrollView)

        emptyLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        emptyLabel.textColor = NSColor(white: 0.62, alpha: 1)
        emptyLabel.isHidden = true
        addSubview(emptyLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        backButton.frame = NSRect(x: 0, y: 2, width: 62, height: max(0, bounds.height - 4))
        scrollView.frame = NSRect(x: 68, y: 0, width: max(0, bounds.width - 68), height: bounds.height)
        emptyLabel.sizeToFit()
        emptyLabel.frame = NSRect(
            x: 78,
            y: bounds.midY - emptyLabel.frame.height / 2,
            width: emptyLabel.frame.width,
            height: emptyLabel.frame.height
        )
        TouchBarStripScrollHelper.applyEdgeFadeMask(to: scrollView)
    }

    func update(chats: [RecentChat], agent: AgentKind, resetScroll: Bool) {
        let noun = agent == .codex ? "threads" : "chats"
        emptyLabel.stringValue = "No recent \(noun) found"
        emptyLabel.isHidden = !chats.isEmpty
        scrollView.isHidden = chats.isEmpty

        let sig = chats.map { "\($0.id):\($0.title):\($0.project):\($0.liveState):\($0.isCurrent)" }.joined(separator: "|")
        if sig != currentSignature {
            currentSignature = sig
            docView.subviews.forEach { $0.removeFromSuperview() }
            var x: CGFloat = 2
            let gap: CGFloat = 6
            for chat in chats {
                let pill = ChatPillView(chat: chat)
                pill.frame = NSRect(x: x, y: 1, width: pill.frame.width, height: max(0, bounds.height - 2))
                pill.onSelect = { [weak self] item in self?.onSelectChat?(item) }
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
