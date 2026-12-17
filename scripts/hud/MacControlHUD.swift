import AppKit
import QuartzCore
import Foundation
import Darwin

struct HudEvent: Decodable {
    let event: String
    let action, title, detail, toast, status: String?
    let keycaps: [String]?
    let x, y, x2, y2: Double?
    let quiet: Bool?
}

private extension NSColor {
    static func hex(_ v: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255.0, green: CGFloat((v >> 8) & 0xFF) / 255.0, blue: CGFloat(v & 0xFF) / 255.0, alpha: alpha)
    }
    static let hudSky = hex(0x38BDF8), hudMist = hex(0x7DD3FC), hudIndigo = hex(0x818CF8)
    static let hudViolet = hex(0xC084FC), hudAmber = hex(0xFBBF24), hudEmerald = hex(0x34D399)
}

private enum VisualCache {
    static var symbols: [String: NSImage] = [:]
    static var masks: [CGFloat: NSImage] = [:]
}

private let _actionSymbols: [String: String] = [
    "click": "cursorarrow.click", "double_click": "cursorarrow.click.2", "right_click": "contextualmenu.and.cursorarrow",
    "move": "cursorarrow.motionlines", "drag": "hand.draw", "swipe": "hand.draw", "scroll": "arrow.up.and.down",
    "hotkey": "command", "paste": "doc.on.clipboard", "type": "keyboard", "set_value": "pencil.line",
    "app": "macwindow", "window": "macwindow", "menu": "slider.horizontal.3", "dock": "slider.horizontal.3",
    "dialog": "slider.horizontal.3", "space": "slider.horizontal.3", "perform_action": "slider.horizontal.3",
]

private func stripLeadingEmoji(_ raw: String) -> String {
    var scalars = Array(raw.unicodeScalars)
    while let first = scalars.first {
        let v = first.value
        let skip = (v >= 0x1F000 && v <= 0x1FAFF) || (v >= 0x2600 && v <= 0x27BF) || (v >= 0x2300 && v <= 0x23FF) || (v >= 0x2190 && v <= 0x21FF) || v == 0x2713 || v == 0x2714 || v == 0x25B6 || v == 0xFE0E || v == 0xFE0F || v == 0x200D || first == " "
        if !skip { break }
        scalars.removeFirst()
    }
    let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
}

private func sfSymbolName(for action: String?, event: String, status: String) -> String {
    if event == "capture_flash" { return "camera.viewfinder" }
    if event == "session_end" || status == "done" { return "checkmark" }
    if status == "warning" || status == "error" { return "exclamationmark.triangle.fill" }
    return _actionSymbols[(action ?? "").lowercased()] ?? "sparkles"
}

private func makeSymbolImage(named name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
    let key = "\(name):\(pointSize):\(weight.rawValue)"
    if let hit = VisualCache.symbols[key] { return hit }
    for c in [name, "cursorarrow.click", "sparkles"] {
        if let base = NSImage(systemSymbolName: c, accessibilityDescription: nil) {
            let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) ?? base
            img.isTemplate = true; VisualCache.symbols[key] = img; return img
        }
    }
    return nil
}

private func accentColor(for action: String?, status: String) -> NSColor {
    if status == "done" { return .hudEmerald }
    if status == "warning" || status == "error" { return .hudAmber }
    switch (action ?? "").lowercased() {
    case "double_click": return .hudViolet
    case "right_click": return .hudAmber
    case "move": return .hudMist
    default: return .hudSky
    }
}

private func makeRoundedMaskImage(cornerRadius r: CGFloat) -> NSImage {
    if let hit = VisualCache.masks[r] { return hit }
    let edge = r * 2.0 + 4.0
    let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
        NSColor.black.setFill(); NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill(); return true
    }
    img.capInsets = NSEdgeInsets(top: r + 1, left: r + 1, bottom: r + 1, right: r + 1); img.resizingMode = .stretch
    VisualCache.masks[r] = img; return img
}

private func makeAnim(_ keyPath: String, from: Any, to: Any, duration: CFTimeInterval, beginTime: CFTimeInterval = 0, timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut), autoreverses: Bool = false, repeatCount: Float = 0, keepFinal: Bool = false) -> CABasicAnimation {
    let a = CABasicAnimation(keyPath: keyPath)
    a.fromValue = from; a.toValue = to; a.duration = duration; a.timingFunction = timing; a.autoreverses = autoreverses; a.repeatCount = repeatCount
    if beginTime > 0 { a.beginTime = beginTime }
    if keepFinal { a.fillMode = .forwards; a.isRemovedOnCompletion = false }
    return a
}

private func makeConfiguredPanel(rect: NSRect, level: NSWindow.Level, hasShadow: Bool, allowCapture: Bool) -> NSPanel {
    let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = hasShadow; p.ignoresMouseEvents = true
    p.level = level; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    p.sharingType = allowCapture ? .readOnly : .none; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
    return p
}

class GlassOverlayPanel {
    let panel: NSPanel, visual = NSVisualEffectView(), contentHost = NSView()
    let tintLayer = CALayer(), rimGradient = CAGradientLayer(), rimMask = CAShapeLayer()
    let cornerRadius: CGFloat
    var isShown = false

    init(initialSize: NSSize, cornerRadius: CGFloat, level: NSWindow.Level, allowCapture: Bool) {
        self.cornerRadius = cornerRadius
        panel = makeConfiguredPanel(rect: NSRect(origin: .zero, size: initialSize), level: level, hasShadow: true, allowCapture: allowCapture)
        panel.alphaValue = 0.0
        let bounds = NSRect(origin: .zero, size: initialSize)
        visual.material = .hudWindow; visual.blendingMode = .behindWindow; visual.state = .active
        visual.appearance = NSAppearance(named: .darkAqua); visual.maskImage = makeRoundedMaskImage(cornerRadius: cornerRadius)
        visual.frame = bounds; visual.autoresizingMask = [.width, .height]
        contentHost.wantsLayer = true; contentHost.layer?.cornerRadius = cornerRadius; contentHost.layer?.cornerCurve = .continuous
        contentHost.layer?.masksToBounds = true; contentHost.autoresizingMask = [.width, .height]; contentHost.frame = bounds
        visual.addSubview(contentHost)
        tintLayer.backgroundColor = NSColor(srgbRed: 0.06, green: 0.08, blue: 0.13, alpha: 0.28).cgColor
        tintLayer.zPosition = -1; contentHost.layer?.addSublayer(tintLayer)
        rimGradient.colors = [0.32, 0.11, 0.06].map { NSColor.white.withAlphaComponent($0).cgColor }
        rimGradient.locations = [0.0, 0.45, 1.0]; rimGradient.startPoint = CGPoint(x: 0.5, y: 1.0); rimGradient.endPoint = CGPoint(x: 0.5, y: 0.0); rimGradient.zPosition = 20
        rimMask.fillColor = NSColor.clear.cgColor; rimMask.strokeColor = NSColor.white.cgColor; rimMask.lineWidth = 1.5
        rimGradient.mask = rimMask; contentHost.layer?.addSublayer(rimGradient); panel.contentView = visual
    }

    func updateGlassGeometry(size: NSSize) {
        let b = NSRect(origin: .zero, size: size); visual.frame = b; contentHost.frame = b
        CATransaction.begin(); CATransaction.setDisableActions(true)
        tintLayer.frame = b; rimGradient.frame = b; rimMask.frame = b
        rimMask.path = CGPath(roundedRect: b, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        CATransaction.commit()
    }

    func animatePanel(to frame: NSRect, alpha: CGFloat, duration: TimeInterval, timing: CAMediaTimingFunctionName, completion: (() -> Void)? = nil) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(frame, display: true); panel.alphaValue = alpha; completion?(); return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration; ctx.timingFunction = CAMediaTimingFunction(name: timing)
            panel.animator().setFrame(frame, display: true); panel.animator().alphaValue = alpha
        } completionHandler: { completion?() }
    }

    func hideImmediatelyForCapture() { panel.alphaValue = 0.0; panel.orderOut(nil) }
    func restoreAfterCapture() { if isShown { panel.alphaValue = 1.0; panel.orderFrontRegardless() } }
}

final class StatusPillPanel: GlassOverlayPanel {
    private let iconBadge = NSView(), iconView = NSImageView(), pulseDot = CALayer()
    private let titleLabel = NSTextField(labelWithString: ""), sepLabel = NSTextField(labelWithString: "·"), detailLabel = NSTextField(labelWithString: "")
    private let pillHeight: CGFloat = 38
    private var animationGeneration: UInt64 = 0

    init(level: NSWindow.Level, allowCapture: Bool) {
        super.init(initialSize: NSSize(width: 220, height: 38), cornerRadius: 19, level: level, allowCapture: allowCapture)
        iconBadge.wantsLayer = true; iconBadge.layer?.cornerRadius = 11; iconBadge.layer?.cornerCurve = .continuous; iconBadge.layer?.borderWidth = 0.75
        iconView.imageScaling = .scaleProportionallyDown; iconView.frame = NSRect(x: 4, y: 4, width: 14, height: 14); iconBadge.addSubview(iconView)
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold); titleLabel.textColor = NSColor.white.withAlphaComponent(0.96)
        sepLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium); sepLabel.textColor = NSColor.white.withAlphaComponent(0.36)
        detailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium); detailLabel.textColor = NSColor.white.withAlphaComponent(0.74)
        for lbl in [titleLabel, sepLabel, detailLabel] { lbl.maximumNumberOfLines = 1; lbl.lineBreakMode = .byTruncatingTail; lbl.allowsDefaultTighteningForTruncation = true }
        pulseDot.cornerRadius = 3.0; pulseDot.frame = CGRect(x: 0, y: 0, width: 6, height: 6); pulseDot.zPosition = 10
        for v in [iconBadge, titleLabel, sepLabel, detailLabel] { contentHost.addSubview(v) }
        contentHost.layer?.addSublayer(pulseDot)
    }

    func configureLayoutOnly(title: String, detail: String?, action: String?, event: String, status: String, visibleFrame: NSRect) -> NSRect {
        let accent = accentColor(for: action, status: status), symbol = sfSymbolName(for: action, event: event, status: status)
        let cleanDetail = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines), hasDetail = !cleanDetail.isEmpty
        iconBadge.layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor; iconBadge.layer?.borderColor = accent.withAlphaComponent(0.32).cgColor
        iconView.image = makeSymbolImage(named: symbol, pointSize: 12.0, weight: symbol == "checkmark" ? .bold : .semibold); iconView.contentTintColor = accent
        titleLabel.stringValue = stripLeadingEmoji(title); detailLabel.stringValue = cleanDetail
        pulseDot.backgroundColor = accent.cgColor; pulseDot.opacity = 1.0
        titleLabel.sizeToFit(); sepLabel.sizeToFit(); detailLabel.sizeToFit()

        let titleSize = titleLabel.frame.size, sepSize = sepLabel.frame.size, detailSize = hasDetail ? detailLabel.frame.size : .zero
        let (leftPad, badgeSize, iconGap, sepGap, rightGap, dotSize, rightPad): (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = (8, 22, 8, 6, 10, 6, 13)
        let rawWidth = leftPad + badgeSize + iconGap + titleSize.width + (hasDetail ? sepGap * 2 + sepSize.width + detailSize.width : 0) + rightGap + dotSize + rightPad
        let pillWidth = min(max(rawWidth, 136), max(240, visibleFrame.width - 48))
        let availText = max(60, pillWidth - (leftPad + badgeSize + iconGap + rightGap + dotSize + rightPad))
        let titleW = min(titleSize.width, availText), detailW = hasDetail ? min(detailSize.width, max(0, availText - titleW - (sepGap * 2 + sepSize.width))) : 0

        updateGlassGeometry(size: NSSize(width: pillWidth, height: pillHeight))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        pulseDot.frame = CGRect(x: pillWidth - rightPad - dotSize, y: round((pillHeight - dotSize) / 2), width: dotSize, height: dotSize)
        CATransaction.commit()
        iconBadge.frame = NSRect(x: leftPad, y: round((pillHeight - badgeSize) / 2), width: badgeSize, height: badgeSize)
        let textX = leftPad + badgeSize + iconGap
        titleLabel.frame = NSRect(x: textX, y: round((pillHeight - titleSize.height) / 2), width: titleW, height: titleSize.height)
        let showDetail = hasDetail && detailW > 12; sepLabel.isHidden = !showDetail; detailLabel.isHidden = !showDetail
        if showDetail {
            let sepX = textX + titleW + sepGap
            sepLabel.frame = NSRect(x: sepX, y: round((pillHeight - sepSize.height) / 2), width: sepSize.width, height: sepSize.height)
            detailLabel.frame = NSRect(x: sepX + sepSize.width + sepGap, y: round((pillHeight - detailSize.height) / 2), width: detailW, height: detailSize.height)
        }
        return NSRect(x: round(visibleFrame.midX - pillWidth / 2), y: round(visibleFrame.maxY - pillHeight - 10), width: pillWidth, height: pillHeight)
    }

    func show(title: String, detail: String?, action: String?, event: String, status: String, visibleFrame: NSRect) {
        animationGeneration &+= 1
        let targetFrame = configureLayoutOnly(title: title, detail: detail, action: action, event: event, status: status, visibleFrame: visibleFrame)
        pulseDot.removeAnimation(forKey: "dotPulse")
        if status == "active" && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            pulseDot.add(makeAnim("opacity", from: 0.45, to: 1.0, duration: 0.9, timing: CAMediaTimingFunction(name: .easeInEaseOut), autoreverses: true, repeatCount: .infinity), forKey: "dotPulse")
        }
        if !(isShown && panel.alphaValue > 0.05) {
            isShown = true
            panel.setFrame(NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y + 6, width: targetFrame.width, height: targetFrame.height), display: false)
            panel.alphaValue = 0.0; panel.orderFrontRegardless()
        }
        animatePanel(to: targetFrame, alpha: 1.0, duration: 0.20, timing: .easeOut) { [weak self] in self?.panel.invalidateShadow() }
    }

    func fadeOut() {
        guard isShown else { return }
        animationGeneration &+= 1
        let gen = animationGeneration
        pulseDot.removeAnimation(forKey: "dotPulse")
        let exitFrame = NSRect(x: panel.frame.origin.x, y: panel.frame.origin.y + 4, width: panel.frame.width, height: panel.frame.height)
        animatePanel(to: exitFrame, alpha: 0.0, duration: 0.28, timing: .easeIn) { [weak self] in
            guard let self = self, self.animationGeneration == gen else { return }
            if self.panel.alphaValue < 0.05 { self.panel.orderOut(nil); self.isShown = false }
        }
    }
}

final class BottomToastPanel: GlassOverlayPanel {
    private let keycapsStack = NSStackView(), iconBadge = NSView(), iconView = NSImageView(), toastLabel = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?
    private var animationGeneration: UInt64 = 0

    init(level: NSWindow.Level, allowCapture: Bool) {
        super.init(initialSize: NSSize(width: 180, height: 42), cornerRadius: 15, level: level, allowCapture: allowCapture)
        keycapsStack.orientation = .horizontal; keycapsStack.alignment = .centerY; keycapsStack.spacing = 6
        iconBadge.wantsLayer = true; iconBadge.layer?.cornerRadius = 10; iconBadge.layer?.cornerCurve = .continuous; iconBadge.layer?.borderWidth = 0.75
        iconView.imageScaling = .scaleProportionallyDown; iconView.frame = NSRect(x: 3.5, y: 3.5, width: 13, height: 13); iconBadge.addSubview(iconView)
        toastLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium); toastLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        toastLabel.lineBreakMode = .byTruncatingTail; toastLabel.maximumNumberOfLines = 1; toastLabel.allowsDefaultTighteningForTruncation = true
        for v in [keycapsStack, iconBadge, toastLabel] { contentHost.addSubview(v) }
    }

    private func makeKeycapBadge(_ text: String) -> NSView {
        let capView = NSView(); capView.wantsLayer = true; capView.layer?.cornerRadius = 8
        capView.layer?.cornerCurve = .continuous; capView.layer?.borderWidth = 0.75; capView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        let label = NSTextField(labelWithString: text); label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.96); label.alignment = .center; label.maximumNumberOfLines = 1; label.sizeToFit()
        let w = max(30, ceil(label.frame.width) + 16), h: CGFloat = 30
        capView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([capView.widthAnchor.constraint(equalToConstant: w), capView.heightAnchor.constraint(equalToConstant: h)])
        let grad = CAGradientLayer(); grad.colors = [0.20, 0.08].map { NSColor.white.withAlphaComponent($0).cgColor }
        grad.startPoint = CGPoint(x: 0.5, y: 1.0); grad.endPoint = CGPoint(x: 0.5, y: 0.0); grad.cornerRadius = 8; grad.cornerCurve = .continuous
        grad.frame = CGRect(x: 0, y: 0, width: w, height: h); capView.layer?.addSublayer(grad)
        label.frame = NSRect(x: 0, y: round((h - label.frame.height) / 2), width: w, height: label.frame.height); capView.addSubview(label)
        return capView
    }

    func configureLayoutOnly(keycaps: [String]?, text: String?, action: String?, visibleFrame: NSRect) -> NSRect? {
        for v in keycapsStack.arrangedSubviews { keycapsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        let caps = keycaps ?? [], toastHeight: CGFloat, toastWidth: CGFloat
        if !caps.isEmpty {
            toastHeight = 44; keycapsStack.isHidden = false; iconBadge.isHidden = true; toastLabel.isHidden = true
            for cap in caps { keycapsStack.addArrangedSubview(makeKeycapBadge(cap)) }
            keycapsStack.layoutSubtreeIfNeeded(); let fit = keycapsStack.fittingSize
            toastWidth = min(max(fit.width + 24, 68), visibleFrame.width - 48)
            keycapsStack.frame = NSRect(x: round((toastWidth - fit.width) / 2), y: round((toastHeight - fit.height) / 2), width: fit.width, height: fit.height)
        } else if let rawText = text, !rawText.isEmpty {
            toastHeight = 40; keycapsStack.isHidden = true; iconBadge.isHidden = false; toastLabel.isHidden = false
            let accent = accentColor(for: action, status: "active")
            iconBadge.layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor; iconBadge.layer?.borderColor = accent.withAlphaComponent(0.30).cgColor
            iconView.image = makeSymbolImage(named: sfSymbolName(for: action, event: "action", status: "active"), pointSize: 11.5, weight: .semibold); iconView.contentTintColor = accent
            toastLabel.stringValue = stripLeadingEmoji(rawText); toastLabel.sizeToFit()
            let labelW = min(toastLabel.frame.width, max(140, visibleFrame.width - 108)), (leftPad, badgeSize, gap, rightPad): (CGFloat, CGFloat, CGFloat, CGFloat) = (10, 20, 8, 15)
            toastWidth = min(max(leftPad + badgeSize + gap + labelW + rightPad, 110), visibleFrame.width - 48)
            iconBadge.frame = NSRect(x: leftPad, y: round((toastHeight - badgeSize) / 2), width: badgeSize, height: badgeSize)
            toastLabel.frame = NSRect(x: leftPad + badgeSize + gap, y: round((toastHeight - toastLabel.frame.height) / 2), width: labelW, height: toastLabel.frame.height)
        } else { return nil }
        updateGlassGeometry(size: NSSize(width: toastWidth, height: toastHeight))
        return NSRect(x: round(visibleFrame.midX - toastWidth / 2), y: round(visibleFrame.minY + 26), width: toastWidth, height: toastHeight)
    }

    func show(keycaps: [String]?, text: String?, action: String?, visibleFrame: NSRect) {
        animationGeneration &+= 1
        hideWork?.cancel()
        guard let targetFrame = configureLayoutOnly(keycaps: keycaps, text: text, action: action, visibleFrame: visibleFrame) else { return }
        let wasShown = isShown; isShown = true
        if !wasShown {
            panel.setFrame(NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y - 6, width: targetFrame.width, height: targetFrame.height), display: false)
            panel.alphaValue = 0.0
        }
        panel.orderFrontRegardless()
        animatePanel(to: targetFrame, alpha: 1.0, duration: 0.16, timing: .easeOut) { [weak self] in self?.panel.invalidateShadow() }
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWork = work; DispatchQueue.main.asyncAfter(deadline: .now() + 1.45, execute: work)
    }

    func fadeOut() {
        guard isShown else { return }
        animationGeneration &+= 1
        let gen = animationGeneration
        hideWork?.cancel(); hideWork = nil
        let exitFrame = NSRect(x: panel.frame.origin.x, y: panel.frame.origin.y - 4, width: panel.frame.width, height: panel.frame.height)
        animatePanel(to: exitFrame, alpha: 0.0, duration: 0.24, timing: .easeIn) { [weak self] in
            guard let self = self, self.animationGeneration == gen else { return }
            if self.panel.alphaValue < 0.05 { self.panel.orderOut(nil); self.isShown = false }
        }
    }
}

final class FxOverlayView: NSView {
    private let rimContainer = CALayer(), glowGradient = CAGradientLayer(), glowMask = CAShapeLayer()
    private let rimGradient = CAGradientLayer(), rimMask = CAShapeLayer(), fxContainer = CALayer()
    private let maxActiveFx = 12
    private var flashWork: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor; layer?.shouldRasterize = false
        rimContainer.opacity = 0.0; rimContainer.shouldRasterize = false
        glowGradient.startPoint = CGPoint(x: 0.0, y: 1.0); glowGradient.endPoint = CGPoint(x: 1.0, y: 0.0); glowGradient.opacity = 0.14
        glowMask.fillColor = NSColor.clear.cgColor; glowMask.strokeColor = NSColor.white.cgColor; glowMask.lineWidth = 4.5; glowGradient.mask = glowMask
        rimGradient.startPoint = CGPoint(x: 0.0, y: 1.0); rimGradient.endPoint = CGPoint(x: 1.0, y: 0.0); rimGradient.opacity = 0.72
        rimMask.fillColor = NSColor.clear.cgColor; rimMask.strokeColor = NSColor.white.cgColor; rimMask.lineWidth = 1.5; rimGradient.mask = rimMask
        rimContainer.addSublayer(glowGradient); rimContainer.addSublayer(rimGradient); layer?.addSublayer(rimContainer)
        applyRimPalette(status: "active"); updateRimGeometry()
        fxContainer.frame = bounds; fxContainer.masksToBounds = false; layer?.addSublayer(fxContainer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); updateRimGeometry(); fxContainer.frame = bounds }

    private func updateRimGeometry() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        rimContainer.frame = bounds; glowGradient.frame = bounds; rimGradient.frame = bounds
        let insetRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        if insetRect.width > 24 && insetRect.height > 24 {
            let path = CGPath(roundedRect: insetRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
            glowMask.frame = bounds; glowMask.path = path; rimMask.frame = bounds; rimMask.path = path
        }
        CATransaction.commit()
    }

    private func applyRimPalette(status: String) {
        let cols: [NSColor] = status == "done" ? [.hudEmerald, .hex(0x10B981), .hex(0x6EE7B7), .hudEmerald]
            : (status == "warning" || status == "error") ? [.hudAmber, .hex(0xF59E0B), .hex(0xFDE68A), .hudAmber]
            : [.hudSky, .hudIndigo, .hudViolet, .hex(0x60A5FA)]
        let cgCols = cols.map { $0.cgColor }; glowGradient.colors = cgCols; rimGradient.colors = cgCols
    }

    func setActiveRim(status: String, pulse: Bool) {
        flashWork?.cancel(); flashWork = nil
        rimContainer.removeAnimation(forKey: "pulse"); rimContainer.removeAnimation(forKey: "flash")
        applyRimPalette(status: status); rimContainer.opacity = 0.65
        if pulse && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            rimContainer.add(makeAnim("opacity", from: 0.38, to: 0.72, duration: 2.6, timing: CAMediaTimingFunction(name: .easeInEaseOut), autoreverses: true, repeatCount: .infinity), forKey: "pulse")
        }
    }

    func playCaptureFlash() {
        flashWork?.cancel(); rimContainer.removeAnimation(forKey: "pulse"); rimContainer.removeAnimation(forKey: "flash")
        let whiteSky = [NSColor.white.withAlphaComponent(0.95).cgColor, NSColor.hudMist.cgColor, NSColor.white.withAlphaComponent(0.95).cgColor, NSColor.hudSky.cgColor]
        glowGradient.colors = whiteSky; rimGradient.colors = whiteSky; rimContainer.opacity = 1.0
        rimContainer.add(makeAnim("opacity", from: 1.0, to: 0.45, duration: 0.28), forKey: "flash")
        let w = DispatchWorkItem { [weak self] in self?.setActiveRim(status: "active", pulse: true) }
        flashWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: w)
    }

    func fadeOutRim() {
        flashWork?.cancel(); flashWork = nil; rimContainer.removeAnimation(forKey: "pulse"); rimContainer.removeAnimation(forKey: "flash")
        CATransaction.begin(); CATransaction.setAnimationDuration(0.30); rimContainer.opacity = 0.0; CATransaction.commit()
    }

    private func enforceFxCap() { while (fxContainer.sublayers?.count ?? 0) >= maxActiveFx { fxContainer.sublayers?.first?.removeFromSuperlayer() } }

    func showPointEffect(at point: CGPoint, action: String) {
        enforceFxCap()
        let color = accentColor(for: action, status: "active"), container = CALayer(); container.frame = bounds; fxContainer.addSublayer(container)
        let smooth = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
        let droplet = CAShapeLayer(); droplet.frame = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
        droplet.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: 8, height: 8)), transform: nil)
        droplet.fillColor = color.withAlphaComponent(0.92).cgColor; container.addSublayer(droplet)
        droplet.add(makeAnim("transform.scale", from: 0.35, to: 1.25, duration: 0.36, timing: smooth, keepFinal: true), forKey: "scale")
        droplet.add(makeAnim("opacity", from: 0.95, to: 0.0, duration: 0.42, keepFinal: true), forKey: "fade")
        for idx in 0..<(action == "move" ? 1 : 2) {
            let ring = CAShapeLayer(); ring.frame = CGRect(x: point.x - 8, y: point.y - 8, width: 16, height: 16)
            ring.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: 16, height: 16)), transform: nil)
            ring.fillColor = (idx == 0 ? color.withAlphaComponent(0.11) : NSColor.clear).cgColor
            ring.strokeColor = color.withAlphaComponent(idx == 0 ? 0.85 : 0.58).cgColor; ring.lineWidth = idx == 0 ? 1.6 : 1.1; container.addSublayer(ring)
            let t0 = CACurrentMediaTime() + CFTimeInterval(idx) * (action == "double_click" ? 0.13 : 0.10)
            ring.add(makeAnim("transform.scale", from: 0.45, to: CGFloat(action == "move" ? 2.4 : (idx == 0 ? 3.4 : 4.5)), duration: 0.58, beginTime: t0, timing: smooth, keepFinal: true), forKey: "scale")
            ring.add(makeAnim("opacity", from: 0.92, to: 0.0, duration: 0.58, beginTime: t0, keepFinal: true), forKey: "fade")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.78) { container.removeFromSuperlayer() }
    }

    private func addDragLayers(to targetLayer: CALayer, from start: CGPoint, to end: CGPoint, animated: Bool) {
        let angle = atan2(end.y - start.y, end.x - start.x), linePath = CGMutablePath()
        linePath.move(to: start); linePath.addLine(to: end)
        for (color, lw) in [(NSColor.hudSky.withAlphaComponent(0.18).cgColor, CGFloat(6.0)), (NSColor.hudSky.withAlphaComponent(0.88).cgColor, CGFloat(2.0))] {
            let seg = CAShapeLayer(); seg.path = linePath; seg.strokeColor = color; seg.lineWidth = lw; seg.lineCap = .round; targetLayer.addSublayer(seg)
            if animated { seg.add(makeAnim("strokeEnd", from: 0.0, to: 1.0, duration: 0.26), forKey: "strokeEnd") }
        }
        let dot = CAShapeLayer(); dot.path = CGPath(ellipseIn: CGRect(x: start.x - 3.5, y: start.y - 3.5, width: 7, height: 7), transform: nil)
        dot.fillColor = NSColor.hudSky.withAlphaComponent(0.9).cgColor; targetLayer.addSublayer(dot)
        let arrowLen: CGFloat = 11, spread: CGFloat = 0.52, chevron = CGMutablePath()
        chevron.move(to: CGPoint(x: end.x - arrowLen * cos(angle - spread), y: end.y - arrowLen * sin(angle - spread))); chevron.addLine(to: end)
        chevron.addLine(to: CGPoint(x: end.x - arrowLen * cos(angle + spread), y: end.y - arrowLen * sin(angle + spread)))
        let arrow = CAShapeLayer(); arrow.path = chevron; arrow.fillColor = NSColor.clear.cgColor
        arrow.strokeColor = NSColor.hudIndigo.withAlphaComponent(0.95).cgColor; arrow.lineWidth = 2.2; arrow.lineCap = .round; arrow.lineJoin = .round
        targetLayer.addSublayer(arrow)
    }

    func showDragEffect(from start: CGPoint, to end: CGPoint) {
        enforceFxCap(); let container = CALayer(); container.frame = bounds; fxContainer.addSublayer(container)
        addDragLayers(to: container, from: start, to: end, animated: true)
        container.add(makeAnim("opacity", from: 1.0, to: 0.0, duration: 0.35, beginTime: CACurrentMediaTime() + 0.45, keepFinal: true), forKey: "fade")
        showPointEffect(at: end, action: "click")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { container.removeFromSuperlayer() }
    }

    func drawStaticSnapshotShowcase(clickAt: CGPoint, dragFrom: CGPoint, dragTo: CGPoint) {
        setActiveRim(status: "active", pulse: false); rimContainer.opacity = 0.72
        let color = NSColor.hudSky, droplet = CAShapeLayer(); droplet.frame = CGRect(x: clickAt.x - 4, y: clickAt.y - 4, width: 8, height: 8)
        droplet.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 8, height: 8), transform: nil)
        droplet.fillColor = color.withAlphaComponent(0.95).cgColor; fxContainer.addSublayer(droplet)
        for (r, fillA, strokeA, lw) in [(24.0, 0.12, 0.85, 1.6), (38.0, 0.0, 0.48, 1.1)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            let ring = CAShapeLayer(); ring.frame = CGRect(x: clickAt.x - r, y: clickAt.y - r, width: r * 2, height: r * 2)
            ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: r * 2, height: r * 2), transform: nil)
            ring.fillColor = (fillA > 0 ? color.withAlphaComponent(fillA) : NSColor.clear).cgColor
            ring.strokeColor = color.withAlphaComponent(strokeA).cgColor; ring.lineWidth = lw; fxContainer.addSublayer(ring)
        }
        addDragLayers(to: fxContainer, from: dragFrom, to: dragTo, animated: false)
    }
}

private func saveViewAsRetinaPNG(_ view: NSView, size: NSSize, cornerRadius: CGFloat?, to path: String, useCacheDisplay: Bool = true) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size; view.layoutSubtreeIfNeeded()
    if useCacheDisplay { view.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep) }
    else {
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            if let cr = cornerRadius { ctx.cgContext.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: cr, cornerHeight: cr, transform: nil)); ctx.cgContext.clip() }
            view.layer?.render(in: ctx.cgContext)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}

private func runSnapshots(outDir: String) -> Int32 {
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let vf = NSRect(x: 0, y: 0, width: 1920, height: 1050), lvl = NSWindow.Level(rawValue: 0), pill = StatusPillPanel(level: lvl, allowCapture: false)
    for (fname, title, detail, action, ev, status) in [("pill-click.png", "单击", "(1045, 856)", "click", "action", "active"), ("pill-hotkey.png", "快捷键", "⌘⇧K", "hotkey", "action", "active"), ("pill-paste.png", "安全粘贴", "Obsidian", "paste", "action", "active"), ("pill-done.png", "操控完成", "Obsidian", nil, "session_end", "done")] as [(String, String, String?, String?, String, String)] {
        saveViewAsRetinaPNG(pill.contentHost, size: pill.configureLayoutOnly(title: title, detail: detail, action: action, event: ev, status: status, visibleFrame: vf).size, cornerRadius: 19, to: "\(outDir)/\(fname)")
    }
    let toast = BottomToastPanel(level: lvl, allowCapture: false)
    if let r = toast.configureLayoutOnly(keycaps: ["⌘", "⇧", "K"], text: nil, action: "hotkey", visibleFrame: vf) { saveViewAsRetinaPNG(toast.contentHost, size: r.size, cornerRadius: 15, to: "\(outDir)/toast-keycaps.png") }
    if let r = toast.configureLayoutOnly(keycaps: nil, text: "粘贴文本 · 18 字符", action: "paste", visibleFrame: vf) { saveViewAsRetinaPNG(toast.contentHost, size: r.size, cornerRadius: 15, to: "\(outDir)/toast-paste.png") }
    let fxSize = NSSize(width: 1920, height: 1080), fxView = FxOverlayView(frame: NSRect(origin: .zero, size: fxSize))
    fxView.drawStaticSnapshotShowcase(clickAt: CGPoint(x: 1045, y: 224), dragFrom: CGPoint(x: 740, y: 510), dragTo: CGPoint(x: 1140, y: 610))
    saveViewAsRetinaPNG(fxView, size: fxSize, cornerRadius: nil, to: "\(outDir)/fx-scene.png", useCacheDisplay: false)
    return 0
}

final class HudController: NSObject {
    private let socketPath: String, pidPath: String, allowCapture: Bool, decoder = JSONDecoder()
    private var recvBuffer = [UInt8](repeating: 0, count: 4096)
    private var fxScreens: [(screen: NSScreen, panel: NSPanel, view: FxOverlayView)] = []
    private var statusPill: StatusPillPanel?, bottomToast: BottomToastPanel?
    private var sockFD: Int32 = -1, readSource: DispatchSourceRead?
    private var autoHideTimer, idleExitTimer, captureRestoreTimer, sessionEndHideTimer, fxOrderOutTimer: DispatchWorkItem?
    private var isHiddenForCapture = false, isFxVisible = false

    init(socketPath: String, pidPath: String, allowCapture: Bool) { self.socketPath = socketPath; self.pidPath = pidPath; self.allowCapture = allowCapture; super.init() }

    func start() {
        rebuildPanels()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        setupSocket()
        let pidDir = (pidPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: pidDir, withIntermediateDirectories: true)
        chmod(pidDir, 0o700)
        try? "\(getpid())\n".write(toFile: pidPath, atomically: true, encoding: .utf8); chmod(pidPath, 0o600)
        resetIdleExitTimer()
    }

    @objc private func screensChanged() { rebuildPanels() }

    private func rebuildPanels() {
        autoHideTimer?.cancel(); autoHideTimer = nil
        captureRestoreTimer?.cancel(); captureRestoreTimer = nil
        sessionEndHideTimer?.cancel(); sessionEndHideTimer = nil
        fxOrderOutTimer?.cancel(); fxOrderOutTimer = nil
        isHiddenForCapture = false
        for item in fxScreens { item.panel.orderOut(nil); item.panel.close() }; fxScreens.removeAll()
        statusPill?.panel.orderOut(nil); statusPill?.panel.close(); bottomToast?.panel.orderOut(nil); bottomToast?.panel.close()
        let windowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        statusPill = StatusPillPanel(level: windowLevel, allowCapture: allowCapture)
        bottomToast = BottomToastPanel(level: windowLevel, allowCapture: allowCapture)
        for screen in NSScreen.screens {
            let panel = makeConfiguredPanel(rect: screen.frame, level: windowLevel, hasShadow: false, allowCapture: allowCapture)
            let view = FxOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
            panel.contentView = view; panel.setFrame(screen.frame, display: true); fxScreens.append((screen, panel, view))
        }
        isFxVisible = false
    }

    private func ensureFxOrderedFront() {
        fxOrderOutTimer?.cancel(); fxOrderOutTimer = nil; guard !isHiddenForCapture, !isFxVisible else { return }; isFxVisible = true
        for item in fxScreens { item.panel.alphaValue = 1.0; item.panel.orderFrontRegardless() }
    }

    private func fadeOutAllChrome() {
        statusPill?.fadeOut(); bottomToast?.fadeOut(); for item in fxScreens { item.view.fadeOutRim() }
        fxOrderOutTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in guard let s = self else { return }; s.isFxVisible = false; for i in s.fxScreens { i.panel.orderOut(nil) } }
        fxOrderOutTimer = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: w)
    }

    private func setupSocket() {
        let sockDir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: sockDir, withIntermediateDirectories: true)
        chmod(sockDir, 0o700)
        unlink(socketPath); sockFD = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard sockFD >= 0 else { fputs("[mac-control-hud] Failed to create UNIX datagram socket\n", stderr); NSApp.terminate(nil); return }
        _ = fcntl(sockFD, F_SETFL, fcntl(sockFD, F_GETFL, 0) | O_NONBLOCK)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); let bytes = socketPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { fputs("[mac-control-hud] Socket path too long\n", stderr); NSApp.terminate(nil); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in bytes.withUnsafeBytes { rawPtr.copyMemory(from: $0) } }
        let oldMask = umask(0o077)
        let bindRes = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sockFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(oldMask)
        guard bindRes == 0 else { fputs("[mac-control-hud] Failed to bind socket at \(socketPath)\n", stderr); NSApp.terminate(nil); return }
        chmod(socketPath, 0o600)
        let src = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            while true {
                let n = recv(self.sockFD, &self.recvBuffer, self.recvBuffer.count, 0); if n <= 0 { break }
                if let ev = try? self.decoder.decode(HudEvent.self, from: Data(self.recvBuffer[0..<n])) { self.handleEvent(ev) }
            }
        }
        src.resume(); self.readSource = src
    }

    func cleanup() {
        readSource?.cancel(); readSource = nil
        if sockFD >= 0 { close(sockFD); sockFD = -1 }
        let ownerPid = (try? String(contentsOfFile: pidPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if ownerPid == nil || ownerPid == String(getpid()) {
            unlink(socketPath); unlink(pidPath)
        }
    }
    private func primaryVisibleFrame() -> NSRect { fxScreens.first?.screen.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900) }

    private func handleEvent(_ ev: HudEvent) {
        resetIdleExitTimer()
        switch ev.event {
        case "shutdown": cleanup(); NSApp.terminate(nil); return
        case "capture_prepare":
            isHiddenForCapture = true; captureRestoreTimer?.cancel(); statusPill?.hideImmediatelyForCapture(); bottomToast?.hideImmediatelyForCapture()
            for item in fxScreens { item.panel.alphaValue = 0.0; item.panel.orderOut(nil) }; CATransaction.flush()
            let r = DispatchWorkItem { [weak self] in self?.restoreAfterCapture() }; captureRestoreTimer = r; DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: r); return
        case "capture_flash":
            restoreAfterCapture(); sessionEndHideTimer?.cancel(); scheduleAutoHide(10.0)
            if ev.quiet != true {
                ensureFxOrderedFront()
                for item in fxScreens { item.view.playCaptureFlash() }
            }
            statusPill?.show(title: ev.title ?? "已截屏", detail: ev.detail, action: nil, event: "capture_flash", status: ev.status ?? "active", visibleFrame: primaryVisibleFrame()); return
        case "session_end":
            restoreAfterCapture(); autoHideTimer?.cancel(); sessionEndHideTimer?.cancel()
            if ev.quiet != true {
                ensureFxOrderedFront()
                for item in fxScreens { item.view.setActiveRim(status: "done", pulse: false) }
            }
            statusPill?.show(title: ev.title ?? "操控完成", detail: ev.detail, action: nil, event: "session_end", status: "done", visibleFrame: primaryVisibleFrame())
            let w = DispatchWorkItem { [weak self] in self?.fadeOutAllChrome() }; sessionEndHideTimer = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: w); return
        default: break
        }
        restoreAfterCapture(); sessionEndHideTimer?.cancel(); scheduleAutoHide(10.0)
        let status = ev.status ?? "active"
        statusPill?.show(title: ev.title ?? "Antigravity 操控中", detail: ev.detail, action: ev.action, event: ev.event, status: status, visibleFrame: primaryVisibleFrame())
        if ev.quiet == true { return }
        ensureFxOrderedFront()
        for item in fxScreens { item.view.setActiveRim(status: status, pulse: true) }
        if !(ev.keycaps ?? []).isEmpty || !(ev.toast ?? "").isEmpty { bottomToast?.show(keycaps: ev.keycaps, text: ev.toast, action: ev.action, visibleFrame: primaryVisibleFrame()) }
        let action = ev.action ?? ""
        if let x = ev.x, let y = ev.y {
            if (action == "drag" || action == "swipe"), let x2 = ev.x2, let y2 = ev.y2,
               let s = mapQuartzToOverlay(cgX: x, cgY: y), let e = mapQuartzToOverlay(cgX: x2, cgY: y2) {
                if s.screen == e.screen {
                    s.view.showDragEffect(from: s.point, to: e.point)
                } else {
                    if let endInStart = mapQuartzToOverlay(cgX: x2, cgY: y2, preferredScreen: s.screen) {
                        s.view.showDragEffect(from: s.point, to: endInStart.point)
                    }
                    e.view.showPointEffect(at: e.point, action: "click")
                }
            } else if let m = mapQuartzToOverlay(cgX: x, cgY: y) { m.view.showPointEffect(at: m.point, action: action) }
        }
    }

    private func restoreAfterCapture() {
        captureRestoreTimer?.cancel(); captureRestoreTimer = nil; guard isHiddenForCapture else { return }
        isHiddenForCapture = false; statusPill?.restoreAfterCapture(); bottomToast?.restoreAfterCapture()
        if isFxVisible { for item in fxScreens { item.panel.alphaValue = 1.0; item.panel.orderFrontRegardless() } }
    }

    private func mapQuartzToOverlay(cgX: Double, cgY: Double, preferredScreen: NSScreen? = nil) -> (screen: NSScreen, view: FxOverlayView, point: CGPoint)? {
        guard !fxScreens.isEmpty else { return nil }
        let cocoaPt = CGPoint(x: cgX, y: (NSScreen.screens.first?.frame.height ?? 0) - cgY)
        let t = preferredScreen.flatMap({ p in fxScreens.first { $0.screen == p } }) ?? fxScreens.first(where: { $0.screen.frame.contains(cocoaPt) }) ?? fxScreens[0]
        return (t.screen, t.view, CGPoint(x: cocoaPt.x - t.screen.frame.origin.x, y: cocoaPt.y - t.screen.frame.origin.y))
    }

    private func scheduleAutoHide(_ seconds: TimeInterval) {
        autoHideTimer?.cancel(); let w = DispatchWorkItem { [weak self] in self?.fadeOutAllChrome() }; autoHideTimer = w; DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    private func resetIdleExitTimer() {
        idleExitTimer?.cancel(); let w = DispatchWorkItem { [weak self] in self?.cleanup(); NSApp.terminate(nil) }; idleExitTimer = w; DispatchQueue.main.asyncAfter(deadline: .now() + 180.0, execute: w)
    }
}

func parseArgs() -> (socket: String, pid: String, snapshotDir: String?) {
    let cacheDir = "\(ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/.cache")/antigravity-mac-control"
    var sock = "\(cacheDir)/hud.sock", pid = "\(cacheDir)/hud.pid", snapshotDir: String? = nil, idx = 1
    let args = CommandLine.arguments
    while idx < args.count {
        if args[idx] == "--socket", idx + 1 < args.count { sock = args[idx + 1]; idx += 2 }
        else if args[idx] == "--pid", idx + 1 < args.count { pid = args[idx + 1]; idx += 2 }
        else if args[idx] == "--snapshot", idx + 1 < args.count { snapshotDir = args[idx + 1]; idx += 2 }
        else { idx += 1 }
    }
    return (sock, pid, snapshotDir)
}

let app = NSApplication.shared; app.setActivationPolicy(.accessory)
let cfg = parseArgs(); if let snapDir = cfg.snapshotDir { exit(runSnapshots(outDir: snapDir)) }
let controller = HudController(socketPath: cfg.socket, pidPath: cfg.pid, allowCapture: ProcessInfo.processInfo.environment["MAC_CONTROL_HUD_ALLOW_CAPTURE"] == "1")
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN); let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { controller.cleanup(); app.terminate(nil) }; src.resume(); signalSources.append(src)
}
controller.start(); app.run()
