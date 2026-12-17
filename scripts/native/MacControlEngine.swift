import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - JSON Helpers

private func jsonString(_ obj: Any) -> String {
    guard JSONSerialization.isValidJSONObject(obj),
          let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
          let s = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return s
}

private func parseJSONObject(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Cache, Activity & HUD Integration

private func macControlCacheDir() -> String {
    let base = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/.cache"
    return "\(base)/antigravity-mac-control"
}

private func macControlConfigFile() -> String {
    let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/.config"
    return "\(base)/antigravity-mac-control/hud.json"
}

private func resolveHudSocketPath() -> String {
    let cacheDir = macControlCacheDir()
    let direct = "\(cacheDir)/hud.sock"
    if direct.utf8.count < 100 { return direct }
    let tmpBase = NSTemporaryDirectory().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let shortDir = "/\(tmpBase)/ag-mc-\(getuid())"
    var st = stat()
    if lstat(shortDir, &st) == 0 {
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        let isLink = (st.st_mode & S_IFMT) == S_IFLNK
        if !isDir || isLink || st.st_uid != getuid() { return direct }
    }
    return "\(shortDir)/hud.sock"
}

private func markGuiActivity() {
    let dir = macControlCacheDir()
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    chmod(dir, 0o700)
    let path = "\(dir)/last-gui-activity"
    let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    if fd >= 0 {
        let stamp = String(format: "%.3f\n", Date().timeIntervalSince1970)
        _ = stamp.withCString { Darwin.write(fd, $0, strlen($0)) }
        close(fd)
        chmod(path, 0o600)
    }
}

private func readHudSettings() -> (enabled: Bool, mode: String) {
    let envEn = (ProcessInfo.processInfo.environment["MAC_CONTROL_HUD"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let envMode = (ProcessInfo.processInfo.environment["MAC_CONTROL_HUD_MODE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var enabled = true
    var mode = "full"
    if let data = FileManager.default.contents(atPath: macControlConfigFile()),
       let obj = parseJSONObject(data) {
        if let e = obj["enabled"] as? Bool { enabled = e }
        if let m = obj["mode"] as? String, m == "quiet" || m == "full" { mode = m }
    }
    if ["0", "false", "off", "no"].contains(envEn) { enabled = false }
    else if ["1", "true", "on", "yes"].contains(envEn) { enabled = true }
    if envMode == "quiet" || envMode == "full" { mode = envMode }
    return (enabled, mode)
}

private func emitHudEvent(_ rawEvent: [String: Any]) {
    let cfg = readHudSettings()
    guard cfg.enabled else { return }
    let sockPath = resolveHudSocketPath()
    guard FileManager.default.fileExists(atPath: sockPath) else { return }
    var ev = rawEvent
    if cfg.mode == "quiet", ev["quiet"] == nil {
        ev["quiet"] = true
    }
    guard let data = try? JSONSerialization.data(withJSONObject: ev), data.count <= 1400 else { return }
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let cstr = sockPath.utf8CString
    guard cstr.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        cstr.withUnsafeBytes { dst.copyMemory(from: $0) }
    }
    _ = data.withUnsafeBytes { buf in
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.sendto(fd, buf.baseAddress, buf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

// MARK: - Window & Process Helpers

struct WindowRecord {
    let windowId: Int
    let pid: Int32
    let app: String
    let title: String
    let bounds: CGRect
    let layer: Int
    let isOnScreen: Bool
}

private func listAppWindows(appFilter: String? = nil, onScreenOnly: Bool = true) -> [WindowRecord] {
    let opts: CGWindowListOption = onScreenOnly
        ? [.optionOnScreenOnly, .excludeDesktopElements]
        : [.excludeDesktopElements]
    let raw = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] ?? []
    let needle = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    var out: [WindowRecord] = []
    out.reserveCapacity(raw.count)
    for item in raw {
        let wid = (item[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
        let pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
        let owner = (item[kCGWindowOwnerName as String] as? String) ?? ""
        let title = (item[kCGWindowName as String] as? String) ?? ""
        let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        let onScr = (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
        if wid <= 0 || pid <= 0 || owner.isEmpty { continue }
        if layer != 0 { continue }
        var rect = CGRect.zero
        if let bDict = item[kCGWindowBounds as String] as? [String: Any] {
            let x = (bDict["X"] as? NSNumber)?.doubleValue ?? 0
            let y = (bDict["Y"] as? NSNumber)?.doubleValue ?? 0
            let w = (bDict["Width"] as? NSNumber)?.doubleValue ?? 0
            let h = (bDict["Height"] as? NSNumber)?.doubleValue ?? 0
            rect = CGRect(x: x, y: y, width: w, height: h)
        }
        if rect.width <= 1 || rect.height <= 1 { continue }
        if !needle.isEmpty && !owner.lowercased().contains(needle) && !title.lowercased().contains(needle) {
            continue
        }
        out.append(WindowRecord(windowId: wid, pid: pid, app: owner, title: title, bounds: rect, layer: layer, isOnScreen: onScr))
    }
    return out
}

private func resolveRunningPid(appName: String?, explicitPid: Int32?) -> (pid: Int32, app: String)? {
    if let p = explicitPid, p > 0 {
        let running = NSRunningApplication(processIdentifier: p)
        return (p, running?.localizedName ?? "pid:\(p)")
    }
    guard let raw = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return nil
    }
    let needle = raw.lowercased()
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited || $0.localizedName != nil }
    if let exact = apps.first(where: { ($0.localizedName ?? "").lowercased() == needle || ($0.bundleIdentifier ?? "").lowercased() == needle }) {
        return (exact.processIdentifier, exact.localizedName ?? raw)
    }
    if let partial = apps.first(where: { ($0.localizedName ?? "").lowercased().contains(needle) || ($0.bundleIdentifier ?? "").lowercased().contains(needle) }) {
        return (partial.processIdentifier, partial.localizedName ?? raw)
    }
    let wins = listAppWindows(appFilter: raw, onScreenOnly: false)
    if let w = wins.first {
        return (w.pid, w.app)
    }
    return nil
}

private func resolveWindowRecord(appName: String?, windowId: Int?, pid: Int32?) -> WindowRecord? {
    let all = listAppWindows(appFilter: nil, onScreenOnly: false)
    if let wid = windowId, wid > 0 {
        if let found = all.first(where: { $0.windowId == wid }) { return found }
    }
    if let p = pid, p > 0 {
        let matches = all.filter { $0.pid == p }
        if let on = matches.first(where: { $0.isOnScreen }) { return on }
        if let any = matches.first { return any }
    }
    if let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
        let needle = app.lowercased()
        let matches = all.filter { $0.app.lowercased() == needle || $0.app.lowercased().contains(needle) }
        if let on = matches.first(where: { $0.isOnScreen }) { return on }
        if let any = matches.first { return any }
    }
    return nil
}

// MARK: - Capture Engine (ScreenCaptureKit + screencapture fallback)

private func encodeCGImage(_ image: CGImage, format: String, quality: Double) -> Data? {
    let uti = (format == "png") ? UTType.png.identifier : UTType.jpeg.identifier
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else { return nil }
    let props: CFDictionary = (format == "png")
        ? ([:] as CFDictionary)
        : ([kCGImageDestinationLossyCompressionQuality: max(0.1, min(1.0, quality))] as CFDictionary)
    CGImageDestinationAddImage(dest, image, props)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

private func displayInfoForIndex(_ index: Int) -> (displayID: CGDirectDisplayID, bounds: CGRect, scale: Double)? {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return nil }
    let idx = max(1, min(Int(count), index)) - 1
    let did = ids[idx]
    let b = CGDisplayBounds(did)
    var scale = 1.0
    if let mode = CGDisplayCopyDisplayMode(did), b.width > 0 {
        scale = Double(mode.pixelWidth) / Double(b.width)
    }
    return (did, b, scale)
}

@available(macOS 14.0, *)
private final class CaptureBox: @unchecked Sendable {
    var data: Data?
    var pixelW = 0
    var pixelH = 0
    var logicalW = 0
    var logicalH = 0
    var errorMsg: String?
}

@available(macOS 14.0, *)
private func captureViaScreenCaptureKit(windowId: Int?, displayIndex: Int, format: String, quality: Double, scale: Double) -> (data: Data, pw: Int, ph: Int, lw: Int, lh: Int)? {
    let box = CaptureBox()
    let sem = DispatchSemaphore(value: 0)
    Task {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let filter: SCContentFilter
            let cfg = SCStreamConfiguration()
            cfg.showsCursor = false
            let lw: Int
            let lh: Int
            if let wid = windowId {
                guard let win = content.windows.first(where: { Int($0.windowID) == wid }) else {
                    box.errorMsg = "SCWindow not found for windowId \(wid)"
                    sem.signal()
                    return
                }
                filter = SCContentFilter(desktopIndependentWindow: win)
                lw = max(1, Int(round(win.frame.width)))
                lh = max(1, Int(round(win.frame.height)))
                let effScale = max(0.5, min(2.0, scale))
                cfg.width = max(1, Int(round(Double(lw) * effScale)))
                cfg.height = max(1, Int(round(Double(lh) * effScale)))
            } else {
                let dInfo = displayInfoForIndex(displayIndex)
                let targetDisp = dInfo.flatMap { info in content.displays.first(where: { $0.displayID == info.displayID }) } ?? content.displays.first
                guard let disp = targetDisp else {
                    box.errorMsg = "No SCDisplay found"
                    sem.signal()
                    return
                }
                filter = SCContentFilter(display: disp, excludingWindows: [])
                lw = Int(disp.width)
                lh = Int(disp.height)
                let effScale = max(0.5, min(2.0, scale))
                cfg.width = max(1, Int(round(Double(lw) * effScale)))
                cfg.height = max(1, Int(round(Double(lh) * effScale)))
            }
            let cgImg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            if let encoded = encodeCGImage(cgImg, format: format, quality: quality) {
                box.data = encoded
                box.pixelW = cgImg.width
                box.pixelH = cgImg.height
                box.logicalW = lw
                box.logicalH = lh
            } else {
                box.errorMsg = "CGImage encode failed"
            }
        } catch {
            box.errorMsg = error.localizedDescription
        }
        sem.signal()
    }
    if sem.wait(timeout: .now() + 1.5) == .timedOut {
        return nil
    }
    guard let d = box.data else { return nil }
    return (d, box.pixelW, box.pixelH, box.logicalW, box.logicalH)
}

private func captureViaScreencaptureFallback(windowId: Int?, displayIndex: Int, format: String, quality: Double, scale: Double) -> (data: Data, pw: Int, ph: Int, lw: Int, lh: Int)? {
    let ext = (format == "png") ? "png" : "jpg"
    let tmp = "\(NSTemporaryDirectory())mac-control-cap-\(UUID().uuidString).\(ext)"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    var args = ["-x"]
    if format != "png" { args += ["-t", "jpg"] }
    if let wid = windowId {
        args += ["-o", "-l", "\(wid)"]
    } else if displayIndex > 1 {
        args += ["-D", "\(displayIndex)"]
    }
    args.append(tmp)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        return nil
    }
    guard p.terminationStatus == 0,
          let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil),
          let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return nil
    }
    let dInfo = displayInfoForIndex(displayIndex)
    let lw = windowId == nil ? Int(round((dInfo.map { Double($0.bounds.width) }) ?? Double(cgImg.width))) : cgImg.width
    let lh = windowId == nil ? Int(round((dInfo.map { Double($0.bounds.height) }) ?? Double(cgImg.height))) : cgImg.height
    var finalImg = cgImg
    if windowId == nil && scale <= 1.05 && cgImg.width > lw && lw > 0 && lh > 0 {
        if let ctx = CGContext(data: nil, width: lw, height: lh, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.interpolationQuality = CGInterpolationQuality.high
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: lw, height: lh))
            if let scaled = ctx.makeImage() { finalImg = scaled }
        }
    }
    guard let encoded = encodeCGImage(finalImg, format: format, quality: quality) else { return nil }
    return (encoded, finalImg.width, finalImg.height, lw, lh)
}

// MARK: - Accessibility Tree & Actions

private let _interactiveRoles: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXSecureTextField", "AXCheckBox",
    "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuItem", "AXMenuButton",
    "AXLink", "AXTab", "AXSlider", "AXDisclosureTriangle", "AXSwitch",
    "AXIncrementor", "AXSegmentedControl", "AXCell", "AXRow", "AXStaticText",
]

private final class AxStore {
    private var refs: [String: AXUIElement] = [:]
    private let lock = NSLock()

    func replaceSnapshot(_ map: [String: AXUIElement]) {
        lock.lock()
        refs = map
        lock.unlock()
    }

    func get(_ ref: String) -> AXUIElement? {
        lock.lock()
        defer { lock.unlock() }
        return refs[ref]
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return refs.count
    }
}

private let gAxStore = AxStore()

private func axStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
    if let s = val as? String { return s }
    if let n = val as? NSNumber { return n.stringValue }
    return nil
}

private func axBoolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
    return (val as? NSNumber)?.boolValue
}

private func axFrame(_ el: AXUIElement) -> [String: Int]? {
    var posVal: AnyObject?
    var sizeVal: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
          let pv = posVal, let sv = sizeVal else {
        return nil
    }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(pv as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sv as! AXValue, .cgSize, &sz) else {
        return nil
    }
    return ["x": Int(round(pt.x)), "y": Int(round(pt.y)), "w": Int(round(sz.width)), "h": Int(round(sz.height))]
}

private func axActions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(el, &names) == .success, let arr = names as? [String] else { return [] }
    return arr
}

private func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    var val: AnyObject?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &val) == .success,
          let arr = val as? [AXUIElement] else {
        return []
    }
    return arr
}

private func clipStr(_ s: String?, limit: Int = 120) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    if s.count <= limit { return s }
    return String(s.prefix(limit - 1)) + "…"
}

private func collectAxTree(pid: Int32, windowTitle: String?, query: String?, maxDepth: Int, maxNodes: Int, interactiveOnly: Bool) -> (nodes: [[String: Any]], map: [String: AXUIElement]) {
    let appEl = AXUIElementCreateApplication(pid)
    var roots: [AXUIElement] = []
    var winVal: AnyObject?
    if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winVal) == .success,
       let wins = winVal as? [AXUIElement], !wins.isEmpty {
        if let wt = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !wt.isEmpty {
            roots = wins.filter { (axStringAttr($0, kAXTitleAttribute) ?? "").lowercased().contains(wt) }
            if roots.isEmpty { roots = [wins[0]] }
        } else {
            roots = Array(wins.prefix(3))
        }
    } else {
        roots = [appEl]
    }

    let qNeedle = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    var nodes: [[String: Any]] = []
    var map: [String: AXUIElement] = [:]
    let hardMax = min(maxNodes, 500)
    var nextId = 1

    func walk(_ el: AXUIElement, depth: Int) {
        if nodes.count >= hardMax || depth > maxDepth { return }
        let role = axStringAttr(el, kAXRoleAttribute) ?? ""
        let title = clipStr(axStringAttr(el, kAXTitleAttribute))
        let desc = clipStr(axStringAttr(el, kAXDescriptionAttribute))
        let actions = axActions(el)
        let isSecure = (role == "AXSecureTextField")
        let valStr: String? = isSecure ? "[REDACTED]" : clipStr(axStringAttr(el, kAXValueAttribute), limit: 100)
        let hasText = (title != nil || desc != nil || valStr != nil)
        let matchesQuery = qNeedle.isEmpty
            || (title?.lowercased().contains(qNeedle) ?? false)
            || (desc?.lowercased().contains(qNeedle) ?? false)
            || (valStr?.lowercased().contains(qNeedle) ?? false)
            || role.lowercased().contains(qNeedle)

        let keep: Bool
        if !qNeedle.isEmpty {
            keep = matchesQuery && (hasText || !actions.isEmpty || !interactiveOnly)
        } else if interactiveOnly {
            keep = (_interactiveRoles.contains(role) && (hasText || !actions.isEmpty)) || (!actions.isEmpty && role != "AXWindow")
        } else {
            keep = true
        }

        if keep {
            let ref = "e\(nextId)"
            nextId += 1
            map[ref] = el
            var item: [String: Any] = ["ref": ref, "role": role]
            if let t = title { item["title"] = t }
            if let d = desc { item["description"] = d }
            if let v = valStr { item["value"] = v }
            if let en = axBoolAttr(el, kAXEnabledAttribute) { item["enabled"] = en }
            if let foc = axBoolAttr(el, kAXFocusedAttribute) { item["focused"] = foc }
            if let fr = axFrame(el) { item["frame"] = fr }
            if !actions.isEmpty { item["actions"] = actions }
            nodes.append(item)
        }

        if depth < maxDepth && nodes.count < hardMax {
            for child in axChildren(el) {
                if nodes.count >= hardMax { break }
                walk(child, depth: depth + 1)
            }
        }
    }

    for r in roots {
        if nodes.count >= hardMax { break }
        walk(r, depth: 0)
    }
    return (nodes, map)
}

// MARK: - Background Input & Polite Yield

private var gLastAgentInputTime: TimeInterval = 0

private func humanIdleSeconds() -> Double {
    let anyEvent = CGEventType(rawValue: ~0)!
    return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyEvent)
}

private func politeYieldIfUserActive(maxWait: Double = 2.0, yieldThreshold: Double = 0.8) {
    let now = Date().timeIntervalSince1970
    if now - gLastAgentInputTime <= yieldThreshold { return }
    let deadline = now + maxWait
    var notified = false
    while Date().timeIntervalSince1970 < deadline {
        let idle = humanIdleSeconds()
        if idle >= yieldThreshold { break }
        if !notified {
            notified = true
            emitHudEvent(["event": "action", "action": "yield", "title": "⏸️ 礼让用户操作", "status": "active"])
        }
        Thread.sleep(forTimeInterval: 0.15)
    }
}

private let _keyCodeMap: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
    "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
    "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36,
    "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
    "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
    "escape": 53, "esc": 53, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96,
    "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    "left": 123, "arrow_left": 123, "right": 124, "arrow_right": 124,
    "down": 125, "arrow_down": 125, "up": 126, "arrow_up": 126,
]

private func parseKeyChord(_ raw: String) -> (flags: CGEventFlags, keyCode: CGKeyCode)? {
    let parts = raw.split(whereSeparator: { $0 == "," || $0 == "+" })
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { !$0.isEmpty }
    var flags: CGEventFlags = []
    var primary: CGKeyCode?
    for p in parts {
        switch p {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "alt", "option", "opt": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        case "fn": flags.insert(.maskSecondaryFn)
        default:
            if let kc = _keyCodeMap[p] { primary = kc }
        }
    }
    guard let kc = primary else { return nil }
    return (flags, kc)
}

private func attachWindowFields(_ ev: CGEvent, windowId: Int) {
    guard windowId > 0 else { return }
    if let f1 = CGEventField(rawValue: 51) { ev.setIntegerValueField(f1, value: Int64(windowId)) }
    if let f2 = CGEventField(rawValue: 52) { ev.setIntegerValueField(f2, value: Int64(windowId)) }
}

private func postEvent(_ ev: CGEvent, pid: pid_t, foreground: Bool) {
    if foreground {
        ev.post(tap: .cghidEventTap)
    } else {
        ev.postToPid(pid)
    }
}

private func performBgInput(_ args: [String: Any]) -> (ok: Bool, info: [String: Any], error: String?) {
    let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    guard !action.isEmpty else { return (false, [:], "Missing required parameter: action") }
    let explicitPid = (args["pid"] as? NSNumber)?.int32Value
    let explicitWid = (args["window_id"] as? NSNumber)?.intValue
    let appName = args["app"] as? String
    let fallbackFg = (args["fallback_foreground"] as? Bool) ?? false

    let winRec = resolveWindowRecord(appName: appName, windowId: explicitWid, pid: explicitPid)
    let pidInfo = resolveRunningPid(appName: appName, explicitPid: explicitPid ?? winRec?.pid)
    guard let targetPid = pidInfo?.pid ?? winRec?.pid else {
        return (false, [:], "Target application/pid not found")
    }
    let targetApp = pidInfo?.app ?? winRec?.app ?? "pid:\(targetPid)"
    let wid = explicitWid ?? winRec?.windowId ?? 0

    let prevApp = fallbackFg ? NSWorkspace.shared.frontmostApplication : nil
    let prevCursor = fallbackFg ? CGEvent(source: nil)?.location : nil
    if fallbackFg {
        politeYieldIfUserActive()
        if let appObj = NSRunningApplication(processIdentifier: targetPid) {
            appObj.activate(options: [])
            Thread.sleep(forTimeInterval: 0.08)
        }
    }
    defer {
        if fallbackFg {
            if let pt = prevCursor { CGWarpMouseCursorPosition(pt) }
            if let pa = prevApp, pa.processIdentifier != targetPid {
                pa.activate(options: [])
            }
        }
        gLastAgentInputTime = Date().timeIntervalSince1970
    }

    markGuiActivity()

    switch action {
    case "click", "double_click", "right_click":
        guard let rawX = (args["x"] as? NSNumber)?.doubleValue,
              let rawY = (args["y"] as? NSNumber)?.doubleValue else {
            return (false, [:], "Missing x/y coordinates for \(action)")
        }
        let coordSpace = (args["coord_space"] as? String)?.lowercased() ?? "screen"
        let pt: CGPoint
        if coordSpace == "window", let b = winRec?.bounds {
            pt = CGPoint(x: b.origin.x + rawX, y: b.origin.y + rawY)
        } else {
            pt = CGPoint(x: rawX, y: rawY)
        }
        let isRight = (action == "right_click")
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = isRight ? .right : .left
        let clicks = (action == "double_click") ? 2 : 1
        for clickState in 1...clicks {
            guard let dn = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: btn),
                  let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: btn) else {
                return (false, [:], "Failed to create CGEvent mouse event")
            }
            dn.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            attachWindowFields(dn, windowId: wid)
            attachWindowFields(up, windowId: wid)
            postEvent(dn, pid: targetPid, foreground: fallbackFg)
            Thread.sleep(forTimeInterval: 0.015)
            postEvent(up, pid: targetPid, foreground: fallbackFg)
            if clickState < clicks { Thread.sleep(forTimeInterval: 0.04) }
        }
        emitHudEvent(["event": "action", "action": action, "title": "⚡ 后台\(isRight ? "右键" : (clicks == 2 ? "双击" : "点击"))", "detail": "\(targetApp) (\(Int(round(pt.x))), \(Int(round(pt.y))))", "status": "active", "quiet": true])
        return (true, ["ok": true, "action": action, "pid": Int(targetPid), "app": targetApp, "windowId": wid, "x": pt.x, "y": pt.y, "mode": fallbackFg ? "foreground_polite" : "background_pid"], nil)

    case "scroll":
        let dy = Int32((args["delta_y"] as? NSNumber)?.intValue ?? -3)
        let dx = Int32((args["delta_x"] as? NSNumber)?.intValue ?? 0)
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else {
            return (false, [:], "Failed to create scroll CGEvent")
        }
        if let rawX = (args["x"] as? NSNumber)?.doubleValue, let rawY = (args["y"] as? NSNumber)?.doubleValue {
            let coordSpace = (args["coord_space"] as? String)?.lowercased() ?? "screen"
            let pt = (coordSpace == "window" && winRec != nil) ? CGPoint(x: winRec!.bounds.origin.x + rawX, y: winRec!.bounds.origin.y + rawY) : CGPoint(x: rawX, y: rawY)
            ev.location = pt
        }
        attachWindowFields(ev, windowId: wid)
        postEvent(ev, pid: targetPid, foreground: fallbackFg)
        emitHudEvent(["event": "action", "action": "scroll", "title": "↕️ 后台滚动", "detail": targetApp, "status": "active", "quiet": true])
        return (true, ["ok": true, "action": "scroll", "pid": Int(targetPid), "app": targetApp, "deltaY": Int(dy), "deltaX": Int(dx)], nil)

    case "type":
        guard let text = args["text"] as? String else {
            return (false, [:], "Missing text parameter for type action")
        }
        let utf16 = Array(text.utf16)
        var idx = 0
        while idx < utf16.count {
            let end = min(idx + 16, utf16.count)
            var slice = Array(utf16[idx..<end])
            guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                return (false, [:], "Failed to create Unicode keyboard CGEvent")
            }
            dn.flags = []
            up.flags = []
            slice.withUnsafeMutableBufferPointer { buf in
                dn.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
            }
            postEvent(dn, pid: targetPid, foreground: fallbackFg)
            postEvent(up, pid: targetPid, foreground: fallbackFg)
            idx = end
        }
        // STRICT PRIVACY REDACTION: emit char count only
        emitHudEvent(["event": "action", "action": "type", "title": "⌨️ 后台输入", "detail": "\(targetApp) · \(text.count) 字符", "status": "active", "quiet": true])
        return (true, ["ok": true, "action": "type", "pid": Int(targetPid), "app": targetApp, "length": text.count, "mode": fallbackFg ? "foreground_polite" : "background_pid"], nil)

    case "key":
        guard let keys = args["keys"] as? String, let chord = parseKeyChord(keys) else {
            return (false, [:], "Invalid or missing keys parameter (e.g. 'return', 'cmd,l')")
        }
        guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: false) else {
            return (false, [:], "Failed to create keyboard CGEvent")
        }
        dn.flags = chord.flags
        up.flags = []
        postEvent(dn, pid: targetPid, foreground: fallbackFg)
        Thread.sleep(forTimeInterval: 0.015)
        postEvent(up, pid: targetPid, foreground: fallbackFg)
        emitHudEvent(["event": "action", "action": "hotkey", "title": "⌨️ 后台按键", "detail": targetApp, "status": "active", "quiet": true])
        return (true, ["ok": true, "action": "key", "pid": Int(targetPid), "app": targetApp, "keys": keys, "mode": fallbackFg ? "foreground_polite" : "background_pid"], nil)

    default:
        return (false, [:], "Unsupported bg_input action: \(action)")
    }
}

private func performAxAction(_ args: [String: Any]) -> (ok: Bool, info: [String: Any], error: String?) {
    let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "press"
    var targetEl: AXUIElement?
    if let ref = args["ref"] as? String, !ref.isEmpty {
        targetEl = gAxStore.get(ref)
        if targetEl == nil {
            return (false, [:], "Unknown or expired AX ref '\(ref)'. Call ax_tree first.")
        }
    } else {
        let explicitPid = (args["pid"] as? NSNumber)?.int32Value
        guard let pidInfo = resolveRunningPid(appName: args["app"] as? String, explicitPid: explicitPid),
              let query = args["query"] as? String, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (false, [:], "Provide either 'ref' or ('app'/'pid' + 'query')")
        }
        let (_, map) = collectAxTree(pid: pidInfo.pid, windowTitle: args["window_title"] as? String, query: query, maxDepth: 6, maxNodes: 20, interactiveOnly: false)
        let roleFilter = (args["role"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rf = roleFilter, !rf.isEmpty {
            targetEl = map.values.first(where: { axStringAttr($0, kAXRoleAttribute) == rf }) ?? map["e1"]
        } else {
            targetEl = map["e1"]
        }
        if targetEl == nil {
            return (false, [:], "No matching AX element found for query '\(query)'")
        }
    }
    guard let el = targetEl else { return (false, [:], "AX element missing") }

    markGuiActivity()
    let err: AXError
    switch action {
    case "press":
        err = AXUIElementPerformAction(el, kAXPressAction as CFString)
        emitHudEvent(["event": "action", "action": "perform_action", "title": "⚡ 后台点击控件", "status": "active", "quiet": true])
    case "confirm":
        err = AXUIElementPerformAction(el, kAXConfirmAction as CFString)
        emitHudEvent(["event": "action", "action": "perform_action", "title": "⚡ 后台确认控件", "status": "active", "quiet": true])
    case "show_menu":
        err = AXUIElementPerformAction(el, kAXShowMenuAction as CFString)
        emitHudEvent(["event": "action", "action": "menu", "title": "⚡ 后台展开菜单", "status": "active", "quiet": true])
    case "raise":
        err = AXUIElementPerformAction(el, kAXRaiseAction as CFString)
        emitHudEvent(["event": "action", "action": "window", "title": "🪟 后台前置窗口", "status": "active", "quiet": true])
    case "focus":
        err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        emitHudEvent(["event": "action", "action": "perform_action", "title": "⚡ 后台聚焦控件", "status": "active", "quiet": true])
    case "set_value":
        guard let val = args["value"] as? String else {
            return (false, [:], "Missing 'value' parameter for set_value")
        }
        err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, val as CFString)
        // STRICT PRIVACY REDACTION: emit char count only
        emitHudEvent(["event": "action", "action": "set_value", "title": "⚡ 后台设值", "detail": "\(val.count) 字符", "status": "active", "quiet": true])
    default:
        return (false, [:], "Unsupported ax_action '\(action)'")
    }

    if err != .success {
        return (false, ["ok": false, "action": action, "axError": Int(err.rawValue)], "AX action '\(action)' failed with AXError \(err.rawValue)")
    }
    return (true, ["ok": true, "action": action, "role": axStringAttr(el, kAXRoleAttribute) ?? ""], nil)
}

// MARK: - MCP Tool Execution

private func runCaptureTool(_ args: [String: Any]) -> (content: [[String: Any]], isError: Bool) {
    let t0 = CFAbsoluteTimeGetCurrent()
    let explicitWid = (args["window_id"] as? NSNumber)?.intValue
    let appName = args["app"] as? String
    let displayIdx = (args["display"] as? NSNumber)?.intValue ?? 1
    let format = ((args["format"] as? String)?.lowercased() == "png") ? "png" : "jpeg"
    let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.78
    let scale = (args["scale"] as? NSNumber)?.doubleValue ?? 1.0
    let savePath = (args["save_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

    var winRec: WindowRecord? = nil
    var targetWid: Int? = explicitWid
    if explicitWid != nil || (appName != nil && !appName!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
        winRec = resolveWindowRecord(appName: appName, windowId: explicitWid, pid: nil)
        targetWid = explicitWid ?? winRec?.windowId
        if targetWid == nil {
            return ([["type": "text", "text": jsonString(["ok": false, "error": "No window found for app '\(appName ?? "")'"])]], true)
        }
    }

    var backend = "screencapture"
    var result: (data: Data, pw: Int, ph: Int, lw: Int, lh: Int)? = nil
    if #available(macOS 14.0, *) {
        if let sck = captureViaScreenCaptureKit(windowId: targetWid, displayIndex: displayIdx, format: format, quality: quality, scale: scale) {
            backend = "screencapturekit"
            result = sck
        }
    }
    if result == nil {
        result = captureViaScreencaptureFallback(windowId: targetWid, displayIndex: displayIdx, format: format, quality: quality, scale: scale)
    }
    guard let cap = result else {
        return ([["type": "text", "text": jsonString(["ok": false, "error": "Capture failed on both ScreenCaptureKit and screencapture"])]], true)
    }

    if let sp = savePath, !sp.isEmpty {
        let expanded = (sp as NSString).expandingTildeInPath
        let parent = (expanded as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try? cap.data.write(to: URL(fileURLWithPath: expanded))
    }

    let elapsedMs = Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000))
    let scaleX = cap.lw > 0 ? Double(cap.pw) / Double(cap.lw) : 1.0
    let scaleY = cap.lh > 0 ? Double(cap.ph) / Double(cap.lh) : 1.0
    var meta: [String: Any] = [
        "ok": true,
        "backend": backend,
        "format": format,
        "pixelWidth": cap.pw,
        "pixelHeight": cap.ph,
        "logicalWidth": cap.lw,
        "logicalHeight": cap.lh,
        "scaleX": round(scaleX * 1000) / 1000,
        "scaleY": round(scaleY * 1000) / 1000,
        "sizeBytes": cap.data.count,
        "elapsedMs": elapsedMs,
    ]
    if let wid = targetWid { meta["windowId"] = wid }
    if let w = winRec {
        meta["pid"] = Int(w.pid)
        meta["app"] = w.app
        meta["bounds"] = ["x": Int(round(w.bounds.origin.x)), "y": Int(round(w.bounds.origin.y)), "width": Int(round(w.bounds.width)), "height": Int(round(w.bounds.height))]
    } else {
        meta["display"] = displayIdx
    }
    if let sp = savePath, !sp.isEmpty { meta["savedPath"] = sp }

    emitHudEvent(["event": "capture_flash", "title": "📸 后台抓帧", "detail": winRec?.app ?? "显示器 \(displayIdx)", "status": "active", "quiet": true])
    let mime = (format == "png") ? "image/png" : "image/jpeg"
    return ([
        ["type": "image", "data": cap.data.base64EncodedString(), "mimeType": mime],
        ["type": "text", "text": jsonString(meta)],
    ], false)
}

private func buildStatusDict() -> [String: Any] {
    let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    let skyAvail = (sky != nil)
    if let h = sky { dlclose(h) }
    var sckAvail = false
    if #available(macOS 14.0, *) { sckAvail = true }
    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    return [
        "ok": true,
        "version": "2.0.0",
        "axTrusted": AXIsProcessTrusted(),
        "screenCaptureAccess": CGPreflightScreenCaptureAccess(),
        "screenCaptureKitAvailable": sckAvail,
        "skyLightAvailable": skyAvail,
        "cachedAxNodes": gAxStore.count,
        "idleSeconds": round(humanIdleSeconds() * 100) / 100,
        "frontmostApp": front,
    ]
}

private func executeTool(name: String, args: [String: Any]) -> (content: [[String: Any]], isError: Bool) {
    switch name {
    case "status":
        return ([["type": "text", "text": jsonString(buildStatusDict())]], false)

    case "windows":
        let t0 = CFAbsoluteTimeGetCurrent()
        let appFilter = args["app"] as? String
        let wins = listAppWindows(appFilter: appFilter, onScreenOnly: false)
        let list: [[String: Any]] = wins.map { w in
            [
                "windowId": w.windowId,
                "pid": Int(w.pid),
                "app": w.app,
                "title": w.title,
                "bounds": ["x": Int(round(w.bounds.origin.x)), "y": Int(round(w.bounds.origin.y)), "width": Int(round(w.bounds.width)), "height": Int(round(w.bounds.height))],
                "layer": w.layer,
                "isOnScreen": w.isOnScreen,
            ]
        }
        let res: [String: Any] = [
            "ok": true,
            "count": list.count,
            "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "",
            "elapsedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)),
            "windows": list,
        ]
        return ([["type": "text", "text": jsonString(res)]], false)

    case "capture":
        return runCaptureTool(args)

    case "ax_tree":
        let t0 = CFAbsoluteTimeGetCurrent()
        let explicitPid = (args["pid"] as? NSNumber)?.int32Value
        guard let pidInfo = resolveRunningPid(appName: args["app"] as? String, explicitPid: explicitPid) else {
            return ([["type": "text", "text": jsonString(["ok": false, "error": "Target app/pid not running"])]], true)
        }
        let maxDepth = min(12, max(1, (args["max_depth"] as? NSNumber)?.intValue ?? 6))
        let maxNodes = min(500, max(1, (args["max_nodes"] as? NSNumber)?.intValue ?? 80))
        let interactiveOnly = (args["interactive_only"] as? Bool) ?? true
        let (nodes, map) = collectAxTree(
            pid: pidInfo.pid,
            windowTitle: args["window_title"] as? String,
            query: args["query"] as? String,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            interactiveOnly: interactiveOnly
        )
        gAxStore.replaceSnapshot(map)
        let out: [String: Any] = [
            "ok": true,
            "pid": Int(pidInfo.pid),
            "app": pidInfo.app,
            "count": nodes.count,
            "elapsedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)),
            "nodes": nodes,
        ]
        return ([["type": "text", "text": jsonString(out)]], false)

    case "ax_action":
        let r = performAxAction(args)
        var payload = r.info
        if let e = r.error { payload["error"] = e }
        return ([["type": "text", "text": jsonString(payload)]], !r.ok)

    case "bg_input":
        let r = performBgInput(args)
        var payload = r.info
        if let e = r.error { payload["error"] = e }
        return ([["type": "text", "text": jsonString(payload)]], !r.ok)

    case "batch":
        let t0 = CFAbsoluteTimeGetCurrent()
        let steps = args["steps"] as? [[String: Any]] ?? []
        let stopOnError = (args["stop_on_error"] as? Bool) ?? true
        var results: [[String: Any]] = []
        var anyFailed = false
        for (idx, step) in steps.enumerated() {
            let tool = (step["tool"] as? String)?.lowercased() ?? ""
            let sArgs = step["args"] as? [String: Any] ?? step
            if tool == "sleep" {
                let ms = min(5000, max(0, (sArgs["ms"] as? NSNumber)?.intValue ?? 100))
                Thread.sleep(forTimeInterval: Double(ms) / 1000.0)
                results.append(["step": idx, "tool": "sleep", "ok": true, "ms": ms])
                continue
            }
            let r: (ok: Bool, info: [String: Any], error: String?)
            if tool == "ax_action" {
                r = performAxAction(sArgs)
            } else if tool == "bg_input" {
                r = performBgInput(sArgs)
            } else {
                r = (false, [:], "Unsupported batch step tool '\(tool)' (allowed: ax_action, bg_input, sleep)")
            }
            var entry = r.info
            entry["step"] = idx
            entry["tool"] = tool
            entry["ok"] = r.ok
            if let e = r.error { entry["error"] = e }
            results.append(entry)
            if !r.ok {
                anyFailed = true
                if stopOnError { break }
            }
        }
        var content: [[String: Any]] = []
        var capSummary: [String: Any]? = nil
        if let capCfg = args["capture_after"] as? [String: Any] {
            let delayMs = min(3000, max(0, (capCfg["delay_ms"] as? NSNumber)?.intValue ?? 150))
            if delayMs > 0 { Thread.sleep(forTimeInterval: Double(delayMs) / 1000.0) }
            let capRes = runCaptureTool(capCfg)
            for item in capRes.content {
                if (item["type"] as? String) == "image" {
                    content.append(item)
                } else if let txt = item["text"] as? String, let d = txt.data(using: .utf8), let obj = parseJSONObject(d) {
                    capSummary = obj
                }
            }
        }
        var summary: [String: Any] = [
            "ok": !anyFailed,
            "completedSteps": results.count,
            "totalSteps": steps.count,
            "elapsedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)),
            "results": results,
        ]
        if let cs = capSummary { summary["capture"] = cs }
        content.append(["type": "text", "text": jsonString(summary)])
        return (content, anyFailed)

    default:
        return ([["type": "text", "text": jsonString(["ok": false, "error": "Unknown tool: \(name)"])]], true)
    }
}

private let _toolSchemas: [[String: Any]] = [
    [
        "name": "windows",
        "description": "Fast (<10ms) CGWindowList query returning open macOS window IDs, PIDs, apps, titles, and screen bounds without stealing focus.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "app": ["type": "string", "description": "Optional app name or title substring filter."]
            ],
        ],
    ],
    [
        "name": "capture",
        "description": "High-speed ScreenCaptureKit capture (even occluded background windows) returning base64 JPEG/PNG image directly in the tool response plus logical coordinate metadata.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "app": ["type": "string", "description": "Optional app name to capture by window ID."],
                "window_id": ["type": "integer", "description": "Optional explicit CGWindowID."],
                "display": ["type": "integer", "description": "Optional 1-based display index when capturing full screen."],
                "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Output format (default: jpeg)."],
                "quality": ["type": "number", "description": "JPEG quality 0.1-1.0 (default: 0.78)."],
                "scale": ["type": "number", "description": "Output scale relative to logical points (1.0 default, 2.0 for raw Retina)."],
                "save_path": ["type": "string", "description": "Optional path to also write the captured image to disk."],
            ],
        ],
    ],
    [
        "name": "ax_tree",
        "description": "Inspect sparse AXUIElement accessibility tree for a background app without stealing focus or moving the cursor. Returns compact refs (e1, e2, ...) for ax_action.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "app": ["type": "string", "description": "Target application name or bundle ID."],
                "pid": ["type": "integer", "description": "Optional explicit process ID."],
                "window_title": ["type": "string", "description": "Optional window title substring filter."],
                "query": ["type": "string", "description": "Optional substring filter on title/description/value/role."],
                "max_depth": ["type": "integer", "description": "Max traversal depth (default: 6)."],
                "max_nodes": ["type": "integer", "description": "Max nodes returned (default: 80, cap: 500)."],
                "interactive_only": ["type": "boolean", "description": "Filter to interactive/labeled elements (default: true)."],
            ],
        ],
    ],
    [
        "name": "ax_action",
        "description": "Perform zero-focus, zero-cursor background UI actions via AXUIElement (press, set_value, confirm, show_menu, focus, raise).",
        "inputSchema": [
            "type": "object",
            "properties": [
                "ref": ["type": "string", "description": "Element ref from latest ax_tree call (e.g. 'e3')."],
                "app": ["type": "string", "description": "Target app when resolving by query instead of ref."],
                "pid": ["type": "integer", "description": "Optional target PID."],
                "query": ["type": "string", "description": "Element query when ref is omitted."],
                "role": ["type": "string", "description": "Optional AX role filter when resolving by query."],
                "action": ["type": "string", "enum": ["press", "set_value", "confirm", "show_menu", "focus", "raise"], "description": "AX action to perform (default: press)."],
                "value": ["type": "string", "description": "Value to write for set_value."],
            ],
            "required": ["action"],
        ],
    ],
    [
        "name": "bg_input",
        "description": "Route clicks, scrolls, Unicode typing (IME-safe), or key chords directly to a background app PID without hijacking hardware cursor or raising windows. Supports optional polite foreground fallback.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "app": ["type": "string", "description": "Target application name."],
                "pid": ["type": "integer", "description": "Optional target PID."],
                "window_id": ["type": "integer", "description": "Optional target CGWindowID."],
                "action": ["type": "string", "enum": ["click", "double_click", "right_click", "scroll", "type", "key"]],
                "x": ["type": "number", "description": "X coordinate."],
                "y": ["type": "number", "description": "Y coordinate."],
                "coord_space": ["type": "string", "enum": ["screen", "window"], "description": "Coordinate origin (default: screen)."],
                "text": ["type": "string", "description": "Text to type for action=type (chunked Unicode, bypasses IME)."],
                "keys": ["type": "string", "description": "Key chord for action=key (e.g. 'return', 'cmd,l')."],
                "delta_y": ["type": "integer", "description": "Vertical scroll lines for action=scroll."],
                "delta_x": ["type": "integer", "description": "Horizontal scroll lines for action=scroll."],
                "fallback_foreground": ["type": "boolean", "description": "Politely yield if human active, activate briefly, and restore focus/cursor afterward (default: false)."],
            ],
            "required": ["action"],
        ],
    ],
    [
        "name": "batch",
        "description": "Execute multiple ax_action / bg_input / sleep steps and optionally capture an after-screenshot in a single MCP round-trip.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "steps": [
                    "type": "array",
                    "description": "Ordered list of {tool: 'ax_action'|'bg_input'|'sleep', args: {...}}.",
                    "items": ["type": "object"],
                ],
                "stop_on_error": ["type": "boolean", "description": "Stop sequence on first failure (default: true)."],
                "capture_after": ["type": "object", "description": "Optional capture options + delay_ms to run after steps complete."],
            ],
            "required": ["steps"],
        ],
    ],
    [
        "name": "status",
        "description": "Inspect mac-control native engine capabilities, permissions, idle time, and cached AX nodes.",
        "inputSchema": ["type": "object", "properties": [:]],
    ],
]

// MARK: - Dual-Framing JSON-RPC Stdio Loop

private enum WireStyle {
    case ndjson
    case contentLength
}

private final class StdioFramer {
    private var buf = Data()

    func readNextMessage() -> (data: Data, style: WireStyle)? {
        while true {
            if let msg = tryPopFrame() { return msg }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
            if n <= 0 {
                if !buf.isEmpty {
                    let rem = buf
                    buf.removeAll()
                    let trimmed = rem.drop(while: { $0 == 10 || $0 == 13 || $0 == 32 || $0 == 9 })
                    if !trimmed.isEmpty { return (Data(trimmed), .ndjson) }
                }
                return nil
            }
            buf.append(chunk, count: n)
        }
    }

    private func tryPopFrame() -> (Data, WireStyle)? {
        // Strip leading blank lines
        while let first = buf.first, first == 10 || first == 13 {
            buf.removeFirst()
        }
        guard let nlIdx = buf.firstIndex(of: 10) else { return nil }
        let firstLineData = buf.subdata(in: 0..<(nlIdx + 1))
        let firstLineStr = String(data: firstLineData, encoding: .utf8) ?? ""
        if firstLineStr.lowercased().hasPrefix("content-length:") {
            let sepCRLF = Data("\r\n\r\n".utf8)
            let sepLF = Data("\n\n".utf8)
            let rCRLF = buf.range(of: sepCRLF)
            let rLF = buf.range(of: sepLF)
            let hdrRange: Range<Data.Index>?
            if let a = rCRLF, let b = rLF { hdrRange = a.lowerBound <= b.lowerBound ? a : b }
            else { hdrRange = rCRLF ?? rLF }
            guard let sep = hdrRange else { return nil }
            let hdrStr = String(data: buf.subdata(in: 0..<sep.lowerBound), encoding: .utf8) ?? ""
            var contentLen = -1
            for line in hdrStr.components(separatedBy: CharacterSet.newlines) {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    let rawNum = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                    contentLen = Int(rawNum) ?? -1
                }
            }
            if contentLen < 0 {
                buf.removeSubrange(0..<sep.upperBound)
                return tryPopFrame()
            }
            let totalEnd = sep.upperBound + contentLen
            guard buf.count >= totalEnd else { return nil }
            let body = buf.subdata(in: sep.upperBound..<totalEnd)
            buf.removeSubrange(0..<totalEnd)
            return (body, .contentLength)
        } else {
            let line = buf.subdata(in: 0..<nlIdx)
            buf.removeSubrange(0..<(nlIdx + 1))
            let trimmed = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmed.isEmpty { return tryPopFrame() }
            return (Data(trimmed.utf8), .ndjson)
        }
    }
}

private func writeMessage(_ obj: [String: Any], style: WireStyle) {
    guard let body = try? JSONSerialization.data(withJSONObject: obj) else { return }
    var out = Data()
    if style == .contentLength {
        out.append(Data("Content-Length: \(body.count)\r\n\r\n".utf8))
        out.append(body)
    } else {
        out.append(body)
        out.append(10)
    }
    out.withUnsafeBytes { ptr in
        guard let base = ptr.baseAddress else { return }
        var written = 0
        while written < out.count {
            let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), out.count - written)
            if n <= 0 { break }
            written += n
        }
    }
}

private func handleRpcMessage(_ msg: [String: Any], style: WireStyle) {
    let method = msg["method"] as? String ?? ""
    let msgId = msg["id"]
    if msgId == nil || msgId is NSNull {
        return // Notification: no reply
    }
    let idVal = msgId!
    switch method {
    case "initialize":
        let params = msg["params"] as? [String: Any]
        let proto = (params?["protocolVersion"] as? String) ?? "2024-11-05"
        writeMessage([
            "jsonrpc": "2.0",
            "id": idVal,
            "result": [
                "protocolVersion": proto,
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": "mac-control-native", "version": "2.0.0"],
            ],
        ], style: style)

    case "ping":
        writeMessage(["jsonrpc": "2.0", "id": idVal, "result": [:]], style: style)

    case "tools/list":
        writeMessage(["jsonrpc": "2.0", "id": idVal, "result": ["tools": _toolSchemas]], style: style)

    case "tools/call":
        let params = msg["params"] as? [String: Any] ?? [:]
        let tName = (params["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tArgs = params["arguments"] as? [String: Any] ?? [:]
        let res = executeTool(name: tName, args: tArgs)
        writeMessage([
            "jsonrpc": "2.0",
            "id": idVal,
            "result": ["content": res.content, "isError": res.isError],
        ], style: style)

    default:
        writeMessage([
            "jsonrpc": "2.0",
            "id": idVal,
            "error": ["code": -32601, "message": "Method not found: \(method)"],
        ], style: style)
    }
}

private func runSelfTest() -> Int32 {
    let st = buildStatusDict()
    let wins = listAppWindows(appFilter: nil, onScreenOnly: false)
    let report: [String: Any] = [
        "ok": true,
        "status": st,
        "windowCount": wins.count,
        "toolCount": _toolSchemas.count,
    ]
    let out = jsonString(report) + "\n"
    _ = out.withCString { Darwin.write(STDOUT_FILENO, $0, strlen($0)) }
    return 0
}

// MARK: - Entry Point

private let args = Array(CommandLine.arguments.dropFirst())
if args.contains("--self-test") {
    exit(runSelfTest())
}

signal(SIGPIPE, SIG_IGN)
private let framer = StdioFramer()
while let frame = framer.readNextMessage() {
    if let obj = parseJSONObject(frame.data) {
        handleRpcMessage(obj, style: frame.style)
    }
}
