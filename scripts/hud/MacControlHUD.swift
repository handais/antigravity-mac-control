import AppKit
import QuartzCore
import Foundation
import Darwin
struct HudEvent: Decodable {
    let event: String
    let action, title, detail, toast, status, style, confirmId: String?
    let keycaps: [String]?
    let x, y, x2, y2, w, h, duration: Double?
    let clear, quiet: Bool?
}
private func hudCacheDir() -> String {
    let base = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/.cache"
    return "\(base)/antigravity-mac-control"
}
private func writeCacheFile(_ name: String, _ text: String) {
    let dir = hudCacheDir(); try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true); chmod(dir, 0o700)
    let dest = "\(dir)/\(name)", tmp = "\(dest).tmp.\(getpid())", fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    if fd >= 0 { _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }; close(fd); chmod(tmp, 0o600); rename(tmp, dest) }
}
private let gAgentEventMagic: Int64 = 0x4D434147
private func releaseAllModifierKeys() {
    for kc: CGKeyCode in [55, 54, 56, 60, 58, 61, 59, 62] {
        if let ev = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false) { ev.flags = []; ev.setIntegerValueField(.eventSourceUserData, value: gAgentEventMagic); ev.post(tap: .cghidEventTap) }
    }
}
private func writeConfirmDecision(confirmId: String, decision: String, source: String) {
    let safeId = confirmId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    if !safeId.isEmpty { writeCacheFile("confirm-\(safeId).json", "{\"decision\":\"\(decision)\",\"source\":\"\(source)\",\"ts\":\(Int(Date().timeIntervalSince1970))}\n") }
}
private extension NSColor {
    static func hex(_ v: UInt32, alpha: CGFloat = 1.0) -> NSColor { NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: alpha) }
    static let hudSky = hex(0x38BDF8), hudMist = hex(0x7DD3FC), hudIndigo = hex(0x818CF8), hudViolet = hex(0xC084FC), hudAmber = hex(0xFBBF24), hudEmerald = hex(0x34D399)
}
private enum VisualCache {
    static var symbols: [String: NSImage] = [:], masks: [CGFloat: NSImage] = [:]
    static let rimActive = [NSColor.hudSky, .hudIndigo, .hudViolet, .hex(0x60A5FA)].map { $0.cgColor }
    static let rimDone = [NSColor.hudEmerald, .hex(0x10B981), .hex(0x6EE7B7), .hudEmerald].map { $0.cgColor }
    static let rimWarn = [NSColor.hudAmber, .hex(0xF59E0B), .hex(0xFDE68A), .hudAmber].map { $0.cgColor }
    static let rimFlash = [NSColor.white.withAlphaComponent(0.95), .hudMist, NSColor.white.withAlphaComponent(0.95), .hudSky].map { $0.cgColor }
    static let dotPath8 = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 8, height: 8), transform: nil)
    static let ringPath16 = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 16, height: 16), transform: nil)
    static let smoothTiming = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
}
private let _actionSymbols: [String: String] = ["click": "cursorarrow.click", "double_click": "cursorarrow.click.2", "right_click": "contextualmenu.and.cursorarrow", "move": "cursorarrow.motionlines", "drag": "hand.draw", "swipe": "hand.draw", "scroll": "arrow.up.and.down", "hotkey": "command", "paste": "doc.on.clipboard", "type": "keyboard", "set_value": "pencil.line", "app": "macwindow", "window": "macwindow", "menu": "slider.horizontal.3", "dock": "slider.horizontal.3", "dialog": "slider.horizontal.3", "space": "slider.horizontal.3", "perform_action": "slider.horizontal.3"]
private func stripLeadingEmoji(_ raw: String) -> String {
    let scalars = raw.unicodeScalars
    var idx = scalars.startIndex
    while idx < scalars.endIndex {
        let f = scalars[idx], v = f.value
        if !((v >= 0x1F000 && v <= 0x1FAFF) || (v >= 0x2600 && v <= 0x27BF) || (v >= 0x2300 && v <= 0x23FF) || (v >= 0x2190 && v <= 0x21FF) || v == 0x2713 || v == 0x2714 || v == 0x25B6 || v == 0xFE0E || v == 0xFE0F || v == 0x200D || f == " ") { break }
        idx = scalars.index(after: idx)
    }
    let cleaned = String(String.UnicodeScalarView(scalars[idx...])).trimmingCharacters(in: .whitespacesAndNewlines)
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
    switch (action ?? "").lowercased() { case "double_click": return .hudViolet; case "right_click": return .hudAmber; case "move": return .hudMist; default: return .hudSky }
}
private func makeRoundedMaskImage(cornerRadius r: CGFloat) -> NSImage {
    if let hit = VisualCache.masks[r] { return hit }
    let edge = r * 2 + 4
    let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in NSColor.black.setFill(); NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill(); return true }
    img.capInsets = NSEdgeInsets(top: r + 1, left: r + 1, bottom: r + 1, right: r + 1); img.resizingMode = .stretch
    VisualCache.masks[r] = img; return img
}
private func makeAnim(_ kp: String, from: Any, to: Any, duration: CFTimeInterval, beginTime: CFTimeInterval = 0, timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut), autoreverses: Bool = false, repeatCount: Float = 0, keepFinal: Bool = false) -> CABasicAnimation {
    let a = CABasicAnimation(keyPath: kp); a.fromValue = from; a.toValue = to; a.duration = duration; a.timingFunction = timing; a.autoreverses = autoreverses; a.repeatCount = repeatCount
    if beginTime > 0 { a.beginTime = beginTime }
    if keepFinal { a.fillMode = .forwards; a.isRemovedOnCompletion = false }
    return a
}
private func makeShape(frame: CGRect? = nil, path: CGPath, fill: CGColor? = nil, stroke: CGColor? = nil, lw: CGFloat = 0) -> CAShapeLayer {
    let s = CAShapeLayer(); if let f = frame { s.frame = f }; s.path = path
    s.fillColor = fill ?? NSColor.clear.cgColor; if let st = stroke { s.strokeColor = st; s.lineWidth = lw }; return s
}
private func makeConfiguredPanel(rect: NSRect, level: NSWindow.Level, hasShadow: Bool, allowCapture: Bool, interactive: Bool = false) -> NSPanel {
    let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = hasShadow; p.ignoresMouseEvents = !interactive
    p.level = level; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    p.sharingType = allowCapture ? .readOnly : .none; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false; return p
}
private func makeLabel(_ text: String = "", font: NSFont, alpha: CGFloat = 0.96, color: NSColor? = nil) -> NSTextField {
    let l = NSTextField(labelWithString: text); l.font = font; l.textColor = color ?? NSColor.white.withAlphaComponent(alpha)
    l.maximumNumberOfLines = 1; l.lineBreakMode = .byTruncatingTail; l.allowsDefaultTighteningForTruncation = true; return l
}
private func makeIconBadge(radius: CGFloat, iconFrame: NSRect) -> (NSView, NSImageView) {
    let b = NSView(); b.wantsLayer = true; b.layer?.cornerRadius = radius; b.layer?.cornerCurve = .continuous; b.layer?.borderWidth = 0.75
    let iv = NSImageView(frame: iconFrame); iv.imageScaling = .scaleProportionallyDown; b.addSubview(iv); return (b, iv)
}

class GlassOverlayPanel: NSObject {
    let panel: NSPanel, visual = NSVisualEffectView(), contentHost = NSView()
    let tintLayer = CALayer(), rimGradient = CAGradientLayer(), rimMask = CAShapeLayer(), cornerRadius: CGFloat
    var isShown = false, animationGeneration: UInt64 = 0
    private var lastGeomSize: NSSize = .zero
    init(initialSize: NSSize, cornerRadius: CGFloat, level: NSWindow.Level, allowCapture: Bool, interactive: Bool = false) {
        self.cornerRadius = cornerRadius
        panel = makeConfiguredPanel(rect: NSRect(origin: .zero, size: initialSize), level: level, hasShadow: true, allowCapture: allowCapture, interactive: interactive)
        panel.alphaValue = 0; super.init()
        let b = NSRect(origin: .zero, size: initialSize)
        visual.material = .hudWindow; visual.blendingMode = .behindWindow; visual.state = .active; visual.appearance = NSAppearance(named: .darkAqua)
        visual.maskImage = makeRoundedMaskImage(cornerRadius: cornerRadius); visual.frame = b; visual.autoresizingMask = [.width, .height]
        contentHost.wantsLayer = true; contentHost.layer?.cornerRadius = cornerRadius; contentHost.layer?.cornerCurve = .continuous; contentHost.layer?.masksToBounds = true; contentHost.autoresizingMask = [.width, .height]; contentHost.frame = b
        visual.addSubview(contentHost)
        tintLayer.backgroundColor = NSColor(srgbRed: 0.06, green: 0.08, blue: 0.13, alpha: 0.28).cgColor; tintLayer.zPosition = -1; contentHost.layer?.addSublayer(tintLayer)
        rimGradient.colors = [0.32, 0.11, 0.06].map { NSColor.white.withAlphaComponent($0).cgColor }; rimGradient.locations = [0, 0.45, 1]; rimGradient.startPoint = CGPoint(x: 0.5, y: 1); rimGradient.endPoint = CGPoint(x: 0.5, y: 0); rimGradient.zPosition = 20
        rimMask.fillColor = NSColor.clear.cgColor; rimMask.strokeColor = NSColor.white.cgColor; rimMask.lineWidth = 1.5; rimGradient.mask = rimMask; contentHost.layer?.addSublayer(rimGradient)
        panel.contentView = visual
    }
    func updateGlassGeometry(size: NSSize) {
        if lastGeomSize == size { return }; lastGeomSize = size
        let b = NSRect(origin: .zero, size: size); visual.frame = b; contentHost.frame = b
        CATransaction.begin(); CATransaction.setDisableActions(true)
        tintLayer.frame = b; rimGradient.frame = b; rimMask.frame = b; rimMask.path = CGPath(roundedRect: b, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        CATransaction.commit()
    }
    func animatePanel(to frame: NSRect, alpha: CGFloat, duration: TimeInterval, timing: CAMediaTimingFunctionName, completion: (() -> Void)? = nil) {
        if panel.frame == frame && abs(panel.alphaValue - alpha) < 0.01 { completion?(); return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { panel.setFrame(frame, display: true); panel.alphaValue = alpha; completion?(); return }
        NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = duration; ctx.timingFunction = CAMediaTimingFunction(name: timing); panel.animator().setFrame(frame, display: true); panel.animator().alphaValue = alpha }, completionHandler: { completion?() })
    }
    func fadeOutGlass(dy: CGFloat, duration: TimeInterval, onBefore: (() -> Void)? = nil) {
        guard isShown else { return }; animationGeneration &+= 1; let gen = animationGeneration; onBefore?()
        animatePanel(to: NSRect(x: panel.frame.origin.x, y: panel.frame.origin.y + dy, width: panel.frame.width, height: panel.frame.height), alpha: 0, duration: duration, timing: .easeIn) { [weak self] in
            guard let s = self, s.animationGeneration == gen else { return }
            if s.panel.alphaValue < 0.05 { s.panel.orderOut(nil); s.isShown = false }
        }
    }
    func hideImmediatelyForCapture() { panel.alphaValue = 0; panel.orderOut(nil) }
    func restoreAfterCapture() { if isShown { panel.alphaValue = 1; panel.orderFrontRegardless() } }
}

final class StatusPillPanel: GlassOverlayPanel {
    private let iconBadge: NSView, iconView: NSImageView, pulseDot = CALayer(), pillH: CGFloat = 38
    private let titleLabel = makeLabel(font: .systemFont(ofSize: 13, weight: .semibold), alpha: 0.96)
    private let sepLabel = makeLabel("·", font: .systemFont(ofSize: 13, weight: .medium), alpha: 0.36)
    private let detailLabel = makeLabel(font: .monospacedDigitSystemFont(ofSize: 12, weight: .medium), alpha: 0.74)
    private var isPulsing = false
    init(level: NSWindow.Level, allowCapture: Bool) {
        (iconBadge, iconView) = makeIconBadge(radius: 11, iconFrame: NSRect(x: 4, y: 4, width: 14, height: 14))
        super.init(initialSize: NSSize(width: 220, height: 38), cornerRadius: 19, level: level, allowCapture: allowCapture)
        pulseDot.cornerRadius = 3; pulseDot.frame = CGRect(x: 0, y: 0, width: 6, height: 6); pulseDot.zPosition = 10
        sepLabel.sizeToFit()
        [iconBadge, titleLabel, sepLabel, detailLabel].forEach { contentHost.addSubview($0) }; contentHost.layer?.addSublayer(pulseDot)
    }
    func configureLayoutOnly(title: String, detail: String?, action: String?, event: String, status: String, visibleFrame: NSRect) -> NSRect {
        let acc = accentColor(for: action, status: status), sym = sfSymbolName(for: action, event: event, status: status)
        let cd = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines), hasD = !cd.isEmpty
        iconBadge.layer?.backgroundColor = acc.withAlphaComponent(0.18).cgColor; iconBadge.layer?.borderColor = acc.withAlphaComponent(0.32).cgColor
        iconView.image = makeSymbolImage(named: sym, pointSize: 12, weight: sym == "checkmark" ? .bold : .semibold); iconView.contentTintColor = acc
        titleLabel.stringValue = stripLeadingEmoji(title); detailLabel.stringValue = cd; pulseDot.backgroundColor = acc.cgColor; pulseDot.opacity = 1
        titleLabel.sizeToFit(); if hasD { detailLabel.sizeToFit() }
        let ts = titleLabel.frame.size, ss = sepLabel.frame.size, ds = hasD ? detailLabel.frame.size : .zero
        let pillW = min(max(67 + ts.width + (hasD ? 12 + ss.width + ds.width : 0), 136), max(240, visibleFrame.width - 48)), avail = max(60, pillW - 67)
        let tw = min(ts.width, avail), dw = hasD ? min(ds.width, max(0, avail - tw - 12 - ss.width)) : 0
        updateGlassGeometry(size: NSSize(width: pillW, height: pillH))
        CATransaction.begin(); CATransaction.setDisableActions(true); pulseDot.frame = CGRect(x: pillW - 19, y: round((pillH - 6) / 2), width: 6, height: 6); CATransaction.commit()
        iconBadge.frame = NSRect(x: 8, y: round((pillH - 22) / 2), width: 22, height: 22); titleLabel.frame = NSRect(x: 38, y: round((pillH - ts.height) / 2), width: tw, height: ts.height)
        let showD = hasD && dw > 12; sepLabel.isHidden = !showD; detailLabel.isHidden = !showD
        if showD { sepLabel.frame = NSRect(x: 44 + tw, y: round((pillH - ss.height) / 2), width: ss.width, height: ss.height); detailLabel.frame = NSRect(x: 50 + tw + ss.width, y: round((pillH - ds.height) / 2), width: dw, height: ds.height) }
        return NSRect(x: round(visibleFrame.midX - pillW / 2), y: round(visibleFrame.maxY - pillH - 10), width: pillW, height: pillH)
    }
    func show(title: String, detail: String?, action: String?, event: String, status: String, visibleFrame: NSRect) {
        animationGeneration &+= 1
        let tf = configureLayoutOnly(title: title, detail: detail, action: action, event: event, status: status, visibleFrame: visibleFrame)
        let wantP = status == "active" && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wantP != isPulsing {
            isPulsing = wantP; pulseDot.removeAnimation(forKey: "dotPulse")
            if wantP { pulseDot.add(makeAnim("opacity", from: 0.45, to: 1.0, duration: 0.9, timing: CAMediaTimingFunction(name: .easeInEaseOut), autoreverses: true, repeatCount: .infinity), forKey: "dotPulse") }
        }
        let wasVis = isShown && panel.alphaValue > 0.95
        if !(isShown && panel.alphaValue > 0.05) { isShown = true; panel.setFrame(NSRect(x: tf.origin.x, y: tf.origin.y + 6, width: tf.width, height: tf.height), display: false); panel.alphaValue = 0; panel.orderFrontRegardless() }
        if wasVis && panel.frame == tf { return }
        let resized = panel.frame.size != tf.size
        animatePanel(to: tf, alpha: 1, duration: 0.20, timing: .easeOut) { [weak self] in if resized || !wasVis { self?.panel.invalidateShadow() } }
    }
    func fadeOut() { fadeOutGlass(dy: 4, duration: 0.28) { self.isPulsing = false; self.pulseDot.removeAnimation(forKey: "dotPulse") } }
}

final class BottomToastPanel: GlassOverlayPanel {
    private let keycapsStack = NSStackView(), iconBadge: NSView, iconView: NSImageView
    private let toastLabel = makeLabel(font: .systemFont(ofSize: 13, weight: .medium), alpha: 0.95)
    private var hideWork: DispatchWorkItem?
    init(level: NSWindow.Level, allowCapture: Bool) {
        (iconBadge, iconView) = makeIconBadge(radius: 10, iconFrame: NSRect(x: 3.5, y: 3.5, width: 13, height: 13))
        super.init(initialSize: NSSize(width: 180, height: 42), cornerRadius: 15, level: level, allowCapture: allowCapture)
        keycapsStack.orientation = .horizontal; keycapsStack.alignment = .centerY; keycapsStack.spacing = 6
        [keycapsStack, iconBadge, toastLabel].forEach { contentHost.addSubview($0) }
    }
    private func makeKeycapBadge(_ text: String) -> NSView {
        let cap = NSView(); cap.wantsLayer = true; cap.layer?.cornerRadius = 8; cap.layer?.cornerCurve = .continuous; cap.layer?.borderWidth = 0.75; cap.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        let l = makeLabel(text, font: .systemFont(ofSize: 14, weight: .medium), alpha: 0.96); l.alignment = .center; l.sizeToFit()
        let w = max(30, ceil(l.frame.width) + 16), h: CGFloat = 30
        cap.translatesAutoresizingMaskIntoConstraints = false; NSLayoutConstraint.activate([cap.widthAnchor.constraint(equalToConstant: w), cap.heightAnchor.constraint(equalToConstant: h)])
        let g = CAGradientLayer(); g.colors = [0.20, 0.08].map { NSColor.white.withAlphaComponent($0).cgColor }; g.startPoint = CGPoint(x: 0.5, y: 1); g.endPoint = CGPoint(x: 0.5, y: 0); g.cornerRadius = 8; g.cornerCurve = .continuous; g.frame = CGRect(x: 0, y: 0, width: w, height: h)
        cap.layer?.addSublayer(g); l.frame = NSRect(x: 0, y: round((h - l.frame.height) / 2), width: w, height: l.frame.height); cap.addSubview(l); return cap
    }
    func configureLayoutOnly(keycaps: [String]?, text: String?, action: String?, visibleFrame: NSRect) -> NSRect? {
        for v in keycapsStack.arrangedSubviews { keycapsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        let caps = keycaps ?? [], toastH: CGFloat, toastW: CGFloat
        if !caps.isEmpty {
            toastH = 44; keycapsStack.isHidden = false; iconBadge.isHidden = true; toastLabel.isHidden = true
            caps.forEach { keycapsStack.addArrangedSubview(makeKeycapBadge($0)) }; keycapsStack.layoutSubtreeIfNeeded()
            let fit = keycapsStack.fittingSize; toastW = min(max(fit.width + 24, 68), visibleFrame.width - 48)
            keycapsStack.frame = NSRect(x: round((toastW - fit.width) / 2), y: round((toastH - fit.height) / 2), width: fit.width, height: fit.height)
        } else if let raw = text, !raw.isEmpty {
            toastH = 40; keycapsStack.isHidden = true; iconBadge.isHidden = false; toastLabel.isHidden = false
            let acc = accentColor(for: action, status: "active")
            iconBadge.layer?.backgroundColor = acc.withAlphaComponent(0.18).cgColor; iconBadge.layer?.borderColor = acc.withAlphaComponent(0.30).cgColor
            iconView.image = makeSymbolImage(named: sfSymbolName(for: action, event: "action", status: "active"), pointSize: 11.5, weight: .semibold); iconView.contentTintColor = acc
            toastLabel.stringValue = stripLeadingEmoji(raw); toastLabel.sizeToFit()
            let lw = min(toastLabel.frame.width, max(140, visibleFrame.width - 108)); toastW = min(max(53 + lw, 110), visibleFrame.width - 48)
            iconBadge.frame = NSRect(x: 10, y: round((toastH - 20) / 2), width: 20, height: 20); toastLabel.frame = NSRect(x: 38, y: round((toastH - toastLabel.frame.height) / 2), width: lw, height: toastLabel.frame.height)
        } else { return nil }
        updateGlassGeometry(size: NSSize(width: toastW, height: toastH))
        return NSRect(x: round(visibleFrame.midX - toastW / 2), y: round(visibleFrame.minY + 26), width: toastW, height: toastH)
    }
    func show(keycaps: [String]?, text: String?, action: String?, visibleFrame: NSRect) {
        animationGeneration &+= 1; hideWork?.cancel()
        guard let tf = configureLayoutOnly(keycaps: keycaps, text: text, action: action, visibleFrame: visibleFrame) else { return }
        let wasShown = isShown; isShown = true
        if !wasShown { panel.setFrame(NSRect(x: tf.origin.x, y: tf.origin.y - 6, width: tf.width, height: tf.height), display: false); panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        animatePanel(to: tf, alpha: 1, duration: 0.16, timing: .easeOut) { [weak self] in if !wasShown { self?.panel.invalidateShadow() } }
        let w = DispatchWorkItem { [weak self] in self?.fadeOut() }; hideWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.45, execute: w)
    }
    func fadeOut() { fadeOutGlass(dy: -4, duration: 0.24) { self.hideWork?.cancel(); self.hideWork = nil } }
}

final class FxOverlayView: NSView {
    private let rimContainer = CALayer(), glowGrad = CAGradientLayer(), glowMask = CAShapeLayer(), rimGrad = CAGradientLayer(), rimMask = CAShapeLayer()
    private let fxContainer = CALayer(), annotateContainer = CALayer(), maxActiveFx = 12
    private var flashWork: DispatchWorkItem?, curRimSt = "", curRimPulse = false
    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor; rimContainer.opacity = 0
        for (g, m, op, lw) in [(glowGrad, glowMask, Float(0.14), CGFloat(4.5)), (rimGrad, rimMask, Float(0.72), CGFloat(1.5))] {
            g.startPoint = CGPoint(x: 0, y: 1); g.endPoint = CGPoint(x: 1, y: 0); g.opacity = op
            m.fillColor = NSColor.clear.cgColor; m.strokeColor = NSColor.white.cgColor; m.lineWidth = lw; g.mask = m; rimContainer.addSublayer(g)
        }
        layer?.addSublayer(rimContainer); glowGrad.colors = VisualCache.rimActive; rimGrad.colors = VisualCache.rimActive; updateRimGeometry()
        fxContainer.frame = bounds; annotateContainer.frame = bounds; annotateContainer.zPosition = 30
        layer?.addSublayer(fxContainer); layer?.addSublayer(annotateContainer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); updateRimGeometry(); fxContainer.frame = bounds; annotateContainer.frame = bounds }
    private func updateRimGeometry() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        rimContainer.frame = bounds; glowGrad.frame = bounds; rimGrad.frame = bounds
        let r = bounds.insetBy(dx: 1, dy: 1)
        if r.width > 24 && r.height > 24 { let p = CGPath(roundedRect: r, cornerWidth: 10, cornerHeight: 10, transform: nil); glowMask.frame = bounds; glowMask.path = p; rimMask.frame = bounds; rimMask.path = p }
        CATransaction.commit()
    }
    func setActiveRim(status: String, pulse: Bool) {
        let wantP = pulse && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if flashWork == nil && rimContainer.opacity > 0.1 && curRimSt == status && curRimPulse == wantP { return }
        flashWork?.cancel(); flashWork = nil; curRimSt = status; curRimPulse = wantP
        rimContainer.removeAnimation(forKey: "pulse"); rimContainer.removeAnimation(forKey: "flash")
        let cg = status == "done" ? VisualCache.rimDone : (status == "warning" || status == "error") ? VisualCache.rimWarn : VisualCache.rimActive
        glowGrad.colors = cg; rimGrad.colors = cg; rimContainer.opacity = 0.65
        if wantP { rimContainer.add(makeAnim("opacity", from: 0.38, to: 0.72, duration: 2.6, timing: CAMediaTimingFunction(name: .easeInEaseOut), autoreverses: true, repeatCount: .infinity), forKey: "pulse") }
    }
    func playCaptureFlash() {
        flashWork?.cancel(); curRimSt = "flash"; curRimPulse = false; rimContainer.removeAnimation(forKey: "pulse"); rimContainer.removeAnimation(forKey: "flash")
        glowGrad.colors = VisualCache.rimFlash; rimGrad.colors = VisualCache.rimFlash; rimContainer.opacity = 1
        rimContainer.add(makeAnim("opacity", from: 1.0, to: 0.45, duration: 0.28), forKey: "flash")
        let w = DispatchWorkItem { [weak self] in self?.flashWork = nil; self?.setActiveRim(status: "active", pulse: true) }
        flashWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: w)
    }
    func fadeOutRim() {
        flashWork?.cancel(); flashWork = nil; curRimSt = ""; curRimPulse = false; rimContainer.removeAnimation(forKey: "pulse"); rimContainer.removeAnimation(forKey: "flash")
        CATransaction.begin(); CATransaction.setAnimationDuration(0.30); rimContainer.opacity = 0; CATransaction.commit()
    }
    private func capFx() { while (fxContainer.sublayers?.count ?? 0) >= maxActiveFx { fxContainer.sublayers?.first?.removeFromSuperlayer() } }
    func showPointEffect(at pt: CGPoint, action: String) {
        capFx(); let col = accentColor(for: action, status: "active"), c = CALayer(); c.frame = bounds; fxContainer.addSublayer(c)
        let sm = VisualCache.smoothTiming
        let d = makeShape(frame: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8), path: VisualCache.dotPath8, fill: col.withAlphaComponent(0.92).cgColor)
        c.addSublayer(d); d.add(makeAnim("transform.scale", from: 0.35, to: 1.25, duration: 0.36, timing: sm, keepFinal: true), forKey: "s"); d.add(makeAnim("opacity", from: 0.95, to: 0.0, duration: 0.42, keepFinal: true), forKey: "f")
        for idx in 0..<(action == "move" ? 1 : 2) {
            let r = makeShape(frame: CGRect(x: pt.x - 8, y: pt.y - 8, width: 16, height: 16), path: VisualCache.ringPath16, fill: idx == 0 ? col.withAlphaComponent(0.11).cgColor : nil, stroke: col.withAlphaComponent(idx == 0 ? 0.85 : 0.58).cgColor, lw: idx == 0 ? 1.6 : 1.1)
            let t0 = CACurrentMediaTime() + CFTimeInterval(idx) * (action == "double_click" ? 0.13 : 0.10); c.addSublayer(r)
            r.add(makeAnim("transform.scale", from: 0.45, to: CGFloat(action == "move" ? 2.4 : (idx == 0 ? 3.4 : 4.5)), duration: 0.58, beginTime: t0, timing: sm, keepFinal: true), forKey: "s")
            r.add(makeAnim("opacity", from: 0.92, to: 0.0, duration: 0.58, beginTime: t0, keepFinal: true), forKey: "f")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.78) { c.removeFromSuperlayer() }
    }
    private func addDragLayers(to target: CALayer, from s: CGPoint, to e: CGPoint, animated: Bool) {
        let ang = atan2(e.y - s.y, e.x - s.x), lp = CGMutablePath(); lp.move(to: s); lp.addLine(to: e)
        for (col, lw) in [(NSColor.hudSky.withAlphaComponent(0.18).cgColor, CGFloat(6)), (NSColor.hudSky.withAlphaComponent(0.88).cgColor, CGFloat(2))] {
            let seg = makeShape(path: lp, stroke: col, lw: lw); seg.lineCap = .round; target.addSublayer(seg)
            if animated { seg.add(makeAnim("strokeEnd", from: 0.0, to: 1.0, duration: 0.26), forKey: "se") }
        }
        target.addSublayer(makeShape(path: CGPath(ellipseIn: CGRect(x: s.x - 3.5, y: s.y - 3.5, width: 7, height: 7), transform: nil), fill: NSColor.hudSky.withAlphaComponent(0.9).cgColor))
        let ch = CGMutablePath(); ch.move(to: CGPoint(x: e.x - 11 * cos(ang - 0.52), y: e.y - 11 * sin(ang - 0.52))); ch.addLine(to: e); ch.addLine(to: CGPoint(x: e.x - 11 * cos(ang + 0.52), y: e.y - 11 * sin(ang + 0.52)))
        let ar = makeShape(path: ch, stroke: NSColor.hudIndigo.withAlphaComponent(0.95).cgColor, lw: 2.2); ar.lineCap = .round; ar.lineJoin = .round; target.addSublayer(ar)
    }
    func showDragEffect(from s: CGPoint, to e: CGPoint) {
        capFx(); let c = CALayer(); c.frame = bounds; fxContainer.addSublayer(c); addDragLayers(to: c, from: s, to: e, animated: true)
        c.add(makeAnim("opacity", from: 1.0, to: 0.0, duration: 0.35, beginTime: CACurrentMediaTime() + 0.45, keepFinal: true), forKey: "f")
        showPointEffect(at: e, action: "click"); DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { c.removeFromSuperlayer() }
    }
    func clearAnnotations() { annotateContainer.sublayers?.forEach { $0.removeFromSuperlayer() } }
    func showAnnotation(rect: CGRect, label: String?, style: String, duration: Double) {
        while (annotateContainer.sublayers?.count ?? 0) >= 8 { annotateContainer.sublayers?.first?.removeFromSuperlayer() }
        let c = CALayer(); c.frame = bounds; annotateContainer.addSublayer(c)
        let acc: NSColor = (style == "pulse") ? .hudAmber : .hudSky
        let p = (style == "circle") ? CGPath(ellipseIn: rect, transform: nil) : CGPath(roundedRect: rect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        c.addSublayer(makeShape(path: p, stroke: acc.withAlphaComponent(0.24).cgColor, lw: 7))
        let sh = makeShape(path: p, fill: acc.withAlphaComponent(0.06).cgColor, stroke: acc.withAlphaComponent(0.95).cgColor, lw: 2.5); c.addSublayer(sh)
        if style == "pulse" && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { sh.add(makeAnim("opacity", from: 1.0, to: 0.45, duration: 0.65, timing: CAMediaTimingFunction(name: .easeInEaseOut), autoreverses: true, repeatCount: .infinity), forKey: "ap") }
        if let raw = label?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let font = NSFont.systemFont(ofSize: 12, weight: .semibold), tsz = (raw as NSString).size(withAttributes: [.font: font])
            let pW = min(max(ceil(tsz.width) + 20, 48), max(120, bounds.width - 24)), pH: CGFloat = 24
            let pX = min(max(8, rect.minX), max(8, bounds.width - pW - 8)), pY = (rect.maxY + 36 <= bounds.height) ? rect.maxY + 6 : max(8, rect.minY - pH - 6)
            let pill = CALayer(); pill.frame = CGRect(x: pX, y: pY, width: pW, height: pH); pill.backgroundColor = NSColor(srgbRed: 0.07, green: 0.09, blue: 0.14, alpha: 0.90).cgColor; pill.cornerRadius = 8; pill.borderWidth = 1; pill.borderColor = acc.withAlphaComponent(0.75).cgColor
            let txt = CATextLayer(); txt.string = stripLeadingEmoji(raw); txt.font = font; txt.fontSize = 12; txt.foregroundColor = NSColor.white.withAlphaComponent(0.96).cgColor; txt.contentsScale = 2; txt.truncationMode = .end; txt.alignmentMode = .center; txt.frame = CGRect(x: 6, y: round((pH - ceil(tsz.height)) / 2) - 1, width: pW - 12, height: ceil(tsz.height) + 2)
            pill.addSublayer(txt); c.addSublayer(pill)
        }
        let dur = min(15, max(0.5, duration)); c.add(makeAnim("opacity", from: 1.0, to: 0.0, duration: 0.25, beginTime: CACurrentMediaTime() + max(0.25, dur - 0.25), keepFinal: true), forKey: "fo")
        DispatchQueue.main.asyncAfter(deadline: .now() + dur + 0.08) { c.removeFromSuperlayer() }
    }
    func drawStaticSnapshotShowcase(clickAt: CGPoint, dragFrom: CGPoint, dragTo: CGPoint) {
        setActiveRim(status: "active", pulse: false); rimContainer.opacity = 0.72; let col = NSColor.hudSky
        fxContainer.addSublayer(makeShape(frame: CGRect(x: clickAt.x - 4, y: clickAt.y - 4, width: 8, height: 8), path: VisualCache.dotPath8, fill: col.withAlphaComponent(0.95).cgColor))
        for (r, fa, sa, lw) in [(24.0, 0.12, 0.85, 1.6), (38.0, 0.0, 0.48, 1.1)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            fxContainer.addSublayer(makeShape(frame: CGRect(x: clickAt.x - r, y: clickAt.y - r, width: r * 2, height: r * 2), path: CGPath(ellipseIn: CGRect(x: 0, y: 0, width: r * 2, height: r * 2), transform: nil), fill: fa > 0 ? col.withAlphaComponent(fa).cgColor : nil, stroke: col.withAlphaComponent(sa).cgColor, lw: lw))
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
    for (f, t, d, a, e, s) in [("pill-click.png", "单击", "(1045, 856)", "click", "action", "active"), ("pill-hotkey.png", "快捷键", "⌘⇧K", "hotkey", "action", "active"), ("pill-paste.png", "安全粘贴", "Obsidian", "paste", "action", "active"), ("pill-done.png", "操控完成", "Obsidian", nil, "session_end", "done")] as [(String, String, String?, String?, String, String)] {
        saveViewAsRetinaPNG(pill.contentHost, size: pill.configureLayoutOnly(title: t, detail: d, action: a, event: e, status: s, visibleFrame: vf).size, cornerRadius: 19, to: "\(outDir)/\(f)")
    }
    let toast = BottomToastPanel(level: lvl, allowCapture: false)
    if let r = toast.configureLayoutOnly(keycaps: ["⌘", "⇧", "K"], text: nil, action: "hotkey", visibleFrame: vf) { saveViewAsRetinaPNG(toast.contentHost, size: r.size, cornerRadius: 15, to: "\(outDir)/toast-keycaps.png") }
    if let r = toast.configureLayoutOnly(keycaps: nil, text: "粘贴文本 · 18 字符", action: "paste", visibleFrame: vf) { saveViewAsRetinaPNG(toast.contentHost, size: r.size, cornerRadius: 15, to: "\(outDir)/toast-paste.png") }
    let fxSize = NSSize(width: 1920, height: 1080), fxView = FxOverlayView(frame: NSRect(origin: .zero, size: fxSize))
    fxView.drawStaticSnapshotShowcase(clickAt: CGPoint(x: 1045, y: 224), dragFrom: CGPoint(x: 740, y: 510), dragTo: CGPoint(x: 1140, y: 610))
    saveViewAsRetinaPNG(fxView, size: fxSize, cornerRadius: nil, to: "\(outDir)/fx-scene.png", useCacheDisplay: false)
    return 0
}

final class ConfirmGatePanel: GlassOverlayPanel {
    private let titleLabel = makeLabel(font: .systemFont(ofSize: 14, weight: .semibold), alpha: 0.96)
    private let detailLabel = makeLabel(font: .systemFont(ofSize: 12, weight: .regular), alpha: 0.75)
    private let allowBtn = NSButton(title: "确认执行", target: nil, action: nil), denyBtn = NSButton(title: "拒绝", target: nil, action: nil)
    private var activeConfirmId: String?, timeoutWork: DispatchWorkItem?
    var onResolved: (() -> Void)?
    var hasActiveGate: Bool { activeConfirmId != nil }
    init(level: NSWindow.Level, allowCapture: Bool) {
        let sz = NSSize(width: 340, height: 132)
        super.init(initialSize: sz, cornerRadius: 16, level: NSWindow.Level(rawValue: level.rawValue + 1), allowCapture: allowCapture, interactive: true)
        tintLayer.backgroundColor = NSColor(srgbRed: 0.08, green: 0.10, blue: 0.16, alpha: 0.72).cgColor
        contentHost.layer?.borderWidth = 1.25; contentHost.layer?.borderColor = NSColor.hudAmber.withAlphaComponent(0.75).cgColor; updateGlassGeometry(size: sz)
        let hdr = makeLabel("高危操作物理确认（不可自动绕过）", font: .systemFont(ofSize: 12, weight: .bold), color: .hudAmber)
        hdr.frame = NSRect(x: 16, y: 102, width: 308, height: 18); titleLabel.frame = NSRect(x: 16, y: 76, width: 308, height: 22); detailLabel.frame = NSRect(x: 16, y: 54, width: 308, height: 18)
        denyBtn.bezelStyle = .rounded; denyBtn.target = self; denyBtn.action = #selector(onDeny); denyBtn.frame = NSRect(x: 16, y: 14, width: 146, height: 30)
        allowBtn.bezelStyle = .rounded; allowBtn.target = self; allowBtn.action = #selector(onAllow); allowBtn.contentTintColor = .hudAmber; allowBtn.frame = NSRect(x: 178, y: 14, width: 146, height: 30)
        [hdr, titleLabel, detailLabel, denyBtn, allowBtn].forEach { contentHost.addSubview($0) }
    }
    func show(confirmId: String, title: String, detail: String?, visibleFrame: NSRect, duration: Double) {
        if activeConfirmId != nil { resolve(decision: "deny", source: "interrupted") }
        activeConfirmId = confirmId; titleLabel.stringValue = stripLeadingEmoji(title); detailLabel.stringValue = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sz = panel.frame.size; panel.setFrame(NSRect(x: round(visibleFrame.midX - sz.width / 2), y: round(visibleFrame.maxY - sz.height - 64), width: sz.width, height: sz.height), display: true)
        panel.alphaValue = 1; panel.orderFrontRegardless()
        let w = DispatchWorkItem { [weak self] in self?.resolve(decision: "timeout", source: "timeout") }; timeoutWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + min(60, max(3, duration)), execute: w)
    }
    func dismissAsAborted() { resolve(decision: "deny", source: "double_esc") }
    func closePanel() { if activeConfirmId != nil { resolve(decision: "deny", source: "interrupted") } else { timeoutWork?.cancel(); timeoutWork = nil; panel.orderOut(nil) } }
    private func resolve(decision: String, source: String) {
        guard let cid = activeConfirmId else { return }
        timeoutWork?.cancel(); timeoutWork = nil; activeConfirmId = nil; panel.orderOut(nil)
        writeConfirmDecision(confirmId: cid, decision: decision, source: source); onResolved?()
    }
    @objc private func onAllow() { resolve(decision: "allow", source: "physical_click") }
    @objc private func onDeny() { resolve(decision: "deny", source: "physical_click") }
}

final class HudController: NSObject {
    private let socketPath: String, pidPath: String, allowCapture: Bool, decoder = JSONDecoder()
    private var recvBuf = [UInt8](repeating: 0, count: 4096), fxScreens: [(screen: NSScreen, panel: NSPanel, view: FxOverlayView)] = []
    private var statusPill: StatusPillPanel?, bottomToast: BottomToastPanel?, confirmGate: ConfirmGatePanel?
    private var sockFD: Int32 = -1, readSource: DispatchSourceRead?, timers: [String: DispatchWorkItem] = [:]
    private var isHiddenForCapture = false, isFxVisible = false, keyMonitor: Any?, lastEscTime: CFAbsoluteTime = 0, primaryScreenH: CGFloat = 0
    init(socketPath: String, pidPath: String, allowCapture: Bool) { self.socketPath = socketPath; self.pidPath = pidPath; self.allowCapture = allowCapture; super.init() }
    private func schedule(_ k: String, _ sec: TimeInterval, _ fn: @escaping () -> Void) { timers[k]?.cancel(); let w = DispatchWorkItem(block: fn); timers[k] = w; DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: w) }
    private func cancel(_ keys: String...) { for k in keys { timers[k]?.cancel(); timers.removeValue(forKey: k) } }
    func start() {
        rebuildPanels(); NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        setupSocket()
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard ev.keyCode == 53, let s = self else { return }
            if ev.cgEvent?.getIntegerValueField(.eventSourceUserData) == gAgentEventMagic { return }
            DispatchQueue.main.async {
                guard s.isAgentGuiActiveRecently() else { s.lastEscTime = 0; return }
                let now = CFAbsoluteTimeGetCurrent()
                if now - s.lastEscTime <= 0.45 { s.lastEscTime = 0; s.triggerEmergencyAbort() } else { s.lastEscTime = now }
            }
        }
        let pidDir = (pidPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: pidDir, withIntermediateDirectories: true); chmod(pidDir, 0o700)
        try? "\(getpid())\n".write(toFile: pidPath, atomically: true, encoding: .utf8); chmod(pidPath, 0o600)
        schedule("idle", 180) { [weak self] in self?.cleanup(); NSApp.terminate(nil) }
    }
    private func isAgentGuiActiveRecently() -> Bool {
        if isFxVisible || (statusPill?.isShown ?? false) || (confirmGate?.hasActiveGate ?? false) { return true }
        var st = stat(); guard stat("\(hudCacheDir())/last-gui-activity", &st) == 0 else { return false }
        let age = Date().timeIntervalSince1970 - (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        return age >= -0.5 && age <= 30.0
    }
    private func triggerEmergencyAbort() {
        confirmGate?.dismissAsAborted(); releaseAllModifierKeys(); writeCacheFile("abort.flag", String(format: "%.3f\n", Date().timeIntervalSince1970))
        restoreAfterCapture(); cancel("sessionEnd"); ensureFxOrderedFront()
        fxScreens.forEach { $0.view.clearAnnotations(); $0.view.setActiveRim(status: "error", pulse: false) }
        statusPill?.show(title: "已手动急停（双击 Esc）", detail: "修饰键已复位", action: nil, event: "abort", status: "error", visibleFrame: primaryVisibleFrame())
        schedule("autoHide", 3) { [weak self] in self?.fadeOutAllChrome() }
    }
    @objc private func screensChanged() { rebuildPanels() }
    private func rebuildPanels() {
        cancel("autoHide", "capRestore", "sessionEnd", "fxOut"); isHiddenForCapture = false
        fxScreens.forEach { $0.panel.orderOut(nil); $0.panel.close() }; fxScreens.removeAll()
        statusPill?.panel.orderOut(nil); statusPill?.panel.close(); bottomToast?.panel.orderOut(nil); bottomToast?.panel.close(); confirmGate?.closePanel()
        let lvl = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        statusPill = StatusPillPanel(level: lvl, allowCapture: allowCapture); bottomToast = BottomToastPanel(level: lvl, allowCapture: allowCapture)
        confirmGate = ConfirmGatePanel(level: lvl, allowCapture: allowCapture); confirmGate?.onResolved = { [weak self] in self?.fxScreens.forEach { $0.view.clearAnnotations() } }
        primaryScreenH = NSScreen.screens.first?.frame.height ?? 0
        fxScreens = NSScreen.screens.map { s in let p = makeConfiguredPanel(rect: s.frame, level: lvl, hasShadow: false, allowCapture: allowCapture), v = FxOverlayView(frame: NSRect(origin: .zero, size: s.frame.size)); p.contentView = v; p.setFrame(s.frame, display: true); return (s, p, v) }
        isFxVisible = false
    }
    private func ensureFxOrderedFront() {
        cancel("fxOut"); guard !isHiddenForCapture, !isFxVisible else { return }; isFxVisible = true
        fxScreens.forEach { $0.panel.alphaValue = 1; $0.panel.orderFrontRegardless() }
    }
    private func fadeOutAllChrome() {
        statusPill?.fadeOut(); bottomToast?.fadeOut(); fxScreens.forEach { $0.view.fadeOutRim() }
        schedule("fxOut", 0.34) { [weak self] in guard let s = self else { return }; s.isFxVisible = false; s.fxScreens.forEach { $0.panel.orderOut(nil) } }
    }
    private func setupSocket() {
        let sockDir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: sockDir, withIntermediateDirectories: true); chmod(sockDir, 0o700)
        unlink(socketPath); sockFD = socket(AF_UNIX, SOCK_DGRAM, 0); guard sockFD >= 0 else { NSApp.terminate(nil); return }
        _ = fcntl(sockFD, F_SETFL, fcntl(sockFD, F_GETFL, 0) | O_NONBLOCK)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); let bytes = socketPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { NSApp.terminate(nil); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { d in bytes.withUnsafeBytes { d.copyMemory(from: $0) } }
        let oldM = umask(0o077)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sockFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(oldM); guard rc == 0 else { NSApp.terminate(nil); return }; chmod(socketPath, 0o600)
        let src = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: .main)
        src.setEventHandler { [weak self] in
            guard let s = self else { return }; var batch: [HudEvent] = []
            while true {
                let n = recv(s.sockFD, &s.recvBuf, s.recvBuf.count, 0); if n <= 0 { break }
                let ev: HudEvent? = s.recvBuf.withUnsafeMutableBytes { p in p.baseAddress.flatMap { try? s.decoder.decode(HudEvent.self, from: Data(bytesNoCopy: $0, count: n, deallocator: .none)) } }
                if let e = ev { batch.append(e) }
            }
            batch.forEach { s.handleEvent($0) }
        }
        src.resume(); readSource = src
    }
    func cleanup() {
        confirmGate?.closePanel(); if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        readSource?.cancel(); readSource = nil; if sockFD >= 0 { close(sockFD); sockFD = -1 }
        let owner = (try? String(contentsOfFile: pidPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if owner == nil || owner == String(getpid()) { unlink(socketPath); unlink(pidPath) }
    }
    private func primaryVisibleFrame() -> NSRect { fxScreens.first?.screen.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900) }
    private func mapQuartzRect(x: Double, y: Double, w: Double, h: Double) -> (view: FxOverlayView, rect: CGRect)? {
        guard !fxScreens.isEmpty else { return nil }
        let cy = primaryScreenH - (y + h), mid = CGPoint(x: x + w / 2, y: cy + h / 2), t = fxScreens.first { $0.screen.frame.contains(mid) } ?? fxScreens[0]
        return (t.view, CGRect(x: x - t.screen.frame.origin.x, y: cy - t.screen.frame.origin.y, width: w, height: h))
    }
    private func mapQuartzPt(_ cgX: Double, _ cgY: Double, preferred: NSScreen? = nil) -> (screen: NSScreen, view: FxOverlayView, point: CGPoint)? {
        guard !fxScreens.isEmpty else { return nil }
        let pt = CGPoint(x: cgX, y: primaryScreenH - cgY)
        let t = preferred.flatMap({ p in fxScreens.first { $0.screen == p } }) ?? fxScreens.first { $0.screen.frame.contains(pt) } ?? fxScreens[0]
        return (t.screen, t.view, CGPoint(x: pt.x - t.screen.frame.origin.x, y: pt.y - t.screen.frame.origin.y))
    }
    private func handleEvent(_ ev: HudEvent) {
        schedule("idle", 180) { [weak self] in self?.cleanup(); NSApp.terminate(nil) }
        switch ev.event {
        case "shutdown": cleanup(); NSApp.terminate(nil); return
        case "capture_prepare":
            isHiddenForCapture = true; statusPill?.hideImmediatelyForCapture(); bottomToast?.hideImmediatelyForCapture()
            fxScreens.forEach { $0.panel.alphaValue = 0; $0.panel.orderOut(nil) }; CATransaction.flush()
            schedule("capRestore", 3) { [weak self] in self?.restoreAfterCapture() }; return
        case "capture_flash":
            restoreAfterCapture(); cancel("sessionEnd"); schedule("autoHide", 10) { [weak self] in self?.fadeOutAllChrome() }
            if ev.quiet != true { ensureFxOrderedFront(); fxScreens.forEach { $0.view.playCaptureFlash() } }
            statusPill?.show(title: ev.title ?? "已截屏", detail: ev.detail, action: nil, event: "capture_flash", status: ev.status ?? "active", visibleFrame: primaryVisibleFrame()); return
        case "session_end":
            restoreAfterCapture(); cancel("autoHide", "sessionEnd")
            if ev.quiet != true && isFxVisible { ensureFxOrderedFront(); fxScreens.forEach { $0.view.setActiveRim(status: "done", pulse: false) } }
            statusPill?.show(title: ev.title ?? "操控完成", detail: ev.detail, action: nil, event: "session_end", status: "done", visibleFrame: primaryVisibleFrame())
            schedule("sessionEnd", 1.4) { [weak self] in self?.fadeOutAllChrome() }; return
        case "confirm_gate":
            if let cid = ev.confirmId, !cid.isEmpty {
                let dur = min(60, max(3, ev.duration ?? 20)); restoreAfterCapture(); cancel("sessionEnd")
                if let x = ev.x, let y = ev.y, let w = ev.w, let h = ev.h, w > 0, h > 0, let m = mapQuartzRect(x: x, y: y, w: w, h: h) { ensureFxOrderedFront(); m.view.showAnnotation(rect: m.rect, label: "⚠️ 等待物理确认", style: "pulse", duration: dur) }
                confirmGate?.show(confirmId: cid, title: ev.title ?? "高危操作", detail: ev.detail, visibleFrame: primaryVisibleFrame(), duration: dur)
                schedule("autoHide", max(10, dur + 2)) { [weak self] in self?.fadeOutAllChrome() }
            }; return
        case "annotate":
            if ev.clear == true { fxScreens.forEach { $0.view.clearAnnotations() }; return }
            if let x = ev.x, let y = ev.y, let w = ev.w, let h = ev.h, w > 0, h > 0, let m = mapQuartzRect(x: x, y: y, w: w, h: h) {
                let dur = min(15, max(0.5, ev.duration ?? 4)); restoreAfterCapture(); cancel("sessionEnd"); ensureFxOrderedFront()
                m.view.showAnnotation(rect: m.rect, label: ev.title, style: ev.style ?? "box", duration: dur); schedule("autoHide", max(10, dur + 1)) { [weak self] in self?.fadeOutAllChrome() }
            }; return
        default: break
        }
        restoreAfterCapture(); cancel("sessionEnd"); schedule("autoHide", 10) { [weak self] in self?.fadeOutAllChrome() }
        let st = ev.status ?? "active"
        statusPill?.show(title: ev.title ?? "Antigravity 操控中", detail: ev.detail, action: ev.action, event: ev.event, status: st, visibleFrame: primaryVisibleFrame())
        if ev.quiet == true { return }
        ensureFxOrderedFront(); fxScreens.forEach { $0.view.setActiveRim(status: st, pulse: true) }
        if !(ev.keycaps ?? []).isEmpty || !(ev.toast ?? "").isEmpty { bottomToast?.show(keycaps: ev.keycaps, text: ev.toast, action: ev.action, visibleFrame: primaryVisibleFrame()) }
        let act = ev.action ?? ""
        if let x = ev.x, let y = ev.y {
            if (act == "drag" || act == "swipe"), let x2 = ev.x2, let y2 = ev.y2, let s = mapQuartzPt(x, y), let e = mapQuartzPt(x2, y2) {
                if s.screen == e.screen { s.view.showDragEffect(from: s.point, to: e.point) }
                else { if let endInS = mapQuartzPt(x2, y2, preferred: s.screen) { s.view.showDragEffect(from: s.point, to: endInS.point) }; e.view.showPointEffect(at: e.point, action: "click") }
            } else if let m = mapQuartzPt(x, y) { m.view.showPointEffect(at: m.point, action: act) }
        }
    }
    private func restoreAfterCapture() {
        cancel("capRestore"); guard isHiddenForCapture else { return }; isHiddenForCapture = false
        statusPill?.restoreAfterCapture(); bottomToast?.restoreAfterCapture()
        if isFxVisible { fxScreens.forEach { $0.panel.alphaValue = 1; $0.panel.orderFrontRegardless() } }
    }
}
let app = NSApplication.shared; app.setActivationPolicy(.accessory)
let _dir = hudCacheDir(); var _sock = "\(_dir)/hud.sock", _pid = "\(_dir)/hud.pid", _snap: String? = nil, _i = 1
let _args = CommandLine.arguments
while _i < _args.count {
    if _args[_i] == "--socket", _i + 1 < _args.count { _sock = _args[_i + 1]; _i += 2 }
    else if _args[_i] == "--pid", _i + 1 < _args.count { _pid = _args[_i + 1]; _i += 2 }
    else if _args[_i] == "--snapshot", _i + 1 < _args.count { _snap = _args[_i + 1]; _i += 2 } else { _i += 1 }
}
if let snapDir = _snap { exit(runSnapshots(outDir: snapDir)) }
let controller = HudController(socketPath: _sock, pidPath: _pid, allowCapture: ProcessInfo.processInfo.environment["MAC_CONTROL_HUD_ALLOW_CAPTURE"] == "1")
var signalSources: [DispatchSourceSignal] = [SIGINT, SIGTERM].map { sig in
    signal(sig, SIG_IGN); let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { controller.cleanup(); app.terminate(nil) }; src.resume(); return src
}
controller.start(); app.run()
