import Cocoa
import QuartzCore

enum Mood: String { case idle, working, waiting, done }
enum AgentKind: String { case codex, antigravity, claude }

struct SceneAction {
    enum Style { case neutral, approve, deny }
    var id: String
    var title: String
    var style: Style
    var maxWidth: CGFloat = 140
}

struct Scene {
    var mood: Mood
    var t: Double          // seconds since this mood started
    var title: String
    var subtitle: String
    var agent: AgentKind = .codex
    var diffAdded: Int = 0
    var diffRemoved: Int = 0
    var actions: [SceneAction] = []
    var attentionPulse: Bool = false
}

// MARK: - Helpers

private func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
private func seg(_ t: Double, _ a: Double, _ b: Double) -> Double { clamp01((t - a) / (b - a)) }
private func power2Out(_ x: Double) -> Double { 1 - (1 - x) * (1 - x) }
private func power2InOut(_ x: Double) -> Double { x < 0.5 ? 2 * x * x : 1 - pow(-2 * x + 2, 2) / 2 }
private func power3In(_ x: Double) -> Double { x * x * x }
private func lerp(_ a: Double, _ b: Double, _ k: Double) -> Double { a + (b - a) * k }
private func rad(_ deg: CGFloat) -> CGFloat { deg * .pi / 180 }
private func fmod(_ a: Double, _ b: Double) -> Double {
    let r = a.truncatingRemainder(dividingBy: b)
    return r < 0 ? r + b : r
}

/// Tiny deterministic RNG so particles look random but stay stable frame to frame.
private struct LCG {
    var s: UInt64
    init(_ seed: Int) { s = UInt64(truncatingIfNeeded: seed &* 2654435761 &+ 1013904223) | 1 }
    mutating func next() -> Double {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Double((s >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
    }
}

private func rgb(_ v: UInt32) -> CGColor {
    CGColor(
        srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
        green: CGFloat((v >> 8) & 0xFF) / 255,
        blue: CGFloat(v & 0xFF) / 255,
        alpha: 1
    )
}

private enum Palette {
    static let gold = rgb(0xF2C14E)
    static let paper = rgb(0xF4F1EA)
    static let blockDim = rgb(0x3B4252)
    static let blockLit = rgb(0x7AA2F7)
    static let blockNew = rgb(0xC0CAF5)
    static let confettiColors: [CGColor] = [0x7AA2F7, 0xB59CFF, 0x5EC2B7, 0xF2C14E, 0xF472B6].map(rgb)
}

// MARK: - Idle patrol timing (full Touch Bar mode)

private let idleRest1 = 2.0
private let idleWalkRight = 1.4
private let idleWave = 0.85
private let idleRest2 = 1.6
private let idleWalkLeft = 1.4
private let idleRest3 = 1.4
private let idleCycle = idleRest1 + idleWalkRight + idleWave + idleRest2 + idleWalkLeft + idleRest3
private let walkDistance: CGFloat = 28

private func idleState(_ t: Double, compact: Bool) -> (anim: PetAnim, animTime: Double, offsetX: CGFloat) {
    if compact { return (.idle, t, 0) }
    let u = fmod(t, idleCycle)
    if u < idleRest1 {
        return (.idle, u, 0)
    }
    let u1 = u - idleRest1
    if u1 < idleWalkRight {
        let p = power2InOut(u1 / idleWalkRight)
        return (.runningRight, u1, walkDistance * CGFloat(p))
    }
    let u2 = u1 - idleWalkRight
    if u2 < idleWave {
        return (.waving, u2, walkDistance)
    }
    let u3 = u2 - idleWave
    if u3 < idleRest2 {
        return (.idle, u3, walkDistance)
    }
    let u4 = u3 - idleRest2
    if u4 < idleWalkLeft {
        let p = power2InOut(u4 / idleWalkLeft)
        return (.runningLeft, u4, walkDistance * CGFloat(1 - p))
    }
    let u5 = u4 - idleWalkLeft
    return (.idle, u5, 0)
}

// MARK: - Renderer

enum Renderer {
    static var workingTitleWidth: CGFloat = 82
    static let fullPetSize = NSSize(width: 40, height: 30)
    static let compactPetSize = NSSize(width: 38, height: 30)

    /// Draws the scene into `bounds` of a flipped CGContext.
    static func draw(
        _ c: CGContext,
        bounds: CGRect,
        scene: Scene,
        compact: Bool,
        pet: PetInfo? = nil,
        sheet: PetSheet? = nil,
        highlightedActionId: String? = nil
    ) {
        let activePet = pet ?? PetStore.shared.activePet
        let activeSheet = sheet ?? PetStore.shared.sheet(for: activePet)

        c.saveGState()
        c.clip(to: bounds)

        if scene.attentionPulse && bounds.width >= 36 {
            let color: CGColor = scene.mood == .waiting ? rgb(0xEF4444) : rgb(0x22C55E)
            drawAttentionPulse(c, bounds: bounds, t: scene.t, color: color, compact: compact)
        }

        if !compact {
            var textMaxX = bounds.maxX - 6
            let buttons = layoutButtons(for: scene, in: bounds)
            if let leftmost = buttons.map(\.rect.minX).min() {
                textMaxX = min(textMaxX, leftmost - 10)
            } else if scene.diffAdded > 0 || scene.diffRemoved > 0 {
                let diffW = drawDiffPill(c, bounds: bounds, added: scene.diffAdded, removed: scene.diffRemoved)
                if diffW > 0 { textMaxX = min(textMaxX, bounds.maxX - 4 - diffW - 10) }
            }
            drawText(scene, x: bounds.minX + 86, maxX: textMaxX, bounds: bounds)
            if !buttons.isEmpty {
                drawActionButtons(c, buttons: buttons, highlightedId: highlightedActionId, pulsing: scene.attentionPulse)
            }
        }

        drawStage(c, bounds: bounds, scene: scene, compact: compact, pet: activePet, sheet: activeSheet)
        c.restoreGState()
    }

    private static func drawAttentionPulse(_ c: CGContext, bounds: CGRect, t: Double, color: CGColor, compact: Bool) {
        let wave = 0.5 - 0.5 * cos(t * 3.8) // smooth ~1.65s full-bar flash/pulse
        let radius: CGFloat = compact ? 6 : 8
        let path = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        c.saveGState()
        if let bg = color.copy(alpha: CGFloat(0.16 + 0.36 * wave)) {
            c.addPath(path)
            c.setFillColor(bg)
            c.fillPath()
        }
        c.restoreGState()
    }

    /// Computes right-aligned button rects so rendering and touch hit-testing share one layout.
    static func layoutButtons(for scene: Scene, in bounds: CGRect) -> [(action: SceneAction, rect: CGRect)] {
        guard !scene.actions.isEmpty else { return [] }
        let isWaiting = scene.mood == .waiting
        let btnHeight: CGFloat = isWaiting ? 26 : 26
        let y = bounds.midY - btnHeight / 2
        let spacing: CGFloat = 6
        var rightEdge = bounds.maxX - 6
        var result: [(action: SceneAction, rect: CGRect)] = []

        for action in scene.actions.reversed() {
            let font = actionFont(for: action.style)
            let textW = ceil(NSAttributedString(string: action.title, attributes: [.font: font]).size().width)
            let hPad: CGFloat = action.style == .neutral ? 11 : 14
            let minW: CGFloat = action.style == .neutral ? 56 : 84
            let w = min(action.maxWidth, max(minW, textW + hPad * 2))
            let rect = CGRect(x: rightEdge - w, y: y, width: w, height: btnHeight)
            result.append((action, rect))
            rightEdge = rect.minX - spacing
        }
        return result.reversed()
    }

    private static func actionFont(for style: SceneAction.Style) -> NSFont {
        style == .neutral
            ? NSFont.systemFont(ofSize: 12.5, weight: .medium)
            : NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    }

    private static func drawActionButtons(
        _ c: CGContext,
        buttons: [(action: SceneAction, rect: CGRect)],
        highlightedId: String?,
        pulsing: Bool = false
    ) {
        for (action, rect) in buttons {
            let pressed = (highlightedId == action.id)
            let fill: CGColor
            let stroke: CGColor?
            switch action.style {
            case .approve:
                fill = pressed ? rgb(0x1D7D43) : rgb(0x269C54)
                stroke = CGColor(srgbRed: 0.45, green: 0.92, blue: 0.58, alpha: 0.40)
            case .deny:
                fill = pressed ? rgb(0xA2312C) : rgb(0xC93E38)
                stroke = pulsing ? CGColor(gray: 0, alpha: 0.55) : CGColor(srgbRed: 1.0, green: 0.55, blue: 0.52, alpha: 0.30)
            case .neutral:
                fill = pressed ? rgb(0x3E404A) : rgb(0x282930)
                stroke = pulsing ? CGColor(gray: 0, alpha: 0.45) : nil
            }

            let radius: CGFloat = action.style == .neutral ? 6 : 7
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            c.saveGState()
            if pulsing {
                // Dark separation halo keeps red/green buttons crisp over a flashing red/green bar.
                c.addPath(CGPath(roundedRect: rect.insetBy(dx: -1, dy: -1), cornerWidth: radius + 1, cornerHeight: radius + 1, transform: nil))
                c.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
                c.setLineWidth(1.5)
                c.strokePath()
            }
            c.addPath(path)
            c.setFillColor(fill)
            c.fillPath()
            if let stroke {
                c.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius, cornerHeight: radius, transform: nil))
                c.setStrokeColor(stroke)
                c.setLineWidth(1)
                c.strokePath()
            }
            c.restoreGState()

            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            para.alignment = .center
            let attr = NSAttributedString(string: action.title, attributes: [
                .font: actionFont(for: action.style),
                .foregroundColor: NSColor.white,
                .paragraphStyle: para,
            ])
            let sz = attr.size()
            let textRect = CGRect(
                x: rect.minX + 6,
                y: rect.midY - sz.height / 2 - 0.5,
                width: max(0, rect.width - 12),
                height: sz.height
            )
            attr.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    @discardableResult
    private static func drawDiffPill(_ c: CGContext, bounds: CGRect, added: Int, removed: Int) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        let addAttr = NSAttributedString(string: "+\(added)", attributes: [
            .font: font,
            .foregroundColor: NSColor(srgbRed: 0.36, green: 0.88, blue: 0.45, alpha: 1),
        ])
        let remAttr = NSAttributedString(string: "-\(removed)", attributes: [
            .font: font,
            .foregroundColor: NSColor(srgbRed: 0.95, green: 0.42, blue: 0.38, alpha: 1),
        ])
        let showAdd = added > 0
        let showRem = removed > 0
        guard showAdd || showRem else { return 0 }

        let addW = showAdd ? ceil(addAttr.size().width) : 0
        let remW = showRem ? ceil(remAttr.size().width) : 0
        let gap: CGFloat = (showAdd && showRem) ? 6 : 0
        let hPad: CGFloat = 8
        let pillW = hPad * 2 + addW + gap + remW
        let pillH: CGFloat = 22
        let pillRect = CGRect(x: bounds.maxX - 4 - pillW, y: bounds.midY - pillH / 2, width: pillW, height: pillH)

        let path = CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        c.saveGState()
        c.addPath(path)
        c.setFillColor(rgb(0x1D2028))
        c.fillPath()
        c.addPath(CGPath(roundedRect: pillRect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 6, cornerHeight: 6, transform: nil))
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.13))
        c.setLineWidth(1)
        c.strokePath()
        c.restoreGState()

        var tx = pillRect.minX + hPad
        let th = max(addAttr.size().height, remAttr.size().height)
        let ty = pillRect.midY - th / 2 - 0.5
        if showAdd {
            addAttr.draw(at: NSPoint(x: tx, y: ty))
            tx += addW + gap
        }
        if showRem {
            remAttr.draw(at: NSPoint(x: tx, y: ty))
        }
        return pillW
    }

    private static let agyAccent = rgb(0x8B7CFF)
    private static let agyCyan = rgb(0x4EE6FF)
    private static let claudeAccent = rgb(0xD97757)
    private static let claudeEye = rgb(0x2A1B16)

    private static func accentColor(for agent: AgentKind, pet: PetInfo) -> CGColor {
        switch agent {
        case .codex: return pet.accentColor
        case .antigravity: return agyAccent
        case .claude: return claudeAccent
        }
    }

    private static func drawStage(
        _ c: CGContext,
        bounds: CGRect,
        scene: Scene,
        compact: Bool,
        pet: PetInfo,
        sheet: PetSheet?
    ) {
        let t = scene.t
        let stageLeft: CGFloat = compact ? bounds.minX + 1 : bounds.minX + 8
        let petW: CGFloat = compact ? min(compactPetSize.width, bounds.width - 2) : fullPetSize.width
        let petH: CGFloat = compact ? min(compactPetSize.height, bounds.height) : min(fullPetSize.height, bounds.height)
        let accent = accentColor(for: scene.agent, pet: pet)

        switch scene.mood {
        case .idle:
            let st = idleState(t, compact: compact)
            let x = compact ? bounds.midX - petW / 2 : stageLeft + st.offsetX
            drawPet(c, sheet: sheet, pet: pet, agent: scene.agent, anim: st.anim, time: st.animTime,
                    targetBox: CGRect(x: x, y: bounds.maxY - petH, width: petW, height: petH),
                    mood: .idle)

        case .working:
            let x = compact ? bounds.midX - petW / 2 : stageLeft + 4
            if !compact {
                drawCodeStack(c, t: t, baseX: x + petW + 6, groundY: bounds.maxY - 2, accent: accent)
                drawSparks(c, t: t, origin: CGPoint(x: x + petW, y: bounds.maxY - 10), accent: accent)
            }
            drawPet(c, sheet: sheet, pet: pet, agent: scene.agent, anim: .working, time: t,
                    targetBox: CGRect(x: x, y: bounds.maxY - petH, width: petW, height: petH),
                    mood: .working)

        case .waiting:
            let waitingW = compact ? min(28, petW) : petW
            let x = compact ? bounds.minX + 1 : stageLeft + 4
            let box = CGRect(x: x, y: bounds.maxY - petH, width: waitingW, height: petH)
            drawPet(c, sheet: sheet, pet: pet, agent: scene.agent, anim: .waiting, time: t, targetBox: box, mood: .waiting)
            let bubbleX = compact ? bounds.maxX - 13 : x + waitingW + 6
            let bubbleScale: CGFloat = compact ? 1.8 : 2.3
            drawQuestionBubble(c, t: t, originX: bubbleX, baseY: bounds.minY + 4, px: bubbleScale, color: accent)

        case .done:
            let celebrateDuration = 3.0
            let x = compact ? bounds.midX - petW / 2 : stageLeft + 8
            let box = CGRect(x: x, y: bounds.maxY - petH, width: petW, height: petH)
            if t < celebrateDuration {
                drawConfetti(c, t: t, center: CGPoint(x: box.midX, y: box.midY))
                drawPet(c, sheet: sheet, pet: pet, agent: scene.agent, anim: .jumping, time: t, targetBox: box, mood: .done)
            } else {
                let tf = t - celebrateDuration
                // Alternate between celebrating (`review`) and waving cheerfully.
                let cycle = fmod(tf, 2.8)
                let anim: PetAnim = cycle < 1.8 ? .celebrate : .waving
                let at = cycle < 1.8 ? cycle : cycle - 1.8
                drawPet(c, sheet: sheet, pet: pet, agent: scene.agent, anim: anim, time: at, targetBox: box, mood: .done)
                if !compact {
                    drawSparkle(c, t: tf, origin: CGPoint(x: box.maxX + 6, y: bounds.minY + 7), color: Palette.gold)
                }
            }
        }
    }

    // MARK: - Pet drawing (spritesheet + Antigravity Agy + procedural fallback)

    private static func drawPet(
        _ c: CGContext,
        sheet: PetSheet?,
        pet: PetInfo,
        agent: AgentKind,
        anim: PetAnim,
        time: Double,
        targetBox: CGRect,
        mood: Mood
    ) {
        if agent == .antigravity {
            drawAgyBot(c, box: targetBox, anim: anim, mood: mood, t: time)
            return
        }
        if agent == .claude {
            drawClaudeBot(c, box: targetBox, anim: anim, mood: mood, t: time)
            return
        }
        guard let sheet, let cgFrame = sheet.frame(for: anim, at: time) else {
            drawFallbackBot(c, box: targetBox, accent: pet.accentColor, mood: mood, t: time)
            return
        }

        // Scale the cell using this animation row's tight content bounds so standing/working
        // poses fill the Touch Bar cleanly without being shrunk by the jump row's extra height.
        let cb = sheet.bounds(for: anim)
        let scale = min(targetBox.width / cb.width, targetBox.height / cb.height)
        let drawW = CGFloat(sheet.cellWidth) * scale
        let drawH = CGFloat(sheet.cellHeight) * scale
        let contentCenterX = (cb.midX) * scale
        let baselineY = (cb.maxY) * scale
        let drawX = targetBox.midX - contentCenterX
        let drawY = targetBox.maxY - baselineY

        c.saveGState()
        c.interpolationQuality = .medium
        // Flip vertically because `MascotView` uses a flipped coordinate system.
        c.translateBy(x: 0, y: drawY + drawH)
        c.scaleBy(x: 1, y: -1)
        c.draw(cgFrame, in: CGRect(x: drawX, y: 0, width: drawW, height: drawH))
        c.restoreGState()
    }

    /// Clay pixel-art mascot for Claude Code.
    private static func drawClaudeBot(_ c: CGContext, box: CGRect, anim: PetAnim, mood: Mood, t: Double) {
        let px = min(box.width / 13.0, box.height / 11.0)
        let breathe: CGFloat = mood == .idle ? CGFloat(sin(t * 2.3) * 0.25) : 0
        let bounce: CGFloat = mood == .done ? CGFloat(-abs(sin(t * 7.2)) * 3.0)
            : (mood == .working ? CGFloat(sin(t * 14.0) * 0.5) : 0)
        let w = px * 11
        let h = px * 9.5
        let ox = box.midX - w / 2
        let oy = box.maxY - h - px * 0.5 + bounce

        func fillPx(_ gx: CGFloat, _ gy: CGFloat, _ gw: CGFloat, _ gh: CGFloat, _ color: CGColor) {
            c.setFillColor(color)
            c.fill(CGRect(x: ox + gx * px, y: oy + gy * px, width: gw * px, height: gh * px))
        }

        c.saveGState()

        // Body
        fillPx(1, 0.5 - breathe, 9, 6.2 + breathe, claudeAccent)

        // Four little legs
        for lx in [1.0, 3.0, 6.8, 8.8] as [CGFloat] {
            let walkLift: CGFloat = (anim == .runningLeft || anim == .runningRight)
                ? CGFloat(max(0, sin(t * 16 + Double(lx))) * 0.8) : 0
            fillPx(lx, 6.7, 1.2, 2.6 - walkLift, claudeAccent)
        }

        // Side arms
        if anim == .waving || mood == .waiting {
            let waveY: CGFloat = anim == .waving ? CGFloat(sin(t * 14) * 0.7) : -0.6
            fillPx(-0.8, 2.8, 1.8, 2.0, claudeAccent)
            fillPx(10.0, 1.2 + waveY, 2.0, 2.2, claudeAccent)
        } else if mood == .working {
            let tap = CGFloat(sin(t * 18) * 0.6)
            fillPx(-0.8, 2.8 + tap, 1.8, 2.0, claudeAccent)
            fillPx(10.0, 2.8 - tap, 1.8, 2.0, claudeAccent)
        } else {
            fillPx(-0.6, 2.8, 1.6, 2.0, claudeAccent)
            fillPx(10.0, 2.8, 1.6, 2.0, claudeAccent)
        }

        // Eyes
        let blink = mood == .idle && fmod(t, 3.7) > 3.54
        if blink {
            fillPx(2.4, 2.7, 1.2, 0.4, claudeEye)
            fillPx(7.4, 2.7, 1.2, 0.4, claudeEye)
        } else if mood == .done {
            // Happy ^ ^ pixel eyes
            fillPx(2.3, 2.0, 1.5, 0.6, claudeEye)
            fillPx(2.0, 2.6, 0.6, 0.6, claudeEye)
            fillPx(3.5, 2.6, 0.6, 0.6, claudeEye)
            fillPx(7.2, 2.0, 1.5, 0.6, claudeEye)
            fillPx(6.9, 2.6, 0.6, 0.6, claudeEye)
            fillPx(8.4, 2.6, 0.6, 0.6, claudeEye)
        } else if mood == .working {
            fillPx(2.4, 2.4, 1.2, 0.8, claudeEye)
            fillPx(7.4, 2.4, 1.2, 0.8, claudeEye)
        } else {
            fillPx(2.4, 2.0, 1.2, 1.3, claudeEye)
            fillPx(7.4, 2.0, 1.2, 1.3, claudeEye)
        }

        c.restoreGState()
    }

    /// Custom Pixel "Agy" Zero-G Astronaut Bot for Antigravity.
    private static func drawAgyBot(_ c: CGContext, box: CGRect, anim: PetAnim, mood: Mood, t: Double) {
        let px = min(box.width / 14.0, box.height / 15.0)
        let hover: CGFloat = {
            switch mood {
            case .done: return CGFloat(-abs(sin(t * 7.0)) * 3.0)
            case .working: return CGFloat(sin(t * 10.0) * 0.6)
            case .waiting: return CGFloat(sin(t * 3.2) * 1.2)
            case .idle: return CGFloat(sin(t * 2.4) * 1.5)
            }
        }()
        let w = px * 14
        let h = px * 14
        let ox = box.midX - w / 2
        let oy = box.maxY - h - px * 0.6 + hover

        func fillPx(_ gx: CGFloat, _ gy: CGFloat, _ gw: CGFloat, _ gh: CGFloat, _ color: CGColor) {
            c.setFillColor(color)
            c.fill(CGRect(x: ox + gx * px, y: oy + gy * px, width: gw * px, height: gh * px))
        }

        let white = rgb(0xEFF3FF)
        let silver = rgb(0xC2CBE0)
        let suit = rgb(0x7C6BFF)
        let suitDark = rgb(0x5646CC)
        let visor = rgb(0x111629)
        let cyan = agyCyan

        c.saveGState()

        // Antenna + glowing cyan orb tip
        fillPx(6.5, 0, 1, 1, cyan)
        fillPx(6.5, 1, 1, 1, suit)

        // Helmet shell (rounded pixel silhouette)
        fillPx(3, 2, 8, 1, white)
        fillPx(2, 3, 10, 5, white)
        fillPx(3, 8, 8, 1, silver)

        // Visor
        fillPx(3, 4, 8, 3.5, visor)

        // Eyes inside visor
        let blink = mood == .idle && fmod(t, 3.5) > 3.34
        if blink {
            fillPx(4.2, 5.6, 2, 0.7, cyan)
            fillPx(7.8, 5.6, 2, 0.7, cyan)
        } else if mood == .done {
            // Happy ^ ^ eyes
            fillPx(4.2, 5.2, 2, 0.8, cyan)
            fillPx(4.2, 5.8, 0.7, 0.6, cyan)
            fillPx(5.5, 5.8, 0.7, 0.6, cyan)
            fillPx(7.8, 5.2, 2, 0.8, cyan)
            fillPx(7.8, 5.8, 0.7, 0.6, cyan)
            fillPx(9.1, 5.8, 0.7, 0.6, cyan)
        } else {
            let lookX: CGFloat = mood == .working ? CGFloat(sin(t * 6.0) * 0.4) : 0
            fillPx(4.4 + lookX, 4.9, 1.7, 1.8, cyan)
            fillPx(7.9 + lookX, 4.9, 1.7, 1.8, cyan)
        }

        // Suit torso + cyan core
        fillPx(3.5, 9, 7, 3.2, suit)
        fillPx(6.2, 9.8, 1.6, 1.4, cyan)

        // Arms (waving / raised / typing)
        if anim == .waving || mood == .waiting {
            let waveY: CGFloat = anim == .waving ? CGFloat(sin(t * 14) * 0.6) : 0
            fillPx(1.5, 9.2, 2, 1.4, silver)
            fillPx(10.5, 6.8 + waveY, 1.8, 2.8, white)
        } else if mood == .working {
            let tap = CGFloat(sin(t * 18) * 0.5)
            fillPx(2, 9.2 + tap, 1.8, 1.5, white)
            fillPx(10.2, 9.2 - tap, 1.8, 1.5, white)
            // Floating cyan holo-console
            fillPx(4.5, 11.4, 5, 0.8, cyan)
        } else {
            fillPx(2, 9.2, 1.6, 2.2, silver)
            fillPx(10.4, 9.2, 1.6, 2.2, silver)
        }

        // Boots + subtle zero-G thruster glow
        fillPx(4, 12.2, 2.2, 1.5, suitDark)
        fillPx(7.8, 12.2, 2.2, 1.5, suitDark)
        let glowAlpha = 0.35 + 0.35 * abs(sin(t * 4.5))
        if let gCol = cyan.copy(alpha: CGFloat(glowAlpha)) {
            fillPx(4.4, 13.9, 1.4, 0.8, gCol)
            fillPx(8.2, 13.9, 1.4, 0.8, gCol)
        }

        c.restoreGState()
    }

    /// Crisp pixel-art fallback if spritesheet assets are unavailable.
    private static func drawFallbackBot(_ c: CGContext, box: CGRect, accent: CGColor, mood: Mood, t: Double) {
        let bounce: CGFloat = mood == .done ? CGFloat(-abs(sin(t * 7)) * 3) : (mood == .working ? CGFloat(sin(t * 14) * 0.7) : 0)
        let r = box.insetBy(dx: 3, dy: 4).offsetBy(dx: 0, dy: bounce)
        c.saveGState()
        c.setFillColor(accent)
        c.fill(CGRect(x: r.midX - 1, y: r.minY - 3, width: 2, height: 3))
        c.fill(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height - 3))
        // Legs
        c.fill(CGRect(x: r.minX + 3, y: r.maxY - 3, width: 3, height: 4))
        c.fill(CGRect(x: r.maxX - 6, y: r.maxY - 3, width: 3, height: 4))
        // Eyes
        c.setFillColor(rgb(0x16181F))
        let blink = mood == .idle && fmod(t, 3.6) > 3.44
        let eyeH: CGFloat = blink ? 1 : 3.5
        c.fill(CGRect(x: r.minX + 4, y: r.minY + 6, width: 3.5, height: eyeH))
        c.fill(CGRect(x: r.maxX - 7.5, y: r.minY + 6, width: 3.5, height: eyeH))
        c.restoreGState()
    }

    // MARK: - World effects

    private static let sparkCycle = 0.65

    private static func drawCodeStack(_ c: CGContext, t: Double, baseX: CGFloat, groundY: CGFloat, accent: CGColor) {
        let ticks = Int(t / sparkCycle)
        let count = ticks % 13
        for i in 0..<count {
            let row = i / 3
            let col = i % 3
            var y = groundY - CGFloat(row + 1) * 4.5 + 1
            let x = baseX + CGFloat(col) * 6.5 + (row % 2 == 1 ? 2.5 : 0)
            var color = i % 2 == 0 ? Palette.blockDim : accent
            if i == count - 1 {
                let landed = Double(ticks) * sparkCycle
                let k = clamp01((t - landed) / 0.16)
                y -= CGFloat(6 * (1 - k) * (1 - k))
                if t - landed < 0.35 { color = Palette.blockNew }
            }
            c.setFillColor(color)
            c.fill(CGRect(x: x, y: y, width: 5.5, height: 3.5))
        }
    }

    private static func drawSparks(_ c: CGContext, t: Double, origin: CGPoint, accent: CGColor) {
        let k = Int(t / sparkCycle)
        let age = t - Double(k) * sparkCycle
        guard age < 0.28 else { return }
        var rng = LCG(k + 17)
        for i in 0..<5 {
            let ang = -Double.pi * (0.2 + 0.6 * rng.next())
            let v = 24.0 + 22.0 * rng.next()
            let x = origin.x + CGFloat(cos(ang) * v * age)
            let y = origin.y + CGFloat(sin(ang) * v * age + 75 * age * age)
            c.setFillColor(i % 2 == 0 ? accent : Palette.gold)
            let sz: CGFloat = age < 0.15 ? 2 : 1.5
            c.fill(CGRect(x: x.rounded(), y: y.rounded(), width: sz, height: sz))
        }
    }

    private static let questionGlyph = [
        ".###.",
        "#...#",
        "....#",
        "..##.",
        "..#..",
        ".....",
        "..#..",
    ]

    private static func drawQuestionBubble(_ c: CGContext, t: Double, originX: CGFloat, baseY: CGFloat, px: CGFloat, color: CGColor) {
        let u = fmod(t, 1.6)
        var hop = 0.0, tilt = 0.0
        if u < 0.16 { hop = sin(u / 0.16 * .pi / 2) }
        else if u < 0.55 { hop = 1; tilt = 12 * sin((u - 0.16) / 0.39 * 2 * .pi) }
        else if u < 0.7 { hop = 1 - power3In(seg(u, 0.55, 0.7)) * 1.25 }
        else if u < 0.86 { hop = lerp(-0.25, 0, power2Out(seg(u, 0.7, 0.86))) }

        let w = px * 5, h = px * 7
        let origin = CGPoint(x: originX, y: baseY + 2 - CGFloat(hop) * 2.5)
        c.saveGState()
        c.translateBy(x: origin.x + w / 2, y: origin.y + h)
        c.rotate(by: rad(CGFloat(tilt)))
        c.translateBy(x: -w / 2, y: -h)
        c.setFillColor(color)
        var rects: [CGRect] = []
        for (r, row) in questionGlyph.enumerated() {
            for (col, ch) in row.enumerated() where ch == "#" {
                rects.append(CGRect(x: CGFloat(col) * px, y: CGFloat(r) * px, width: px, height: px))
            }
        }
        c.beginPath(); c.addRects(rects); c.fillPath()
        c.restoreGState()
    }

    private static func drawConfetti(_ c: CGContext, t: Double, center: CGPoint) {
        let cycle = 0.95
        for wave in 0..<3 {
            let start = Double(wave) * 0.42
            guard t >= start else { continue }
            let age = t - start
            guard age < cycle else { continue }
            var rng = LCG(wave * 101 + 7)
            for i in 0..<10 {
                let ang = -Double.pi * (0.1 + 0.8 * rng.next())
                let speed = 22.0 + 34.0 * rng.next()
                let x = center.x + CGFloat(cos(ang) * speed * age)
                let y = center.y - 4 + CGFloat(sin(ang) * speed * age + 42 * age * age)
                c.setFillColor(Palette.confettiColors[i % Palette.confettiColors.count])
                let sz: CGFloat = age < 0.5 ? 2.5 : 1.5
                c.fill(CGRect(x: x, y: y, width: sz, height: sz))
            }
        }
    }

    private static func drawSparkle(_ c: CGContext, t: Double, origin: CGPoint, color: CGColor) {
        let pulse = 0.45 + 0.55 * abs(sin(t * 2.6))
        c.saveGState()
        c.setFillColor(color.copy(alpha: CGFloat(pulse)) ?? color)
        let s: CGFloat = 2.0
        c.fill(CGRect(x: origin.x + s, y: origin.y, width: s, height: s * 3))
        c.fill(CGRect(x: origin.x, y: origin.y + s, width: s * 3, height: s))
        c.restoreGState()
    }

    // MARK: - Text

    private static func drawText(_ sc: Scene, x: CGFloat, maxX: CGFloat, bounds: CGRect) {
        let title = NSAttributedString(string: sc.title, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let sub = NSAttributedString(string: sc.subtitle, attributes: [
            .paragraphStyle: para,
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor(white: 1, alpha: 0.6),
        ])
        let th = title.size().height
        let y = bounds.midY - th / 2
        title.draw(at: NSPoint(x: x, y: y))
        let titleCol = sc.mood == .working ? workingTitleWidth : title.size().width
        let subX = x + titleCol + 10
        sub.draw(
            with: NSRect(x: subX, y: y + (th - sub.size().height) / 2 + 0.5, width: max(0, maxX - subX), height: sub.size().height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
    }
}
