import AppKit
import QuartzCore
import Foundation
import Darwin

// MARK: - Event Model

struct HudEvent: Decodable {
    let event: String
    let action: String?
    let title: String?
    let detail: String?
    let toast: String?
    let keycaps: [String]?
    let x: Double?
    let y: Double?
    let x2: Double?
    let y2: Double?
    let status: String?
}

// MARK: - Colors & Helpers

private extension NSColor {
    static func hex(_ value: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    static let hudSky = NSColor.hex(0x38BDF8)
    static let hudMist = NSColor.hex(0x7DD3FC)
    static let hudIndigo = NSColor.hex(0x818CF8)
    static let hudViolet = NSColor.hex(0xC084FC)
    static let hudAmber = NSColor.hex(0xFBBF24)
    static let hudEmerald = NSColor.hex(0x34D399)
}

private func stripLeadingEmoji(_ raw: String) -> String {
    var scalars = Array(raw.unicodeScalars)
    while let first = scalars.first {
        let v = first.value
        let isEmojiOrSymbol =
            (v >= 0x1F000 && v <= 0x1FAFF) ||
            (v >= 0x2600 && v <= 0x27BF) ||
            (v >= 0x2300 && v <= 0x23FF) ||
            (v >= 0x2190 && v <= 0x21FF) ||
            v == 0x2713 || v == 0x2714 || v == 0x25B6 ||
            v == 0xFE0E || v == 0xFE0F || v == 0x200D
        if isEmojiOrSymbol || first == " " {
            scalars.removeFirst()
        } else {
            break
        }
    }
    let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
}

private func sfSymbolName(for action: String?, event: String, status: String) -> String {
    if event == "capture_flash" {
        return "camera.viewfinder"
    }
    if event == "session_end" || status == "done" {
        return "checkmark"
    }
    if status == "warning" || status == "error" {
        return "exclamationmark.triangle.fill"
    }
    switch (action ?? "").lowercased() {
    case "click":
        return "cursorarrow.click"
    case "double_click":
        return "cursorarrow.click.2"
    case "right_click":
        return "contextualmenu.and.cursorarrow"
    case "move":
        return "cursorarrow.motionlines"
    case "drag", "swipe":
        return "hand.draw"
    case "scroll":
        return "arrow.up.and.down"
    case "hotkey":
        return "command"
    case "paste":
        return "doc.on.clipboard"
    case "type":
        return "keyboard"
    case "set_value":
        return "pencil.line"
    case "app", "window":
        return "macwindow"
    case "menu", "dock", "dialog", "space", "perform_action":
        return "slider.horizontal.3"
    default:
        return "sparkles"
    }
}

private func makeSymbolImage(named name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
    let candidates = [name, "cursorarrow.click", "sparkles"]
    for candidate in candidates {
        if let base = NSImage(systemSymbolName: candidate, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            let configured = base.withSymbolConfiguration(cfg) ?? base
            configured.isTemplate = true
            return configured
        }
    }
    return nil
}

private func accentColor(for action: String?, status: String) -> NSColor {
    switch status {
    case "done":
        return .hudEmerald
    case "warning", "error":
        return .hudAmber
    default:
        break
    }
    switch (action ?? "").lowercased() {
    case "double_click":
        return .hudViolet
    case "right_click":
        return .hudAmber
    case "move":
        return .hudMist
    default:
        return .hudSky
    }
}

private func makeRoundedMaskImage(cornerRadius: CGFloat) -> NSImage {
    let edge = cornerRadius * 2.0 + 4.0
    let size = NSSize(width: edge, height: edge)
    let img = NSImage(size: size, flipped: false) { rect in
        NSColor.black.setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
        path.fill()
        return true
    }
    img.capInsets = NSEdgeInsets(top: cornerRadius + 1, left: cornerRadius + 1, bottom: cornerRadius + 1, right: cornerRadius + 1)
    img.resizingMode = .stretch
    return img
}

private func makeSpecularGlassContainer(cornerRadius: CGFloat) -> (
    visual: NSVisualEffectView,
    contentHost: NSView,
    tintLayer: CALayer,
    rimGradient: CAGradientLayer,
    rimMask: CAShapeLayer
) {
    let visual = NSVisualEffectView()
    visual.material = .hudWindow
    visual.blendingMode = .behindWindow
    visual.state = .active
    visual.appearance = NSAppearance(named: .darkAqua)
    visual.maskImage = makeRoundedMaskImage(cornerRadius: cornerRadius)

    let contentHost = NSView()
    contentHost.wantsLayer = true
    contentHost.layer?.cornerRadius = cornerRadius
    contentHost.layer?.cornerCurve = .continuous
    contentHost.layer?.masksToBounds = true
    contentHost.autoresizingMask = [.width, .height]
    visual.addSubview(contentHost)

    let tintLayer = CALayer()
    tintLayer.backgroundColor = NSColor(srgbRed: 0.06, green: 0.08, blue: 0.13, alpha: 0.28).cgColor
    tintLayer.zPosition = -1
    contentHost.layer?.addSublayer(tintLayer)

    let rimGradient = CAGradientLayer()
    rimGradient.colors = [
        NSColor.white.withAlphaComponent(0.32).cgColor,
        NSColor.white.withAlphaComponent(0.11).cgColor,
        NSColor.white.withAlphaComponent(0.06).cgColor
    ]
    rimGradient.locations = [0.0, 0.45, 1.0]
    rimGradient.startPoint = CGPoint(x: 0.5, y: 1.0)
    rimGradient.endPoint = CGPoint(x: 0.5, y: 0.0)
    rimGradient.zPosition = 20

    let rimMask = CAShapeLayer()
    rimMask.fillColor = NSColor.clear.cgColor
    rimMask.strokeColor = NSColor.white.cgColor
    rimMask.lineWidth = 1.5
    rimGradient.mask = rimMask
    contentHost.layer?.addSublayer(rimGradient)

    return (visual, contentHost, tintLayer, rimGradient, rimMask)
}

private func makeConfiguredPanel(
    rect: NSRect,
    level: NSWindow.Level,
    hasShadow: Bool,
    allowCapture: Bool
) -> NSPanel {
    let panel = NSPanel(
        contentRect: rect,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = hasShadow
    panel.ignoresMouseEvents = true
    panel.level = level
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.sharingType = allowCapture ? .readOnly : .none
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    return panel
}

// MARK: - Top Frosted Dynamic Pill Panel

final class StatusPillPanel {
    let panel: NSPanel
    let visual: NSVisualEffectView
    let contentHost: NSView
    private let tintLayer: CALayer
    private let rimGradient: CAGradientLayer
    private let rimMask: CAShapeLayer

    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let sepLabel = NSTextField(labelWithString: "·")
    private let detailLabel = NSTextField(labelWithString: "")
    private let pulseDot = CALayer()

    private let pillHeight: CGFloat = 38
    private var fadeWork: DispatchWorkItem?
    private var isShown = false

    init(level: NSWindow.Level, allowCapture: Bool) {
        panel = makeConfiguredPanel(
            rect: NSRect(x: 0, y: 0, width: 220, height: 38),
            level: level,
            hasShadow: true,
            allowCapture: allowCapture
        )
        panel.alphaValue = 0.0

        let glass = makeSpecularGlassContainer(cornerRadius: 19)
        visual = glass.visual
        contentHost = glass.contentHost
        tintLayer = glass.tintLayer
        rimGradient = glass.rimGradient
        rimMask = glass.rimMask

        let initialBounds = NSRect(x: 0, y: 0, width: 220, height: 38)
        visual.frame = initialBounds
        visual.autoresizingMask = [.width, .height]
        contentHost.frame = initialBounds

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 11
        iconBadge.layer?.cornerCurve = .continuous
        iconBadge.layer?.borderWidth = 0.75

        iconView.imageScaling = .scaleProportionallyDown
        iconView.frame = NSRect(x: 4, y: 4, width: 14, height: 14)
        iconBadge.addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.96)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.allowsDefaultTighteningForTruncation = true

        sepLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        sepLabel.textColor = NSColor.white.withAlphaComponent(0.36)
        sepLabel.maximumNumberOfLines = 1

        detailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.74)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.allowsDefaultTighteningForTruncation = true

        pulseDot.cornerRadius = 3.0
        pulseDot.frame = CGRect(x: 0, y: 0, width: 6, height: 6)
        pulseDot.zPosition = 10

        contentHost.addSubview(iconBadge)
        contentHost.addSubview(titleLabel)
        contentHost.addSubview(sepLabel)
        contentHost.addSubview(detailLabel)
        contentHost.layer?.addSublayer(pulseDot)

        panel.contentView = visual
    }

    func configureLayoutOnly(
        title: String,
        detail: String?,
        action: String?,
        event: String,
        status: String,
        visibleFrame: NSRect
    ) -> NSRect {
        let accent = accentColor(for: action, status: status)
        let symbol = sfSymbolName(for: action, event: event, status: status)
        let cleanTitle = stripLeadingEmoji(title)
        let cleanDetail = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetail = !cleanDetail.isEmpty

        iconBadge.layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor
        iconBadge.layer?.borderColor = accent.withAlphaComponent(0.32).cgColor
        let symWeight: NSFont.Weight = (symbol == "checkmark") ? .bold : .semibold
        iconView.image = makeSymbolImage(named: symbol, pointSize: 12.0, weight: symWeight)
        iconView.contentTintColor = accent

        titleLabel.stringValue = cleanTitle
        detailLabel.stringValue = cleanDetail
        sepLabel.isHidden = !hasDetail
        detailLabel.isHidden = !hasDetail

        pulseDot.backgroundColor = accent.cgColor
        pulseDot.opacity = 1.0

        titleLabel.sizeToFit()
        sepLabel.sizeToFit()
        detailLabel.sizeToFit()

        let titleSize = titleLabel.frame.size
        let sepSize = sepLabel.frame.size
        let detailSize = hasDetail ? detailLabel.frame.size : .zero

        let leftPad: CGFloat = 8
        let badgeSize: CGFloat = 22
        let iconGap: CGFloat = 8
        let sepGap: CGFloat = 6
        let rightGap: CGFloat = 10
        let dotSize: CGFloat = 6
        let rightPad: CGFloat = 13

        let maxAllowedWidth = max(240, visibleFrame.width - 48)
        let detailBlockW = hasDetail ? (sepGap + sepSize.width + sepGap + detailSize.width) : 0
        let rawWidth = leftPad + badgeSize + iconGap + titleSize.width + detailBlockW + rightGap + dotSize + rightPad
        let pillWidth = min(max(rawWidth, 136), maxAllowedWidth)

        let fixedChrome = leftPad + badgeSize + iconGap + rightGap + dotSize + rightPad
        let availText = max(60, pillWidth - fixedChrome)
        let titleW = min(titleSize.width, availText)
        let remaining = max(0, availText - titleW - (hasDetail ? (sepGap * 2 + sepSize.width) : 0))
        let detailW = hasDetail ? min(detailSize.width, remaining) : 0
        let showDetailNow = hasDetail && detailW > 12

        let targetX = round(visibleFrame.midX - pillWidth / 2)
        let targetY = round(visibleFrame.maxY - pillHeight - 10)
        let targetFrame = NSRect(x: targetX, y: targetY, width: pillWidth, height: pillHeight)

        let bounds = NSRect(x: 0, y: 0, width: pillWidth, height: pillHeight)
        visual.frame = bounds
        contentHost.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = bounds
        rimGradient.frame = bounds
        rimMask.frame = bounds
        rimMask.path = CGPath(roundedRect: bounds, cornerWidth: 19, cornerHeight: 19, transform: nil)
        pulseDot.frame = CGRect(
            x: pillWidth - rightPad - dotSize,
            y: round((pillHeight - dotSize) / 2),
            width: dotSize,
            height: dotSize
        )
        CATransaction.commit()

        iconBadge.frame = NSRect(x: leftPad, y: round((pillHeight - badgeSize) / 2), width: badgeSize, height: badgeSize)
        iconView.frame = NSRect(x: 4, y: 4, width: 14, height: 14)

        let textX = leftPad + badgeSize + iconGap
        titleLabel.frame = NSRect(
            x: textX,
            y: round((pillHeight - titleSize.height) / 2),
            width: titleW,
            height: titleSize.height
        )
        if showDetailNow {
            sepLabel.isHidden = false
            detailLabel.isHidden = false
            let sepX = textX + titleW + sepGap
            sepLabel.frame = NSRect(
                x: sepX,
                y: round((pillHeight - sepSize.height) / 2),
                width: sepSize.width,
                height: sepSize.height
            )
            detailLabel.frame = NSRect(
                x: sepX + sepSize.width + sepGap,
                y: round((pillHeight - detailSize.height) / 2),
                width: detailW,
                height: detailSize.height
            )
        } else {
            sepLabel.isHidden = true
            detailLabel.isHidden = true
        }

        return targetFrame
    }

    func show(
        title: String,
        detail: String?,
        action: String?,
        event: String,
        status: String,
        visibleFrame: NSRect
    ) {
        fadeWork?.cancel()
        fadeWork = nil

        let targetFrame = configureLayoutOnly(
            title: title,
            detail: detail,
            action: action,
            event: event,
            status: status,
            visibleFrame: visibleFrame
        )

        pulseDot.removeAnimation(forKey: "dotPulse")
        if status == "active" && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 0.45
            anim.toValue = 1.0
            anim.duration = 0.9
            anim.autoreverses = true
            anim.repeatCount = .infinity
            pulseDot.add(anim, forKey: "dotPulse")
        }

        if isShown && panel.alphaValue > 0.05 {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.setFrame(targetFrame, display: true)
                panel.alphaValue = 1.0
                panel.invalidateShadow()
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetFrame, display: true)
                    panel.animator().alphaValue = 1.0
                } completionHandler: { [weak self] in
                    self?.panel.invalidateShadow()
                }
            }
        } else {
            isShown = true
            let startFrame = NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y + 6, width: targetFrame.width, height: targetFrame.height)
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.setFrame(targetFrame, display: true)
                panel.alphaValue = 1.0
                panel.invalidateShadow()
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetFrame, display: true)
                    panel.animator().alphaValue = 1.0
                } completionHandler: { [weak self] in
                    self?.panel.invalidateShadow()
                }
            }
        }
    }

    func fadeOut() {
        guard isShown else { return }
        fadeWork?.cancel()
        pulseDot.removeAnimation(forKey: "dotPulse")

        let currentFrame = panel.frame
        let exitFrame = NSRect(x: currentFrame.origin.x, y: currentFrame.origin.y + 4, width: currentFrame.width, height: currentFrame.height)

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            isShown = false
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.28
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0.0
            panel.animator().setFrame(exitFrame, display: true)
        } completionHandler: { [weak self] in
            guard let self = self else { return }
            if self.panel.alphaValue < 0.05 {
                self.panel.orderOut(nil)
                self.isShown = false
            }
        }
    }

    func hideImmediatelyForCapture() {
        panel.alphaValue = 0.0
        panel.orderOut(nil)
    }

    func restoreAfterCapture() {
        if isShown {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }
}

// MARK: - Bottom Frosted Toast / Keycap Panel

final class BottomToastPanel {
    let panel: NSPanel
    let visual: NSVisualEffectView
    let contentHost: NSView
    private let tintLayer: CALayer
    private let rimGradient: CAGradientLayer
    private let rimMask: CAShapeLayer

    private let keycapsStack = NSStackView()
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let toastLabel = NSTextField(labelWithString: "")

    private var hideWork: DispatchWorkItem?
    private var isShown = false

    init(level: NSWindow.Level, allowCapture: Bool) {
        panel = makeConfiguredPanel(
            rect: NSRect(x: 0, y: 0, width: 180, height: 42),
            level: level,
            hasShadow: true,
            allowCapture: allowCapture
        )
        panel.alphaValue = 0.0

        let glass = makeSpecularGlassContainer(cornerRadius: 15)
        visual = glass.visual
        contentHost = glass.contentHost
        tintLayer = glass.tintLayer
        rimGradient = glass.rimGradient
        rimMask = glass.rimMask

        let initialBounds = NSRect(x: 0, y: 0, width: 180, height: 42)
        visual.frame = initialBounds
        visual.autoresizingMask = [.width, .height]
        contentHost.frame = initialBounds

        keycapsStack.orientation = .horizontal
        keycapsStack.alignment = .centerY
        keycapsStack.spacing = 6

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 10
        iconBadge.layer?.cornerCurve = .continuous
        iconBadge.layer?.borderWidth = 0.75

        iconView.imageScaling = .scaleProportionallyDown
        iconView.frame = NSRect(x: 3.5, y: 3.5, width: 13, height: 13)
        iconBadge.addSubview(iconView)

        toastLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        toastLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        toastLabel.lineBreakMode = .byTruncatingTail
        toastLabel.maximumNumberOfLines = 1
        toastLabel.allowsDefaultTighteningForTruncation = true

        contentHost.addSubview(keycapsStack)
        contentHost.addSubview(iconBadge)
        contentHost.addSubview(toastLabel)
        panel.contentView = visual
    }

    private func makeKeycapBadge(_ text: String) -> NSView {
        let capView = NSView()
        capView.wantsLayer = true
        capView.layer?.cornerRadius = 8
        capView.layer?.cornerCurve = .continuous
        capView.layer?.borderWidth = 0.75
        capView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor

        let grad = CAGradientLayer()
        grad.colors = [
            NSColor.white.withAlphaComponent(0.20).cgColor,
            NSColor.white.withAlphaComponent(0.08).cgColor
        ]
        grad.startPoint = CGPoint(x: 0.5, y: 1.0)
        grad.endPoint = CGPoint(x: 0.5, y: 0.0)
        grad.cornerRadius = 8
        grad.cornerCurve = .continuous

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.96)
        label.alignment = .center
        label.maximumNumberOfLines = 1
        label.sizeToFit()

        let w = max(30, ceil(label.frame.width) + 16)
        let h: CGFloat = 30
        capView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            capView.widthAnchor.constraint(equalToConstant: w),
            capView.heightAnchor.constraint(equalToConstant: h)
        ])

        grad.frame = CGRect(x: 0, y: 0, width: w, height: h)
        capView.layer?.addSublayer(grad)

        label.frame = NSRect(x: 0, y: round((h - label.frame.height) / 2), width: w, height: label.frame.height)
        capView.addSubview(label)
        return capView
    }

    func configureLayoutOnly(keycaps: [String]?, text: String?, action: String?, visibleFrame: NSRect) -> NSRect? {
        for v in keycapsStack.arrangedSubviews {
            keycapsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let caps = keycaps ?? []
        let toastHeight: CGFloat
        let toastWidth: CGFloat

        if !caps.isEmpty {
            toastHeight = 44
            keycapsStack.isHidden = false
            iconBadge.isHidden = true
            toastLabel.isHidden = true
            for cap in caps {
                keycapsStack.addArrangedSubview(makeKeycapBadge(cap))
            }
            keycapsStack.layoutSubtreeIfNeeded()
            let fitting = keycapsStack.fittingSize
            toastWidth = min(max(fitting.width + 24, 68), visibleFrame.width - 48)
            keycapsStack.frame = NSRect(
                x: round((toastWidth - fitting.width) / 2),
                y: round((toastHeight - fitting.height) / 2),
                width: fitting.width,
                height: fitting.height
            )
        } else if let rawText = text, !rawText.isEmpty {
            toastHeight = 40
            let cleanText = stripLeadingEmoji(rawText)
            keycapsStack.isHidden = true
            iconBadge.isHidden = false
            toastLabel.isHidden = false

            let accent = accentColor(for: action, status: "active")
            let sym = sfSymbolName(for: action, event: "action", status: "active")
            iconBadge.layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor
            iconBadge.layer?.borderColor = accent.withAlphaComponent(0.30).cgColor
            iconView.image = makeSymbolImage(named: sym, pointSize: 11.5, weight: .semibold)
            iconView.contentTintColor = accent

            toastLabel.stringValue = cleanText
            toastLabel.sizeToFit()
            let maxTextW = max(140, visibleFrame.width - 108)
            let labelW = min(toastLabel.frame.width, maxTextW)

            let leftPad: CGFloat = 10
            let badgeSize: CGFloat = 20
            let gap: CGFloat = 8
            let rightPad: CGFloat = 15
            toastWidth = min(max(leftPad + badgeSize + gap + labelW + rightPad, 110), visibleFrame.width - 48)

            iconBadge.frame = NSRect(x: leftPad, y: round((toastHeight - badgeSize) / 2), width: badgeSize, height: badgeSize)
            iconView.frame = NSRect(x: 3.5, y: 3.5, width: 13, height: 13)
            toastLabel.frame = NSRect(
                x: leftPad + badgeSize + gap,
                y: round((toastHeight - toastLabel.frame.height) / 2),
                width: labelW,
                height: toastLabel.frame.height
            )
        } else {
            return nil
        }

        let targetX = round(visibleFrame.midX - toastWidth / 2)
        let targetY = round(visibleFrame.minY + 26)
        let targetFrame = NSRect(x: targetX, y: targetY, width: toastWidth, height: toastHeight)

        let bounds = NSRect(x: 0, y: 0, width: toastWidth, height: toastHeight)
        visual.frame = bounds
        contentHost.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = bounds
        rimGradient.frame = bounds
        rimMask.frame = bounds
        rimMask.path = CGPath(roundedRect: bounds, cornerWidth: 15, cornerHeight: 15, transform: nil)
        CATransaction.commit()

        return targetFrame
    }

    func show(keycaps: [String]?, text: String?, action: String?, visibleFrame: NSRect) {
        hideWork?.cancel()

        guard let targetFrame = configureLayoutOnly(keycaps: keycaps, text: text, action: action, visibleFrame: visibleFrame) else {
            return
        }

        let wasShown = isShown
        isShown = true
        if !wasShown {
            panel.setFrame(NSRect(x: targetFrame.origin.x, y: targetFrame.origin.y - 6, width: targetFrame.width, height: targetFrame.height), display: false)
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
        } else {
            panel.orderFrontRegardless()
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 1.0
            panel.invalidateShadow()
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
                panel.animator().alphaValue = 1.0
            } completionHandler: { [weak self] in
                self?.panel.invalidateShadow()
            }
        }

        let work = DispatchWorkItem { [weak self] in
            self?.fadeOut()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.45, execute: work)
    }

    func fadeOut() {
        guard isShown else { return }
        hideWork?.cancel()
        hideWork = nil

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            isShown = false
            return
        }

        let exitFrame = NSRect(x: panel.frame.origin.x, y: panel.frame.origin.y - 4, width: panel.frame.width, height: panel.frame.height)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0.0
            panel.animator().setFrame(exitFrame, display: true)
        } completionHandler: { [weak self] in
            guard let self = self else { return }
            if self.panel.alphaValue < 0.05 {
                self.panel.orderOut(nil)
                self.isShown = false
            }
        }
    }

    func hideImmediatelyForCapture() {
        panel.alphaValue = 0.0
        panel.orderOut(nil)
    }

    func restoreAfterCapture() {
        if isShown {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }
}

// MARK: - Ambient Edge & Pointer Effects View (Zero-Shadow GPU Optimized)

final class FxOverlayView: NSView {
    private let rimContainer = CALayer()
    private let glowGradient = CAGradientLayer()
    private let glowMask = CAShapeLayer()
    private let rimGradient = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private let fxContainer = CALayer()

    private let maxActiveFx = 12

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.shouldRasterize = false
        setupAmbientRim()
        setupFxContainer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateRimGeometry()
        fxContainer.frame = bounds
    }

    private func setupAmbientRim() {
        rimContainer.opacity = 0.0
        rimContainer.shouldRasterize = false

        glowGradient.startPoint = CGPoint(x: 0.0, y: 1.0)
        glowGradient.endPoint = CGPoint(x: 1.0, y: 0.0)
        glowGradient.opacity = 0.14

        glowMask.fillColor = NSColor.clear.cgColor
        glowMask.strokeColor = NSColor.white.cgColor
        glowMask.lineWidth = 4.5
        glowGradient.mask = glowMask

        rimGradient.startPoint = CGPoint(x: 0.0, y: 1.0)
        rimGradient.endPoint = CGPoint(x: 1.0, y: 0.0)
        rimGradient.opacity = 0.72

        rimMask.fillColor = NSColor.clear.cgColor
        rimMask.strokeColor = NSColor.white.cgColor
        rimMask.lineWidth = 1.5
        rimGradient.mask = rimMask

        rimContainer.addSublayer(glowGradient)
        rimContainer.addSublayer(rimGradient)
        layer?.addSublayer(rimContainer)

        applyRimPalette(status: "active")
        updateRimGeometry()
    }

    private func updateRimGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimContainer.frame = bounds
        glowGradient.frame = bounds
        rimGradient.frame = bounds

        let insetRect = bounds.insetBy(dx: 1.0, dy: 1.0)
        if insetRect.width > 24 && insetRect.height > 24 {
            let path = CGPath(roundedRect: insetRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
            glowMask.frame = bounds
            glowMask.path = path
            rimMask.frame = bounds
            rimMask.path = path
        }
        CATransaction.commit()
    }

    private func applyRimPalette(status: String) {
        let colors: [CGColor]
        switch status {
        case "done":
            colors = [
                NSColor.hudEmerald.cgColor,
                NSColor.hex(0x10B981).cgColor,
                NSColor.hex(0x6EE7B7).cgColor,
                NSColor.hudEmerald.cgColor
            ]
        case "warning", "error":
            colors = [
                NSColor.hudAmber.cgColor,
                NSColor.hex(0xF59E0B).cgColor,
                NSColor.hex(0xFDE68A).cgColor,
                NSColor.hudAmber.cgColor
            ]
        default:
            colors = [
                NSColor.hudSky.cgColor,
                NSColor.hudIndigo.cgColor,
                NSColor.hudViolet.cgColor,
                NSColor.hex(0x60A5FA).cgColor
            ]
        }
        glowGradient.colors = colors
        rimGradient.colors = colors
    }

    private func setupFxContainer() {
        fxContainer.frame = bounds
        fxContainer.masksToBounds = false
        layer?.addSublayer(fxContainer)
    }

    func setActiveRim(status: String, pulse: Bool) {
        rimContainer.removeAnimation(forKey: "pulse")
        rimContainer.removeAnimation(forKey: "flash")
        applyRimPalette(status: status)
        rimContainer.opacity = 0.65

        if pulse && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 0.38
            anim.toValue = 0.72
            anim.duration = 2.6
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            rimContainer.add(anim, forKey: "pulse")
        }
    }

    func playCaptureFlash() {
        rimContainer.removeAnimation(forKey: "pulse")
        rimContainer.removeAnimation(forKey: "flash")
        let whiteSky = [
            NSColor.white.withAlphaComponent(0.95).cgColor,
            NSColor.hudMist.cgColor,
            NSColor.white.withAlphaComponent(0.95).cgColor,
            NSColor.hudSky.cgColor
        ]
        glowGradient.colors = whiteSky
        rimGradient.colors = whiteSky
        rimContainer.opacity = 1.0

        let flash = CABasicAnimation(keyPath: "opacity")
        flash.fromValue = 1.0
        flash.toValue = 0.45
        flash.duration = 0.28
        flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
        rimContainer.add(flash, forKey: "flash")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            self?.setActiveRim(status: "active", pulse: true)
        }
    }

    func fadeOutRim() {
        rimContainer.removeAnimation(forKey: "pulse")
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.30)
        rimContainer.opacity = 0.0
        CATransaction.commit()
    }

    private func enforceFxCap() {
        while (fxContainer.sublayers?.count ?? 0) >= maxActiveFx {
            fxContainer.sublayers?.first?.removeFromSuperlayer()
        }
    }

    func showPointEffect(at point: CGPoint, action: String) {
        enforceFxCap()
        let color = accentColor(for: action, status: "active")

        let container = CALayer()
        container.frame = bounds
        fxContainer.addSublayer(container)

        let smoothEase = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)

        let droplet = CAShapeLayer()
        let dropSize: CGFloat = 8
        droplet.frame = CGRect(x: point.x - dropSize / 2, y: point.y - dropSize / 2, width: dropSize, height: dropSize)
        droplet.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: dropSize, height: dropSize)), transform: nil)
        droplet.fillColor = color.withAlphaComponent(0.92).cgColor
        container.addSublayer(droplet)

        let dropScale = CABasicAnimation(keyPath: "transform.scale")
        dropScale.fromValue = 0.35
        dropScale.toValue = 1.25
        dropScale.duration = 0.36
        dropScale.timingFunction = smoothEase
        dropScale.fillMode = .forwards
        dropScale.isRemovedOnCompletion = false

        let dropFade = CABasicAnimation(keyPath: "opacity")
        dropFade.fromValue = 0.95
        dropFade.toValue = 0.0
        dropFade.duration = 0.42
        dropFade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dropFade.fillMode = .forwards
        dropFade.isRemovedOnCompletion = false

        droplet.add(dropScale, forKey: "scale")
        droplet.add(dropFade, forKey: "fade")

        let ringCount = (action == "move") ? 1 : 2
        for idx in 0..<ringCount {
            let ring = CAShapeLayer()
            let size: CGFloat = 16
            ring.frame = CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size)
            ring.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: size, height: size)), transform: nil)
            ring.fillColor = (idx == 0 ? color.withAlphaComponent(0.11) : NSColor.clear).cgColor
            ring.strokeColor = color.withAlphaComponent(idx == 0 ? 0.85 : 0.58).cgColor
            ring.lineWidth = (idx == 0) ? 1.6 : 1.1
            container.addSublayer(ring)

            let delay = CFTimeInterval(idx) * (action == "double_click" ? 0.13 : 0.10)
            let targetScale: CGFloat = (action == "move") ? 2.4 : (idx == 0 ? 3.4 : 4.5)

            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.45
            scale.toValue = targetScale
            scale.duration = 0.58
            scale.beginTime = CACurrentMediaTime() + delay
            scale.timingFunction = smoothEase
            scale.fillMode = .forwards
            scale.isRemovedOnCompletion = false

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.92
            fade.toValue = 0.0
            fade.duration = 0.58
            fade.beginTime = CACurrentMediaTime() + delay
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false

            ring.add(scale, forKey: "scale")
            ring.add(fade, forKey: "fade")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.78) {
            container.removeFromSuperlayer()
        }
    }

    func showDragEffect(from start: CGPoint, to end: CGPoint) {
        enforceFxCap()
        let container = CALayer()
        container.frame = bounds
        fxContainer.addSublayer(container)

        let dx = end.x - start.x
        let dy = end.y - start.y
        let angle = atan2(dy, dx)

        let linePath = CGMutablePath()
        linePath.move(to: start)
        linePath.addLine(to: end)

        let glowLine = CAShapeLayer()
        glowLine.path = linePath
        glowLine.strokeColor = NSColor.hudSky.withAlphaComponent(0.18).cgColor
        glowLine.lineWidth = 6.0
        glowLine.lineCap = .round
        container.addSublayer(glowLine)

        let line = CAShapeLayer()
        line.path = linePath
        line.strokeColor = NSColor.hudSky.withAlphaComponent(0.88).cgColor
        line.lineWidth = 2.0
        line.lineCap = .round
        container.addSublayer(line)

        let strokeAnim = CABasicAnimation(keyPath: "strokeEnd")
        strokeAnim.fromValue = 0.0
        strokeAnim.toValue = 1.0
        strokeAnim.duration = 0.26
        strokeAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        glowLine.add(strokeAnim, forKey: "strokeEnd")
        line.add(strokeAnim, forKey: "strokeEnd")

        let startDot = CAShapeLayer()
        startDot.path = CGPath(ellipseIn: CGRect(x: start.x - 3.5, y: start.y - 3.5, width: 7, height: 7), transform: nil)
        startDot.fillColor = NSColor.hudSky.withAlphaComponent(0.9).cgColor
        container.addSublayer(startDot)

        let arrowLen: CGFloat = 11
        let spread: CGFloat = 0.52
        let p1 = CGPoint(x: end.x - arrowLen * cos(angle - spread), y: end.y - arrowLen * sin(angle - spread))
        let p2 = CGPoint(x: end.x - arrowLen * cos(angle + spread), y: end.y - arrowLen * sin(angle + spread))
        let chevronPath = CGMutablePath()
        chevronPath.move(to: p1)
        chevronPath.addLine(to: end)
        chevronPath.addLine(to: p2)

        let arrow = CAShapeLayer()
        arrow.path = chevronPath
        arrow.fillColor = NSColor.clear.cgColor
        arrow.strokeColor = NSColor.hudIndigo.withAlphaComponent(0.95).cgColor
        arrow.lineWidth = 2.2
        arrow.lineCap = .round
        arrow.lineJoin = .round
        container.addSublayer(arrow)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.beginTime = CACurrentMediaTime() + 0.45
        fade.duration = 0.35
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        container.add(fade, forKey: "fade")

        showPointEffect(at: end, action: "click")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) {
            container.removeFromSuperlayer()
        }
    }

    func drawStaticSnapshotShowcase(clickAt: CGPoint, dragFrom: CGPoint, dragTo: CGPoint) {
        setActiveRim(status: "active", pulse: false)
        rimContainer.opacity = 0.72

        // Static mid-frame concentric ripple
        let color = NSColor.hudSky
        let droplet = CAShapeLayer()
        droplet.frame = CGRect(x: clickAt.x - 4, y: clickAt.y - 4, width: 8, height: 8)
        droplet.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 8, height: 8), transform: nil)
        droplet.fillColor = color.withAlphaComponent(0.95).cgColor
        fxContainer.addSublayer(droplet)

        for (r, fillA, strokeA, lw) in [(24.0, 0.12, 0.85, 1.6), (38.0, 0.0, 0.48, 1.1)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
            let ring = CAShapeLayer()
            ring.frame = CGRect(x: clickAt.x - r, y: clickAt.y - r, width: r * 2, height: r * 2)
            ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: r * 2, height: r * 2), transform: nil)
            ring.fillColor = (fillA > 0 ? color.withAlphaComponent(fillA) : NSColor.clear).cgColor
            ring.strokeColor = color.withAlphaComponent(strokeA).cgColor
            ring.lineWidth = lw
            fxContainer.addSublayer(ring)
        }

        // Static drag arrow
        let dx = dragTo.x - dragFrom.x
        let dy = dragTo.y - dragFrom.y
        let angle = atan2(dy, dx)
        let linePath = CGMutablePath()
        linePath.move(to: dragFrom)
        linePath.addLine(to: dragTo)

        let glowLine = CAShapeLayer()
        glowLine.path = linePath
        glowLine.strokeColor = NSColor.hudSky.withAlphaComponent(0.18).cgColor
        glowLine.lineWidth = 6.0
        glowLine.lineCap = .round
        fxContainer.addSublayer(glowLine)

        let line = CAShapeLayer()
        line.path = linePath
        line.strokeColor = NSColor.hudSky.withAlphaComponent(0.88).cgColor
        line.lineWidth = 2.0
        line.lineCap = .round
        fxContainer.addSublayer(line)

        let startDot = CAShapeLayer()
        startDot.path = CGPath(ellipseIn: CGRect(x: dragFrom.x - 3.5, y: dragFrom.y - 3.5, width: 7, height: 7), transform: nil)
        startDot.fillColor = NSColor.hudSky.withAlphaComponent(0.9).cgColor
        fxContainer.addSublayer(startDot)

        let arrowLen: CGFloat = 11
        let spread: CGFloat = 0.52
        let chevronPath = CGMutablePath()
        chevronPath.move(to: CGPoint(x: dragTo.x - arrowLen * cos(angle - spread), y: dragTo.y - arrowLen * sin(angle - spread)))
        chevronPath.addLine(to: dragTo)
        chevronPath.addLine(to: CGPoint(x: dragTo.x - arrowLen * cos(angle + spread), y: dragTo.y - arrowLen * sin(angle + spread)))
        let arrow = CAShapeLayer()
        arrow.path = chevronPath
        arrow.fillColor = NSColor.clear.cgColor
        arrow.strokeColor = NSColor.hudIndigo.withAlphaComponent(0.95).cgColor
        arrow.lineWidth = 2.2
        arrow.lineCap = .round
        arrow.lineJoin = .round
        fxContainer.addSublayer(arrow)
    }
}

// MARK: - Snapshot Renderer (Visual QA Only)

private func saveViewAsRetinaPNG(_ view: NSView, size: NSSize, cornerRadius: CGFloat?, to path: String, useCacheDisplay: Bool = true) {
    let scale = 2
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width) * scale,
        pixelsHigh: Int(size.height) * scale,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = size
    view.layoutSubtreeIfNeeded()

    if useCacheDisplay {
        view.cacheDisplay(in: NSRect(origin: .zero, size: size), to: rep)
    } else {
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            let cg = ctx.cgContext
            if let cr = cornerRadius {
                let clipPath = CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: cr, cornerHeight: cr, transform: nil)
                cg.addPath(clipPath)
                cg.clip()
            }
            view.layer?.render(in: cg)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
    }
}

private func runSnapshots(outDir: String) -> Int32 {
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let vf = NSRect(x: 0, y: 0, width: 1920, height: 1050)
    let lvl = NSWindow.Level(rawValue: 0)

    let pill = StatusPillPanel(level: lvl, allowCapture: false)
    let pillCases: [(String, String, String?, String?, String, String)] = [
        ("pill-click.png", "单击", "(1045, 856)", "click", "action", "active"),
        ("pill-hotkey.png", "快捷键", "⌘⇧K", "hotkey", "action", "active"),
        ("pill-paste.png", "安全粘贴", "Obsidian", "paste", "action", "active"),
        ("pill-done.png", "操控完成", "Obsidian", nil, "session_end", "done")
    ]
    for (fname, title, detail, action, ev, status) in pillCases {
        let rect = pill.configureLayoutOnly(title: title, detail: detail, action: action, event: ev, status: status, visibleFrame: vf)
        saveViewAsRetinaPNG(pill.contentHost, size: rect.size, cornerRadius: 19, to: "\(outDir)/\(fname)", useCacheDisplay: true)
    }

    let toast = BottomToastPanel(level: lvl, allowCapture: false)
    if let rect = toast.configureLayoutOnly(keycaps: ["⌘", "⇧", "K"], text: nil, action: "hotkey", visibleFrame: vf) {
        saveViewAsRetinaPNG(toast.contentHost, size: rect.size, cornerRadius: 15, to: "\(outDir)/toast-keycaps.png", useCacheDisplay: true)
    }
    if let rect = toast.configureLayoutOnly(keycaps: nil, text: "粘贴文本 · 18 字符", action: "paste", visibleFrame: vf) {
        saveViewAsRetinaPNG(toast.contentHost, size: rect.size, cornerRadius: 15, to: "\(outDir)/toast-paste.png", useCacheDisplay: true)
    }

    let fxSize = NSSize(width: 1920, height: 1080)
    let fxView = FxOverlayView(frame: NSRect(origin: .zero, size: fxSize))
    fxView.drawStaticSnapshotShowcase(
        clickAt: CGPoint(x: 1045, y: 224),
        dragFrom: CGPoint(x: 740, y: 510),
        dragTo: CGPoint(x: 1140, y: 610)
    )
    saveViewAsRetinaPNG(fxView, size: fxSize, cornerRadius: nil, to: "\(outDir)/fx-scene.png", useCacheDisplay: false)
    return 0
}

// MARK: - HUD Controller

final class HudController: NSObject {
    private let socketPath: String
    private let pidPath: String
    private let allowCapture: Bool
    private let decoder = JSONDecoder()
    private var recvBuffer = [UInt8](repeating: 0, count: 4096)

    private var fxScreens: [(screen: NSScreen, panel: NSPanel, view: FxOverlayView)] = []
    private var statusPill: StatusPillPanel?
    private var bottomToast: BottomToastPanel?

    private var sockFD: Int32 = -1
    private var readSource: DispatchSourceRead?

    private var autoHideTimer: DispatchWorkItem?
    private var idleExitTimer: DispatchWorkItem?
    private var captureRestoreTimer: DispatchWorkItem?
    private var sessionEndHideTimer: DispatchWorkItem?
    private var fxOrderOutTimer: DispatchWorkItem?

    private var isHiddenForCapture = false
    private var isFxVisible = false

    init(socketPath: String, pidPath: String, allowCapture: Bool) {
        self.socketPath = socketPath
        self.pidPath = pidPath
        self.allowCapture = allowCapture
        super.init()
    }

    func start() {
        rebuildPanels()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        setupSocket()
        writePidFile()
        resetIdleExitTimer()
    }

    @objc private func screensChanged() {
        rebuildPanels()
    }

    private func rebuildPanels() {
        for item in fxScreens {
            item.panel.orderOut(nil)
            item.panel.close()
        }
        fxScreens.removeAll()
        statusPill?.panel.orderOut(nil)
        statusPill?.panel.close()
        bottomToast?.panel.orderOut(nil)
        bottomToast?.panel.close()

        let windowLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        statusPill = StatusPillPanel(level: windowLevel, allowCapture: allowCapture)
        bottomToast = BottomToastPanel(level: windowLevel, allowCapture: allowCapture)

        for screen in NSScreen.screens {
            let panel = makeConfiguredPanel(
                rect: screen.frame,
                level: windowLevel,
                hasShadow: false,
                allowCapture: allowCapture
            )
            let view = FxOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
            panel.contentView = view
            panel.setFrame(screen.frame, display: true)
            fxScreens.append((screen, panel, view))
        }
        isFxVisible = false
    }

    private func ensureFxOrderedFront() {
        fxOrderOutTimer?.cancel()
        fxOrderOutTimer = nil
        guard !isHiddenForCapture else { return }
        if !isFxVisible {
            isFxVisible = true
            for item in fxScreens {
                item.panel.alphaValue = 1.0
                item.panel.orderFrontRegardless()
            }
        }
    }

    private func fadeOutAllChrome() {
        statusPill?.fadeOut()
        bottomToast?.fadeOut()
        for item in fxScreens {
            item.view.fadeOutRim()
        }
        fxOrderOutTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.isFxVisible = false
            for item in self.fxScreens {
                item.panel.orderOut(nil)
            }
        }
        fxOrderOutTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: work)
    }

    private func setupSocket() {
        let parent = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        unlink(socketPath)

        sockFD = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard sockFD >= 0 else {
            fputs("[mac-control-hud] Failed to create UNIX datagram socket\n", stderr)
            NSApp.terminate(nil)
            return
        }

        let flags = fcntl(sockFD, F_GETFL, 0)
        _ = fcntl(sockFD, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = socketPath.utf8CString
        guard bytes.count <= maxLen else {
            fputs("[mac-control-hud] Socket path too long\n", stderr)
            NSApp.terminate(nil)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            bytes.withUnsafeBytes { srcPtr in
                rawPtr.copyMemory(from: srcPtr)
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(sockFD, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            fputs("[mac-control-hud] Failed to bind socket at \(socketPath)\n", stderr)
            NSApp.terminate(nil)
            return
        }
        chmod(socketPath, 0o600)

        let source = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: .main)
        source.setEventHandler { [weak self] in
            self?.drainSocket()
        }
        source.resume()
        self.readSource = source
    }

    private func writePidFile() {
        let parent = (pidPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let pidStr = "\(getpid())\n"
        try? pidStr.write(toFile: pidPath, atomically: true, encoding: .utf8)
        chmod(pidPath, 0o600)
    }

    func cleanup() {
        readSource?.cancel()
        readSource = nil
        if sockFD >= 0 {
            close(sockFD)
            sockFD = -1
        }
        unlink(socketPath)
        unlink(pidPath)
    }

    private func drainSocket() {
        while true {
            let n = recv(sockFD, &recvBuffer, recvBuffer.count, 0)
            if n <= 0 { break }
            let data = Data(recvBuffer[0..<n])
            if let ev = try? decoder.decode(HudEvent.self, from: data) {
                handleEvent(ev)
            }
        }
    }

    private func primaryVisibleFrame() -> NSRect {
        return fxScreens.first?.screen.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func handleEvent(_ ev: HudEvent) {
        resetIdleExitTimer()

        switch ev.event {
        case "shutdown":
            cleanup()
            NSApp.terminate(nil)
            return

        case "capture_prepare":
            isHiddenForCapture = true
            captureRestoreTimer?.cancel()
            statusPill?.hideImmediatelyForCapture()
            bottomToast?.hideImmediatelyForCapture()
            for item in fxScreens {
                item.panel.alphaValue = 0.0
                item.panel.orderOut(nil)
            }
            CATransaction.flush()
            let restore = DispatchWorkItem { [weak self] in
                self?.restoreAfterCapture()
            }
            captureRestoreTimer = restore
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: restore)
            return

        case "capture_flash":
            restoreAfterCapture()
            ensureFxOrderedFront()
            sessionEndHideTimer?.cancel()
            scheduleAutoHide(seconds: 10.0)
            for item in fxScreens {
                item.view.playCaptureFlash()
            }
            statusPill?.show(
                title: ev.title ?? "已截屏",
                detail: ev.detail,
                action: nil,
                event: "capture_flash",
                status: ev.status ?? "active",
                visibleFrame: primaryVisibleFrame()
            )
            return

        case "session_end":
            restoreAfterCapture()
            ensureFxOrderedFront()
            autoHideTimer?.cancel()
            sessionEndHideTimer?.cancel()
            for item in fxScreens {
                item.view.setActiveRim(status: "done", pulse: false)
            }
            statusPill?.show(
                title: ev.title ?? "操控完成",
                detail: ev.detail,
                action: nil,
                event: "session_end",
                status: "done",
                visibleFrame: primaryVisibleFrame()
            )
            let endWork = DispatchWorkItem { [weak self] in
                self?.fadeOutAllChrome()
            }
            sessionEndHideTimer = endWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: endWork)
            return

        default:
            break
        }

        restoreAfterCapture()
        ensureFxOrderedFront()
        sessionEndHideTimer?.cancel()
        scheduleAutoHide(seconds: 10.0)

        let status = ev.status ?? "active"
        for item in fxScreens {
            item.view.setActiveRim(status: status, pulse: true)
        }
        statusPill?.show(
            title: ev.title ?? "Antigravity 操控中",
            detail: ev.detail,
            action: ev.action,
            event: ev.event,
            status: status,
            visibleFrame: primaryVisibleFrame()
        )
        if (ev.keycaps != nil && !(ev.keycaps?.isEmpty ?? true)) || (ev.toast != nil && !(ev.toast?.isEmpty ?? true)) {
            bottomToast?.show(
                keycaps: ev.keycaps,
                text: ev.toast,
                action: ev.action,
                visibleFrame: primaryVisibleFrame()
            )
        }

        let action = ev.action ?? ""
        if let x = ev.x, let y = ev.y {
            if (action == "drag" || action == "swipe"), let x2 = ev.x2, let y2 = ev.y2 {
                if let mappedStart = mapQuartzToOverlay(cgX: x, cgY: y),
                   let mappedEnd = mapQuartzToOverlay(cgX: x2, cgY: y2, preferredScreen: mappedStart.screen) {
                    mappedStart.view.showDragEffect(from: mappedStart.point, to: mappedEnd.point)
                }
            } else if let mapped = mapQuartzToOverlay(cgX: x, cgY: y) {
                mapped.view.showPointEffect(at: mapped.point, action: action)
            }
        }
    }

    private func restoreAfterCapture() {
        captureRestoreTimer?.cancel()
        captureRestoreTimer = nil
        if isHiddenForCapture {
            isHiddenForCapture = false
            statusPill?.restoreAfterCapture()
            bottomToast?.restoreAfterCapture()
            if isFxVisible {
                for item in fxScreens {
                    item.panel.alphaValue = 1.0
                    item.panel.orderFrontRegardless()
                }
            }
        }
    }

    private func mapQuartzToOverlay(
        cgX: Double,
        cgY: Double,
        preferredScreen: NSScreen? = nil
    ) -> (screen: NSScreen, view: FxOverlayView, point: CGPoint)? {
        guard !fxScreens.isEmpty else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let cocoaPt = CGPoint(x: cgX, y: primaryHeight - cgY)

        let target: (screen: NSScreen, panel: NSPanel, view: FxOverlayView)
        if let pref = preferredScreen, let match = fxScreens.first(where: { $0.screen == pref }) {
            target = match
        } else if let hit = fxScreens.first(where: { $0.screen.frame.contains(cocoaPt) }) {
            target = hit
        } else {
            target = fxScreens[0]
        }

        let localPt = CGPoint(
            x: cocoaPt.x - target.screen.frame.origin.x,
            y: cocoaPt.y - target.screen.frame.origin.y
        )
        return (target.screen, target.view, localPt)
    }

    private func scheduleAutoHide(seconds: TimeInterval) {
        autoHideTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.fadeOutAllChrome()
        }
        autoHideTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func resetIdleExitTimer() {
        idleExitTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.cleanup()
            NSApp.terminate(nil)
        }
        idleExitTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 180.0, execute: work)
    }
}

// MARK: - Entry Point

func parseArgs() -> (socket: String, pid: String, snapshotDir: String?) {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let cacheBase = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? "\(home)/.cache"
    let cacheDir = "\(cacheBase)/antigravity-mac-control"
    var sock = "\(cacheDir)/hud.sock"
    var pid = "\(cacheDir)/hud.pid"
    var snapshotDir: String? = nil

    let args = CommandLine.arguments
    var idx = 1
    while idx < args.count {
        if args[idx] == "--socket", idx + 1 < args.count {
            sock = args[idx + 1]
            idx += 2
        } else if args[idx] == "--pid", idx + 1 < args.count {
            pid = args[idx + 1]
            idx += 2
        } else if args[idx] == "--snapshot", idx + 1 < args.count {
            snapshotDir = args[idx + 1]
            idx += 2
        } else {
            idx += 1
        }
    }
    return (sock, pid, snapshotDir)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let cfg = parseArgs()
if let snapDir = cfg.snapshotDir {
    exit(runSnapshots(outDir: snapDir))
}

let allowCapture = ProcessInfo.processInfo.environment["MAC_CONTROL_HUD_ALLOW_CAPTURE"] == "1"
let controller = HudController(socketPath: cfg.socket, pidPath: cfg.pid, allowCapture: allowCapture)

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigIntSrc.setEventHandler {
    controller.cleanup()
    app.terminate(nil)
}
sigIntSrc.resume()

let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTermSrc.setEventHandler {
    controller.cleanup()
    app.terminate(nil)
}
sigTermSrc.resume()

controller.start()
app.run()
