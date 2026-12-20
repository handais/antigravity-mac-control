import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox
private extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { (self[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
    func low(_ k: String, _ fb: String = "") -> String { str(k)?.lowercased() ?? fb }
    func dbl(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func i32(_ k: String) -> Int32? { (self[k] as? NSNumber)?.int32Value }
    func bool(_ k: String, _ fb: Bool = false) -> Bool { (self[k] as? Bool) ?? fb }
}
private func jsonString(_ obj: Any) -> String { (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}" }
private func parseJSONObject(_ data: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
private func clipStr(_ s: String?, limit: Int = 120) -> String? { guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }; return t.count <= limit ? t : String(t.prefix(limit - 1)) + "…" }
private func envLow(_ k: String) -> String { (ProcessInfo.processInfo.environment[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
private func xdgPath(_ envKey: String, _ rel: String) -> String { "\(ProcessInfo.processInfo.environment[envKey].flatMap { $0.isEmpty ? nil : $0 } ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/\(rel)")/antigravity-mac-control" }
private let gCacheDir = xdgPath("XDG_CACHE_HOME", ".cache"), gConfigFile = "\(xdgPath("XDG_CONFIG_HOME", ".config"))/hud.json"
private let gAbortPath = "\(gCacheDir)/abort.flag", gActivityPath = "\(gCacheDir)/last-gui-activity"
private let gScriptsDir = ProcessInfo.processInfo.environment["MAC_CONTROL_SCRIPTS_DIR"].flatMap { $0.isEmpty ? nil : $0 }
private let gRGBSpace = CGColorSpaceCreateDeviceRGB(), gGraySpace = CGColorSpaceCreateDeviceGray()
private let gJpegUTI = UTType.jpeg.identifier as CFString, gPngUTI = UTType.png.identifier as CFString
private let gSkyLightAvailable: Bool = { guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return false }; dlclose(h); return true }()
private let gHudSocketPath: String = {
    let direct = "\(gCacheDir)/hud.sock"; if direct.utf8.count < 100 { return direct }
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX)); let len = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
    let tmpBase = (len > 1 && len < buf.count ? String(cString: buf) : NSTemporaryDirectory()).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let shortDir = "/\(tmpBase)/ag-mc-\(getuid())"; var st = stat()
    if lstat(shortDir, &st) == 0 && ((st.st_mode & S_IFMT) != S_IFDIR || (st.st_mode & S_IFMT) == S_IFLNK || st.st_uid != getuid()) { return direct }
    return "\(shortDir)/hud.sock"
}()
private let gStateLock = NSLock(), _validExecModes: Set<String> = ["guide", "dry_run", "background", "drive"]
private let _envExecMode: String? = { let v = envLow("MAC_CONTROL_MODE"); return _validExecModes.contains(v) ? v : nil }()
private let _envHudEnabled: Bool? = { let v = envLow("MAC_CONTROL_HUD"); return ["0","false","off","no"].contains(v) ? false : (["1","true","on","yes"].contains(v) ? true : nil) }()
private let _envHudMode: String? = { let v = envLow("MAC_CONTROL_HUD_MODE"); return (v == "quiet" || v == "full") ? v : nil }()
private var gCfgCachedAt: CFAbsoluteTime = 0, gCfgMtimeSec = -1, gCfgMtimeNsec = -1, gCfgSize: off_t = -1
private var gCfgVal: (enabled: Bool, mode: String, execMode: String) = (true, "full", "drive")
private var gAbortCheckAt: CFAbsoluteTime = 0, gAbortCached = false, gCacheDirReady = false, gLastActivityWrite: CFAbsoluteTime = 0, gLastHudSpawnTime: CFAbsoluteTime = 0, gHudFd: Int32 = -1
private func readConfigCached() -> (enabled: Bool, mode: String, execMode: String) {
    let now = CFAbsoluteTimeGetCurrent(); gStateLock.lock(); defer { gStateLock.unlock() }
    if now - gCfgCachedAt < 0.25 && gCfgMtimeSec >= 0 { return gCfgVal }
    var st = stat(); let hasFile = (stat(gConfigFile, &st) == 0)
    if hasFile && st.st_mtimespec.tv_sec == gCfgMtimeSec && st.st_mtimespec.tv_nsec == gCfgMtimeNsec && st.st_size == gCfgSize { gCfgCachedAt = now; return gCfgVal }
    var en = true, mode = "full", ex = "drive"
    if hasFile, let d = FileManager.default.contents(atPath: gConfigFile), let o = parseJSONObject(d) {
        if let e = o["enabled"] as? Bool { en = e }
        if let m = o["mode"] as? String, m == "quiet" || m == "full" { mode = m }
        let em = o.low("execMode"); if _validExecModes.contains(em) { ex = em }
        gCfgMtimeSec = st.st_mtimespec.tv_sec; gCfgMtimeNsec = st.st_mtimespec.tv_nsec; gCfgSize = st.st_size
    } else { gCfgMtimeSec = 0; gCfgMtimeNsec = 0; gCfgSize = 0 }
    if let e = _envHudEnabled { en = e }; if let m = _envHudMode { mode = m }; if let em = _envExecMode { ex = em }
    gCfgVal = (en, mode, ex); gCfgCachedAt = now; return gCfgVal
}
private func readExecMode() -> String { readConfigCached().execMode }
private func isAbortActive(ttl: Double = 15.0) -> Bool {
    let nowM = CFAbsoluteTimeGetCurrent(); gStateLock.lock()
    if nowM - gAbortCheckAt < 0.05 { let r = gAbortCached; gStateLock.unlock(); return r }
    gStateLock.unlock(); var st = stat(); var active = false
    if stat(gAbortPath, &st) == 0 {
        let age = Date().timeIntervalSince1970 - (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        active = (age >= -0.5 && age <= ttl)
    }
    gStateLock.lock(); gAbortCheckAt = nowM; gAbortCached = active; gStateLock.unlock(); return active
}
private func clearAbortFlag() { unlink(gAbortPath); gStateLock.lock(); gAbortCheckAt = 0; gAbortCached = false; gStateLock.unlock() }
private func markGuiActivity() {
    let now = CFAbsoluteTimeGetCurrent(); gStateLock.lock()
    let skip = (now - gLastActivityWrite < 0.8) && access(gActivityPath, F_OK) == 0
    if !skip { gLastActivityWrite = now }; gStateLock.unlock(); if skip { return }
    if !gCacheDirReady { try? FileManager.default.createDirectory(atPath: gCacheDir, withIntermediateDirectories: true); chmod(gCacheDir, 0o700); gCacheDirReady = true }
    let fd = open(gActivityPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    if fd >= 0 { _ = String(format: "%.3f\n", Date().timeIntervalSince1970).withCString { Darwin.write(fd, $0, strlen($0)) }; close(fd); chmod(gActivityPath, 0o600) }
}
private func closeHudSocketLocked() { if gHudFd >= 0 { close(gHudFd); gHudFd = -1 } }
private func ensureHudRunningIfEnabled(waitSocketMs: Int = 0) {
    guard readConfigCached().enabled, access(gHudSocketPath, F_OK) != 0 else { return }
    gStateLock.lock(); let now = CFAbsoluteTimeGetCurrent(), shouldSpawn = (now - gLastHudSpawnTime) >= 10.0; if shouldSpawn { gLastHudSpawnTime = now }; gStateLock.unlock()
    if shouldSpawn && access(gHudSocketPath, F_OK) != 0 {
        let p = Process(); p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        if let sd = gScriptsDir, FileManager.default.fileExists(atPath: "\(sd)/hud.py") { p.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); p.arguments = ["\(sd)/hud.py", "start"]; try? p.run() }
        else if let best = (try? FileManager.default.contentsOfDirectory(atPath: gCacheDir))?.filter({ $0.hasPrefix("mac-control-hud-") && !$0.contains(".tmp.") }).map({ "\(gCacheDir)/\($0)" }).filter({ FileManager.default.isExecutableFile(atPath: $0) }).max(by: { ((try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? .distantPast) < ((try? FileManager.default.attributesOfItem(atPath: $1)[.modificationDate] as? Date) ?? .distantPast) }) {
            p.executableURL = URL(fileURLWithPath: best); p.arguments = ["--socket", gHudSocketPath, "--pid", "\(gCacheDir)/hud.pid"]; try? p.run()
        }
    }
    if waitSocketMs > 0 { let dl = CFAbsoluteTimeGetCurrent() + Double(min(500, waitSocketMs)) / 1000; while CFAbsoluteTimeGetCurrent() < dl && access(gHudSocketPath, F_OK) != 0 { Thread.sleep(forTimeInterval: 0.015) } }
}
private func connectHudSocketLocked() -> Int32 {
    if gHudFd >= 0 { return gHudFd }
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0); guard fd >= 0 else { return -1 }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); let cs = gHudSocketPath.utf8CString
    guard cs.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return -1 }
    withUnsafeMutableBytes(of: &addr.sun_path) { d in cs.withUnsafeBytes { d.copyMemory(from: $0) } }
    guard withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 else { close(fd); return -1 }
    gHudFd = fd; return fd
}
@discardableResult
private func emitHudEvent(_ rawEvent: [String: Any], ensureRunning: Bool = false, waitSocketMs: Int = 0) -> Bool {
    let cfg = readConfigCached(); guard cfg.enabled else { return false }
    if ensureRunning { ensureHudRunningIfEnabled(waitSocketMs: waitSocketMs) }
    var ev = rawEvent; if cfg.mode == "quiet", ev["quiet"] == nil, (ev["event"] as? String) != "annotate" { ev["quiet"] = true }
    guard let data = try? JSONSerialization.data(withJSONObject: ev), data.count <= 1400 else { return false }
    gStateLock.lock(); defer { gStateLock.unlock() }
    for _ in 0..<2 {
        let fd = connectHudSocketLocked(); guard fd >= 0 else { return false }
        if data.withUnsafeBytes({ Darwin.send(fd, $0.baseAddress, $0.count, 0) }) > 0 { return true }
        closeHudSocketLocked(); if access(gHudSocketPath, F_OK) != 0 { return false }
    }
    return false
}

// MARK: - Window & Process Helpers
struct WindowRecord { let windowId: Int, pid: Int32, app: String, title: String, bounds: CGRect, layer: Int, isOnScreen: Bool }
private func parseWindowDict(_ item: [String: Any], needle: String = "") -> WindowRecord? {
    let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0, wid = (item[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0, pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
    guard layer == 0, wid > 0, pid > 0, let owner = item[kCGWindowOwnerName as String] as? String, !owner.isEmpty, let b = item[kCGWindowBounds as String] as? [String: Any] else { return nil }
    let rect = CGRect(x: b.dbl("X") ?? 0, y: b.dbl("Y") ?? 0, width: b.dbl("Width") ?? 0, height: b.dbl("Height") ?? 0)
    guard rect.width > 1, rect.height > 1 else { return nil }
    let title = (item[kCGWindowName as String] as? String) ?? ""
    if !needle.isEmpty && !owner.lowercased().contains(needle) && !title.lowercased().contains(needle) { return nil }
    return WindowRecord(windowId: wid, pid: pid, app: owner, title: title, bounds: rect, layer: layer, isOnScreen: (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true)
}
private func listAppWindows(appFilter: String? = nil, onScreenOnly: Bool = true) -> [WindowRecord] {
    let raw = CGWindowListCopyWindowInfo(onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let needle = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    return raw.compactMap { parseWindowDict($0, needle: needle) }
}
private func resolveRunningPid(appName: String?, explicitPid: Int32?) -> (pid: Int32, app: String)? {
    if let p = explicitPid, p > 0 { return (p, NSRunningApplication(processIdentifier: p)?.localizedName ?? "pid:\(p)") }
    guard let raw = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
    let n = raw.lowercased(), apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited || $0.localizedName != nil }
    if let m = apps.first(where: { ($0.localizedName ?? "").lowercased() == n || ($0.bundleIdentifier ?? "").lowercased() == n }) ?? apps.first(where: { ($0.localizedName ?? "").lowercased().contains(n) || ($0.bundleIdentifier ?? "").lowercased().contains(n) }) {
        return (m.processIdentifier, m.localizedName ?? raw)
    }
    return listAppWindows(appFilter: raw, onScreenOnly: false).first.map { ($0.pid, $0.app) }
}
private func resolveWindowRecord(appName: String?, windowId: Int?, pid: Int32?) -> WindowRecord? {
    if let wid = windowId, wid > 0, let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(wid)) as? [[String: Any]], let first = raw.first, let rec = parseWindowDict(first) { return rec }
    let all = listAppWindows(appFilter: nil, onScreenOnly: false)
    if let p = pid, p > 0 { let m = all.filter { $0.pid == p }; return m.first { $0.isOnScreen } ?? m.first }
    if let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
        let n = app.lowercased(), m = all.filter { $0.app.lowercased() == n || $0.app.lowercased().contains(n) }
        return m.first { $0.isOnScreen } ?? m.first
    }
    return nil
}

// MARK: - Capture Engine (ScreenCaptureKit + Direct BGRA dHash + Native BGRX)
private func makeBGRXContext(_ w: Int, _ h: Int) -> CGContext? {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: gRGBSpace, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
}
private func encodeCGImage(_ image: CGImage, format: String, quality: Double) -> Data? {
    let data = NSMutableData(); guard let dest = CGImageDestinationCreateWithData(data, format == "png" ? gPngUTI : gJpegUTI, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, (format == "png" ? [:] : [kCGImageDestinationLossyCompressionQuality: max(0.1, min(1.0, quality))]) as CFDictionary)
    return CGImageDestinationFinalize(dest) ? (data as Data) : nil
}
private func displayInfoForIndex(_ index: Int) -> (displayID: CGDirectDisplayID, bounds: CGRect, scale: Double)? {
    var count: UInt32 = 0, ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return nil }
    let did = ids[max(1, min(Int(count), index)) - 1], b = CGDisplayBounds(did)
    return (did, b, CGDisplayCopyDisplayMode(did).flatMap { b.width > 0 ? Double($0.pixelWidth) / Double(b.width) : nil } ?? 1.0)
}
private func dHashFromLuma(_ luma: [UInt8]) -> UInt64 {
    var h: UInt64 = 0
    for y in 0..<8 { let r = y * 9; for x in 0..<8 where luma[r + x] > luma[r + x + 1] { h |= (UInt64(1) << UInt64(y * 8 + x)) } }
    return h
}
private func computeDHash(_ image: CGImage) -> UInt64 {
    var px = [UInt8](repeating: 0, count: 72)
    let ok = px.withUnsafeMutableBytes { buf -> Bool in
        guard let b = buf.baseAddress, let ctx = CGContext(data: b, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: gGraySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .low; ctx.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8)); return true
    }
    return ok ? dHashFromLuma(px) : 0
}
private func computeDHashPixelBuffer(_ pb: CVPixelBuffer, lw: Int, lh: Int, region: [String: Any]?) -> UInt64 {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
    let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb); guard pw > 0, ph > 0 else { return 0 }
    var x0 = 0, y0 = 0, rw = pw, rh = ph
    if let r = region, let rx = r.dbl("x"), let ry = r.dbl("y"), let rW = r.dbl("width"), let rH = r.dbl("height"), rW > 0, rH > 0, lw > 0, lh > 0 {
        let sx = Double(pw) / Double(lw), sy = Double(ph) / Double(lh)
        x0 = max(0, min(pw - 1, Int(floor(rx * sx)))); y0 = max(0, min(ph - 1, Int(floor(ry * sy))))
        rw = max(1, min(pw - x0, Int(round(rW * sx)))); rh = max(1, min(ph - y0, Int(round(rH * sy))))
    }
    let ptr = base.assumingMemoryBound(to: UInt8.self); var luma = [UInt8](repeating: 0, count: 72)
    for gy in 0..<8 {
        let rowOff = min(ph - 1, y0 + (gy * 2 + 1) * rh / 16) * bpr
        for gx in 0..<9 {
            let off = rowOff + min(pw - 1, x0 + (gx * 2 + 1) * rw / 18) * 4
            let bv = Int(ptr[off]) * 29, gv = Int(ptr[off + 1]) * 150, rv = Int(ptr[off + 2]) * 77
            luma[gy * 9 + gx] = UInt8((bv + gv + rv) >> 8)
        }
    }
    return dHashFromLuma(luma)
}
private func dHashHex(_ h: UInt64) -> String { String(format: "%016llx", h) }
private func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
private final class FrameHashCache {
    private var hashes: [String: UInt64] = [:]; private let lock = NSLock()
    func checkAndUpdate(key: String, hash: UInt64, threshold: Int = 2) -> (changed: Bool, previous: UInt64?) {
        lock.lock(); defer { lock.unlock() }
        let prev = hashes[key]; if hashes.count >= 256 && prev == nil { hashes.removeAll(keepingCapacity: true) }
        hashes[key] = hash; return prev.map { (hammingDistance(hash, $0) > threshold, $0) } ?? (true, nil)
    }
}
private let gFrameHashCache = FrameHashCache()
private func computeCropRect(_ imgW: Int, _ imgH: Int, _ lw: Int, _ lh: Int, _ region: [String: Any]?) -> (pxRect: CGRect?, lw: Int, lh: Int, origin: [String: Int]?) {
    let oLW = max(1, lw), oLH = max(1, lh)
    guard let r = region, let rx0 = r.dbl("x"), let ry0 = r.dbl("y"), let rw0 = r.dbl("width"), let rh0 = r.dbl("height"), rw0 > 0, rh0 > 0 else { return (nil, oLW, oLH, nil) }
    let rx = max(0, min(Double(max(0, oLW - 1)), rx0)), ry = max(0, min(Double(max(0, oLH - 1)), ry0))
    let rw = max(1, min(Double(oLW) - rx, rw0)), rh = max(1, min(Double(oLH) - ry, rh0))
    let sx = Double(imgW) / Double(oLW), sy = Double(imgH) / Double(oLH)
    return (CGRect(x: floor(rx * sx), y: floor(ry * sy), width: max(1, round(rw * sx)), height: max(1, round(rh * sy))), max(1, Int(round(rw))), max(1, Int(round(rh))), ["x": Int(round(rx)), "y": Int(round(ry))])
}
private let gSomPalette: [(CGFloat, CGFloat, CGFloat)] = [(0.05, 0.65, 0.91), (0.96, 0.62, 0.04), (0.06, 0.73, 0.51), (0.96, 0.25, 0.37)]
private let gSomStroke = gSomPalette.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 0.92).cgColor }
private let gSomFill = gSomPalette.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 0.95).cgColor }
private let gSomTextAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.white]
private func cropResizeAndSom(_ image: CGImage, logicalW: Int, logicalH: Int, region: [String: Any]?, maxWidth: Int?, somNodes: [[String: Any]]? = nil, capOriginX: Double = 0, capOriginY: Double = 0) -> (image: CGImage, lw: Int, lh: Int, regionOrigin: [String: Int]?, drawn: [[String: Any]]) {
    let crop = computeCropRect(image.width, image.height, logicalW, logicalH, region)
    let baseImg = (crop.pxRect.flatMap { image.cropping(to: $0) }) ?? image
    var tw = baseImg.width, th = baseImg.height
    if let mwRaw = maxWidth { let mw = min(4096, max(160, mwRaw)); if tw > mw && th > 0 { th = max(1, Int(round(Double(th) * Double(mw) / Double(tw)))); tw = mw } }
    let nodes = somNodes ?? []
    guard (tw != baseImg.width || th != baseImg.height || somNodes != nil), tw > 0, th > 0, let ctx = makeBGRXContext(tw, th) else { return (baseImg, crop.lw, crop.lh, crop.origin, []) }
    ctx.interpolationQuality = .medium; ctx.draw(baseImg, in: CGRect(x: 0, y: 0, width: tw, height: th))
    var drawn: [[String: Any]] = []
    if !nodes.isEmpty {
        let sx = Double(tw) / Double(crop.lw), sy = Double(th) / Double(crop.lh), ox = capOriginX + Double(crop.origin?["x"] ?? 0), oy = capOriginY + Double(crop.origin?["y"] ?? 0)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (idx, n) in nodes.enumerated() {
            guard let ref = n["ref"] as? String, let fr = n["frame"] as? [String: Int], let fx = fr["x"], let fy = fr["y"], let fw = fr["w"], let fh = fr["h"], fw > 0, fh > 0 else { continue }
            let rw = Double(fw) * sx, rh = Double(fh) * sy; if rw < 6 || rh < 6 || (rw > Double(tw) * 0.92 && rh > Double(th) * 0.92) { continue }
            let box = CGRect(x: (Double(fx) - ox) * sx, y: Double(th) - ((Double(fy) - oy) * sy + rh), width: rw, height: rh)
            if !box.intersects(CGRect(x: 0, y: 0, width: Double(tw), height: Double(th))) { continue }
            ctx.setStrokeColor(gSomStroke[idx % 4]); ctx.setLineWidth(1.5); ctx.stroke(box.insetBy(dx: 0.75, dy: 0.75))
            let tag = ref as NSString, sz = tag.size(withAttributes: gSomTextAttrs), pW = ceil(sz.width) + 8, pH = ceil(sz.height) + 2
            let pX = max(1, min(CGFloat(tw) - pW - 1, box.minX)), pY = max(1, min(CGFloat(th) - pH - 1, box.maxY - pH))
            ctx.setFillColor(gSomFill[idx % 4]); ctx.fill(CGRect(x: pX, y: pY, width: pW, height: pH)); tag.draw(at: NSPoint(x: pX + 4, y: pY + 1), withAttributes: gSomTextAttrs)
            var c: [String: Any] = ["ref": ref, "role": n["role"] as? String ?? "", "frame": fr]
            if let t = n["title"] as? String ?? n["description"] as? String { c["title"] = t }
            drawn.append(c)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
    return (ctx.makeImage() ?? baseImg, crop.lw, crop.lh, crop.origin, drawn)
}
@available(macOS 14.0, *)
private func buildSCFilter(windowId: Int?, displayIndex: Int, scale: Double, maxWidth: Int? = nil) async throws -> (SCContentFilter, SCStreamConfiguration, Int, Int)? {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let filter: SCContentFilter, lw: Int, lh: Int
    if let wid = windowId {
        guard let win = content.windows.first(where: { Int($0.windowID) == wid }) else { return nil }
        filter = SCContentFilter(desktopIndependentWindow: win); lw = max(1, Int(round(win.frame.width))); lh = max(1, Int(round(win.frame.height)))
    } else {
        guard let disp = displayInfoForIndex(displayIndex).flatMap({ i in content.displays.first { $0.displayID == i.displayID } }) ?? content.displays.first else { return nil }
        filter = SCContentFilter(display: disp, excludingWindows: []); lw = Int(disp.width); lh = Int(disp.height)
    }
    let eff = max(0.5, min(2.0, scale)); var outW = max(1, Int(round(Double(lw) * eff))), outH = max(1, Int(round(Double(lh) * eff)))
    if let mwRaw = maxWidth { let mw = min(4096, max(160, mwRaw)); if outW > mw { outH = max(1, Int(round(Double(outH) * Double(mw) / Double(outW)))); outW = mw } }
    let cfg = SCStreamConfiguration(); cfg.showsCursor = false; cfg.minimumFrameInterval = CMTime(value: 1, timescale: 10); cfg.queueDepth = 3
    cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.width = outW; cfg.height = outH
    return (filter, cfg, lw, lh)
}
@available(macOS 14.0, *)
private final class CaptureBox: @unchecked Sendable { var image: CGImage?; var lw = 0, lh = 0 }
@available(macOS 14.0, *)
private final class WarmStreamManager: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = WarmStreamManager()
    private let lock = NSLock(), sampleQueue = DispatchQueue(label: "mac-control.scstream.output", qos: .userInteractive)
    private var activeKey: String?, stream: SCStream?, latestPB: CVPixelBuffer?, cachedCG: CGImage?, lw = 0, lh = 0, firstSem: DispatchSemaphore?, idleWork: DispatchWorkItem?, gen: UInt64 = 0
    var isStreamActive: Bool { lock.lock(); defer { lock.unlock() }; return stream != nil }
    private func resetLocked(bumpGen: Bool) -> (SCStream?, DispatchSemaphore?) {
        let r = (stream, firstSem); stream = nil; activeKey = nil; latestPB = nil; cachedCG = nil; lw = 0; lh = 0; idleWork?.cancel(); idleWork = nil; firstSem = nil
        if bumpGen { gen &+= 1 }; return r
    }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sb) else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[AnyHashable: Any]], let raw = atts.first?[SCStreamFrameInfo.status.rawValue as AnyHashable] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete { return }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lock.lock(); var sem: DispatchSemaphore? = nil
        if self.stream === s { latestPB = pb; cachedCG = nil; sem = firstSem; firstSem = nil }
        lock.unlock(); sem?.signal()
    }
    func stream(_ s: SCStream, didStopWithError error: Error) { lock.lock(); let sem = (self.stream === s) ? resetLocked(bumpGen: true).1 : nil; lock.unlock(); sem?.signal() }
    private func scheduleIdleLocked() { idleWork?.cancel(); let w = DispatchWorkItem { [weak self] in self?.stopActiveStream() }; idleWork = w; DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: w) }
    func stopActiveStream() { lock.lock(); let (oldS, sem) = resetLocked(bumpGen: true); lock.unlock(); sem?.signal(); if let s = oldS { Task { try? await s.stopCapture() } } }
    private func install(_ s: SCStream, gen g: UInt64, lw w: Int, lh h: Int) -> Bool { lock.lock(); defer { lock.unlock() }; guard gen == g else { return false }; stream = s; lw = w; lh = h; return true }
    private func failStart(gen g: UInt64, sem: DispatchSemaphore) { lock.lock(); if gen == g { _ = resetLocked(bumpGen: false) }; lock.unlock(); sem.signal() }
    private func ensureFrame(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool) -> (pb: CVPixelBuffer, cg: CGImage?, lw: Int, lh: Int, warmHit: Bool)? {
        let eff = max(0.5, min(2.0, scale)), pfx = windowId.map { "win:\($0):" } ?? "disp:\(displayIndex):", key = "\(pfx)\(Int(round(eff * 100))):\(maxWidth ?? 0)"
        let curWin = windowId != nil ? (winRec ?? resolveWindowRecord(appName: nil, windowId: windowId, pid: nil)) : nil
        lock.lock()
        if ((activeKey == key) || (allowStatic && (activeKey?.hasPrefix(pfx) ?? false))), stream != nil, let pb = latestPB {
            if windowId == nil || (curWin.map { abs(Int(round($0.bounds.width)) - lw) <= 1 && abs(Int(round($0.bounds.height)) - lh) <= 1 } ?? false) {
                let r = (pb, cachedCG, lw, lh, true); scheduleIdleLocked(); lock.unlock(); return r
            }
        }
        let (oldS, prevSem) = resetLocked(bumpGen: true); activeKey = key; let myGen = gen, sem = DispatchSemaphore(value: 0); firstSem = sem
        lock.unlock(); prevSem?.signal()
        Task {
            do {
                if let os = oldS { try? await os.stopCapture() }
                guard let (f, cfg, w, h) = try await buildSCFilter(windowId: windowId, displayIndex: displayIndex, scale: eff, maxWidth: maxWidth) else { self.failStart(gen: myGen, sem: sem); return }
                let ns = SCStream(filter: f, configuration: cfg, delegate: self); try ns.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                guard self.install(ns, gen: myGen, lw: w, lh: h) else { sem.signal(); return }
                try await ns.startCapture()
            } catch { self.failStart(gen: myGen, sem: sem) }
        }
        _ = sem.wait(timeout: .now() + 1.2); lock.lock()
        if gen == myGen, let pb = latestPB { let r = (pb, cachedCG, lw, lh, false); scheduleIdleLocked(); lock.unlock(); return r }
        let stale = (gen == myGen) ? resetLocked(bumpGen: true).0 : nil; lock.unlock()
        if let ss = stale { Task { try? await ss.stopCapture() } }; return nil
    }
    func grabImage(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool = false) -> (image: CGImage, lw: Int, lh: Int, warmHit: Bool)? {
        guard let f = ensureFrame(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic) else { return nil }
        if let cg = f.cg { return (cg, f.lw, f.lh, f.warmHit) }
        var out: CGImage?; guard VTCreateCGImageFromCVPixelBuffer(f.pb, options: nil, imageOut: &out) == noErr, let img = out else { return nil }
        lock.lock(); if latestPB === f.pb { cachedCG = img }; lock.unlock(); return (img, f.lw, f.lh, f.warmHit)
    }
    func grabDHash(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, region: [String: Any]?) -> UInt64? {
        ensureFrame(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: 1.0, maxWidth: nil, allowStatic: true).map { computeDHashPixelBuffer($0.pb, lw: $0.lw, lh: $0.lh, region: region) }
    }
}
private func captureCGImageViaScreencaptureFallback(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, format: String, scale: Double) -> (image: CGImage, lw: Int, lh: Int)? {
    let tmp = "\(NSTemporaryDirectory())mac-control-cap-\(UUID().uuidString).\(format == "png" ? "png" : "jpg")"; defer { try? FileManager.default.removeItem(atPath: tmp) }
    var args = ["-x"]; if format != "png" { args += ["-t", "jpg"] }
    if let wid = windowId { args += ["-o", "-l", "\(wid)"] } else if displayIndex > 1 { args += ["-D", "\(displayIndex)"] }; args.append(tmp)
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = args; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit() } catch { return nil }
    guard p.terminationStatus == 0, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil), let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let dInfo = displayInfoForIndex(displayIndex), lw: Int, lh: Int
    if let wid = windowId {
        let rec = winRec ?? resolveWindowRecord(appName: nil, windowId: wid, pid: nil), ds = max(1.0, dInfo?.scale ?? 1.0)
        lw = rec.map { max(1, Int(round($0.bounds.width))) } ?? max(1, Int(round(Double(cgImg.width) / ds)))
        lh = rec.map { max(1, Int(round($0.bounds.height))) } ?? max(1, Int(round(Double(cgImg.height) / ds)))
    } else {
        lw = Int(round((dInfo.map { Double($0.bounds.width) }) ?? Double(cgImg.width))); lh = Int(round((dInfo.map { Double($0.bounds.height) }) ?? Double(cgImg.height)))
    }
    var finalImg = cgImg
    if windowId == nil && scale <= 1.05 && cgImg.width > lw && lw > 0 && lh > 0, let ctx = makeBGRXContext(lw, lh) {
        ctx.interpolationQuality = .medium; ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: lw, height: lh)); if let s = ctx.makeImage() { finalImg = s }
    }
    return (finalImg, lw, lh)
}
private func captureRawCGImage(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, format: String, scale: Double, maxWidth: Int? = nil, allowStatic: Bool = false) -> (image: CGImage, lw: Int, lh: Int, backend: String)? {
    if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() {
        if let w = WarmStreamManager.shared.grabImage(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic) { return (w.image, w.lw, w.lh, w.warmHit ? "scstream_warm" : "scstream_cold") }
        let box = CaptureBox(), sem = DispatchSemaphore(value: 0)
        Task { if let (f, cfg, lw, lh) = try? await buildSCFilter(windowId: windowId, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth), let img = try? await SCScreenshotManager.captureImage(contentFilter: f, configuration: cfg) { box.image = img; box.lw = lw; box.lh = lh }; sem.signal() }
        if sem.wait(timeout: .now() + 1.5) != .timedOut, let img = box.image { return (img, box.lw, box.lh, "screencapturekit") }
    }
    return captureCGImageViaScreencaptureFallback(windowId: windowId, winRec: winRec, displayIndex: displayIndex, format: format, scale: scale).map { ($0.image, $0.lw, $0.lh, "screencapture") }
}

// MARK: - Accessibility Tree, Batch IPC & Actions
private let _interactiveRoles: Set<String> = ["AXButton","AXTextField","AXTextArea","AXSecureTextField","AXCheckBox","AXRadioButton","AXPopUpButton","AXComboBox","AXMenuItem","AXMenuButton","AXLink","AXTab","AXSlider","AXDisclosureTriangle","AXSwitch","AXIncrementor","AXSegmentedControl","AXCell","AXRow","AXStaticText"]
private let _valueBearingRoles: Set<String> = ["AXTextField","AXTextArea","AXComboBox","AXStaticText","AXSlider","AXCheckBox","AXRadioButton","AXSwitch","AXPopUpButton","AXIncrementor","AXCell"]
private let _containerRoles: Set<String> = ["AXWindow","AXGroup","AXScrollArea","AXSplitGroup","AXLayoutArea","AXToolbar","AXWebArea","AXGenericElement","AXList","AXTable","AXOutline","AXColumn","AXScrollBar","AXSplitter","AXImage","AXHeading"]
private let _visibleChildRoles: Set<String> = ["AXScrollArea","AXTable","AXOutline","AXList"]
private let _batchAxAttrs: CFArray = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
private let _batchAxAttrsWithKids: CFArray = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute] as CFArray
private let _destructiveKeywords = ["永久删除","彻底删除","清空废纸篓","确认支付","立即付款","确认转账","抹掉所有","恢复出厂","delete permanently","permanently delete","empty trash","confirm payment","pay now","erase all","factory reset"]
private final class AxStore {
    private var refs: [String: AXUIElement] = [:], snapPid: Int32 = 0, snapWinTitle: String? = nil; private let lock = NSLock()
    func replaceSnapshot(_ map: [String: AXUIElement], pid: Int32, windowTitle: String?) { lock.lock(); refs = map; snapPid = pid; snapWinTitle = windowTitle; lock.unlock() }
    func get(_ ref: String, expectedPid: Int32? = nil) -> AXUIElement? { lock.lock(); defer { lock.unlock() }; if let ep = expectedPid, ep > 0, snapPid > 0, ep != snapPid { return nil }; return refs[ref] }
    func matches(pid: Int32?, windowTitle: String?) -> Bool { lock.lock(); defer { lock.unlock() }; guard let p = pid, p > 0, !refs.isEmpty else { return false }; return snapPid == p && snapWinTitle == windowTitle }
    var count: Int { lock.lock(); defer { lock.unlock() }; return refs.count }
}
private let gAxStore = AxStore()
private func axAttr(_ el: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success ? v : nil }
private func axStr(_ el: AXUIElement, _ a: String) -> String? { let v = axAttr(el, a); return (v as? String) ?? (v as? NSNumber)?.stringValue }
private func axFrame(_ pObj: AnyObject?, _ sObj: AnyObject?) -> [String: Int]? {
    guard let po = pObj, let so = sObj, CFGetTypeID(po) == AXValueGetTypeID(), CFGetTypeID(so) == AXValueGetTypeID() else { return nil }
    let pav = po as! AXValue, sav = so as! AXValue
    var p = CGPoint.zero, s = CGSize.zero
    guard AXValueGetType(pav) == .cgPoint, AXValueGetType(sav) == .cgSize, AXValueGetValue(pav, .cgPoint, &p), AXValueGetValue(sav, .cgSize, &s) else { return nil }
    return ["x": Int(round(p.x)), "y": Int(round(p.y)), "w": Int(round(s.width)), "h": Int(round(s.height))]
}
private func axActions(_ el: AXUIElement) -> [String] { var n: CFArray?; return (AXUIElementCopyActionNames(el, &n) == .success ? n as? [String] : nil) ?? [] }
private func fetchBatchAx(_ el: AXUIElement, includeChildren: Bool = false) -> (role: String, subrole: String, title: String?, desc: String?, enabled: Bool?, focused: Bool?, frame: [String: Int]?, children: [AXUIElement]?) {
    var cfVals: CFArray?
    if AXUIElementCopyMultipleAttributeValues(el, includeChildren ? _batchAxAttrsWithKids : _batchAxAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &cfVals) == .success, let a = cfVals as? [AnyObject], a.count >= 8 {
        return ((a[0] as? String) ?? "", (a[1] as? String) ?? "", (a[2] as? String) ?? (a[2] as? NSNumber)?.stringValue, (a[3] as? String) ?? (a[3] as? NSNumber)?.stringValue,
                (a[4] as? NSNumber)?.boolValue, (a[5] as? NSNumber)?.boolValue, axFrame(a[6], a[7]), (includeChildren && a.count >= 9) ? (a[8] as? [AXUIElement]) : nil)
    }
    return (axStr(el, kAXRoleAttribute) ?? "", axStr(el, kAXSubroleAttribute) ?? "", axStr(el, kAXTitleAttribute), axStr(el, kAXDescriptionAttribute),
            (axAttr(el, kAXEnabledAttribute) as? NSNumber)?.boolValue, (axAttr(el, kAXFocusedAttribute) as? NSNumber)?.boolValue,
            axFrame(axAttr(el, kAXPositionAttribute), axAttr(el, kAXSizeAttribute)), includeChildren ? (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) : nil)
}
private func collectAxTree(pid: Int32, windowTitle: String?, query: String?, maxDepth: Int, maxNodes: Int, interactiveOnly: Bool, includeActions: Bool = true) -> (nodes: [[String: Any]], map: [String: AXUIElement]) {
    let appEl = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(appEl, 0.5)
    var roots: [AXUIElement] = [appEl]
    if let wins = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !wins.isEmpty {
        if let wt = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !wt.isEmpty {
            let m = wins.filter { (axStr($0, kAXTitleAttribute) ?? "").lowercased().contains(wt) }; roots = m.isEmpty ? [wins[0]] : m
        } else { roots = Array(wins.prefix(3)) }
    }
    let qn = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "", hardMax = min(maxNodes, 500)
    var nodes: [[String: Any]] = [], map: [String: AXUIElement] = [:], nextId = 1
    func walk(_ el: AXUIElement, depth: Int) {
        if nodes.count >= hardMax || depth > maxDepth { return }
        let wantKids = depth < maxDepth, at = fetchBatchAx(el, includeChildren: wantKids), role = at.role, title = clipStr(at.title), desc = clipStr(at.desc)
        let isSec = (role == "AXSecureTextField") || (at.subrole == "AXSecureTextField")
        let valStr: String? = isSec ? "[REDACTED]" : ((!isSec && (_valueBearingRoles.contains(role) || (!qn.isEmpty && !_containerRoles.contains(role)))) ? clipStr(axStr(el, kAXValueAttribute), limit: 100) : nil)
        let hasTxt = (title != nil || desc != nil || valStr != nil)
        let matchQ = qn.isEmpty || (title?.lowercased().contains(qn) ?? false) || (desc?.lowercased().contains(qn) ?? false) || (valStr?.lowercased().contains(qn) ?? false) || role.lowercased().contains(qn)
        let acts = (includeActions && !(interactiveOnly && qn.isEmpty && _containerRoles.contains(role)) && (qn.isEmpty || matchQ)) ? axActions(el) : []
        let keep = !qn.isEmpty ? (matchQ && (hasTxt || !acts.isEmpty || !interactiveOnly)) : (interactiveOnly ? ((_interactiveRoles.contains(role) && (hasTxt || !acts.isEmpty)) || (!acts.isEmpty && role != "AXWindow")) : true)
        if keep {
            let ref = "e\(nextId)"; nextId += 1; map[ref] = el
            var item: [String: Any] = ["ref": ref, "role": role]
            if let t = title { item["title"] = t }; if let d = desc { item["description"] = d }; if let v = valStr { item["value"] = v }
            if let en = at.enabled { item["enabled"] = en }; if let f = at.focused { item["focused"] = f }; if let fr = at.frame { item["frame"] = fr }; if !acts.isEmpty { item["actions"] = acts }
            nodes.append(item)
        }
        if wantKids && nodes.count < hardMax {
            for child in ((_visibleChildRoles.contains(role) ? (axAttr(el, kAXVisibleChildrenAttribute) as? [AXUIElement]) : nil) ?? at.children ?? []) {
                if nodes.count >= hardMax { break }; walk(child, depth: depth + 1)
            }
        }
    }
    for r in roots { if nodes.count >= hardMax { break }; walk(r, depth: 0) }
    return (nodes, map)
}

// MARK: - Destructive Confirm Gate & Shared Helpers
private typealias ToolRes = (ok: Bool, info: [String: Any], error: String?)
private func abortResult() -> ToolRes { (false, ["ok": false, "aborted": true], "Aborted by user double-Esc kill switch (call status(clear_abort: true) to resume)") }
private func destructiveTextHaystack(_ el: AXUIElement, at: (role: String, subrole: String, title: String?, desc: String?, enabled: Bool?, focused: Bool?, frame: [String: Int]?, children: [AXUIElement]?)) -> (haystack: String, label: String) {
    var parts: [String] = []
    for s in [at.title, at.desc, axStr(el, kAXHelpAttribute), (at.role == "AXSecureTextField" || at.subrole == "AXSecureTextField") ? nil : axStr(el, kAXValueAttribute)] {
        if let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { parts.append(t) }
    }
    for c in (at.children ?? (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(6) where axStr(c, kAXRoleAttribute) == "AXStaticText" {
        if let t = (axStr(c, kAXValueAttribute) ?? axStr(c, kAXTitleAttribute))?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { parts.append(t) }
    }
    return (parts.joined(separator: " ").lowercased(), clipStr(parts.first) ?? at.role)
}
private func runConfirmGate(label: String, detail: String, action: String, frame: [String: Int]?, allowLlmConfirm: Bool) -> ToolRes? {
    if allowLlmConfirm { return nil }
    let cid = String(UUID().uuidString.prefix(8)).lowercased(), timeoutSec = min(60, max(0.2, Double(ProcessInfo.processInfo.environment["MAC_CONTROL_CONFIRM_TIMEOUT_SEC"] ?? "") ?? 20))
    var gateEv: [String: Any] = ["event": "confirm_gate", "confirmId": cid, "title": label, "detail": detail, "duration": timeoutSec]
    if let fr = frame, let fx = fr["x"], let fy = fr["y"], let fw = fr["w"], let fh = fr["h"] { gateEv["x"] = Double(fx); gateEv["y"] = Double(fy); gateEv["w"] = Double(fw); gateEv["h"] = Double(fh) }
    let decPath = "\(gCacheDir)/confirm-\(cid).json"; unlink(decPath)
    func deny(_ extra: [String: Any], _ msg: String) -> ToolRes {
        var info: [String: Any] = ["ok": false, "needsPhysicalConfirmation": true, "action": action, "elementTitle": label]
        for (k, v) in extra { info[k] = v }; return (false, info, msg)
    }
    guard (ProcessInfo.processInfo.environment["MAC_CONTROL_CONFIRM_GATE"] ?? "1") != "0" && emitHudEvent(gateEv, ensureRunning: true, waitSocketMs: 150) else {
        return deny(["needsConfirmation": true, "hint": "High-risk destructive action blocked fail-closed (HUD Confirm Gate unavailable)."], "Destructive action requires local physical user confirmation")
    }
    let dl = CFAbsoluteTimeGetCurrent() + timeoutSec
    while CFAbsoluteTimeGetCurrent() < dl {
        if isAbortActive() { unlink(decPath); return deny(["aborted": true], "Aborted by user double-Esc kill switch during confirmation gate") }
        if let d = FileManager.default.contents(atPath: decPath), let dec = parseJSONObject(d)?.low("decision") {
            unlink(decPath); return dec == "allow" ? nil : deny(["deniedByUser": dec == "deny", "timedOut": dec == "timeout"], "Destructive action rejected by local physical Confirm Gate (\(dec))")
        }
        Thread.sleep(forTimeInterval: 0.04)
    }
    unlink(decPath); return deny(["timedOut": true], "Destructive action timed out waiting for local physical confirmation")
}
private func checkDestructiveAtPoint(_ pt: CGPoint, pid: Int32, action: String) -> ToolRes? {
    guard AXIsProcessTrusted() else { return nil }
    var hit: AXUIElement?; guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(pt.x), Float(pt.y), &hit) == .success, var cur = hit else { return nil }
    for _ in 0..<3 {
        let at = fetchBatchAx(cur, includeChildren: true), (hay, label) = destructiveTextHaystack(cur, at: at)
        if _destructiveKeywords.contains(where: { hay.contains($0) }) { return runConfirmGate(label: label, detail: "BG \(action)", action: action, frame: at.frame, allowLlmConfirm: false) }
        guard let parent = axAttr(cur, kAXParentAttribute) else { break }; cur = (parent as! AXUIElement)
    }
    return nil
}
private func previewBlocked(mode: String, action: String, title: String, extra: [String: Any], rect: (Double, Double, Double, Double)?) -> ToolRes {
    let isG = (mode == "guide")
    if let r = rect { emitHudEvent(["event": "annotate", "x": r.0, "y": r.1, "w": r.2, "h": r.3, "title": title, "style": isG ? "pulse" : "box", "duration": 4.0, "clear": false], ensureRunning: true, waitSocketMs: 120) }
    var info: [String: Any] = ["ok": true, "mode": mode, "action": action, "executed": false, isG ? "guided" : "dryRun": true]
    for (k, v) in extra { info[k] = v }; return (true, info, nil)
}

// MARK: - Background Input & Polite Yield
private var gLastFgAgentInputTime: CFAbsoluteTime = 0
private func humanIdleSeconds() -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) }
private func politeYieldIfUserActive() {
    if ["0","false","off","no"].contains(envLow("MAC_CONTROL_POLITE_YIELD")) { return }
    let thresh = Double(ProcessInfo.processInfo.environment["MAC_CONTROL_POLITE_YIELD_SEC"] ?? "") ?? 0.8
    let maxW = Double(ProcessInfo.processInfo.environment["MAC_CONTROL_POLITE_YIELD_MAX_SEC"] ?? "") ?? 2.0, now = CFAbsoluteTimeGetCurrent()
    if now - gLastFgAgentInputTime <= thresh { return }
    let dl = now + maxW; var noted = false
    while CFAbsoluteTimeGetCurrent() < dl && humanIdleSeconds() < thresh {
        if !noted { noted = true; emitHudEvent(["event": "action", "action": "yield", "title": "⏸️ 礼让用户操作", "status": "active"]) }
        Thread.sleep(forTimeInterval: 0.15)
    }
}
private let _keyCodeMap: [String: CGKeyCode] = ["a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,"]":30,"o":31,"u":32,"[":33,"i":34,"p":35,"return":36,"enter":36,"l":37,"j":38,"'":39,"k":40,";":41,"\\":42,",":43,"/":44,"n":45,"m":46,".":47,"tab":48,"space":49,"`":50,"delete":51,"backspace":51,"escape":53,"esc":53,"f1":122,"f2":120,"f3":99,"f4":118,"f5":96,"f6":97,"f7":98,"f8":100,"f9":101,"f10":109,"f11":103,"f12":111,"left":123,"arrow_left":123,"right":124,"arrow_right":124,"down":125,"arrow_down":125,"up":126,"arrow_up":126]
private func parseKeyChord(_ raw: String) -> (flags: CGEventFlags, keyCode: CGKeyCode)? {
    var flags: CGEventFlags = [], primary: CGKeyCode?
    for p in raw.split(whereSeparator: { $0 == "," || $0 == "+" }).map({ $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) where !p.isEmpty {
        switch p {
        case "cmd","command": flags.insert(.maskCommand); case "shift": flags.insert(.maskShift); case "alt","option","opt": flags.insert(.maskAlternate)
        case "ctrl","control": flags.insert(.maskControl); case "fn": flags.insert(.maskSecondaryFn); default: if let kc = _keyCodeMap[p] { primary = kc }
        }
    }
    return primary.map { (flags, $0) }
}
private func attachWindowFields(_ ev: CGEvent, _ wid: Int) { guard wid > 0 else { return }; if let f1 = CGEventField(rawValue: 51) { ev.setIntegerValueField(f1, value: Int64(wid)) }; if let f2 = CGEventField(rawValue: 52) { ev.setIntegerValueField(f2, value: Int64(wid)) } }
private func postEv(_ ev: CGEvent, _ pid: pid_t, _ fg: Bool) { if fg { ev.post(tap: .cghidEventTap) } else { ev.postToPid(pid) } }
private func resolvePt(_ a: [String: Any], _ w: WindowRecord?) -> CGPoint? { guard let x = a.dbl("x"), let y = a.dbl("y") else { return nil }; return (a.low("coord_space", "screen") == "window" && w != nil) ? CGPoint(x: w!.bounds.origin.x + x, y: w!.bounds.origin.y + y) : CGPoint(x: x, y: y) }
private func performBgInput(_ args: [String: Any]) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let action = args.low("action"); guard !action.isEmpty else { return (false, [:], "Missing required parameter: action") }
    let exPid = args.i32("pid"), exWid = args.int("window_id"), appN = args["app"] as? String, fg = args.bool("fallback_foreground"), execMode = readExecMode()
    if execMode == "background" && fg { return (false, ["ok": false, "blockedByMode": "background", "action": action], "Foreground fallback is blocked in 'background' mode") }
    let winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: exPid), pidInfo = resolveRunningPid(appName: appN, explicitPid: exPid ?? winRec?.pid)
    guard let tPid = pidInfo?.pid ?? winRec?.pid else { return (false, [:], "Target application/pid not found") }
    let tApp = pidInfo?.app ?? winRec?.app ?? "pid:\(tPid)", wid = exWid ?? winRec?.windowId ?? 0
    if execMode == "guide" || execMode == "dry_run" {
        let rect: (Double, Double, Double, Double)? = resolvePt(args, winRec).map { ($0.x - 22, $0.y - 22, 44, 44) } ?? winRec.map { (Double($0.bounds.origin.x), Double($0.bounds.origin.y), Double($0.bounds.width), Double($0.bounds.height)) }
        var extra: [String: Any] = ["app": tApp, "pid": Int(tPid)]; if let r = rect { extra["previewBounds"] = ["x": Int(round(r.0)), "y": Int(round(r.1)), "w": Int(round(r.2)), "h": Int(round(r.3))] }
        return previewBlocked(mode: execMode, action: action, title: execMode == "guide" ? "👆 请手动 \(action) · \(tApp)" : "🧪 预演 \(action) · \(tApp)", extra: extra, rect: rect)
    }
    if (action == "click" || action == "double_click"), let pt = resolvePt(args, winRec), let blocked = checkDestructiveAtPoint(pt, pid: tPid, action: action) { return blocked }
    let prevApp = fg ? NSWorkspace.shared.frontmostApplication : nil, prevCursor = fg ? CGEvent(source: nil)?.location : nil; var expPt: CGPoint? = nil
    if fg { politeYieldIfUserActive(); if let o = NSRunningApplication(processIdentifier: tPid) { o.activate(options: []); Thread.sleep(forTimeInterval: 0.08) } }
    defer {
        if fg {
            let cur = CGEvent(source: nil)?.location
            if !(expPt != nil && cur != nil && hypot(cur!.x - expPt!.x, cur!.y - expPt!.y) > 25), let pt = prevCursor { CGWarpMouseCursorPosition(pt) }
            if let pa = prevApp, pa.processIdentifier != tPid { pa.activate(options: []) }
            gLastFgAgentInputTime = CFAbsoluteTimeGetCurrent()
        }
    }
    markGuiActivity(); let modeStr = fg ? "foreground_polite" : "background_pid"
    switch action {
    case "click", "double_click", "right_click":
        guard let pt = resolvePt(args, winRec) else { return (false, [:], "Missing x/y coordinates for \(action)") }; expPt = pt
        let isR = (action == "right_click"), clicks = (action == "double_click") ? 2 : 1
        let dnT: CGEventType = isR ? .rightMouseDown : .leftMouseDown, upT: CGEventType = isR ? .rightMouseUp : .leftMouseUp, btn: CGMouseButton = isR ? .right : .left
        for cs in 1...clicks {
            guard let dn = CGEvent(mouseEventSource: nil, mouseType: dnT, mouseCursorPosition: pt, mouseButton: btn), let up = CGEvent(mouseEventSource: nil, mouseType: upT, mouseCursorPosition: pt, mouseButton: btn) else { return (false, [:], "Failed to create CGEvent") }
            dn.setIntegerValueField(.mouseEventClickState, value: Int64(cs)); up.setIntegerValueField(.mouseEventClickState, value: Int64(cs))
            attachWindowFields(dn, wid); attachWindowFields(up, wid); postEv(dn, tPid, fg); Thread.sleep(forTimeInterval: 0.015); postEv(up, tPid, fg)
            if cs < clicks { Thread.sleep(forTimeInterval: 0.04) }
        }
        emitHudEvent(["event": "action", "action": action, "title": "⚡ 后台\(isR ? "右键" : (clicks == 2 ? "双击" : "点击"))", "detail": "\(tApp) (\(Int(round(pt.x))), \(Int(round(pt.y))))", "status": "active", "quiet": true], ensureRunning: true)
        return (true, ["ok": true, "action": action, "pid": Int(tPid), "app": tApp, "windowId": wid, "x": pt.x, "y": pt.y, "mode": modeStr], nil)
    case "scroll":
        let dy = Int32(args.int("delta_y") ?? -3), dx = Int32(args.int("delta_x") ?? 0)
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return (false, [:], "Failed to create scroll CGEvent") }
        if let pt = resolvePt(args, winRec) { ev.location = pt }; attachWindowFields(ev, wid); postEv(ev, tPid, fg)
        emitHudEvent(["event": "action", "action": "scroll", "title": "↕️ 后台滚动", "detail": tApp, "status": "active", "quiet": true], ensureRunning: true)
        return (true, ["ok": true, "action": "scroll", "pid": Int(tPid), "app": tApp, "deltaY": Int(dy), "deltaX": Int(dx)], nil)
    case "type":
        guard let text = args["text"] as? String else { return (false, [:], "Missing text parameter for type action") }
        let u16 = Array(text.utf16); var i = 0
        while i < u16.count {
            var end = min(i + 16, u16.count)
            if end < u16.count && end > i + 1 && (0xD800...0xDBFF).contains(u16[end - 1]) { end -= 1 }
            var sl = Array(u16[i..<end])
            guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return (false, [:], "Failed to create keyboard CGEvent") }
            dn.flags = []; up.flags = []; sl.withUnsafeMutableBufferPointer { dn.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress); up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
            postEv(dn, tPid, fg); postEv(up, tPid, fg); i = end
        }
        emitHudEvent(["event": "action", "action": "type", "title": "⌨️ 后台输入", "detail": "\(tApp) · \(text.count) 字符", "status": "active", "quiet": true], ensureRunning: true)
        return (true, ["ok": true, "action": "type", "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr], nil)
    case "key":
        guard let keys = args["keys"] as? String, let ch = parseKeyChord(keys) else { return (false, [:], "Invalid or missing keys parameter") }
        guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: ch.keyCode, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: ch.keyCode, keyDown: false) else { return (false, [:], "Failed to create keyboard CGEvent") }
        dn.flags = ch.flags; up.flags = []; postEv(dn, tPid, fg); Thread.sleep(forTimeInterval: 0.015); postEv(up, tPid, fg)
        emitHudEvent(["event": "action", "action": "hotkey", "title": "⌨️ 后台按键", "detail": tApp, "status": "active", "quiet": true], ensureRunning: true)
        return (true, ["ok": true, "action": "key", "pid": Int(tPid), "app": tApp, "keys": keys, "mode": modeStr], nil)
    default: return (false, [:], "Unsupported bg_input action: \(action)")
    }
}
private func performAxAction(_ args: [String: Any]) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let action = args.low("action", "press"); var targetEl: AXUIElement?
    if let ref = args["ref"] as? String, !ref.isEmpty {
        targetEl = gAxStore.get(ref, expectedPid: resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid"))?.pid)
        guard targetEl != nil else { return (false, [:], "Unknown or expired AX ref '\(ref)'. Call ax_tree first.") }
    } else {
        guard let pInfo = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid")), let q = args.str("query"), !q.isEmpty else { return (false, [:], "Provide either 'ref' or ('app'/'pid' + 'query')") }
        let (nodes, map) = collectAxTree(pid: pInfo.pid, windowTitle: args["window_title"] as? String, query: q, maxDepth: 6, maxNodes: 20, interactiveOnly: false, includeActions: false)
        if let rf = args.str("role"), !rf.isEmpty {
            guard let m = nodes.first(where: { ($0["role"] as? String) == rf }), let ref = m["ref"] as? String else { return (false, [:], "No matching AX element for query '\(q)' with role '\(rf)'") }
            targetEl = map[ref]
        } else { targetEl = map["e1"] }
        guard targetEl != nil else { return (false, [:], "No matching AX element for query '\(q)'") }
    }
    guard let el = targetEl else { return (false, [:], "AX element missing") }
    let at = fetchBatchAx(el, includeChildren: action == "press" || action == "confirm"), execMode = readExecMode()
    if execMode == "guide" || execMode == "dry_run" {
        let lbl = clipStr(at.title) ?? clipStr(at.desc) ?? (at.role.isEmpty ? action : at.role)
        let rect = at.frame.flatMap { f in f["x"].flatMap { x in f["y"].flatMap { y in f["w"].flatMap { w in f["h"].map { (Double(x), Double(y), Double(w), Double($0)) } } } } }
        var extra: [String: Any] = ["elementTitle": lbl]; if let fr = at.frame { extra["frame"] = fr }
        return previewBlocked(mode: execMode, action: action, title: execMode == "guide" ? "👆 请手动操作：\(lbl)" : "🧪 预演 \(action)：\(lbl)", extra: extra, rect: rect)
    }
    if action == "press" || action == "confirm" {
        let (hay, lbl) = destructiveTextHaystack(el, at: at), allowLlm = (ProcessInfo.processInfo.environment["MAC_CONTROL_ALLOW_LLM_CONFIRM"] == "1") && args.bool("confirmed")
        if _destructiveKeywords.contains(where: { hay.contains($0) }), let blocked = runConfirmGate(label: lbl, detail: "AX \(action)", action: action, frame: at.frame, allowLlmConfirm: allowLlm) { return blocked }
    }
    markGuiActivity()
    let err: AXError, hAct: String, hTitle: String; var hDet: String? = nil
    switch action {
    case "press": err = AXUIElementPerformAction(el, kAXPressAction as CFString); hAct = "perform_action"; hTitle = "⚡ 后台点击控件"
    case "confirm": err = AXUIElementPerformAction(el, kAXConfirmAction as CFString); hAct = "perform_action"; hTitle = "⚡ 后台确认控件"
    case "show_menu": err = AXUIElementPerformAction(el, kAXShowMenuAction as CFString); hAct = "menu"; hTitle = "⚡ 后台展开菜单"
    case "raise": err = AXUIElementPerformAction(el, kAXRaiseAction as CFString); hAct = "window"; hTitle = "🪟 后台前置窗口"
    case "focus": err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue); hAct = "perform_action"; hTitle = "⚡ 后台聚焦控件"
    case "set_value": guard let v = args["value"] as? String else { return (false, [:], "Missing 'value' parameter for set_value") }; err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, v as CFString); hAct = "set_value"; hTitle = "⚡ 后台设值"; hDet = "\(v.count) 字符"
    default: return (false, [:], "Unsupported ax_action '\(action)'")
    }
    var ev: [String: Any] = ["event": "action", "action": hAct, "title": hTitle, "status": "active", "quiet": true]; if let d = hDet { ev["detail"] = d }; emitHudEvent(ev, ensureRunning: true)
    return err == .success ? (true, ["ok": true, "action": action, "role": at.role], nil) : (false, ["ok": false, "action": action, "axError": Int(err.rawValue)], "AX action '\(action)' failed with AXError \(err.rawValue)")
}

// MARK: - MCP Tools: annotate, wait_for_change, capture, status, batch
private func runAnnotateTool(_ args: [String: Any]) -> ToolRes {
    if args.bool("clear") { return (true, ["ok": true, "clear": true, "delivered": emitHudEvent(["event": "annotate", "clear": true])], nil) }
    guard let x = args.dbl("x"), let y = args.dbl("y"), let w = args.dbl("width") ?? args.dbl("w"), let h = args.dbl("height") ?? args.dbl("h"), w > 0, h > 0 else { return (false, [:], "Provide valid x, y, width, height (>0) or clear: true") }
    let rs = args.low("style", "box"), style = (rs == "circle" || rs == "pulse") ? rs : "box", dur = min(15, max(0.5, args.dbl("duration_sec") ?? 4)), lbl = clipStr(args["label"] as? String, limit: 80)
    var ev: [String: Any] = ["event": "annotate", "x": x, "y": y, "w": w, "h": h, "style": style, "duration": dur, "clear": false]; if let l = lbl { ev["title"] = l }
    var info: [String: Any] = ["ok": true, "clear": false, "delivered": emitHudEvent(ev, ensureRunning: true, waitSocketMs: 120), "style": style, "durationSec": dur, "bounds": ["x": x, "y": y, "width": w, "height": h]]
    if let l = lbl { info["label"] = l }; return (true, info, nil)
}
private func runWaitForChangeStep(_ args: [String: Any]) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let exWid = args.int("window_id"), appN = args.str("app"), disp = args.int("display") ?? 1, reg = args["region"] as? [String: Any]
    let toMs = min(10000, max(100, args.int("timeout_ms") ?? 2500)), stMs = min(2000, max(0, args.int("settle_ms") ?? 150)), poMs = min(500, max(20, args.int("poll_ms") ?? 40)), minH = min(32, max(1, args.int("min_hamming") ?? 3))
    let winRec = (exWid != nil || !(appN ?? "").isEmpty) ? resolveWindowRecord(appName: appN, windowId: exWid, pid: nil) : nil, tWid = exWid ?? winRec?.windowId
    func sampleHash() -> UInt64? {
        if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess(), let h = WarmStreamManager.shared.grabDHash(windowId: tWid, winRec: winRec, displayIndex: disp, region: reg) { return h }
        guard let raw = captureRawCGImage(windowId: tWid, winRec: winRec, displayIndex: disp, format: "jpeg", scale: 1.0, allowStatic: true) else { return nil }
        return computeDHash(cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: nil).image)
    }
    guard let base = sampleHash() else { return (false, ["ok": false], "Unable to capture baseline frame") }
    var prev = base, saw = false, settled = false; let t0 = CFAbsoluteTimeGetCurrent(); var lastCh = t0
    while (CFAbsoluteTimeGetCurrent() - t0) < Double(toMs) / 1000 {
        if isAbortActive() { return abortResult() }
        Thread.sleep(forTimeInterval: Double(poMs) / 1000); guard let cur = sampleHash() else { continue }; let now = CFAbsoluteTimeGetCurrent()
        if !saw { if hammingDistance(cur, base) >= minH { saw = true; lastCh = now; if stMs == 0 { prev = cur; settled = true; break } } }
        else if hammingDistance(cur, prev) > 1 { lastCh = now }
        else if (now - lastCh) >= Double(stMs) / 1000 { prev = cur; settled = true; break }
        prev = cur
    }
    return (true, ["ok": true, "changed": saw, "settled": settled, "timedOut": !settled, "waitedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)), "settleMs": stMs, "frameHash": dHashHex(prev)], nil)
}
private func runCaptureTool(_ args: [String: Any]) -> (content: [[String: Any]], isError: Bool) {
    let t0 = CFAbsoluteTimeGetCurrent(), exWid = args.int("window_id"), appN = args.str("app"), disp = args.int("display") ?? 1
    let fmt = (args.low("format", "jpeg") == "png") ? "png" : "jpeg", qual = args.dbl("quality") ?? 0.78, scale = args.dbl("scale") ?? 1.0
    let reg = args["region"] as? [String: Any], mw = args.int("max_width"), skipUnc = args.bool("skip_if_unchanged"), som = args.bool("som"), somMax = min(150, max(5, args.int("som_max_nodes") ?? 60)), saveP = args.str("save_path")
    var winRec: WindowRecord? = nil, tWid = exWid
    if exWid != nil || !(appN ?? "").isEmpty {
        winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: nil); tWid = exWid ?? winRec?.windowId
        if tWid == nil { return ([["type": "text", "text": jsonString(["ok": false, "error": "No window found for app '\(appN ?? "")'"])]], true) }
    }
    guard let raw = captureRawCGImage(windowId: tWid, winRec: winRec, displayIndex: disp, format: fmt, scale: scale, maxWidth: reg == nil ? mw : nil, allowStatic: false) else {
        return ([["type": "text", "text": jsonString(["ok": false, "error": "Capture failed on all backends"])]], true)
    }
    let cropOnly = cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: som ? nil : mw)
    let hash = computeDHash(cropOnly.image), regTag = cropOnly.regionOrigin.map { "\($0["x"] ?? 0),\($0["y"] ?? 0),\(cropOnly.lw)x\(cropOnly.lh)" } ?? "full"
    let hSt = gFrameHashCache.checkAndUpdate(key: "\(tWid.map { "win:\($0)" } ?? "disp:\(disp)"):\(regTag):\(mw ?? 0):som=\(som ? 1 : 0)", hash: hash)
    let somPid = som ? (winRec?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier) : nil
    var meta: [String: Any] = ["ok": true, "backend": raw.backend, "format": fmt, "logicalWidth": cropOnly.lw, "logicalHeight": cropOnly.lh, "frameHash": dHashHex(hash), "changed": hSt.changed]
    if let wid = tWid { meta["windowId"] = wid }; if let ro = cropOnly.regionOrigin { meta["regionOrigin"] = ro }
    if let w = winRec { meta["pid"] = Int(w.pid); meta["app"] = w.app; meta["bounds"] = ["x": Int(round(w.bounds.origin.x)), "y": Int(round(w.bounds.origin.y)), "width": Int(round(w.bounds.width)), "height": Int(round(w.bounds.height))] } else { meta["display"] = disp }
    if skipUnc && !hSt.changed && (!som || gAxStore.matches(pid: somPid, windowTitle: winRec?.title)) {
        meta["pixelWidth"] = cropOnly.image.width; meta["pixelHeight"] = cropOnly.image.height
        meta["scaleX"] = round(Double(cropOnly.image.width) / Double(cropOnly.lw) * 1000) / 1000; meta["scaleY"] = round(Double(cropOnly.image.height) / Double(cropOnly.lh) * 1000) / 1000
        meta["skippedImage"] = true; meta["sizeBytes"] = 0; meta["elapsedMs"] = Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000))
        return ([["type": "text", "text": jsonString(meta)]], false)
    }
    var finalImg = cropOnly.image
    if som {
        meta["som"] = true
        if let pid = somPid, pid > 0 {
            let (axNodes, axMap) = collectAxTree(pid: pid, windowTitle: winRec?.title, query: nil, maxDepth: 6, maxNodes: somMax, interactiveOnly: true, includeActions: false)
            gAxStore.replaceSnapshot(axMap, pid: pid, windowTitle: winRec?.title)
            let ox = winRec.map { Double($0.bounds.origin.x) } ?? (displayInfoForIndex(disp).map { Double($0.bounds.origin.x) } ?? 0)
            let oy = winRec.map { Double($0.bounds.origin.y) } ?? (displayInfoForIndex(disp).map { Double($0.bounds.origin.y) } ?? 0)
            let proc = cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: mw, somNodes: axNodes, capOriginX: ox, capOriginY: oy)
            finalImg = proc.image; meta["somCount"] = proc.drawn.count; meta["somElements"] = proc.drawn
        } else { meta["somCount"] = 0; meta["somElements"] = [] }
    }
    meta["pixelWidth"] = finalImg.width; meta["pixelHeight"] = finalImg.height
    meta["scaleX"] = round(Double(finalImg.width) / Double(cropOnly.lw) * 1000) / 1000; meta["scaleY"] = round(Double(finalImg.height) / Double(cropOnly.lh) * 1000) / 1000
    guard let enc = encodeCGImage(finalImg, format: fmt, quality: qual) else { return ([["type": "text", "text": jsonString(["ok": false, "error": "CGImage encode failed"])]], true) }
    if let sp = saveP, !sp.isEmpty {
        let exp = (sp as NSString).expandingTildeInPath
        do { try FileManager.default.createDirectory(atPath: (exp as NSString).deletingLastPathComponent, withIntermediateDirectories: true); try enc.write(to: URL(fileURLWithPath: exp)); chmod(exp, 0o600); meta["savedPath"] = sp }
        catch { meta["saveError"] = error.localizedDescription }
    }
    meta["sizeBytes"] = enc.count; meta["elapsedMs"] = Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000))
    emitHudEvent(["event": "capture_flash", "title": "📸 后台抓帧", "detail": winRec?.app ?? "显示器 \(disp)", "status": "active", "quiet": true])
    return ([["type": "image", "data": enc.base64EncodedString(), "mimeType": fmt == "png" ? "image/png" : "image/jpeg"], ["type": "text", "text": jsonString(meta)]], false)
}
private func buildStatusDict() -> [String: Any] {
    var sck = false, warm = false; if #available(macOS 14.0, *) { sck = true; warm = WarmStreamManager.shared.isStreamActive }
    return ["ok": true, "version": "2.2.0", "execMode": readExecMode(), "axTrusted": AXIsProcessTrusted(), "screenCaptureAccess": CGPreflightScreenCaptureAccess(), "screenCaptureKitAvailable": sck, "warmStreamActive": warm, "skyLightAvailable": gSkyLightAvailable, "aborted": isAbortActive(), "cachedAxNodes": gAxStore.count, "idleSeconds": round(humanIdleSeconds() * 100) / 100, "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? ""]
}
private func executeTool(name: String, args: [String: Any]) -> (content: [[String: Any]], isError: Bool) {
    func wrap(_ r: ToolRes) -> ([[String: Any]], Bool) { var p = r.info; if let e = r.error { p["error"] = e }; return ([["type": "text", "text": jsonString(p)]], !r.ok) }
    switch name {
    case "status": if args.bool("clear_abort") { clearAbortFlag() }; return ([["type": "text", "text": jsonString(buildStatusDict())]], false)
    case "windows":
        let t0 = CFAbsoluteTimeGetCurrent(), list: [[String: Any]] = listAppWindows(appFilter: args["app"] as? String, onScreenOnly: false).map { w in ["windowId": w.windowId, "pid": Int(w.pid), "app": w.app, "title": w.title, "bounds": ["x": Int(round(w.bounds.origin.x)), "y": Int(round(w.bounds.origin.y)), "width": Int(round(w.bounds.width)), "height": Int(round(w.bounds.height))], "layer": w.layer, "isOnScreen": w.isOnScreen] }
        return ([["type": "text", "text": jsonString(["ok": true, "count": list.count, "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "", "elapsedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)), "windows": list])]], false)
    case "capture": return runCaptureTool(args)
    case "ax_tree":
        let t0 = CFAbsoluteTimeGetCurrent(); guard let pi = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid")) else { return ([["type": "text", "text": jsonString(["ok": false, "error": "Target app/pid not running"])]], true) }
        let wt = args["window_title"] as? String, (nodes, map) = collectAxTree(pid: pi.pid, windowTitle: wt, query: args["query"] as? String, maxDepth: min(12, max(1, args.int("max_depth") ?? 6)), maxNodes: min(500, max(1, args.int("max_nodes") ?? 80)), interactiveOnly: args.bool("interactive_only", true))
        gAxStore.replaceSnapshot(map, pid: pi.pid, windowTitle: wt)
        return ([["type": "text", "text": jsonString(["ok": true, "pid": Int(pi.pid), "app": pi.app, "count": nodes.count, "elapsedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)), "nodes": nodes])]], false)
    case "ax_action": return wrap(performAxAction(args))
    case "bg_input": return wrap(performBgInput(args))
    case "annotate": return wrap(runAnnotateTool(args))
    case "batch":
        let t0 = CFAbsoluteTimeGetCurrent(); if isAbortActive() { return wrap(abortResult()) }; markGuiActivity()
        let steps = args["steps"] as? [[String: Any]] ?? [], stopOnErr = args.bool("stop_on_error", true)
        let pauseOnMove = (args["pause_on_mouse_move"] as? Bool) ?? steps.contains { ($0["args"] as? [String: Any] ?? $0).bool("fallback_foreground") }
        var expCur = CGEvent(source: nil)?.location, results: [[String: Any]] = [], anyFail = false, paused = false, aborted = false
        for (idx, step) in steps.enumerated() {
            if isAbortActive() { anyFail = true; aborted = true; results.append(["step": idx, "tool": "abort_guard", "ok": false, "aborted": true, "error": "Aborted by user double-Esc kill switch"]); break }
            if pauseOnMove, idx > 0, let exp = expCur, let cur = CGEvent(source: nil)?.location, hypot(cur.x - exp.x, cur.y - exp.y) > 25 {
                anyFail = true; paused = true; emitHudEvent(["event": "action", "action": "yield", "title": "✋ 检测到鼠标接管，已暂停", "status": "warning"], ensureRunning: true)
                results.append(["step": idx, "tool": "takeover_guard", "ok": false, "pausedByHuman": true, "error": "Paused: user moved physical mouse"]); break
            }
            let tool = step.low("tool"), sa = step["args"] as? [String: Any] ?? step
            if tool == "sleep" { let ms = min(5000, max(0, sa.int("ms") ?? 100)); Thread.sleep(forTimeInterval: Double(ms) / 1000); results.append(["step": idx, "tool": "sleep", "ok": true, "ms": ms]); continue }
            let r: ToolRes = tool == "ax_action" ? performAxAction(sa) : tool == "bg_input" ? performBgInput(sa) : tool == "wait_for_change" ? runWaitForChangeStep(sa) : tool == "annotate" ? runAnnotateTool(sa) : (false, [:], "Unsupported batch step '\(tool)'")
            if pauseOnMove && tool == "bg_input" && sa.bool("fallback_foreground") { expCur = CGEvent(source: nil)?.location }
            var e = r.info; e["step"] = idx; e["tool"] = tool; e["ok"] = r.ok; if let err = r.error { e["error"] = err }; results.append(e)
            if (r.info["aborted"] as? Bool) == true { aborted = true }
            if !r.ok { anyFail = true; if stopOnErr || aborted { break } }
        }
        var content: [[String: Any]] = [], capSum: [String: Any]? = nil
        if !paused && !aborted, let capCfg = args["capture_after"] as? [String: Any] {
            let dMs = min(3000, max(0, capCfg.int("delay_ms") ?? 150)); if dMs > 0 { Thread.sleep(forTimeInterval: Double(dMs) / 1000) }
            for item in runCaptureTool(capCfg).content {
                if (item["type"] as? String) == "image" { content.append(item) }
                else if let txt = item["text"] as? String, let d = txt.data(using: .utf8), let o = parseJSONObject(d) { capSum = o }
            }
        }
        var sum: [String: Any] = ["ok": !anyFail, "completedSteps": results.count, "totalSteps": steps.count, "elapsedMs": Int(round((CFAbsoluteTimeGetCurrent() - t0) * 1000)), "results": results]
        if paused { sum["pausedByHuman"] = true }; if aborted { sum["aborted"] = true }; if let cs = capSum { sum["capture"] = cs }
        content.append(["type": "text", "text": jsonString(sum)]); return (content, anyFail)
    default: return ([["type": "text", "text": jsonString(["ok": false, "error": "Unknown tool: \(name)"])]], true)
    }
}

// MARK: - Compact MCP Tool Schemas
private func prop(_ t: String, _ d: String, _ en: [String]? = nil, _ extra: [String: Any] = [:]) -> [String: Any] {
    var m: [String: Any] = ["type": t, "description": d]; if let e = en { m["enum"] = e }; for (k, v) in extra { m[k] = v }; return m
}
private func toolSchema(_ name: String, _ desc: String, _ props: [String: Any], _ req: [String] = []) -> [String: Any] {
    var sc: [String: Any] = ["type": "object", "properties": props]; if !req.isEmpty { sc["required"] = req }
    return ["name": name, "description": desc, "inputSchema": sc]
}
private let _toolSchemas: [[String: Any]] = [
    toolSchema("windows", "Fast (<10ms) CGWindowList query returning open macOS window IDs, PIDs, apps, titles, and bounds.", ["app": prop("string", "Optional app/title filter.")]),
    toolSchema("capture", "Ultra-fast ScreenCaptureKit capture (warm SCStream + occluded windows) with JPEG/PNG, dHash, region, max_width, SoM, and skip_if_unchanged.", [
        "app": prop("string", "Target app."), "window_id": prop("integer", "Explicit CGWindowID."), "display": prop("integer", "1-based display index."),
        "format": prop("string", "Output format.", ["jpeg","png"]), "quality": prop("number", "JPEG quality 0.1-1.0."), "scale": prop("number", "Scale relative to logical pts."),
        "region": prop("object", "Logical crop {x,y,width,height}.", nil, ["properties": ["x":["type":"number"],"y":["type":"number"],"width":["type":"number"],"height":["type":"number"]]]),
        "max_width": prop("integer", "Pixel width cap (160-4096)."), "skip_if_unchanged": prop("boolean", "Omit image if dHash unchanged."),
        "som": prop("boolean", "Set-of-Mark AX overlay."), "som_max_nodes": prop("integer", "Max SoM nodes (cap 150)."), "save_path": prop("string", "Optional output file path."),
    ]),
    toolSchema("ax_tree", "Inspect sparse AXUIElement tree without stealing focus; returns refs (e1, e2, ...).", [
        "app": prop("string", "Target app or bundle ID."), "pid": prop("integer", "Explicit PID."), "window_title": prop("string", "Window title filter."),
        "query": prop("string", "Substring filter."), "max_depth": prop("integer", "Max depth (default 6)."), "max_nodes": prop("integer", "Max nodes (default 80, cap 500)."),
        "interactive_only": prop("boolean", "Filter interactive elements (default true)."),
    ]),
    toolSchema("ax_action", "Zero-focus AXUIElement action (press/set_value/confirm/show_menu/focus/raise) with physical Confirm Gate.", [
        "ref": prop("string", "AX ref from ax_tree."), "app": prop("string", "Target app."), "pid": prop("integer", "Target PID."),
        "window_title": prop("string", "Window title filter."), "query": prop("string", "Query when ref omitted."), "role": prop("string", "AX role filter."),
        "action": prop("string", "AX action.", ["press","set_value","confirm","show_menu","focus","raise"]), "value": prop("string", "Value for set_value."), "confirmed": prop("boolean", "Legacy opt-in flag."),
    ], ["action"]),
    toolSchema("bg_input", "Route clicks, scrolls, Unicode typing, or key chords to a background app PID without hijacking cursor.", [
        "app": prop("string", "Target app."), "pid": prop("integer", "Target PID."), "window_id": prop("integer", "Target CGWindowID."),
        "action": prop("string", "Input action.", ["click","double_click","right_click","scroll","type","key"]),
        "x": prop("number", "X coord."), "y": prop("number", "Y coord."), "coord_space": prop("string", "Coordinate origin.", ["screen","window"]),
        "text": prop("string", "Text for type."), "keys": prop("string", "Key chord."), "delta_y": prop("integer", "Vertical scroll."), "delta_x": prop("integer", "Horizontal scroll."),
        "fallback_foreground": prop("boolean", "Polite foreground fallback."),
    ], ["action"]),
    toolSchema("batch", "Execute multiple ax_action/bg_input/wait_for_change/annotate/sleep steps + optional capture_after in one round-trip.", [
        "steps": prop("array", "Ordered list of {tool, args}.", nil, ["items": ["type": "object"]]),
        "stop_on_error": prop("boolean", "Stop on first error."), "pause_on_mouse_move": prop("boolean", "Pause on >25pt human mouse move."),
        "capture_after": prop("object", "Optional capture config + delay_ms."),
    ], ["steps"]),
    toolSchema("annotate", "Draw non-intrusive HUD highlight/callout (box/circle/pulse + label) without clicking.", [
        "x": prop("number", "Top-left X."), "y": prop("number", "Top-left Y."), "width": prop("number", "Width."), "height": prop("number", "Height."),
        "label": prop("string", "Optional label."), "style": prop("string", "Style.", ["box","circle","pulse"]), "duration_sec": prop("number", "Duration (0.5-15s)."), "clear": prop("boolean", "Clear annotations."),
    ]),
    toolSchema("status", "Inspect native engine capabilities, permissions, warm stream, abort flag, idle time, and cached AX nodes.", ["clear_abort": prop("boolean", "Clear abort flag.")]),
]

// MARK: - Cursor StdioFramer (EINTR-Safe, Header-Order Agnostic, Overflow-Safe)
private enum WireStyle { case ndjson, contentLength }
private let gSepCRLF = Data([13, 10, 13, 10]), gSepLF = Data([10, 10]), gMaxFrameBytes = 64 * 1024 * 1024
private final class StdioFramer {
    private var buf = Data(), pos = 0, scanPos = 0, pendingBody: (start: Int, end: Int)? = nil, chunk = [UInt8](repeating: 0, count: 65536)
    private func compact() {
        if pos >= buf.count { buf.removeAll(keepingCapacity: true); pos = 0; scanPos = 0 }
        else if pos > 65536 { buf.removeSubrange(0..<pos); scanPos = max(0, scanPos - pos); pos = 0 }
    }
    private func isHeaderLine(_ slice: Data) -> Bool {
        var saw = false
        for b in slice { if b == 58 { return saw }; if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 45 { saw = true } else { return false } }
        return false
    }
    func readNextMessage() -> (data: Data, style: WireStyle)? {
        while true {
            if let msg = tryPopFrame() { return msg }
            var n: Int; repeat { n = Darwin.read(STDIN_FILENO, &chunk, chunk.count) } while n < 0 && errno == EINTR
            if n <= 0 {
                if pos < buf.count { let rem = buf[pos...].drop(while: { $0 == 10 || $0 == 13 || $0 == 32 || $0 == 9 }); buf.removeAll(); pos = 0; scanPos = 0; if !rem.isEmpty { return (Data(rem), .ndjson) } }
                return nil
            }
            buf.append(chunk, count: n)
        }
    }
    private func tryPopFrame() -> (Data, WireStyle)? {
        if let p = pendingBody { guard buf.count >= p.end else { return nil }; let b = buf.subdata(in: p.start..<p.end); pos = p.end; scanPos = p.end; pendingBody = nil; compact(); return (b, .contentLength) }
        while pos < buf.count && (buf[pos] == 10 || buf[pos] == 13) { pos += 1 }
        if scanPos < pos { scanPos = pos }
        guard let nl = buf[scanPos...].firstIndex(of: 10) else { scanPos = buf.count; return nil }
        if isHeaderLine(buf[pos..<nl]) {
            let rC = buf.range(of: gSepCRLF, in: pos..<buf.count), rL = buf.range(of: gSepLF, in: pos..<buf.count)
            guard let s = (rC != nil && rL != nil) ? (rC!.lowerBound <= rL!.lowerBound ? rC : rL) : (rC ?? rL) else { return nil }
            var clen = -1
            for line in (String(data: buf[pos..<s.lowerBound], encoding: .utf8) ?? "").components(separatedBy: .newlines) where line.lowercased().hasPrefix("content-length:") {
                clen = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? -1
            }
            if clen < 0 || clen > gMaxFrameBytes { pos = s.upperBound; scanPos = pos; compact(); return tryPopFrame() }
            let end = s.upperBound + clen
            if buf.count >= end { let b = buf.subdata(in: s.upperBound..<end); pos = end; scanPos = end; compact(); return (b, .contentLength) }
            pendingBody = (s.upperBound, end); return nil
        }
        let line = buf[pos..<nl].drop(while: { $0 == 32 || $0 == 9 || $0 == 13 }); pos = nl + 1; scanPos = pos; compact()
        return line.isEmpty ? tryPopFrame() : (Data(line), .ndjson)
    }
}
private func writeAll(_ data: Data) {
    data.withUnsafeBytes { ptr in
        guard let base = ptr.baseAddress else { return }; var w = 0
        while w < data.count { let n = Darwin.write(STDOUT_FILENO, base.advanced(by: w), data.count - w); if n < 0 { if errno == EINTR { continue }; break }; if n == 0 { break }; w += n }
    }
}
private func writeMessage(_ obj: [String: Any], style: WireStyle) {
    guard let body = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
    if style == .contentLength { writeAll(Data("Content-Length: \(body.count)\r\n\r\n".utf8)); writeAll(body) } else { writeAll(body); writeAll(Data([10])) }
}
private func handleRpcMessage(_ msg: [String: Any], style: WireStyle) {
    guard let idVal = msg["id"], !(idVal is NSNull) else { return }
    switch msg["method"] as? String ?? "" {
    case "initialize": writeMessage(["jsonrpc": "2.0", "id": idVal, "result": ["protocolVersion": ((msg["params"] as? [String: Any])?["protocolVersion"] as? String) ?? "2024-11-05", "capabilities": ["tools": [:]], "serverInfo": ["name": "mac-control-native", "version": "2.2.0"]]], style: style)
    case "ping": writeMessage(["jsonrpc": "2.0", "id": idVal, "result": [:]], style: style)
    case "tools/list": writeMessage(["jsonrpc": "2.0", "id": idVal, "result": ["tools": _toolSchemas]], style: style)
    case "tools/call":
        let p = msg["params"] as? [String: Any] ?? [:], r = executeTool(name: p.str("name") ?? "", args: p["arguments"] as? [String: Any] ?? [:])
        writeMessage(["jsonrpc": "2.0", "id": idVal, "result": ["content": r.content, "isError": r.isError]], style: style)
    default: writeMessage(["jsonrpc": "2.0", "id": idVal, "error": ["code": -32601, "message": "Method not found: \(msg["method"] as? String ?? "")"]], style: style)
    }
}
if CommandLine.arguments.dropFirst().contains("--self-test") {
    writeAll(Data((jsonString(["ok": true, "status": buildStatusDict(), "windowCount": listAppWindows(appFilter: nil, onScreenOnly: false).count, "toolCount": _toolSchemas.count]) + "\n").utf8)); exit(0)
}
signal(SIGPIPE, SIG_IGN)
private let framer = StdioFramer()
while let frame = framer.readNextMessage() { if let obj = parseJSONObject(frame.data) { handleRpcMessage(obj, style: frame.style) } }
