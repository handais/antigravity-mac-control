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

private let gAgentEventMagic: Int64 = 0x4D434147
private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
private extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
private extension NSColor {
  static func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a) }
  func cg(_ a: CGFloat = 1) -> CGColor { withAlphaComponent(a).cgColor }
  static func whiteCG(_ a: CGFloat) -> CGColor { white.cg(a) }
  static let sky = hex(0x38BDF8), mist = hex(0x7DD3FC), indigo = hex(0x818CF8), violet = hex(0xC084FC), amber = hex(0xFBBF24), emerald = hex(0x34D399)
}
private extension CALayer {
  func cfg(bg: CGColor? = nil, r: CGFloat = 0, bw: CGFloat = 0, bc: CGColor? = nil, clip: Bool = false, op: Float? = nil, z: CGFloat? = nil) {
    if let v = bg { backgroundColor = v }; if let v = bc { borderColor = v }
    if let v = op { opacity = v }; if let v = z { zPosition = v }
    if r > 0 { cornerRadius = r; cornerCurve = .continuous }
    if bw > 0 { borderWidth = bw }; if clip { masksToBounds = true }
  }
  func anim(_ k: String, _ kp: String, _ f: Any, _ t: Any, _ d: CFTimeInterval, b: CFTimeInterval = 0, tm: CAMediaTimingFunction = VisualCache.easeOut, rev: Bool = false, rep: Float = 0, keep: Bool = false) {
    let a = CABasicAnimation(keyPath: kp)
    a.fromValue = f; a.toValue = t; a.duration = d
    a.timingFunction = tm; a.autoreverses = rev; a.repeatCount = rep
    if b > 0 { a.beginTime = b }
    if keep { a.fillMode = .forwards; a.isRemovedOnCompletion = false }
    add(a, forKey: k)
  }
  func pulse(_ k: String, _ f: Double, _ t: Double, _ d: CFTimeInterval) { anim(k, "opacity", f, t, d, tm: VisualCache.easeInOut, rev: true, rep: .infinity) }
  func fadeRemove(_ delay: CFTimeInterval, _ fade: CFTimeInterval, _ rm: TimeInterval) { anim("fo", "opacity", 1.0, 0.0, fade, b: CACurrentMediaTime() + delay, keep: true); after(rm) { self.removeFromSuperlayer() } }
}
private enum VisualCache {
  static var symbols: [String: NSImage] = [:]
  static let dotPath8 = CGPath(ellipseIn: rect(0, 0, 8, 8), transform: nil), ringPath16 = CGPath(ellipseIn: rect(0, 0, 16, 16), transform: nil)
  static let smoothTiming = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
  static let easeOut = CAMediaTimingFunction(name: .easeOut), easeInOut = CAMediaTimingFunction(name: .easeInEaseOut)
  static let actSyms = [
    "click": "cursorarrow.click", "double_click": "cursorarrow.click.2", "right_click": "contextualmenu.and.cursorarrow",
    "move": "cursorarrow.motionlines", "drag": "hand.draw", "swipe": "hand.draw", "scroll": "arrow.up.and.down",
    "hotkey": "command", "paste": "doc.on.clipboard", "type": "keyboard", "set_value": "pencil.line", "app": "macwindow", "window": "macwindow",
  ]
  static let sliderActs: Set<String> = ["menu", "dock", "dialog", "space", "perform_action"]
  static let actColors: [String: NSColor] = ["double_click": .violet, "right_click": .amber, "move": .mist]
}

@discardableResult
private func after(_ sec: TimeInterval, _ fn: @escaping () -> Void) -> DispatchWorkItem {
  let w = DispatchWorkItem(block: fn)
  DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: w)
  return w
}
private func ensurePrivateDir(_ d: String) { try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true); chmod(d, 0o700) }
private func noAnim(_ body: () -> Void) { CATransaction.begin(); CATransaction.setDisableActions(true); body(); CATransaction.commit() }
private func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
private func vRect(_ x: CGFloat, _ h: CGFloat, _ w: CGFloat, _ ih: CGFloat) -> CGRect { rect(x, round((h - ih) / 2), w, ih) }
private func cRect(_ p: CGPoint, _ r: CGFloat) -> CGRect { rect(p.x - r, p.y - r, r * 2, r * 2) }
private func hudCacheDir() -> String {
  (ProcessInfo.processInfo.environment["XDG_CACHE_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/.cache") + "/antigravity-mac-control"
}
private func writeCacheFile(_ name: String, _ text: String) {
  let d = hudCacheDir(), dest = "\(d)/\(name)", tmp = "\(dest).tmp.\(getpid())"
  ensurePrivateDir(d)
  let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
  guard fd >= 0 else { return }
  _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }; close(fd); chmod(tmp, 0o600); rename(tmp, dest)
}
private func releaseAllModifierKeys() {
  for kc: CGKeyCode in [55, 54, 56, 60, 58, 61, 59, 62] {
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false) else { continue }
    ev.flags = []; ev.setIntegerValueField(.eventSourceUserData, value: gAgentEventMagic); ev.post(tap: .cghidEventTap)
  }
}
private func writeConfirmDecision(confirmId: String, decision: String, source: String) {
  let id = confirmId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
  if !id.isEmpty { writeCacheFile("confirm-\(id).json", "{\"decision\":\"\(decision)\",\"source\":\"\(source)\",\"ts\":\(Int(Date().timeIntervalSince1970))}\n") }
}
private func stripLeadingEmoji(_ raw: String) -> String {
  let scalars = raw.unicodeScalars
  var i = scalars.startIndex
  while i < scalars.endIndex {
    let f = scalars[i], v = f.value
    let skip = (0x1F000...0x1FAFF).contains(v) || (0x2600...0x27BF).contains(v) || (0x2300...0x23FF).contains(v) || (0x2190...0x21FF).contains(v)
    if !(skip || v == 0x25B6 || v == 0xFE0E || v == 0xFE0F || v == 0x200D || f == " ") { break }
    i = scalars.index(after: i)
  }
  let s = String(String.UnicodeScalarView(scalars[i...])).trimmed
  return s.isEmpty ? raw.trimmed : s
}
private func sfSymbol(_ a: String?, _ ev: String, _ st: String) -> String {
  if ev == "capture_flash" { return "camera.viewfinder" }
  if ev == "session_end" || st == "done" { return "checkmark" }
  if st == "warning" || st == "error" { return "exclamationmark.triangle.fill" }
  let k = (a ?? "").lowercased()
  return VisualCache.actSyms[k] ?? (VisualCache.sliderActs.contains(k) ? "slider.horizontal.3" : "sparkles")
}
private func symbolImg(_ name: String, _ pt: CGFloat, _ w: NSFont.Weight) -> NSImage? {
  let k = "\(name):\(pt):\(w.rawValue)"
  if let hit = VisualCache.symbols[k] { return hit }
  guard let base = [name, "cursorarrow.click", "sparkles"].compactMap({ NSImage(systemSymbolName: $0, accessibilityDescription: nil) }).first else { return nil }
  let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pt, weight: w)) ?? base
  img.isTemplate = true; VisualCache.symbols[k] = img
  return img
}
private func accentColor(_ a: String?, _ st: String) -> NSColor {
  st == "done" ? .emerald : (st == "warning" || st == "error") ? .amber : (VisualCache.actColors[(a ?? "").lowercased()] ?? .sky)
}
private func makeShape(_ path: CGPath, frame: CGRect? = nil, fill: CGColor? = nil, stroke: CGColor? = nil, lw: CGFloat = 0, cap: Bool = false) -> CAShapeLayer {
  let s = CAShapeLayer()
  if let f = frame { s.frame = f }
  s.path = path; s.fillColor = fill ?? NSColor.clear.cgColor
  if let st = stroke { s.strokeColor = st; s.lineWidth = lw }
  if cap { s.lineCap = .round; s.lineJoin = .round }
  return s
}
private func makePanel(_ r: CGRect, level: NSWindow.Level, shadow: Bool, cap: Bool, interactive: Bool = false) -> NSPanel {
  let p = NSPanel(contentRect: r, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = shadow; p.ignoresMouseEvents = !interactive
  p.level = level; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
  p.sharingType = cap ? .readOnly : .none; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
  return p
}
private func makeLabel(_ text: String = "", _ sz: CGFloat, _ w: NSFont.Weight, alpha: CGFloat = 0.96, mono: Bool = false, color: NSColor? = nil, frame: CGRect? = nil) -> NSTextField {
  let l = NSTextField(labelWithString: text)
  l.font = mono ? NSFont.monospacedDigitSystemFont(ofSize: sz, weight: w) : NSFont.systemFont(ofSize: sz, weight: w)
  l.textColor = color ?? NSColor.white.withAlphaComponent(alpha)
  l.maximumNumberOfLines = 1; l.lineBreakMode = .byTruncatingTail; l.allowsDefaultTighteningForTruncation = true
  if let f = frame { l.frame = f }
  return l
}

class GlassOverlayPanel: NSObject {
  let panel: NSPanel, visual = NSVisualEffectView(), contentHost = NSView(), badge = NSView(), iconView = NSImageView()
  var isShown = false, animGen: UInt64 = 0
  private var timer: DispatchWorkItem?
  init(_ w: CGFloat, _ h: CGFloat, r: CGFloat, level: NSWindow.Level, cap: Bool, interactive: Bool = false, badgeR: CGFloat = 0, iconRect: CGRect? = nil) {
    let b = rect(0, 0, w, h)
    panel = makePanel(b, level: level, shadow: true, cap: cap, interactive: interactive)
    panel.alphaValue = 0
    super.init()
    visual.material = .hudWindow; visual.blendingMode = .behindWindow; visual.state = .active; visual.appearance = NSAppearance(named: .darkAqua)
    for v in [visual, contentHost] { v.wantsLayer = true; v.frame = b; v.autoresizingMask = [.width, .height] }
    visual.layer?.cfg(r: r, clip: true)
    contentHost.layer?.cfg(bg: NSColor.hex(0x0F1421, 0.34).cgColor, r: r, bw: 1, bc: NSColor.whiteCG(0.20), clip: true)
    if let ir = iconRect {
      badge.wantsLayer = true; badge.layer?.cfg(r: badgeR, bw: 0.75)
      iconView.frame = ir; iconView.imageScaling = .scaleProportionallyDown
      badge.addSubview(iconView); contentHost.addSubview(badge)
    }
    visual.addSubview(contentHost); panel.contentView = visual
  }
  func tintBadge(_ acc: NSColor, _ sym: String, _ pt: CGFloat, _ w: NSFont.Weight, _ ba: CGFloat = 0.32) {
    badge.layer?.cfg(bg: acc.cg(0.18), bc: acc.cg(ba)); iconView.image = symbolImg(sym, pt, w); iconView.contentTintColor = acc
  }
  func schedule(_ sec: TimeInterval, _ fn: @escaping () -> Void) { timer?.cancel(); timer = after(sec, fn) }
  func cancelTimer() { timer?.cancel(); timer = nil }
  func centered(_ vf: CGRect, _ w: CGFloat, _ h: CGFloat, _ y: CGFloat) -> CGRect {
    let b = rect(0, 0, w, h); visual.frame = b; contentHost.frame = b
    return rect(round(vf.midX - w / 2), round(y), w, h)
  }
  func move(_ f: CGRect, alpha: CGFloat, dur: TimeInterval, timing: CAMediaTimingFunctionName, done: (() -> Void)? = nil) {
    if panel.frame == f && abs(panel.alphaValue - alpha) < 0.01 { done?(); return }
    if reduceMotion { panel.setFrame(f, display: true); panel.alphaValue = alpha; done?(); return }
    NSAnimationContext.runAnimationGroup({
      $0.duration = dur; $0.timingFunction = CAMediaTimingFunction(name: timing)
      panel.animator().setFrame(f, display: true); panel.animator().alphaValue = alpha
    }, completionHandler: { done?() })
  }
  func present(to tf: CGRect, dy: CGFloat, dur: TimeInterval, skipSame: Bool = false) {
    let wasVis = skipSame ? (isShown && panel.alphaValue > 0.95) : isShown
    if skipSame ? !(isShown && panel.alphaValue > 0.05) : !isShown {
      isShown = true; panel.alphaValue = 0; panel.setFrame(rect(tf.origin.x, tf.origin.y + dy, tf.width, tf.height), display: false)
    }
    panel.orderFrontRegardless()
    if skipSame && wasVis && panel.frame == tf { return }
    let resized = panel.frame.size != tf.size
    move(tf, alpha: 1, dur: dur, timing: .easeOut) { [weak self] in if resized || !wasVis { self?.panel.invalidateShadow() } }
  }
  func fadeOutGlass(dy: CGFloat, dur: TimeInterval, before: (() -> Void)? = nil) {
    guard isShown else { return }
    animGen &+= 1; let gen = animGen, f = panel.frame; before?()
    move(rect(f.origin.x, f.origin.y + dy, f.width, f.height), alpha: 0, dur: dur, timing: .easeIn) { [weak self] in
      guard let s = self, s.animGen == gen, s.panel.alphaValue < 0.05 else { return }
      s.panel.orderOut(nil); s.isShown = false
    }
  }
  func setHidden(_ h: Bool) { if h { panel.alphaValue = 0; panel.orderOut(nil) } else if isShown { panel.alphaValue = 1; panel.orderFrontRegardless() } }
  func closePanel() { cancelTimer(); panel.orderOut(nil); panel.close() }
}

final class StatusPillPanel: GlassOverlayPanel {
  private var isPulsing = false
  private let pulseDot = CALayer(), pillH: CGFloat = 38, titleLabel = makeLabel(13, .semibold), sepLabel = makeLabel("·", 13, .medium, alpha: 0.36), detailLabel = makeLabel(12, .medium, alpha: 0.74, mono: true)
  init(level: NSWindow.Level, cap: Bool) {
    super.init(220, 38, r: 19, level: level, cap: cap, badgeR: 11, iconRect: rect(4, 4, 14, 14))
    pulseDot.cfg(r: 3, z: 10); pulseDot.frame = rect(0, 0, 6, 6); sepLabel.sizeToFit()
    [titleLabel, sepLabel, detailLabel].forEach { contentHost.addSubview($0) }; contentHost.layer?.addSublayer(pulseDot)
  }
  func layout(_ title: String, _ detail: String?, _ action: String?, _ event: String, _ status: String, vf: CGRect) -> CGRect {
    let acc = accentColor(action, status), sym = sfSymbol(action, event, status), cd = (detail ?? "").trimmed, hasD = !cd.isEmpty
    tintBadge(acc, sym, 12, sym == "checkmark" ? .bold : .semibold)
    titleLabel.stringValue = stripLeadingEmoji(title); detailLabel.stringValue = cd; pulseDot.cfg(bg: acc.cgColor, op: 1)
    titleLabel.sizeToFit(); if hasD { detailLabel.sizeToFit() }
    let ts = titleLabel.frame.size, ss = sepLabel.frame.size, ds = hasD ? detailLabel.frame.size : .zero
    let w = min(max(67 + ts.width + (hasD ? 12 + ss.width + ds.width : 0), 136), max(240, vf.width - 48))
    let avail = max(60, w - 67), tw = min(ts.width, avail), dw = hasD ? min(ds.width, max(0, avail - tw - 12 - ss.width)) : 0, showD = hasD && dw > 12
    noAnim { pulseDot.frame = rect(w - 19, round((pillH - 6) / 2), 6, 6) }
    badge.frame = vRect(8, pillH, 22, 22); titleLabel.frame = vRect(38, pillH, tw, ts.height)
    sepLabel.isHidden = !showD; detailLabel.isHidden = !showD
    if showD { sepLabel.frame = vRect(44 + tw, pillH, ss.width, ss.height); detailLabel.frame = vRect(50 + tw + ss.width, pillH, dw, ds.height) }
    return centered(vf, w, pillH, vf.maxY - pillH - 10)
  }
  func show(_ title: String, _ detail: String?, _ action: String?, _ event: String, _ status: String, vf: CGRect) {
    animGen &+= 1
    let tf = layout(title, detail, action, event, status, vf: vf), wantP = status == "active" && !reduceMotion
    if wantP != isPulsing {
      isPulsing = wantP; pulseDot.removeAnimation(forKey: "dotPulse")
      if wantP { pulseDot.pulse("dotPulse", 0.45, 1.0, 0.9) }
    }
    present(to: tf, dy: 6, dur: 0.20, skipSame: true)
  }
  func fadeOut() { fadeOutGlass(dy: 4, dur: 0.28) { self.isPulsing = false; self.pulseDot.removeAnimation(forKey: "dotPulse") } }
}

final class BottomToastPanel: GlassOverlayPanel {
  private var capViews: [NSView] = []
  private let toastLabel = makeLabel(13, .medium, alpha: 0.95)
  init(level: NSWindow.Level, cap: Bool) {
    super.init(180, 42, r: 15, level: level, cap: cap, badgeR: 10, iconRect: rect(3.5, 3.5, 13, 13))
    contentHost.addSubview(toastLabel)
  }
  func layout(_ keycaps: [String]?, _ text: String?, _ action: String?, vf: CGRect) -> CGRect? {
    capViews.forEach { $0.removeFromSuperview() }; capViews.removeAll()
    let caps = keycaps ?? [], h: CGFloat, w: CGFloat
    if !caps.isEmpty {
      h = 44; badge.isHidden = true; toastLabel.isHidden = true
      let items: [(NSView, CGFloat)] = caps.map { t in
        let l = makeLabel(t, 14, .medium), c = NSView()
        l.alignment = .center; l.sizeToFit()
        let cw = max(30, ceil(l.frame.width) + 16)
        c.wantsLayer = true; c.layer?.cfg(bg: NSColor.whiteCG(0.14), r: 8, bw: 0.75, bc: NSColor.whiteCG(0.24))
        l.frame = vRect(0, 30, cw, l.frame.height); c.addSubview(l)
        return (c, cw)
      }
      let total = items.reduce(CGFloat(0)) { $0 + $1.1 } + CGFloat(max(0, items.count - 1)) * 6
      w = min(max(total + 24, 68), vf.width - 48)
      var x = round((w - total) / 2)
      for (c, cw) in items { c.frame = vRect(x, h, cw, 30); contentHost.addSubview(c); capViews.append(c); x += cw + 6 }
    } else if let raw = text, !raw.isEmpty {
      h = 40; badge.isHidden = false; toastLabel.isHidden = false
      tintBadge(accentColor(action, "active"), sfSymbol(action, "action", "active"), 11.5, .semibold, 0.30)
      toastLabel.stringValue = stripLeadingEmoji(raw); toastLabel.sizeToFit()
      let lw = min(toastLabel.frame.width, max(140, vf.width - 108))
      w = min(max(53 + lw, 110), vf.width - 48)
      badge.frame = vRect(10, h, 20, 20); toastLabel.frame = vRect(38, h, lw, toastLabel.frame.height)
    } else { return nil }
    return centered(vf, w, h, vf.minY + 26)
  }
  func show(_ keycaps: [String]?, _ text: String?, _ action: String?, vf: CGRect) {
    animGen &+= 1; cancelTimer()
    guard let tf = layout(keycaps, text, action, vf: vf) else { return }
    present(to: tf, dy: -6, dur: 0.16); schedule(1.45) { [weak self] in self?.fadeOut() }
  }
  func fadeOut() { fadeOutGlass(dy: -4, dur: 0.24) { self.cancelTimer() } }
}

final class FxOverlayView: NSView {
  private let rim = CALayer(), fxBox = CALayer(), noteBox = CALayer(), maxActiveFx = 12
  private var flashWork: DispatchWorkItem?, curSt = "", curPulse = false
  override init(frame: CGRect) {
    super.init(frame: frame)
    wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor
    rim.cfg(r: 10, bw: 2, op: 0); rim.shadowRadius = 6; rim.shadowOpacity = 0.55; rim.shadowOffset = .zero; noteBox.zPosition = 30
    [rim, fxBox, noteBox].forEach { layer?.addSublayer($0) }
    layout()
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func layout() { super.layout(); noAnim { rim.frame = bounds.insetBy(dx: 1, dy: 1); fxBox.frame = bounds; noteBox.frame = bounds } }
  private func resetRim(_ st: String, _ pulse: Bool) {
    flashWork?.cancel(); flashWork = nil; curSt = st; curPulse = pulse
    rim.removeAnimation(forKey: "pulse"); rim.removeAnimation(forKey: "flash")
  }
  private func addScoped(_ parent: CALayer, limit: Int) -> CALayer {
    while (parent.sublayers?.count ?? 0) >= limit { parent.sublayers?.first?.removeFromSuperlayer() }
    let c = CALayer(); c.frame = bounds; parent.addSublayer(c)
    return c
  }
  func setActiveRim(status: String, pulse: Bool) {
    let wantP = pulse && !reduceMotion
    if flashWork == nil && rim.opacity > 0.1 && curSt == status && curPulse == wantP { return }
    resetRim(status, wantP)
    let c: NSColor = status == "done" ? .emerald : (status == "warning" || status == "error") ? .amber : .sky
    rim.cfg(bc: c.cg(0.85), op: 0.72); rim.shadowColor = c.cgColor
    if wantP { rim.pulse("pulse", 0.38, 0.78, 2.6) }
  }
  func playCaptureFlash() {
    resetRim("flash", false)
    rim.cfg(bc: NSColor.whiteCG(0.95), op: 1); rim.shadowColor = NSColor.mist.cgColor; rim.anim("flash", "opacity", 1.0, 0.45, 0.28)
    flashWork = after(0.30) { [weak self] in self?.flashWork = nil; self?.setActiveRim(status: "active", pulse: true) }
  }
  func fadeOutRim() { resetRim("", false); CATransaction.begin(); CATransaction.setAnimationDuration(0.30); rim.opacity = 0; CATransaction.commit() }
  func showPointEffect(at pt: CGPoint, action: String, animated: Bool = true) {
    let c = addScoped(fxBox, limit: maxActiveFx), col = accentColor(action, "active")
    let d = makeShape(VisualCache.dotPath8, frame: cRect(pt, 4), fill: col.cg(animated ? 0.92 : 0.95))
    c.addSublayer(d)
    if animated { d.anim("s", "transform.scale", 0.35, 1.25, 0.36, tm: VisualCache.smoothTiming, keep: true); d.anim("f", "opacity", 0.95, 0.0, 0.42, keep: true) }
    for idx in 0..<(action == "move" ? 1 : 2) {
      let rad: CGFloat = animated ? 8 : (idx == 0 ? 24 : 38), path = animated ? VisualCache.ringPath16 : CGPath(ellipseIn: rect(0, 0, rad * 2, rad * 2), transform: nil)
      let r = makeShape(path, frame: cRect(pt, rad), fill: idx == 0 ? col.cg(animated ? 0.11 : 0.12) : nil, stroke: col.cg(idx == 0 ? 0.85 : (animated ? 0.58 : 0.48)), lw: idx == 0 ? 1.6 : 1.1)
      c.addSublayer(r)
      if animated {
        let t0 = CACurrentMediaTime() + CFTimeInterval(idx) * (action == "double_click" ? 0.13 : 0.10)
        r.anim("s", "transform.scale", 0.45, CGFloat(action == "move" ? 2.4 : (idx == 0 ? 3.4 : 4.5)), 0.58, b: t0, tm: VisualCache.smoothTiming, keep: true)
        r.anim("f", "opacity", 0.92, 0.0, 0.58, b: t0, keep: true)
      }
    }
    if animated { after(0.78) { c.removeFromSuperlayer() } }
  }
  func addDrag(to target: CALayer, from s: CGPoint, to e: CGPoint, animated: Bool) {
    let ang = atan2(e.y - s.y, e.x - s.x), lp = CGMutablePath(), ch = CGMutablePath()
    lp.move(to: s); lp.addLine(to: e)
    for (col, lw) in [(NSColor.sky.cg(0.18), CGFloat(6)), (NSColor.sky.cg(0.88), CGFloat(2))] {
      let seg = makeShape(lp, stroke: col, lw: lw, cap: true); target.addSublayer(seg)
      if animated { seg.anim("se", "strokeEnd", 0.0, 1.0, 0.26) }
    }
    target.addSublayer(makeShape(CGPath(ellipseIn: cRect(s, 3.5), transform: nil), fill: NSColor.sky.cg(0.9)))
    ch.move(to: CGPoint(x: e.x - 11 * cos(ang - 0.52), y: e.y - 11 * sin(ang - 0.52))); ch.addLine(to: e)
    ch.addLine(to: CGPoint(x: e.x - 11 * cos(ang + 0.52), y: e.y - 11 * sin(ang + 0.52)))
    target.addSublayer(makeShape(ch, stroke: NSColor.indigo.cg(0.95), lw: 2.2, cap: true))
  }
  func showDragEffect(from s: CGPoint, to e: CGPoint) {
    let c = addScoped(fxBox, limit: maxActiveFx)
    addDrag(to: c, from: s, to: e, animated: true); c.fadeRemove(0.45, 0.35, 0.85); showPointEffect(at: e, action: "click")
  }
  func clearAnnotations() { noteBox.sublayers?.forEach { $0.removeFromSuperlayer() } }
  func showAnnotation(rect r: CGRect, label: String?, style: String, duration: Double) {
    let c = addScoped(noteBox, limit: 8), acc: NSColor = style == "pulse" ? .amber : .sky
    let p = style == "circle" ? CGPath(ellipseIn: r, transform: nil) : CGPath(roundedRect: r, cornerWidth: 10, cornerHeight: 10, transform: nil)
    let sh = makeShape(p, fill: acc.cg(0.06), stroke: acc.cg(0.95), lw: 2.5)
    c.addSublayer(makeShape(p, stroke: acc.cg(0.24), lw: 7)); c.addSublayer(sh)
    if style == "pulse" && !reduceMotion { sh.pulse("ap", 1.0, 0.45, 0.65) }
    if let raw = label?.trimmed, !raw.isEmpty {
      let font = NSFont.systemFont(ofSize: 12, weight: .semibold), txt = CATextLayer()
      let pW = min(max(ceil((raw as NSString).size(withAttributes: [.font: font]).width) + 20, 48), max(120, bounds.width - 24))
      txt.frame = rect(min(max(8, r.minX), max(8, bounds.width - pW - 8)), (r.maxY + 36 <= bounds.height) ? r.maxY + 6 : max(8, r.minY - 30), pW, 24)
      txt.cfg(bg: NSColor.hex(0x121724, 0.90).cgColor, r: 8, bw: 1, bc: acc.cg(0.75))
      txt.string = stripLeadingEmoji(raw); txt.font = font; txt.fontSize = 12; txt.foregroundColor = NSColor.whiteCG(0.96)
      txt.contentsScale = 2; txt.truncationMode = .end; txt.alignmentMode = .center; c.addSublayer(txt)
    }
    let dur = min(15, max(0.5, duration)); c.fadeRemove(max(0.25, dur - 0.25), 0.25, dur + 0.08)
  }
}

private func runSnapshots(outDir: String) -> Int32 {
  ensurePrivateDir(outDir)
  func save(_ view: NSView, _ sz: CGSize, _ name: String, cache: Bool = true) {
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: Int(sz.width) * 2, pixelsHigh: Int(sz.height) * 2,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = sz; view.layoutSubtreeIfNeeded()
    if cache { view.cacheDisplay(in: CGRect(origin: .zero, size: sz), to: rep) } else {
      NSGraphicsContext.saveGraphicsState()
      if let ctx = NSGraphicsContext(bitmapImageRep: rep) { NSGraphicsContext.current = ctx; view.layer?.render(in: ctx.cgContext) }
      NSGraphicsContext.restoreGraphicsState()
    }
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
  }
  let vf = rect(0, 0, 1920, 1050), lvl = NSWindow.Level(rawValue: 0), pill = StatusPillPanel(level: lvl, cap: false), toast = BottomToastPanel(level: lvl, cap: false)
  let pills: [(String, String, String?, String?, String, String)] = [
    ("pill-click.png", "单击", "(1045, 856)", "click", "action", "active"), ("pill-hotkey.png", "快捷键", "⌘⇧K", "hotkey", "action", "active"),
    ("pill-paste.png", "安全粘贴", "Obsidian", "paste", "action", "active"), ("pill-done.png", "操控完成", "Obsidian", nil, "session_end", "done"),
  ]
  for (f, t, d, a, e, s) in pills { save(pill.contentHost, pill.layout(t, d, a, e, s, vf: vf).size, f) }
  let toasts: [(String, [String]?, String?, String)] = [("toast-keycaps.png", ["⌘", "⇧", "K"], nil, "hotkey"), ("toast-paste.png", nil, "粘贴文本 · 18 字符", "paste")]
  for (f, kc, txt, act) in toasts { if let r = toast.layout(kc, txt, act, vf: vf) { save(toast.contentHost, r.size, f) } }
  let fxSz = CGSize(width: 1920, height: 1080), fxView = FxOverlayView(frame: CGRect(origin: .zero, size: fxSz))
  fxView.setActiveRim(status: "active", pulse: false); fxView.showPointEffect(at: CGPoint(x: 1045, y: 224), action: "click", animated: false)
  if let l = fxView.layer { fxView.addDrag(to: l, from: CGPoint(x: 740, y: 510), to: CGPoint(x: 1140, y: 610), animated: false) }
  save(fxView, fxSz, "fx-scene.png", cache: false)
  return 0
}

final class ConfirmGatePanel: GlassOverlayPanel {
  private let titleLabel = makeLabel(14, .semibold, frame: rect(16, 76, 308, 22)), detailLabel = makeLabel(12, .regular, alpha: 0.75, frame: rect(16, 54, 308, 18))
  private var activeId: String?
  var onResolved: (() -> Void)?
  var hasActiveGate: Bool { activeId != nil }
  init(level: NSWindow.Level, cap: Bool) {
    super.init(340, 132, r: 16, level: NSWindow.Level(rawValue: level.rawValue + 1), cap: cap, interactive: true)
    contentHost.layer?.cfg(bg: NSColor.hex(0x141A29, 0.78).cgColor, bw: 1.25, bc: NSColor.amber.cg(0.75))
    [makeLabel("高危操作物理确认（不可自动绕过）", 12, .bold, color: .amber, frame: rect(16, 102, 308, 18)), titleLabel, detailLabel].forEach { contentHost.addSubview($0) }
    for (t, x, sel, c) in [("拒绝", CGFloat(16), #selector(onDeny), nil), ("确认执行", CGFloat(178), #selector(onAllow), NSColor.amber)] as [(String, CGFloat, Selector, NSColor?)] {
      let b = NSButton(title: t, target: self, action: sel); b.bezelStyle = .rounded; b.contentTintColor = c; b.frame = rect(x, 14, 146, 30); contentHost.addSubview(b)
    }
  }
  func show(confirmId: String, title: String, detail: String?, vf: CGRect, duration: Double) {
    if activeId != nil { resolve(decision: "deny", source: "interrupted") }
    activeId = confirmId; titleLabel.stringValue = stripLeadingEmoji(title); detailLabel.stringValue = (detail ?? "").trimmed
    panel.setFrame(centered(vf, 340, 132, vf.maxY - 196), display: true); panel.alphaValue = 1; panel.orderFrontRegardless()
    schedule(min(60, max(3, duration))) { [weak self] in self?.resolve(decision: "timeout", source: "timeout") }
  }
  func dismissAsAborted() { resolve(decision: "deny", source: "double_esc") }
  override func closePanel() { if activeId != nil { resolve(decision: "deny", source: "interrupted") } else { cancelTimer(); panel.orderOut(nil) }; panel.close() }
  private func resolve(decision: String, source: String) {
    guard let cid = activeId else { return }
    cancelTimer(); activeId = nil; panel.orderOut(nil); writeConfirmDecision(confirmId: cid, decision: decision, source: source); onResolved?()
  }
  @objc private func onAllow() { resolve(decision: "allow", source: "physical_click") }
  @objc private func onDeny() { resolve(decision: "deny", source: "physical_click") }
}

final class HudController: NSObject {
  private let socketPath: String, pidPath: String, allowCapture: Bool, decoder = JSONDecoder()
  private var recvBuf = [UInt8](repeating: 0, count: 4096), fxScreens: [(screen: NSScreen, panel: NSPanel, view: FxOverlayView)] = []
  private var pill: StatusPillPanel?, toast: BottomToastPanel?, gate: ConfirmGatePanel?, readSource: DispatchSourceRead?, keyMonitor: Any?
  private var sockFD: Int32 = -1, timers: [String: DispatchWorkItem] = [:], hiddenCap = false, isFxVisible = false, lastEscTime: CFAbsoluteTime = 0, screenH: CGFloat = 0
  init(socketPath: String, pidPath: String, allowCapture: Bool) { self.socketPath = socketPath; self.pidPath = pidPath; self.allowCapture = allowCapture; super.init() }
  private func schedule(_ k: String, _ sec: TimeInterval, _ fn: @escaping () -> Void) { timers[k]?.cancel(); timers[k] = after(sec, fn) }
  private func cancel(_ keys: String...) { for k in keys { timers[k]?.cancel(); timers.removeValue(forKey: k) } }
  private func vf() -> CGRect { fxScreens.first?.screen.visibleFrame ?? NSScreen.main?.visibleFrame ?? rect(0, 0, 1440, 900) }
  private func forEachFx(_ fn: (FxOverlayView) -> Void) { fxScreens.forEach { fn($0.view) } }
  private func setFxVisible(_ on: Bool) { fxScreens.forEach { $0.panel.alphaValue = on ? 1 : 0; if on { $0.panel.orderFrontRegardless() } else { $0.panel.orderOut(nil) } } }
  private func resetIdle() { schedule("idle", 180) { [weak self] in self?.cleanup(); NSApp.terminate(nil) } }
  private func prepChrome(_ autoHide: TimeInterval = 10) { restoreCap(); cancel("sessionEnd"); schedule("autoHide", autoHide) { [weak self] in self?.fadeOutAll() } }
  func start() {
    rebuildPanels(); setupSocket()
    _ = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.rebuildPanels() }
    keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] ev in
      guard ev.keyCode == 53, let s = self, ev.cgEvent?.getIntegerValueField(.eventSourceUserData) != gAgentEventMagic else { return }
      DispatchQueue.main.async {
        guard s.guiActive() else { s.lastEscTime = 0; return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - s.lastEscTime <= 0.45 { s.lastEscTime = 0; s.emergencyAbort() } else { s.lastEscTime = now }
      }
    }
    ensurePrivateDir((pidPath as NSString).deletingLastPathComponent)
    try? "\(getpid())\n".write(toFile: pidPath, atomically: true, encoding: .utf8); chmod(pidPath, 0o600); resetIdle()
  }
  private func guiActive() -> Bool {
    if isFxVisible || (pill?.isShown ?? false) || (gate?.hasActiveGate ?? false) { return true }
    var st = stat()
    guard stat("\(hudCacheDir())/last-gui-activity", &st) == 0 else { return false }
    let age = Date().timeIntervalSince1970 - (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
    return age >= -0.5 && age <= 30.0
  }
  private func emergencyAbort() {
    gate?.dismissAsAborted(); releaseAllModifierKeys(); writeCacheFile("abort.flag", String(format: "%.3f\n", Date().timeIntervalSince1970))
    prepChrome(3); showFxFront(); forEachFx { $0.clearAnnotations(); $0.setActiveRim(status: "error", pulse: false) }
    pill?.show("已手动急停（双击 Esc）", "修饰键已复位", nil, "abort", "error", vf: vf())
  }
  private func rebuildPanels() {
    cancel("autoHide", "capRestore", "sessionEnd", "fxOut"); hiddenCap = false
    fxScreens.forEach { $0.panel.orderOut(nil); $0.panel.close() }; fxScreens.removeAll()
    pill?.closePanel(); toast?.closePanel(); gate?.closePanel()
    let lvl = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    pill = StatusPillPanel(level: lvl, cap: allowCapture); toast = BottomToastPanel(level: lvl, cap: allowCapture)
    gate = ConfirmGatePanel(level: lvl, cap: allowCapture); gate?.onResolved = { [weak self] in self?.forEachFx { $0.clearAnnotations() } }
    screenH = NSScreen.screens.first?.frame.height ?? 0
    fxScreens = NSScreen.screens.map { s in
      let p = makePanel(s.frame, level: lvl, shadow: false, cap: allowCapture), v = FxOverlayView(frame: CGRect(origin: .zero, size: s.frame.size))
      p.contentView = v; p.setFrame(s.frame, display: true)
      return (s, p, v)
    }
    isFxVisible = false
  }
  private func showFxFront() { cancel("fxOut"); guard !hiddenCap, !isFxVisible else { return }; isFxVisible = true; setFxVisible(true) }
  private func fadeOutAll() {
    pill?.fadeOut(); toast?.fadeOut(); forEachFx { $0.fadeOutRim() }
    schedule("fxOut", 0.34) { [weak self] in guard let s = self else { return }; s.isFxVisible = false; s.fxScreens.forEach { $0.panel.orderOut(nil) } }
  }
  private func setupSocket() {
    ensurePrivateDir((socketPath as NSString).deletingLastPathComponent); unlink(socketPath)
    sockFD = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard sockFD >= 0 else { NSApp.terminate(nil); return }
    _ = fcntl(sockFD, F_SETFL, fcntl(sockFD, F_GETFL, 0) | O_NONBLOCK)
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); let bytes = socketPath.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { NSApp.terminate(nil); return }
    withUnsafeMutableBytes(of: &addr.sun_path) { d in bytes.withUnsafeBytes { d.copyMemory(from: $0) } }
    let oldM = umask(0o077), rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(sockFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    umask(oldM)
    guard rc == 0 else { NSApp.terminate(nil); return }
    chmod(socketPath, 0o600)
    let src = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: .main)
    src.setEventHandler { [weak self] in
      guard let s = self else { return }
      var batch: [HudEvent] = []
      while true {
        let n = recv(s.sockFD, &s.recvBuf, s.recvBuf.count, 0)
        if n <= 0 { break }
        if let e = s.recvBuf.withUnsafeMutableBytes({ p in p.baseAddress.flatMap { try? s.decoder.decode(HudEvent.self, from: Data(bytesNoCopy: $0, count: n, deallocator: .none)) } }) { batch.append(e) }
      }
      batch.forEach { s.handleEvent($0) }
    }
    src.resume(); readSource = src
  }
  func cleanup() {
    gate?.closePanel()
    if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    readSource?.cancel(); readSource = nil
    if sockFD >= 0 { close(sockFD); sockFD = -1 }
    let owner = (try? String(contentsOfFile: pidPath, encoding: .utf8))?.trimmed
    if owner == nil || owner == String(getpid()) { unlink(socketPath); unlink(pidPath) }
  }
  private func mapPt(_ cgX: Double, _ cgY: Double, pref: NSScreen? = nil) -> (screen: NSScreen, view: FxOverlayView, pt: CGPoint)? {
    guard !fxScreens.isEmpty else { return nil }
    let pt = CGPoint(x: cgX, y: screenH - cgY)
    let t = pref.flatMap({ p in fxScreens.first { $0.screen == p } }) ?? fxScreens.first { $0.screen.frame.contains(pt) } ?? fxScreens[0]
    return (t.screen, t.view, CGPoint(x: pt.x - t.screen.frame.origin.x, y: pt.y - t.screen.frame.origin.y))
  }
  private func showAnnotate(_ ev: HudEvent, label: String?, style: String, dur: Double, prep: TimeInterval? = nil) {
    guard let x = ev.x, let y = ev.y, let w = ev.w, let h = ev.h, w > 0, h > 0, let m = mapPt(x + w / 2, y + h / 2) else { return }
    if let p = prep { prepChrome(p) }
    showFxFront()
    m.view.showAnnotation(rect: rect(x - m.screen.frame.origin.x, screenH - (y + h) - m.screen.frame.origin.y, w, h), label: label, style: style, duration: dur)
  }
  private func handleEvent(_ ev: HudEvent) {
    resetIdle(); let f = vf()
    switch ev.event {
    case "shutdown": cleanup(); NSApp.terminate(nil)
    case "capture_prepare":
      hiddenCap = true; pill?.setHidden(true); toast?.setHidden(true); setFxVisible(false); CATransaction.flush()
      schedule("capRestore", 3) { [weak self] in self?.restoreCap() }
    case "capture_flash":
      prepChrome()
      if ev.quiet != true { showFxFront(); forEachFx { $0.playCaptureFlash() } }
      pill?.show(ev.title ?? "已截屏", ev.detail, nil, "capture_flash", ev.status ?? "active", vf: f)
    case "session_end":
      restoreCap(); cancel("autoHide", "sessionEnd")
      if ev.quiet != true && isFxVisible { showFxFront(); forEachFx { $0.setActiveRim(status: "done", pulse: false) } }
      pill?.show(ev.title ?? "操控完成", ev.detail, nil, "session_end", "done", vf: f)
      schedule("sessionEnd", 1.4) { [weak self] in self?.fadeOutAll() }
    case "confirm_gate":
      if let cid = ev.confirmId, !cid.isEmpty {
        let dur = min(60, max(3, ev.duration ?? 20))
        prepChrome(max(10, dur + 2)); showAnnotate(ev, label: "⚠️ 等待物理确认", style: "pulse", dur: dur)
        gate?.show(confirmId: cid, title: ev.title ?? "高危操作", detail: ev.detail, vf: f, duration: dur)
      }
    case "annotate":
      if ev.clear == true { forEachFx { $0.clearAnnotations() }; return }
      let dur = min(15, max(0.5, ev.duration ?? 4))
      showAnnotate(ev, label: ev.title, style: ev.style ?? "box", dur: dur, prep: max(10, dur + 1))
    default:
      prepChrome(); let st = ev.status ?? "active"
      pill?.show(ev.title ?? "Antigravity 操控中", ev.detail, ev.action, ev.event, st, vf: f)
      if ev.quiet == true { return }
      showFxFront(); forEachFx { $0.setActiveRim(status: st, pulse: true) }
      if !(ev.keycaps ?? []).isEmpty || !(ev.toast ?? "").isEmpty { toast?.show(ev.keycaps, ev.toast, ev.action, vf: f) }
      if let x = ev.x, let y = ev.y {
        let act = ev.action ?? ""
        if (act == "drag" || act == "swipe"), let x2 = ev.x2, let y2 = ev.y2, let s = mapPt(x, y), let e = mapPt(x2, y2) {
          if s.screen == e.screen { s.view.showDragEffect(from: s.pt, to: e.pt) } else {
            if let end = mapPt(x2, y2, pref: s.screen) { s.view.showDragEffect(from: s.pt, to: end.pt) }
            e.view.showPointEffect(at: e.pt, action: "click")
          }
        } else if let m = mapPt(x, y) { m.view.showPointEffect(at: m.pt, action: act) }
      }
    }
  }
  private func restoreCap() {
    cancel("capRestore"); guard hiddenCap else { return }
    hiddenCap = false; pill?.setHidden(false); toast?.setHidden(false)
    if isFxVisible { setFxVisible(true) }
  }
}

let app = NSApplication.shared, _dir = hudCacheDir(), _args = CommandLine.arguments
app.setActivationPolicy(.accessory)
var _sock = "\(_dir)/hud.sock", _pid = "\(_dir)/hud.pid", _snap: String? = nil, _i = 1
while _i + 1 < _args.count {
  switch _args[_i] {
  case "--socket": _sock = _args[_i + 1]; _i += 2
  case "--pid": _pid = _args[_i + 1]; _i += 2
  case "--snapshot": _snap = _args[_i + 1]; _i += 2
  default: _i += 1
  }
}
if let snapDir = _snap { exit(runSnapshots(outDir: snapDir)) }
let controller = HudController(socketPath: _sock, pidPath: _pid, allowCapture: ProcessInfo.processInfo.environment["MAC_CONTROL_HUD_ALLOW_CAPTURE"] == "1")
var signalSources: [DispatchSourceSignal] = [SIGINT, SIGTERM].map { sig in
  signal(sig, SIG_IGN); let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  src.setEventHandler { controller.cleanup(); app.terminate(nil) }; src.resume(); return src
}
controller.start(); app.run()
