import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox
import Vision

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
private func envStr(_ k: String) -> String? { let v = (ProcessInfo.processInfo.environment[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines); return v.isEmpty ? nil : v }
private func envLow(_ k: String) -> String { (envStr(k) ?? "").lowercased() }
private func normalizePathNoSymlinks(_ p: String) -> String {
    var s = p
    while s.contains("//") { s = s.replacingOccurrences(of: "//", with: "/") }
    if s.count > 1 && s.hasSuffix("/") { s.removeLast() }
    return s
}
private func xdgPath(_ envKey: String, _ rel: String) -> String {
    let base = normalizePathNoSymlinks(envStr(envKey) ?? "\(FileManager.default.homeDirectoryForCurrentUser.path)/\(rel)")
    return base == "/" ? "/antigravity-mac-control" : "\(base)/antigravity-mac-control"
}
private func fnv1aHex(_ s: String) -> String {
    var h: UInt64 = 14695981039346656037
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
    return String(format: "%012llx", h & 0xFFFFFFFFFFFF)
}
private func resolveShortSocketDir(_ cacheDir: String) -> String {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX)); let len = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
    let tmpBase = (len > 1 && len < buf.count ? String(cString: buf) : NSTemporaryDirectory()).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let shortDir = "/\(tmpBase)/ag-mc-\(getuid())"; var st = stat()
    if lstat(shortDir, &st) == 0 && ((st.st_mode & S_IFMT) != S_IFDIR || (st.st_mode & S_IFMT) == S_IFLNK || st.st_uid != getuid()) { return cacheDir }
    try? FileManager.default.createDirectory(atPath: shortDir, withIntermediateDirectories: true); chmod(shortDir, 0o700)
    return shortDir
}
private let gCacheDir = xdgPath("XDG_CACHE_HOME", ".cache"), gDefaultConfigFile = "\(xdgPath("XDG_CONFIG_HOME", ".config"))/hud.json"
private let gAbortPath = "\(gCacheDir)/abort.flag", gActivityPath = "\(gCacheDir)/last-gui-activity"
private let gBrokerPidPath = "\(gCacheDir)/broker.pid", gBrokerMetaPath = "\(gCacheDir)/broker.meta"
private let gBrokerLockPath = "\(gCacheDir)/broker.lock", gBrokerStartLockPath = "\(gCacheDir)/broker-start.lock"
private let gScriptsDir = envStr("MAC_CONTROL_SCRIPTS_DIR")
private let gRGBSpace = CGColorSpaceCreateDeviceRGB(), gGraySpace = CGColorSpaceCreateDeviceGray()
private let gJpegUTI = UTType.jpeg.identifier as CFString, gPngUTI = UTType.png.identifier as CFString
private let gSkyLightAvailable: Bool = { guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return false }; dlclose(h); return true }()
private let gVirtualDisplayAvailable: Bool = NSClassFromString("CGVirtualDisplay") != nil
private let gAgentEventMagic: Int64 = 0x4D434147 // "MCAG" — distinguishes broker-injected CGEvents from physical human HID events
private let gHudSocketPath: String = {
    let direct = "\(gCacheDir)/hud.sock"; if direct.utf8.count < 100 { return direct }
    return "\(resolveShortSocketDir(gCacheDir))/hud.sock"
}()
private let gBrokerSocketPath: String = {
    let direct = "\(gCacheDir)/broker.sock"; if direct.utf8.count < 100 { return direct }
    return "\(resolveShortSocketDir(gCacheDir))/b-\(fnv1aHex(gCacheDir)).sock"
}()
private let gBinarySignature: String = {
    if let h = envStr("MAC_CONTROL_BIN_HASH") { return h }
    let path = CommandLine.arguments.first ?? ""; var st = stat()
    if stat(path, &st) == 0 { return "\(st.st_ino)-\(st.st_size)-\(st.st_mtimespec.tv_sec)" }
    return "2.3.0"
}()
private let gStateLock = NSLock(), _validExecModes: Set<String> = ["guide", "dry_run", "background", "drive"], _validActionSpeeds: Set<String> = ["slow", "balanced", "fast"]
private var gCfgCacheMap: [String: (cachedAt: CFAbsoluteTime, mtimeSec: Int, mtimeNsec: Int, size: off_t, val: (enabled: Bool, mode: String, execMode: String, actionSpeed: String))] = [:]
private var gAbortCheckAt: CFAbsoluteTime = 0, gAbortCached = false, gCacheDirReady = false, gLastActivityWrite: CFAbsoluteTime = 0, gLastHudSpawnTime: CFAbsoluteTime = 0, gHudFd: Int32 = -1
private var gManualAxPids = Set<pid_t>(), gLastCapAtByTarget: [String: CFAbsoluteTime] = [:], gSckGlobalCooldownUntil: CFAbsoluteTime = 0, gStreamCooldownByTarget: [String: CFAbsoluteTime] = [:]
private func isSckGlobalCooling(_ now: CFAbsoluteTime) -> Bool { gStateLock.lock(); defer { gStateLock.unlock() }; return now < gSckGlobalCooldownUntil }
private func isStreamCooling(_ key: String, _ now: CFAbsoluteTime) -> Bool { gStateLock.lock(); defer { gStateLock.unlock() }; return now < gSckGlobalCooldownUntil || (gStreamCooldownByTarget[key].map { now < $0 } ?? false) }
private func markStreamCooldown(_ key: String, secs: Double = 60.0) {
    let now = CFAbsoluteTimeGetCurrent()
    gStateLock.lock()
    if gStreamCooldownByTarget.count >= 32 { gStreamCooldownByTarget = gStreamCooldownByTarget.filter { now < $0.value } }
    gStreamCooldownByTarget[key] = now + secs
    gStateLock.unlock()
}
private var gWinListCache: [Bool: (at: CFAbsoluteTime, records: [WindowRecord])] = [:]
private func invalidateWindowListCache() { gStateLock.lock(); gWinListCache.removeAll(keepingCapacity: true); gStateLock.unlock() }
private var gIsBrokerDaemon = false
private var gMainQueueRunning = false
private var gBrokerSources: [AnyObject] = []

// MARK: - Per-Client Isolated Context & Environment Overrides
private final class ClientContext {
    let clientId: String
    let clientPid: Int32
    let agentLabel: String?
    let configFile: String
    let envExecMode: String?
    let envActionSpeed: String?
    let envHudEnabled: Bool?
    let envHudMode: String?
    let envCaptureText: Bool?
    let envPoliteYield: Bool?
    let envPoliteYieldSec: Double?
    let envPoliteYieldMaxSec: Double?
    let envConfirmGate: Bool?
    let envConfirmTimeoutSec: Double?
    let envAllowLlmConfirm: Bool
    let envLockTimeoutMs: Int?
    let axStore = AxStore()
    let frameHashCache = FrameHashCache()

    init(clientId: String, clientPid: Int32, agentLabel: String?, configFile: String,
         envExecMode: String?, envActionSpeed: String?, envHudEnabled: Bool?, envHudMode: String?,
         envCaptureText: Bool?, envPoliteYield: Bool?, envPoliteYieldSec: Double?, envPoliteYieldMaxSec: Double?,
         envConfirmGate: Bool?, envConfirmTimeoutSec: Double?, envAllowLlmConfirm: Bool, envLockTimeoutMs: Int?) {
        self.clientId = clientId; self.clientPid = clientPid; self.agentLabel = agentLabel; self.configFile = configFile
        self.envExecMode = envExecMode; self.envActionSpeed = envActionSpeed; self.envHudEnabled = envHudEnabled; self.envHudMode = envHudMode
        self.envCaptureText = envCaptureText; self.envPoliteYield = envPoliteYield; self.envPoliteYieldSec = envPoliteYieldSec; self.envPoliteYieldMaxSec = envPoliteYieldMaxSec
        self.envConfirmGate = envConfirmGate; self.envConfirmTimeoutSec = envConfirmTimeoutSec; self.envAllowLlmConfirm = envAllowLlmConfirm; self.envLockTimeoutMs = envLockTimeoutMs
    }

    static func parseBoolEnv(_ raw: String?) -> Bool? {
        guard let v = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else { return nil }
        if ["0", "false", "off", "no"].contains(v) { return false }
        if ["1", "true", "on", "yes"].contains(v) { return true }
        return nil
    }

    static func fromProcessEnv(clientId: String = "standalone") -> ClientContext {
        let em = envLow("MAC_CONTROL_MODE"), asp = envLow("MAC_CONTROL_ACTION_SPEED"), hm = envLow("MAC_CONTROL_HUD_MODE")
        let capTxt = envStr("MAC_CONTROL_CAPTURE_TEXT").map { $0 != "0" }
        let cGate = envStr("MAC_CONTROL_CONFIRM_GATE").map { $0 != "0" }
        return ClientContext(
            clientId: clientId, clientPid: getpid(), agentLabel: envStr("MAC_CONTROL_AGENT_ID"), configFile: gDefaultConfigFile,
            envExecMode: _validExecModes.contains(em) ? em : nil,
            envActionSpeed: _validActionSpeeds.contains(asp) ? asp : nil,
            envHudEnabled: parseBoolEnv(envStr("MAC_CONTROL_HUD")),
            envHudMode: (hm == "quiet" || hm == "full") ? hm : nil,
            envCaptureText: capTxt,
            envPoliteYield: parseBoolEnv(envStr("MAC_CONTROL_POLITE_YIELD")),
            envPoliteYieldSec: envStr("MAC_CONTROL_POLITE_YIELD_SEC").flatMap(Double.init),
            envPoliteYieldMaxSec: envStr("MAC_CONTROL_POLITE_YIELD_MAX_SEC").flatMap(Double.init),
            envConfirmGate: cGate,
            envConfirmTimeoutSec: envStr("MAC_CONTROL_CONFIRM_TIMEOUT_SEC").flatMap(Double.init),
            envAllowLlmConfirm: envStr("MAC_CONTROL_ALLOW_LLM_CONFIRM") == "1",
            envLockTimeoutMs: envStr("MAC_CONTROL_LOCK_TIMEOUT_MS").flatMap(Int.init)
        )
    }

    static func processEnvDict() -> [String: Any] {
        var d: [String: Any] = ["configFile": gDefaultConfigFile]
        for k in ["MAC_CONTROL_MODE", "MAC_CONTROL_ACTION_SPEED", "MAC_CONTROL_HUD", "MAC_CONTROL_HUD_MODE",
                  "MAC_CONTROL_CAPTURE_TEXT", "MAC_CONTROL_POLITE_YIELD", "MAC_CONTROL_POLITE_YIELD_SEC",
                  "MAC_CONTROL_POLITE_YIELD_MAX_SEC", "MAC_CONTROL_CONFIRM_GATE", "MAC_CONTROL_CONFIRM_TIMEOUT_SEC",
                  "MAC_CONTROL_ALLOW_LLM_CONFIRM", "MAC_CONTROL_LOCK_TIMEOUT_MS", "MAC_CONTROL_AGENT_ID"] {
            if let v = envStr(k) { d[k] = v }
        }
        return d
    }

    static func fromHello(_ params: [String: Any], fallbackClientId: String) -> ClientContext {
        let env = params["env"] as? [String: Any] ?? [:]
        func es(_ k: String) -> String? { env.str(k).flatMap { $0.isEmpty ? nil : $0 } }
        let em = (es("MAC_CONTROL_MODE") ?? "").lowercased(), asp = (es("MAC_CONTROL_ACTION_SPEED") ?? "").lowercased(), hm = (es("MAC_CONTROL_HUD_MODE") ?? "").lowercased()
        let cid = params.str("clientId").flatMap { $0.isEmpty ? nil : $0 } ?? fallbackClientId
        return ClientContext(
            clientId: cid, clientPid: params.i32("pid") ?? 0, agentLabel: es("MAC_CONTROL_AGENT_ID"),
            configFile: env.str("configFile").flatMap { $0.isEmpty ? nil : $0 } ?? gDefaultConfigFile,
            envExecMode: _validExecModes.contains(em) ? em : nil,
            envActionSpeed: _validActionSpeeds.contains(asp) ? asp : nil,
            envHudEnabled: parseBoolEnv(es("MAC_CONTROL_HUD")),
            envHudMode: (hm == "quiet" || hm == "full") ? hm : nil,
            envCaptureText: es("MAC_CONTROL_CAPTURE_TEXT").map { $0 != "0" },
            envPoliteYield: parseBoolEnv(es("MAC_CONTROL_POLITE_YIELD")),
            envPoliteYieldSec: es("MAC_CONTROL_POLITE_YIELD_SEC").flatMap(Double.init),
            envPoliteYieldMaxSec: es("MAC_CONTROL_POLITE_YIELD_MAX_SEC").flatMap(Double.init),
            envConfirmGate: es("MAC_CONTROL_CONFIRM_GATE").map { $0 != "0" },
            envConfirmTimeoutSec: es("MAC_CONTROL_CONFIRM_TIMEOUT_SEC").flatMap(Double.init),
            envAllowLlmConfirm: es("MAC_CONTROL_ALLOW_LLM_CONFIRM") == "1",
            envLockTimeoutMs: es("MAC_CONTROL_LOCK_TIMEOUT_MS").flatMap(Int.init)
        )
    }

    var lockTimeoutMs: Int { min(60000, max(100, envLockTimeoutMs ?? 30000)) }
}

private func readConfigCached(for ctx: ClientContext) -> (enabled: Bool, mode: String, execMode: String, actionSpeed: String) {
    let path = ctx.configFile, now = CFAbsoluteTimeGetCurrent()
    gStateLock.lock()
    var base: (enabled: Bool, mode: String, execMode: String, actionSpeed: String)
    if let hit = gCfgCacheMap[path], now - hit.cachedAt < 0.25 && hit.mtimeSec >= 0 {
        base = hit.val
    } else {
        var st = stat(); let hasFile = (stat(path, &st) == 0)
        if let hit = gCfgCacheMap[path], hasFile && st.st_mtimespec.tv_sec == hit.mtimeSec && st.st_mtimespec.tv_nsec == hit.mtimeNsec && st.st_size == hit.size {
            gCfgCacheMap[path] = (now, hit.mtimeSec, hit.mtimeNsec, hit.size, hit.val); base = hit.val
        } else {
            var en = true, mode = "full", ex = "drive", sp = "balanced"
            if hasFile, let d = FileManager.default.contents(atPath: path), let o = parseJSONObject(d) {
                if let e = o["enabled"] as? Bool { en = e }
                if let m = o["mode"] as? String, m == "quiet" || m == "full" { mode = m }
                let em = o.low("execMode"); if _validExecModes.contains(em) { ex = em }
                let asp = o.low("actionSpeed"); if _validActionSpeeds.contains(asp) { sp = asp }
                gCfgCacheMap[path] = (now, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size, (en, mode, ex, sp))
            } else {
                gCfgCacheMap[path] = (now, 0, 0, 0, (en, mode, ex, sp))
            }
            if gCfgCacheMap.count > 32 { gCfgCacheMap.removeAll(keepingCapacity: true) }
            base = (en, mode, ex, sp)
        }
    }
    gStateLock.unlock()
    return (ctx.envHudEnabled ?? base.enabled, ctx.envHudMode ?? base.mode, ctx.envExecMode ?? base.execMode, ctx.envActionSpeed ?? base.actionSpeed)
}
private func readExecMode(_ ctx: ClientContext) -> String { readConfigCached(for: ctx).execMode }
private func readActionSpeed(_ ctx: ClientContext) -> String { readConfigCached(for: ctx).actionSpeed }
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
private func ensureCacheDirReady() {
    gStateLock.lock(); let ready = gCacheDirReady; if !ready { gCacheDirReady = true }; gStateLock.unlock()
    if !ready { try? FileManager.default.createDirectory(atPath: gCacheDir, withIntermediateDirectories: true); chmod(gCacheDir, 0o700) }
}
private func markGuiActivity() {
    let now = CFAbsoluteTimeGetCurrent(); gStateLock.lock()
    let skip = (now - gLastActivityWrite < 0.8) && access(gActivityPath, F_OK) == 0
    if !skip { gLastActivityWrite = now }; gStateLock.unlock(); if skip { return }
    ensureCacheDirReady()
    let fd = open(gActivityPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    if fd >= 0 { _ = String(format: "%.3f\n", Date().timeIntervalSince1970).withCString { Darwin.write(fd, $0, strlen($0)) }; close(fd); chmod(gActivityPath, 0o600) }
}
private func closeHudSocketLocked() { if gHudFd >= 0 { close(gHudFd); gHudFd = -1 } }
private func ensureHudRunningIfEnabled(_ ctx: ClientContext, waitSocketMs: Int = 0) {
    guard readConfigCached(for: ctx).enabled, access(gHudSocketPath, F_OK) != 0 else { return }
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
private func emitHudEvent(_ rawEvent: [String: Any], ctx: ClientContext, ensureRunning: Bool = false, waitSocketMs: Int = 0) -> Bool {
    let cfg = readConfigCached(for: ctx); guard cfg.enabled else { return false }
    if ensureRunning { ensureHudRunningIfEnabled(ctx, waitSocketMs: waitSocketMs) }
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

// MARK: - Multi-Agent Concurrency Scheduler (L0/L1/L2/L3)
private struct LeaseSpec { let scope: String, pid: Int32, windowId: Int }
private func leasesConflict(_ a: LeaseSpec, _ b: LeaseSpec) -> Bool {
    if a.scope == "foreground" || b.scope == "foreground" { return a.scope == "foreground" && b.scope == "foreground" }
    if a.scope == "app" && b.scope == "app" { return a.pid > 0 && a.pid == b.pid }
    if a.scope == "window" && b.scope == "window" {
        if a.windowId > 0 && b.windowId > 0 { return a.windowId == b.windowId }
        return a.pid > 0 && a.pid == b.pid
    }
    // One is "app", the other is "window": conflict iff they belong to the same PID
    return a.pid > 0 && a.pid == b.pid
}

private final class MultiAgentCoordinator {
    static let shared = MultiAgentCoordinator()
    private struct LeaseRecord {
        let leaseId: String, ownerClientId: String, scope: String, pid: Int32, windowId: Int, app: String, reason: String?
        let acquiredAt: CFAbsoluteTime; var expiresAt: CFAbsoluteTime
        var spec: LeaseSpec { LeaseSpec(scope: scope, pid: pid, windowId: windowId) }
        func toDict(now: CFAbsoluteTime) -> [String: Any] {
            var d: [String: Any] = ["leaseId": leaseId, "ownerClientId": ownerClientId, "scope": scope, "remainingMs": max(0, Int(round((expiresAt - now) * 1000)))]
            if pid > 0 { d["pid"] = Int(pid) }; if windowId > 0 { d["windowId"] = windowId }
            if !app.isEmpty { d["app"] = app }; if let r = reason, !r.isEmpty { d["reason"] = r }
            return d
        }
    }
    private struct PidLockState { var ownerClientId: String? = nil, depth = 0, waitQueue: [UInt64] = [] }

    private let cond = NSCondition()
    private var nextTicket: UInt64 = 1
    private var clients: [String: (pid: Int32, label: String?, connectedAt: CFAbsoluteTime)] = [:]
    private var leases: [LeaseRecord] = []
    private var pidLocks: [Int32: PidLockState] = [:]
    private var clientMutatingOps: [String: Int] = [:]
    private var fgOwner: (clientId: String, token: String, depth: Int)? = nil
    private var fgWaitQueue: [UInt64] = []
    private var fgBurstActive = false
    private var fgSavedApp: NSRunningApplication? = nil
    private var fgSavedCursor: CGPoint? = nil
    private var fgShouldRestoreApp = true
    private var fgShouldRestoreCursor = true
    private var fgExpectedCursor: CGPoint? = nil
    private var fgHandoffCount = 0
    private var _lastAgentInputAt: CFAbsoluteTime = 0
    private var _lastActivityAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    var lastAgentInputAt: CFAbsoluteTime { cond.lock(); defer { cond.unlock() }; return _lastAgentInputAt }
    func recordAgentInput() { cond.lock(); let now = CFAbsoluteTimeGetCurrent(); _lastAgentInputAt = now; _lastActivityAt = now; cond.unlock() }
    func touchActivity() { cond.lock(); _lastActivityAt = CFAbsoluteTimeGetCurrent(); cond.unlock() }
    func beginMutatingOp(clientId: String) { cond.lock(); clientMutatingOps[clientId, default: 0] += 1; _lastActivityAt = CFAbsoluteTimeGetCurrent(); cond.unlock() }
    func endMutatingOp(clientId: String) {
        cond.lock()
        let next = (clientMutatingOps[clientId] ?? 0) - 1
        if next > 0 { clientMutatingOps[clientId] = next } else { clientMutatingOps.removeValue(forKey: clientId) }
        _lastActivityAt = CFAbsoluteTimeGetCurrent()
        cond.unlock()
    }

    func registerClient(_ ctx: ClientContext) {
        cond.lock(); clients[ctx.clientId] = (ctx.clientPid, ctx.agentLabel, CFAbsoluteTimeGetCurrent()); _lastActivityAt = CFAbsoluteTimeGetCurrent(); cond.unlock()
    }
    func unregisterClient(_ clientId: String) {
        var restoreInfo: (restoreApp: Bool, restoreCursor: Bool, app: NSRunningApplication?, cursor: CGPoint?, expCursor: CGPoint?)? = nil
        cond.lock()
        clients.removeValue(forKey: clientId)
        clientMutatingOps.removeValue(forKey: clientId)
        leases.removeAll { $0.ownerClientId == clientId }
        for (pid, var st) in pidLocks where st.ownerClientId == clientId {
            st.ownerClientId = nil; st.depth = 0
            if st.waitQueue.isEmpty { pidLocks.removeValue(forKey: pid) } else { pidLocks[pid] = st }
        }
        if let cur = fgOwner, cur.clientId == clientId {
            fgOwner = nil; _lastAgentInputAt = CFAbsoluteTimeGetCurrent()
            if fgWaitQueue.isEmpty {
                restoreInfo = (fgShouldRestoreApp, fgShouldRestoreCursor, fgSavedApp, fgSavedCursor, fgExpectedCursor)
                fgBurstActive = false; fgSavedApp = nil; fgSavedCursor = nil; fgExpectedCursor = nil
                fgShouldRestoreApp = true; fgShouldRestoreCursor = true
            }
        }
        _lastActivityAt = CFAbsoluteTimeGetCurrent()
        cond.broadcast(); cond.unlock()
        if let r = restoreInfo { performHumanRestore(r) }
    }

    private func pruneExpiredLeasesLocked(_ now: CFAbsoluteTime) -> Bool {
        let before = leases.count; leases.removeAll { $0.expiresAt <= now }; return leases.count != before
    }

    // L3 Explicit Short-TTL Lease API
    func acquireLease(clientId: String, scope: String, pid: Int32, windowId: Int, app: String, ttlSec: Double, waitMs: Int, reason: String?) -> (ok: Bool, info: [String: Any], error: String?) {
        let spec = LeaseSpec(scope: scope, pid: pid, windowId: windowId)
        let ttl = min(60.0, max(1.0, ttlSec)), dl = CFAbsoluteTimeGetCurrent() + Double(max(0, waitMs)) / 1000.0
        cond.lock(); defer { cond.unlock() }
        while true {
            let now = CFAbsoluteTimeGetCurrent(); _ = pruneExpiredLeasesLocked(now)
            if let idx = leases.firstIndex(where: { $0.ownerClientId == clientId && $0.scope == scope && $0.pid == pid && $0.windowId == windowId }) {
                leases[idx].expiresAt = now + ttl; _lastActivityAt = now
                var info = leases[idx].toDict(now: now); info["ok"] = true; info["renewed"] = true
                return (true, info, nil)
            }
            let blockers = leases.filter { $0.ownerClientId != clientId && leasesConflict($0.spec, spec) }
            // Also wait for any active conflicting L2 foreground or L1 PID op owned by another agent to drain
            let activeFgBlocker: String? = (scope == "foreground" && fgOwner != nil && fgOwner!.clientId != clientId) ? fgOwner!.clientId : nil
            let activePidBlocker: String? = (scope != "foreground" && pid > 0 && pidLocks[pid]?.ownerClientId != nil && pidLocks[pid]?.ownerClientId != clientId) ? pidLocks[pid]?.ownerClientId : nil
            if blockers.isEmpty && activeFgBlocker == nil && activePidBlocker == nil {
                let lid = "ls-\(String(UUID().uuidString.prefix(8)).lowercased())"
                let rec = LeaseRecord(leaseId: lid, ownerClientId: clientId, scope: scope, pid: pid, windowId: windowId, app: app, reason: reason, acquiredAt: now, expiresAt: now + ttl)
                leases.append(rec); _lastActivityAt = now
                var info = rec.toDict(now: now); info["ok"] = true; info["renewed"] = false
                return (true, info, nil)
            }
            if isAbortActive() { return (false, ["ok": false, "aborted": true], "Aborted by user double-Esc kill switch while waiting for lease") }
            if now >= dl {
                if let b = blockers.first {
                    return (false, ["ok": false, "leaseConflict": true, "holderClientId": b.ownerClientId, "scope": b.scope, "remainingMs": max(0, Int(round((b.expiresAt - now) * 1000)))],
                            "Target '\(app.isEmpty ? scope : app)' is currently leased by another agent (\(b.ownerClientId))")
                }
                let holder = activeFgBlocker ?? activePidBlocker ?? "unknown"
                return (false, ["ok": false, "busy": true, "leaseConflict": true, "holderClientId": holder, "scope": scope],
                        "Target '\(app.isEmpty ? scope : app)' is currently busy with another agent (\(holder))")
            }
            let nextExp = blockers.map(\.expiresAt).min() ?? dl
            cond.wait(until: Date(timeIntervalSinceNow: min(0.03, max(0.005, min(dl, nextExp) - now))))
        }
    }

    func renewLease(clientId: String, leaseId: String, ttlSec: Double) -> (ok: Bool, info: [String: Any], error: String?) {
        let ttl = min(60.0, max(1.0, ttlSec)); cond.lock(); defer { cond.unlock() }
        let now = CFAbsoluteTimeGetCurrent(); _ = pruneExpiredLeasesLocked(now)
        guard let idx = leases.firstIndex(where: { $0.leaseId == leaseId && $0.ownerClientId == clientId }) else {
            return (false, ["ok": false, "leaseId": leaseId], "Lease '\(leaseId)' not found or expired")
        }
        leases[idx].expiresAt = now + ttl; _lastActivityAt = now
        var info = leases[idx].toDict(now: now); info["ok"] = true; info["renewed"] = true
        return (true, info, nil)
    }

    func releaseLease(clientId: String, leaseId: String?, scope: String?, pid: Int32?, windowId: Int?) -> (ok: Bool, info: [String: Any], error: String?) {
        cond.lock(); defer { cond.unlock() }
        let now = CFAbsoluteTimeGetCurrent(); _ = pruneExpiredLeasesLocked(now)
        let before = leases.count
        leases.removeAll { rec in
            guard rec.ownerClientId == clientId else { return false }
            if let lid = leaseId, !lid.isEmpty { return rec.leaseId == lid }
            if let sc = scope, !sc.isEmpty, rec.scope != sc { return false }
            if let p = pid, p > 0, rec.pid != p { return false }
            if let w = windowId, w > 0, rec.windowId != w { return false }
            return true
        }
        let released = before - leases.count
        if released > 0 { cond.broadcast() }
        _lastActivityAt = now
        return (true, ["ok": true, "releasedCount": released, "remainingClientLeases": leases.filter { $0.ownerClientId == clientId }.count], nil)
    }

    func listLeases(callerClientId: String) -> [String: Any] {
        cond.lock(); defer { cond.unlock() }
        let now = CFAbsoluteTimeGetCurrent(); _ = pruneExpiredLeasesLocked(now)
        let items = leases.map { $0.toDict(now: now) }
        return ["ok": true, "clientId": callerClientId, "count": items.count, "leases": items]
    }

    func waitForNoConflictingLease(clientId: String, needsForeground: Bool, pids: [Int32], windowId: Int?, waitMs: Int) -> ToolRes? {
        var checks: [LeaseSpec] = []
        if needsForeground { checks.append(LeaseSpec(scope: "foreground", pid: 0, windowId: 0)) }
        if let wid = windowId, wid > 0, let p = pids.first { checks.append(LeaseSpec(scope: "window", pid: p, windowId: wid)) }
        else { for p in pids where p > 0 { checks.append(LeaseSpec(scope: "app", pid: p, windowId: 0)) } }
        if checks.isEmpty { return nil }
        let dl = CFAbsoluteTimeGetCurrent() + Double(max(0, waitMs)) / 1000.0
        cond.lock(); defer { cond.unlock() }
        while true {
            let now = CFAbsoluteTimeGetCurrent(); _ = pruneExpiredLeasesLocked(now)
            let blocker = leases.first { rec in rec.ownerClientId != clientId && checks.contains { leasesConflict(rec.spec, $0) } }
            if blocker == nil { return nil }
            if isAbortActive() { return abortResult() }
            if now >= dl, let b = blocker {
                return (false, ["ok": false, "leaseConflict": true, "holderClientId": b.ownerClientId, "scope": b.scope, "remainingMs": max(0, Int(round((b.expiresAt - now) * 1000)))],
                        "Target is leased by another agent (\(b.ownerClientId)); wait or retry after release")
            }
            let nextExp = blocker?.expiresAt ?? dl
            cond.wait(until: Date(timeIntervalSinceNow: min(0.05, max(0.005, min(dl, nextExp) - now))))
        }
    }

    // L2 Foreground Micro-Transaction Lease (FIFO + Queue Handoff Optimization)
    func acquireForeground(clientId: String, ctx: ClientContext?, restoreApp: Bool, restoreCursor: Bool, waitMs: Int, skipYield: Bool = false) -> (token: String?, handedOff: Bool, error: ToolRes?) {
        let dl = CFAbsoluteTimeGetCurrent() + Double(max(0, waitMs)) / 1000.0
        cond.lock()
        if let cur = fgOwner, cur.clientId == clientId {
            fgOwner = (cur.clientId, cur.token, cur.depth + 1)
            fgShouldRestoreApp = fgShouldRestoreApp && restoreApp
            fgShouldRestoreCursor = fgShouldRestoreCursor || restoreCursor
            cond.unlock(); return (cur.token, false, nil)
        }
        let ticket = nextTicket; nextTicket &+= 1; fgWaitQueue.append(ticket)
        while fgOwner != nil || fgWaitQueue.first != ticket {
            let now = CFAbsoluteTimeGetCurrent()
            if isAbortActive() { fgWaitQueue.removeAll { $0 == ticket }; cond.broadcast(); cond.unlock(); return (nil, false, abortResult()) }
            if now >= dl { fgWaitQueue.removeAll { $0 == ticket }; cond.broadcast(); cond.unlock(); return (nil, false, (false, ["ok": false, "busy": true, "lockLevel": "L2_foreground"], "Timed out waiting for foreground transaction lease")) }
            cond.wait(until: Date(timeIntervalSinceNow: min(0.025, max(0.005, dl - now))))
        }
        fgWaitQueue.removeFirst()
        let tok = "fg-\(ticket)"
        let wasBurstActive = fgBurstActive
        fgOwner = (clientId, tok, 1)
        fgBurstActive = true
        if wasBurstActive {
            fgHandoffCount += 1
            fgShouldRestoreApp = fgShouldRestoreApp && restoreApp
            fgShouldRestoreCursor = fgShouldRestoreCursor || restoreCursor
            _lastActivityAt = CFAbsoluteTimeGetCurrent()
            cond.unlock()
            return (tok, true, nil)
        }
        // Transitioning idle -> busy: yield politely to human (once per burst), then snapshot human focus & cursor
        fgShouldRestoreApp = restoreApp; fgShouldRestoreCursor = restoreCursor; fgExpectedCursor = nil
        _lastActivityAt = CFAbsoluteTimeGetCurrent()
        cond.unlock()

        if !skipYield, let c = ctx { politeYieldIfUserActive(c) }
        if isAbortActive() {
            releaseForeground(clientId: clientId, token: tok, restoreOnEmpty: false)
            return (nil, false, abortResult())
        }
        let snapApp = NSWorkspace.shared.frontmostApplication
        let snapCursor = CGEvent(source: nil)?.location
        cond.lock()
        if fgOwner?.token == tok { fgSavedApp = snapApp; fgSavedCursor = snapCursor }
        cond.unlock()
        return (tok, false, nil)
    }

    func updateExpectedCursor(_ pt: CGPoint, clientId: String) {
        cond.lock(); if fgOwner?.clientId == clientId { fgExpectedCursor = pt }; cond.unlock()
    }

    @discardableResult
    func releaseForeground(clientId: String, token: String?, restoreOnEmpty: Bool = true) -> Bool {
        var restoreInfo: (restoreApp: Bool, restoreCursor: Bool, app: NSRunningApplication?, cursor: CGPoint?, expCursor: CGPoint?)? = nil
        cond.lock()
        guard let cur = fgOwner, cur.clientId == clientId, (token == nil || cur.token == token) else { cond.unlock(); return false }
        if cur.depth > 1 { fgOwner = (cur.clientId, cur.token, cur.depth - 1); cond.unlock(); return true }
        fgOwner = nil
        let now = CFAbsoluteTimeGetCurrent(); _lastAgentInputAt = now; _lastActivityAt = now
        if fgWaitQueue.isEmpty {
            if restoreOnEmpty { restoreInfo = (fgShouldRestoreApp, fgShouldRestoreCursor, fgSavedApp, fgSavedCursor, fgExpectedCursor) }
            fgBurstActive = false; fgSavedApp = nil; fgSavedCursor = nil; fgExpectedCursor = nil
            fgShouldRestoreApp = true; fgShouldRestoreCursor = true
        }
        cond.broadcast(); cond.unlock()
        if let r = restoreInfo { performHumanRestore(r) }
        return true
    }

    private func performHumanRestore(_ r: (restoreApp: Bool, restoreCursor: Bool, app: NSRunningApplication?, cursor: CGPoint?, expCursor: CGPoint?)) {
        if r.restoreCursor, let pt = r.cursor {
            let cur = CGEvent(source: nil)?.location
            if !(r.expCursor != nil && cur != nil && hypot(cur!.x - r.expCursor!.x, cur!.y - r.expCursor!.y) > 25) {
                CGWarpMouseCursorPosition(pt)
            }
        }
        if r.restoreApp, let pa = r.app, !pa.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier != pa.processIdentifier {
            pa.activate(options: [])
        }
        recordAgentInput()
    }

    // L1 Per-PID FIFO Resource Lock (sorted multi-PID acquisition -> deadlock-free)
    func acquirePidLocks(clientId: String, pids: [Int32], waitMs: Int) -> (acquired: [Int32], error: ToolRes?) {
        let sorted = Array(Set(pids.filter { $0 > 0 })).sorted()
        if sorted.isEmpty { return ([], nil) }
        var held: [Int32] = []
        let dl = CFAbsoluteTimeGetCurrent() + Double(max(0, waitMs)) / 1000.0
        for pid in sorted {
            if let err = acquireSinglePidLock(clientId: clientId, pid: pid, deadline: dl) {
                releasePidLocks(clientId: clientId, pids: held)
                return ([], err)
            }
            held.append(pid)
        }
        return (held, nil)
    }

    private func acquireSinglePidLock(clientId: String, pid: Int32, deadline: CFAbsoluteTime) -> ToolRes? {
        cond.lock(); defer { cond.unlock() }
        var st = pidLocks[pid] ?? PidLockState()
        if st.ownerClientId == clientId { st.depth += 1; pidLocks[pid] = st; return nil }
        let ticket = nextTicket; nextTicket &+= 1; st.waitQueue.append(ticket); pidLocks[pid] = st
        while true {
            let cur = pidLocks[pid] ?? PidLockState()
            if cur.ownerClientId == nil && cur.waitQueue.first == ticket {
                var next = cur; next.waitQueue.removeFirst(); next.ownerClientId = clientId; next.depth = 1
                pidLocks[pid] = next; _lastActivityAt = CFAbsoluteTimeGetCurrent(); return nil
            }
            let now = CFAbsoluteTimeGetCurrent()
            if isAbortActive() {
                var next = cur; next.waitQueue.removeAll { $0 == ticket }
                if next.ownerClientId == nil && next.waitQueue.isEmpty { pidLocks.removeValue(forKey: pid) } else { pidLocks[pid] = next }
                cond.broadcast(); return abortResult()
            }
            if now >= deadline {
                var next = cur; next.waitQueue.removeAll { $0 == ticket }
                if next.ownerClientId == nil && next.waitQueue.isEmpty { pidLocks.removeValue(forKey: pid) } else { pidLocks[pid] = next }
                cond.broadcast()
                return (false, ["ok": false, "busy": true, "lockLevel": "L1_pid", "pid": Int(pid)], "Timed out waiting for app/PID \(pid) background lock")
            }
            cond.wait(until: Date(timeIntervalSinceNow: min(0.025, max(0.005, deadline - now))))
        }
    }

    func releasePidLocks(clientId: String, pids: [Int32]) {
        if pids.isEmpty { return }
        cond.lock()
        for pid in pids.reversed() {
            guard var st = pidLocks[pid], st.ownerClientId == clientId else { continue }
            if st.depth > 1 { st.depth -= 1; pidLocks[pid] = st }
            else {
                st.ownerClientId = nil; st.depth = 0
                if st.waitQueue.isEmpty { pidLocks.removeValue(forKey: pid) } else { pidLocks[pid] = st }
            }
        }
        cond.broadcast(); cond.unlock()
    }

    func brokerMetrics() -> (connectedClients: Int, activeMutatingOps: Int, activeForeground: Bool, fgQueueDepth: Int, activeLeases: Int, activePidLocks: Int, fgHandoffCount: Int, idleForSec: Double, lastAgentInputAgeMs: Int) {
        cond.lock(); defer { cond.unlock() }
        let now = CFAbsoluteTimeGetCurrent(); _ = pruneExpiredLeasesLocked(now)
        let inputAgeMs = _lastAgentInputAt > 0 ? max(0, Int(round((now - _lastAgentInputAt) * 1000))) : -1
        let activeOps = clientMutatingOps.values.reduce(0, +)
        return (clients.count, activeOps, fgOwner != nil, fgWaitQueue.count, leases.count, pidLocks.filter { $0.value.ownerClientId != nil }.count, fgHandoffCount, max(0, now - _lastActivityAt), inputAgeMs)
    }
}
private let gCoordinator = MultiAgentCoordinator.shared

// MARK: - Window & Process Helpers
struct WindowRecord {
    let windowId: Int, pid: Int32, app: String, title: String, bounds: CGRect, layer: Int, isOnScreen: Bool
    var boundsDict: [String: Int] { ["x": Int(round(bounds.origin.x)), "y": Int(round(bounds.origin.y)), "width": Int(round(bounds.width)), "height": Int(round(bounds.height))] }
}
private func msSince(_ t: CFAbsoluteTime) -> Int { Int(round((CFAbsoluteTimeGetCurrent() - t) * 1000)) }
private func parseWindowDict(_ item: [String: Any], needle: String = "") -> WindowRecord? {
    let layer = (item[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0, wid = (item[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0, pid = (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
    guard layer == 0, wid > 0, pid > 0, let owner = item[kCGWindowOwnerName as String] as? String, !owner.isEmpty, let b = item[kCGWindowBounds as String] as? [String: Any] else { return nil }
    let rect = CGRect(x: b.dbl("X") ?? 0, y: b.dbl("Y") ?? 0, width: b.dbl("Width") ?? 0, height: b.dbl("Height") ?? 0)
    guard rect.width > 1, rect.height > 1 else { return nil }
    let title = (item[kCGWindowName as String] as? String) ?? ""
    if !needle.isEmpty && !owner.lowercased().contains(needle) && !title.lowercased().contains(needle) { return nil }
    return WindowRecord(windowId: wid, pid: pid, app: owner, title: title, bounds: rect, layer: layer, isOnScreen: (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true)
}
private let _ghostWindowApps: Set<String> = ["cursoruiviewservice","autofill","自动填充","open and save panel service","loginwindow","window server","dock","control center","控制中心","notification center","通知中心","wallpaper","spotlight","聚焦"]
private func isGhostWindow(_ w: WindowRecord) -> Bool {
    let low = w.app.lowercased()
    if w.bounds.height <= 36 && (w.bounds.width >= 600 || w.bounds.origin.y <= 2) { return true }
    if _ghostWindowApps.contains(low) && w.title.isEmpty { return true }
    if w.title.isEmpty && w.bounds.width < 80 && w.bounds.height < 80 { return true }
    if w.title.isEmpty && Int(round(w.bounds.origin.x)) == 0 && Int(round(w.bounds.width)) == 500 && Int(round(w.bounds.height)) == 500 { return true }
    return false
}
private func listAppWindows(appFilter: String? = nil, onScreenOnly: Bool = true, includeAll: Bool = false) -> [WindowRecord] {
    let now = CFAbsoluteTimeGetCurrent()
    gStateLock.lock()
    let cached = gWinListCache[onScreenOnly].flatMap { (now - $0.at) < 0.05 ? $0.records : nil }
    gStateLock.unlock()
    let allParsed: [WindowRecord]
    if let hit = cached {
        allParsed = hit
    } else {
        let raw = CGWindowListCopyWindowInfo(onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        allParsed = raw.compactMap { parseWindowDict($0) }
        gStateLock.lock(); gWinListCache[onScreenOnly] = (now, allParsed); gStateLock.unlock()
    }
    let needle = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let parsed = needle.isEmpty ? allParsed : allParsed.filter { $0.app.lowercased().contains(needle) || $0.title.lowercased().contains(needle) }
    if includeAll { return parsed }
    let kept = parsed.filter { !isGhostWindow($0) }
    return kept.isEmpty && !needle.isEmpty ? parsed : kept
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
private func pickMainWindow(_ matches: [WindowRecord]) -> WindowRecord? {
    let real = matches.filter { $0.bounds.width >= 100 && $0.bounds.height >= 100 }
    let pool = real.isEmpty ? matches : real
    return pool.filter { $0.isOnScreen }.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        ?? pool.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
}
private func resolveWindowRecord(appName: String?, windowId: Int?, pid: Int32?) -> WindowRecord? {
    if let wid = windowId, wid > 0, let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(clamping: wid)) as? [[String: Any]], let first = raw.first, let rec = parseWindowDict(first) { return rec }
    let all = listAppWindows(appFilter: nil, onScreenOnly: false)
    if let wid = windowId, let rec = all.first(where: { $0.windowId == wid }) { return rec }
    if let p = pid, p > 0 { return pickMainWindow(all.filter { $0.pid == p }) }
    if let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
        let n = app.lowercased(), m = all.filter { $0.app.lowercased().contains(n) }
        if m.isEmpty, let p = resolveRunningPid(appName: app, explicitPid: nil)?.pid { return pickMainWindow(all.filter { $0.pid == p }) }
        return pickMainWindow(m)
    }
    return nil
}

// MARK: - Capture Engine (ScreenCaptureKit Multi-Stream Pool + Direct BGRA dHash + Native BGRX)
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
private func computeDHashAndBlank(_ image: CGImage) -> (hash: UInt64, blank: Bool) {
    var px = [UInt8](repeating: 0, count: 72)
    let ok = px.withUnsafeMutableBytes { buf -> Bool in
        guard let b = buf.baseAddress, let ctx = CGContext(data: b, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: gGraySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .low; ctx.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8)); return true
    }
    guard ok else { return (0, false) }
    var lo: UInt8 = 255, hi: UInt8 = 0
    for v in px { if v < lo { lo = v }; if v > hi { hi = v } }
    return (dHashFromLuma(px), Int(hi) - Int(lo) <= 2)
}
private func computeDHash(_ image: CGImage) -> UInt64 { computeDHashAndBlank(image).hash }
private func computeDHashPixelBuffer(_ pb: CVPixelBuffer, lw: Int, lh: Int, region: [String: Any]?) -> UInt64 {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
    let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb); guard pw > 0, ph > 0 else { return 0 }
    let r = computeCropRect(pw, ph, lw, lh, region).pxRect ?? CGRect(x: 0, y: 0, width: pw, height: ph)
    let x0 = Int(r.minX), y0 = Int(r.minY), rw = Int(r.width), rh = Int(r.height)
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
private struct FrameSample { let dhash: UInt64, exact: UInt64, pw: Int, ph: Int }
private func hashBytes(_ p: UnsafeRawBufferPointer, seed: UInt64 = 14695981039346656037) -> UInt64 {
    var h = seed; let words = p.count / 8
    for i in 0..<words { h = (h ^ p.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* 1099511628211; h ^= h >> 32 }
    for i in (words * 8)..<p.count { h = (h ^ UInt64(p[i])) &* 1099511628211 }
    return h
}
private func contentHashImage(_ image: CGImage) -> UInt64? {
    guard let d = image.dataProvider?.data as Data? else { return nil }
    let h = image.height; guard h > 0 else { return nil }
    let row = image.width * image.bitsPerPixel / 8, bpr = image.bytesPerRow; guard d.count >= (h - 1) * bpr + row else { return nil }
    let step = h >= 1100 ? 4 : (h >= 480 ? 2 : 1)
    return d.withUnsafeBytes { p in
        var acc: UInt64 = 14695981039346656037
        var y = 0
        while y < h { acc = hashBytes(UnsafeRawBufferPointer(rebasing: p[(y * bpr)..<(y * bpr + row)]), seed: acc); y += step }
        if step > 1, (h - 1) % step != 0 { acc = hashBytes(UnsafeRawBufferPointer(rebasing: p[((h - 1) * bpr)..<((h - 1) * bpr + row)]), seed: acc) }
        return acc
    }
}
private func contentHashPixelBuffer(_ pb: CVPixelBuffer, lw: Int, lh: Int, region: [String: Any]?) -> UInt64 {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
    let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
    let r = (computeCropRect(pw, ph, lw, lh, region).pxRect ?? CGRect(x: 0, y: 0, width: pw, height: ph)).intersection(CGRect(x: 0, y: 0, width: pw, height: ph))
    guard !r.isEmpty else { return 0 }
    let y0 = Int(r.minY), y1 = Int(r.maxY), hPx = y1 - y0, step = hPx >= 1100 ? 4 : (hPx >= 480 ? 2 : 1)
    let xOff = Int(r.minX) * 4, rowBytes = Int(r.width) * 4
    var h: UInt64 = 14695981039346656037
    var y = y0
    while y < y1 { h = hashBytes(UnsafeRawBufferPointer(start: base + y * bpr + xOff, count: rowBytes), seed: h); y += step }
    if step > 1, (y1 - 1 - y0) % step != 0 { h = hashBytes(UnsafeRawBufferPointer(start: base + (y1 - 1) * bpr + xOff, count: rowBytes), seed: h) }
    return h
}
private func dHashHex(_ h: UInt64) -> String { String(format: "%016llx", h) }
private func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
private final class FrameHashCache {
    private var refs: [String: (hash: UInt64, exact: UInt64?)] = [:]; private let lock = NSLock()
    func check(key: String, hash: UInt64, exact: UInt64?, mayskip: Bool, threshold: Int = 2) -> (changed: Bool, contentChanged: Bool) {
        lock.lock(); defer { lock.unlock() }
        let ref = refs[key], changed = ref.map { hammingDistance(hash, $0.hash) > threshold } ?? true
        if changed || !mayskip { if refs.count >= 256 && ref == nil { refs.removeAll(keepingCapacity: true) }; refs[key] = (hash, exact) }
        return (changed, changed || ref?.exact != exact)
    }
}
private func computeCropRect(_ imgW: Int, _ imgH: Int, _ lw: Int, _ lh: Int, _ region: [String: Any]?) -> (pxRect: CGRect?, lw: Int, lh: Int, origin: [String: Int]?) {
    let oLW = max(1, lw), oLH = max(1, lh)
    guard let r = region, let rx0 = r.dbl("x"), let ry0 = r.dbl("y"), let rw0 = r.dbl("width"), let rh0 = r.dbl("height"), rw0 > 0, rh0 > 0 else { return (nil, oLW, oLH, nil) }
    let rx = max(0, min(Double(max(0, oLW - 1)), rx0)), ry = max(0, min(Double(max(0, oLH - 1)), ry0))
    let rw = max(1, min(Double(oLW) - rx, rw0)), rh = max(1, min(Double(oLH) - ry, rh0))
    let sx = Double(imgW) / Double(oLW), sy = Double(imgH) / Double(oLH)
    return (CGRect(x: floor(rx * sx), y: floor(ry * sy), width: max(1, round(rw * sx)), height: max(1, round(rh * sy))), max(1, Int(round(rw))), max(1, Int(round(rh))), ["x": Int(round(rx)), "y": Int(round(ry))])
}
private let gSomPalette: [(CGFloat, CGFloat, CGFloat)] = [(0.05, 0.65, 0.91), (0.96, 0.62, 0.04), (0.06, 0.73, 0.51), (0.96, 0.25, 0.37)]
private let gSomStroke = gSomPalette.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 0.94).cgColor }
private let gSomFill = gSomPalette.map { NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 0.96).cgColor }
private let gSomBadgeBorder = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 0.95).cgColor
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
        let imgArea = Double(tw * th); var placedBadges: [CGRect] = []
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (idx, n) in nodes.enumerated() {
            guard let ref = n["ref"] as? String, let fr = n["frame"] as? [String: Int], let fx = fr["x"], let fy = fr["y"], let fw = fr["w"], let fh = fr["h"], fw > 0, fh > 0 else { continue }
            let role = n["role"] as? String ?? "", label = (n["title"] as? String) ?? (n["description"] as? String)
            if (role == "AXRow" || role == "AXCell") && label == nil && (n["value"] as? String) == nil { continue }
            let rw = Double(fw) * sx, rh = Double(fh) * sy
            if rw < 6 || rh < 6 || (rw * rh > imgArea * 0.55) || (rw > Double(tw) * 0.90 && rh > Double(th) * 0.90) { continue }
            let box = CGRect(x: (Double(fx) - ox) * sx, y: Double(th) - ((Double(fy) - oy) * sy + rh), width: rw, height: rh)
            if !box.intersects(CGRect(x: 0, y: 0, width: Double(tw), height: Double(th))) { continue }
            ctx.setStrokeColor(gSomStroke[idx % 4]); ctx.setLineWidth(1.6); ctx.stroke(box.insetBy(dx: 0.8, dy: 0.8))
            let tag = ref as NSString, sz = tag.size(withAttributes: gSomTextAttrs), pW = ceil(sz.width) + 8, pH = ceil(sz.height) + 3
            let cands: [(CGFloat, CGFloat)] = [(box.minX, box.maxY - pH), (box.maxX - pW, box.maxY - pH), (box.minX, box.minY), (box.minX + pW + 2, box.maxY - pH), (box.minX, box.maxY - pH * 2 - 2)]
            var badge = CGRect(x: max(1, min(CGFloat(tw) - pW - 1, box.minX)), y: max(1, min(CGFloat(th) - pH - 1, box.maxY - pH)), width: pW, height: pH)
            for (cx0, cy0) in cands {
                let r = CGRect(x: max(1, min(CGFloat(tw) - pW - 1, cx0)), y: max(1, min(CGFloat(th) - pH - 1, cy0)), width: pW, height: pH)
                if !placedBadges.contains(where: { $0.intersects(r) }) { badge = r; break }
            }
            placedBadges.append(badge)
            ctx.setFillColor(gSomFill[idx % 4]); ctx.fill(badge)
            ctx.setStrokeColor(gSomBadgeBorder); ctx.setLineWidth(1.0); ctx.stroke(badge)
            tag.draw(at: NSPoint(x: badge.minX + 4, y: badge.minY + 1.5), withAttributes: gSomTextAttrs)
            var c: [String: Any] = ["ref": ref, "role": role, "cx": fx + fw / 2, "cy": fy + fh / 2, "frame": fr]
            if let t = label { c["title"] = t }; if let v = n["value"] as? String { c["value"] = v }
            drawn.append(c)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
    return (ctx.makeImage() ?? baseImg, crop.lw, crop.lh, crop.origin, drawn)
}
private struct OcrHit { let text: String, cx: Int, cy: Int, frame: [String: Int], confidence: Double }
private final class OcrCache {
    private var items: [(key: String, hits: [OcrHit])] = []; private let lock = NSLock()
    func get(_ k: String) -> [OcrHit]? { lock.lock(); defer { lock.unlock() }; return items.first { $0.key == k }?.hits }
    func put(_ k: String, _ h: [OcrHit]) { lock.lock(); items.removeAll { $0.key == k }; items.append((k, h)); if items.count > 24 { items.removeFirst() }; lock.unlock() }
}
private let gOcrCache = OcrCache()
private let gRemoteAppsFile = "\(xdgPath("XDG_CONFIG_HOME", ".config"))/remote-apps.json"
private var gCustomRemoteAppsCache: (at: CFAbsoluteTime, items: [String]) = (0, [])
private func loadCustomRemoteApps() -> [String] {
    let now = CFAbsoluteTimeGetCurrent()
    gStateLock.lock(); let cached = gCustomRemoteAppsCache; gStateLock.unlock()
    if now - cached.at < 5.0 { return cached.items }
    var out: [String] = []
    if let env = ProcessInfo.processInfo.environment["MAC_CONTROL_REMOTE_APPS"], !env.isEmpty {
        out.append(contentsOf: env.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }
    if let data = FileManager.default.contents(atPath: gRemoteAppsFile), let obj = try? JSONSerialization.jsonObject(with: data) {
        let arr = (obj as? [String]) ?? ((obj as? [String: Any])?["apps"] as? [String]) ?? []
        out.append(contentsOf: arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }
    let uniq = Array(Set(out))
    gStateLock.lock(); gCustomRemoteAppsCache = (now, uniq); gStateLock.unlock()
    return uniq
}
private let _asciiFastOcrHints = ["vnc", "xquartz", "x11", "terminal", "iterm", "warp", "ghostty", "alacritty", "kitty", "wezterm", "citrix", "remote desktop"]
private func prefersFastAsciiOcr(pid: pid_t?, appName: String?) -> Bool {
    let app: NSRunningApplication? = {
        if let p = pid, p > 0 { return NSRunningApplication(processIdentifier: p) }
        if (appName ?? "").isEmpty { return NSWorkspace.shared.frontmostApplication }
        return nil
    }()
    let hay = "\((appName ?? "").lowercased()) \((app?.localizedName ?? "").lowercased()) \((app?.bundleIdentifier ?? "").lowercased())"
    return _asciiFastOcrHints.contains(where: { hay.contains($0) }) || loadCustomRemoteApps().contains(where: { hay.contains($0) })
}
private func runVisionOcr(_ image: CGImage, logicalW: Int, logicalH: Int, originX: Double = 0, originY: Double = 0, fast: Bool = false, maxItems: Int = 80, precomputedHash: UInt64? = nil) -> [OcrHit] {
    let cacheKey: String? = (precomputedHash ?? contentHashImage(image)).map { h in "\(h):\(image.width)x\(image.height):\(logicalW)x\(logicalH):\(originX),\(originY):\(fast)" }
    if let k = cacheKey, let c = gOcrCache.get(k) { return Array(c.prefix(min(250, max(1, maxItems)))) }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = fast ? .fast : .accurate
    req.usesLanguageCorrection = false
    req.minimumTextHeight = 0.008
    if !fast { req.recognitionLanguages = ["zh-Hans", "en-US"] }
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do { try handler.perform([req]) } catch { return [] }
    guard let obs = req.results else { return [] }
    let lw = Double(max(1, logicalW)), lh = Double(max(1, logicalH))
    var hits: [OcrHit] = []
    for o in obs {
        guard let cand = o.topCandidates(1).first, cand.confidence >= 0.30 else { continue }
        let txt = cand.string.trimmingCharacters(in: .whitespacesAndNewlines); if txt.isEmpty { continue }
        let bb = o.boundingBox
        let fx = Int(round(originX + Double(bb.origin.x) * lw))
        let fy = Int(round(originY + (1.0 - Double(bb.origin.y) - Double(bb.size.height)) * lh))
        let fw = max(1, Int(round(Double(bb.size.width) * lw))), fh = max(1, Int(round(Double(bb.size.height) * lh)))
        hits.append(OcrHit(text: txt, cx: fx + fw / 2, cy: fy + fh / 2, frame: ["x": fx, "y": fy, "w": fw, "h": fh], confidence: round(Double(cand.confidence) * 1000) / 1000))
    }
    hits.sort { let r1 = $0.cy / 14, r2 = $1.cy / 14; return r1 != r2 ? r1 < r2 : $0.cx < $1.cx }
    if let k = cacheKey { gOcrCache.put(k, hits) }
    return Array(hits.prefix(min(250, max(1, maxItems))))
}
private func ocrHitsToDicts(_ hits: [OcrHit]) -> [[String: Any]] {
    hits.map { ["text": $0.text, "cx": $0.cx, "cy": $0.cy, "frame": $0.frame, "confidence": $0.confidence] }
}
private func matchOcrHit(_ hits: [OcrHit], query: String, exact: Bool = false, occurrence: Int = 0) -> OcrHit? {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !q.isEmpty else { return nil }
    let exactMatches = hits.filter { $0.text.lowercased() == q }
    if !exactMatches.isEmpty { return exactMatches[min(max(0, occurrence), exactMatches.count - 1)] }
    if exact { return nil }
    let sub = hits.filter { $0.text.lowercased().contains(q) }.sorted { $0.text.count != $1.text.count ? $0.text.count < $1.text.count : $0.cy < $1.cy }
    return sub.isEmpty ? nil : sub[min(max(0, occurrence), sub.count - 1)]
}
@available(macOS 14.0, *)
private final class SCFilterCache: @unchecked Sendable {
    static let shared = SCFilterCache()
    private let lock = NSLock(); private var items: [String: (filter: SCContentFilter, lw: Int, lh: Int, size: CGSize, at: CFAbsoluteTime)] = [:]
    static func key(windowId: Int?, displayIndex: Int) -> String { windowId.map { "win:\($0)" } ?? "disp:\(displayInfoForIndex(displayIndex)?.displayID ?? 0)" }
    func get(_ key: String, size: CGSize?) -> (filter: SCContentFilter, lw: Int, lh: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let s = size, let it = items[key], CFAbsoluteTimeGetCurrent() - it.at < 60, it.size == s else { return nil }
        return (it.filter, it.lw, it.lh)
    }
    func put(_ key: String, _ f: SCContentFilter, _ lw: Int, _ lh: Int, size: CGSize?) { guard let size else { return }; lock.lock(); if items.count >= 64 { items.removeAll() }; items[key] = (f, lw, lh, size, CFAbsoluteTimeGetCurrent()); lock.unlock() }
    func evict(_ key: String) { lock.lock(); items[key] = nil; lock.unlock() }
}
@available(macOS 14.0, *)
private func buildSCFilter(windowId: Int?, displayIndex: Int, scale: Double, maxWidth: Int? = nil) async throws -> (SCContentFilter, SCStreamConfiguration, Int, Int)? {
    let cacheKey = SCFilterCache.key(windowId: windowId, displayIndex: displayIndex)
    let curSize = windowId != nil ? resolveWindowRecord(appName: nil, windowId: windowId, pid: nil)?.bounds.size : displayInfoForIndex(displayIndex)?.bounds.size
    let filter: SCContentFilter, lw: Int, lh: Int
    if let hit = SCFilterCache.shared.get(cacheKey, size: curSize) { (filter, lw, lh) = hit } else {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if let wid = windowId {
            guard let win = content.windows.first(where: { Int($0.windowID) == wid }) else { return nil }
            filter = SCContentFilter(desktopIndependentWindow: win); lw = max(1, Int(round(win.frame.width))); lh = max(1, Int(round(win.frame.height)))
        } else {
            guard let disp = displayInfoForIndex(displayIndex).flatMap({ i in content.displays.first { $0.displayID == i.displayID } }) ?? content.displays.first else { return nil }
            filter = SCContentFilter(display: disp, excludingWindows: []); lw = Int(disp.width); lh = Int(disp.height)
        }
        SCFilterCache.shared.put(cacheKey, filter, lw, lh, size: curSize)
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
private final class WarmStreamSlot: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock(), sampleQueue = DispatchQueue(label: "mac-control.scstream.output", qos: .userInteractive)
    private var activeKey: String?, stream: SCStream?, latestPB: CVPixelBuffer?, cachedCG: CGImage?, lw = 0, lh = 0, streamPxW = 0, firstSem: DispatchSemaphore?, idleWork: DispatchWorkItem?, gen: UInt64 = 0
    var lastUsedAt: CFAbsoluteTime = 0
    var isStreamActive: Bool { lock.lock(); defer { lock.unlock() }; return stream != nil }
    private func resetLocked(bumpGen: Bool) -> (SCStream?, DispatchSemaphore?) {
        let r = (stream, firstSem); stream = nil; activeKey = nil; latestPB = nil; cachedCG = nil; lw = 0; lh = 0; streamPxW = 0; idleWork?.cancel(); idleWork = nil; firstSem = nil
        if bumpGen { gen &+= 1 }; return r
    }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sb) else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[AnyHashable: Any]], let raw = atts.first?[SCStreamFrameInfo.status.rawValue as AnyHashable] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete { return }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lock.lock(); var sem: DispatchSemaphore? = nil
        if self.stream === s { latestPB = pb; cachedCG = nil; streamPxW = CVPixelBufferGetWidth(pb); sem = firstSem; firstSem = nil }
        lock.unlock(); sem?.signal()
    }
    func stream(_ s: SCStream, didStopWithError error: Error) { lock.lock(); let sem = (self.stream === s) ? resetLocked(bumpGen: true).1 : nil; lock.unlock(); sem?.signal() }
    private func scheduleIdleLocked() { idleWork?.cancel(); let w = DispatchWorkItem { [weak self] in self?.stopActiveStream() }; idleWork = w; DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: w) }
    func stopActiveStream() { lock.lock(); let (oldS, sem) = resetLocked(bumpGen: true); lock.unlock(); sem?.signal(); if let s = oldS { Task { try? await s.stopCapture() } } }
    private func install(_ s: SCStream, gen g: UInt64, lw w: Int, lh h: Int, pxW: Int) -> Bool { lock.lock(); defer { lock.unlock() }; guard gen == g else { return false }; stream = s; lw = w; lh = h; streamPxW = pxW; return true }
    private func isStillCurrent(_ s: SCStream, gen g: UInt64) -> Bool { lock.lock(); defer { lock.unlock() }; return gen == g && stream === s }
    private func failStart(gen g: UInt64, sem: DispatchSemaphore) { lock.lock(); if gen == g { _ = resetLocked(bumpGen: false) }; lock.unlock(); sem.signal() }
    private func canReuseLocked(pfx: String, key: String, eff: Double, maxWidth: Int?, allowStatic: Bool) -> Bool {
        guard stream != nil, latestPB != nil else { return false }
        if allowStatic, activeKey?.hasPrefix(pfx) ?? false { return true }
        guard activeKey == key else { return false }
        let wantW = min(maxWidth ?? Int.max, Int(round(Double(lw) * eff)))
        return streamPxW >= max(1, wantW - 2)
    }
    func ensureFrame(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool) -> (pb: CVPixelBuffer, cg: CGImage?, lw: Int, lh: Int, warmHit: Bool)? {
        let eff = max(0.5, min(2.0, scale)), pfx = windowId.map { "win:\($0):" } ?? "disp:\(displayIndex):", key = "\(pfx)\(Int(round(eff * 100)))"
        let curWin = windowId != nil ? (winRec ?? resolveWindowRecord(appName: nil, windowId: windowId, pid: nil)) : nil
        lock.lock(); lastUsedAt = CFAbsoluteTimeGetCurrent()
        if canReuseLocked(pfx: pfx, key: key, eff: eff, maxWidth: maxWidth, allowStatic: allowStatic), let pb = latestPB {
            if windowId == nil || (curWin.map { abs(Int(round($0.bounds.width)) - lw) <= 1 && abs(Int(round($0.bounds.height)) - lh) <= 1 } ?? false) {
                let r = (pb, cachedCG, lw, lh, true); scheduleIdleLocked(); lock.unlock(); return r
            }
        }
        let (oldS, prevSem) = resetLocked(bumpGen: true); activeKey = key; let myGen = gen, sem = DispatchSemaphore(value: 0); firstSem = sem
        lock.unlock(); prevSem?.signal()
        // Stream at full requested scale (capped at 2560px) so subsequent calls with smaller max_width reuse this warm stream without cold restarts.
        let streamCap: Int? = (eff <= 1.05) ? 2560 : maxWidth
        Task {
            do {
                if let os = oldS { try? await os.stopCapture() }
                guard let (f, cfg, w, h) = try await buildSCFilter(windowId: windowId, displayIndex: displayIndex, scale: eff, maxWidth: streamCap) else { self.failStart(gen: myGen, sem: sem); return }
                let ns = SCStream(filter: f, configuration: cfg, delegate: self); try ns.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                guard self.install(ns, gen: myGen, lw: w, lh: h, pxW: cfg.width) else { sem.signal(); return }
                try await ns.startCapture()
                if !self.isStillCurrent(ns, gen: myGen) { try? await ns.stopCapture() }
            } catch { SCFilterCache.shared.evict(SCFilterCache.key(windowId: windowId, displayIndex: displayIndex)); self.failStart(gen: myGen, sem: sem) }
        }
        _ = sem.wait(timeout: .now() + (windowId != nil ? 0.5 : 0.8)); lock.lock()
        if gen == myGen, let pb = latestPB { let r = (pb, cachedCG, lw, lh, false); scheduleIdleLocked(); lock.unlock(); return r }
        let stale = (gen == myGen) ? resetLocked(bumpGen: true).0 : nil; lock.unlock()
        if let ss = stale { Task { try? await ss.stopCapture() } }; return nil
    }
    func grabIfWarm(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool = false) -> (image: CGImage, lw: Int, lh: Int, warmHit: Bool)? {
        let eff = max(0.5, min(2.0, scale)), pfx = windowId.map { "win:\($0):" } ?? "disp:\(displayIndex):", key = "\(pfx)\(Int(round(eff * 100)))"
        let curWin = windowId != nil ? (winRec ?? resolveWindowRecord(appName: nil, windowId: windowId, pid: nil)) : nil
        lock.lock()
        guard canReuseLocked(pfx: pfx, key: key, eff: eff, maxWidth: maxWidth, allowStatic: allowStatic), let pb = latestPB else { lock.unlock(); return nil }
        if windowId != nil && !(curWin.map { abs(Int(round($0.bounds.width)) - lw) <= 1 && abs(Int(round($0.bounds.height)) - lh) <= 1 } ?? false) { lock.unlock(); return nil }
        let cached = cachedCG, w = lw, h = lh; lastUsedAt = CFAbsoluteTimeGetCurrent(); scheduleIdleLocked(); lock.unlock()
        if let cg = cached { return (cg, w, h, true) }
        var out: CGImage?; guard VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &out) == noErr, let img = out else { return nil }
        lock.lock(); if latestPB === pb { cachedCG = img }; lock.unlock(); return (img, w, h, true)
    }
    func grabImage(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool = false) -> (image: CGImage, lw: Int, lh: Int, warmHit: Bool)? {
        guard let f = ensureFrame(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic) else { return nil }
        if let cg = f.cg { return (cg, f.lw, f.lh, f.warmHit) }
        var out: CGImage?; guard VTCreateCGImageFromCVPixelBuffer(f.pb, options: nil, imageOut: &out) == noErr, let img = out else { return nil }
        lock.lock(); if latestPB === f.pb { cachedCG = img }; lock.unlock(); return (img, f.lw, f.lh, f.warmHit)
    }
    func grabSample(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, region: [String: Any]?) -> FrameSample? {
        ensureFrame(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: 1.0, maxWidth: nil, allowStatic: true).map {
            FrameSample(dhash: computeDHashPixelBuffer($0.pb, lw: $0.lw, lh: $0.lh, region: region), exact: contentHashPixelBuffer($0.pb, lw: $0.lw, lh: $0.lh, region: region), pw: CVPixelBufferGetWidth($0.pb), ph: CVPixelBufferGetHeight($0.pb))
        }
    }
}
/// Multi-agent warm stream pool: keeps up to 4 concurrent SCStreams (e.g. different app windows) alive without thrashing.
@available(macOS 14.0, *)
private final class WarmStreamManager: @unchecked Sendable {
    static let shared = WarmStreamManager()
    private let lock = NSLock(), maxSlots = 6
    private var slots: [String: WarmStreamSlot] = [:]
    var activeStreamCount: Int { lock.lock(); defer { lock.unlock() }; return slots.values.filter(\.isStreamActive).count }
    var isStreamActive: Bool { activeStreamCount > 0 }
    private func slotKey(windowId: Int?, displayIndex: Int) -> String { windowId.map { "win:\($0)" } ?? "disp:\(displayIndex)" }
    private func slot(for key: String, create: Bool) -> WarmStreamSlot? {
        lock.lock()
        if let existing = slots[key] { lock.unlock(); return existing }
        guard create else { lock.unlock(); return nil }
        var evicted: WarmStreamSlot? = nil
        if slots.count >= maxSlots, let oldest = slots.min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt }) {
            evicted = slots.removeValue(forKey: oldest.key)
        }
        let s = WarmStreamSlot(); s.lastUsedAt = CFAbsoluteTimeGetCurrent(); slots[key] = s
        lock.unlock(); evicted?.stopActiveStream(); return s
    }
    func stopActiveStream() { lock.lock(); let all = Array(slots.values); slots.removeAll(); lock.unlock(); for s in all { s.stopActiveStream() } }
    func grabIfWarm(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool = false) -> (image: CGImage, lw: Int, lh: Int, warmHit: Bool)? {
        slot(for: slotKey(windowId: windowId, displayIndex: displayIndex), create: false)?.grabIfWarm(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic)
    }
    func grabImage(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, scale: Double, maxWidth: Int?, allowStatic: Bool = false) -> (image: CGImage, lw: Int, lh: Int, warmHit: Bool)? {
        slot(for: slotKey(windowId: windowId, displayIndex: displayIndex), create: true)?.grabImage(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic)
    }
    func grabSample(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, region: [String: Any]?) -> FrameSample? {
        slot(for: slotKey(windowId: windowId, displayIndex: displayIndex), create: true)?.grabSample(windowId: windowId, winRec: winRec, displayIndex: displayIndex, region: region)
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
private func captureRawCGImage(windowId: Int?, winRec: WindowRecord?, displayIndex: Int, format: String, scale: Double, maxWidth: Int? = nil, allowStatic: Bool = false, preferWarm: Bool = false) -> (image: CGImage, lw: Int, lh: Int, backend: String)? {
    let targetKey = windowId.map { "win:\($0)" } ?? "disp:\(displayIndex)"
    let now = CFAbsoluteTimeGetCurrent()
    gStateLock.lock()
    let isRepeat = gLastCapAtByTarget[targetKey].map { (now - $0) < 6.0 } ?? false
    let globalCooling = (now < gSckGlobalCooldownUntil)
    let streamCooling = globalCooling || (gStreamCooldownByTarget[targetKey].map { now < $0 } ?? false)
    if gLastCapAtByTarget.count >= 16 { gLastCapAtByTarget = gLastCapAtByTarget.filter { (now - $0.value) < 6.0 } }
    gLastCapAtByTarget[targetKey] = now
    gStateLock.unlock()
    if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess(), !globalCooling {
        if let w = WarmStreamManager.shared.grabIfWarm(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic) { return (w.image, w.lw, w.lh, "scstream_warm") }
        if (preferWarm || isRepeat) && !streamCooling {
            if let w = WarmStreamManager.shared.grabImage(windowId: windowId, winRec: winRec, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth, allowStatic: allowStatic) { return (w.image, w.lw, w.lh, w.warmHit ? "scstream_warm" : "scstream_cold") }
            markStreamCooldown(targetKey)
        }
        let box = CaptureBox(), sem = DispatchSemaphore(value: 0)
        Task {
            for _ in 0..<2 {
                if let (f, cfg, lw, lh) = try? await buildSCFilter(windowId: windowId, displayIndex: displayIndex, scale: scale, maxWidth: maxWidth), let img = try? await SCScreenshotManager.captureImage(contentFilter: f, configuration: cfg) { box.image = img; box.lw = lw; box.lh = lh; break }
                SCFilterCache.shared.evict(SCFilterCache.key(windowId: windowId, displayIndex: displayIndex))
            }
            sem.signal()
        }
        if sem.wait(timeout: .now() + 1.0) != .timedOut, let img = box.image { return (img, box.lw, box.lh, "screencapturekit") }
        if windowId == nil { gStateLock.lock(); gSckGlobalCooldownUntil = CFAbsoluteTimeGetCurrent() + 60.0; gStateLock.unlock() }
        else { markStreamCooldown(targetKey) }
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
private let _destructiveKeywords = ["永久删除","彻底删除","立即删除","清空废纸篓","清倒废纸篓","确认支付","立即付款","确认转账","抹掉所有","恢复出厂","格式化磁盘","注销账号","删除账号","delete permanently","permanently delete","delete immediately","empty trash","empty bin","confirm payment","pay now","erase all","factory reset","format disk","delete account","deactivate account"]
private let _electronHints = ["chrome","chromium","edge","arc","brave","vivaldi","opera","electron","obsidian","vscode","code","cursor","slack","discord","notion","feishu","lark","wechat","dingtalk","figma","linear","spotify"]
private let _foldableRoles: Set<String> = ["AXButton","AXMenuItem","AXLink","AXTab","AXCheckBox","AXRadioButton","AXPopUpButton","AXSwitch","AXRow","AXCell"]
private let _prunableEmptyRoles: Set<String> = ["AXRow","AXCell","AXStaticText"]
private func isChromiumOrElectron(pid: Int32) -> Bool {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
    let hay = "\((app.bundleIdentifier ?? "").lowercased()) \((app.localizedName ?? "").lowercased())"
    return _electronHints.contains(where: { hay.contains($0) })
}
@discardableResult
private func enableManualAccessibilityIfNeeded(appEl: AXUIElement, pid: Int32) -> Bool {
    gStateLock.lock(); let already = gManualAxPids.contains(pid); if !already { if gManualAxPids.count > 128 { gManualAxPids.removeAll() }; gManualAxPids.insert(pid) }; gStateLock.unlock()
    if already { return true }
    let e1 = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    let e2 = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    return e1 == .success || e2 == .success
}
private final class AxStore {
    private var refs: [String: AXUIElement] = [:], snapPid: Int32 = 0, snapWinTitle: String? = nil
    private var lastObsKey = "", lastObsLines: [String] = [], lastObsText: [String] = []
    private let lock = NSLock()
    func replaceSnapshot(_ map: [String: AXUIElement], pid: Int32, windowTitle: String?) { lock.lock(); refs = map; snapPid = pid; snapWinTitle = windowTitle; lock.unlock() }
    func get(_ ref: String, expectedPid: Int32? = nil) -> AXUIElement? { lock.lock(); defer { lock.unlock() }; if let ep = expectedPid, ep > 0, snapPid > 0, ep != snapPid { return nil }; return refs[ref] }
    func matches(pid: Int32?, windowTitle: String?) -> Bool { lock.lock(); defer { lock.unlock() }; guard let p = pid, p > 0, !refs.isEmpty else { return false }; return snapPid == p && snapWinTitle == windowTitle }
    func seedObservation(key: String, lines: [String], screenText: [String]?) {
        lock.lock(); lastObsKey = key; lastObsLines = lines; if let st = screenText { lastObsText = st } else if lastObsKey != key { lastObsText = [] }; lock.unlock()
    }
    func diffAndUpdateObservation(key: String, lines: [String], screenText: [String]?) -> (isDiff: Bool, addedLines: [String], removedLines: [String], unchangedLines: Int, addedText: [String]?, removedText: [String]?, unchangedText: Int) {
        lock.lock(); defer { lock.unlock() }
        let sameTarget = (key == lastObsKey) && (!lastObsLines.isEmpty || !lastObsText.isEmpty)
        let prevLines = lastObsLines, prevText = lastObsText
        lastObsKey = key; lastObsLines = lines; if let st = screenText { lastObsText = st } else if !sameTarget { lastObsText = [] }
        guard sameTarget else { return (false, lines, [], 0, screenText, nil, 0) }
        let lineDiff = computeCompactLineDiff(prev: prevLines, cur: lines, stripRef: true)
        if let st = screenText {
            let txtDiff = computeCompactLineDiff(prev: prevText, cur: st, stripRef: false)
            return (true, lineDiff.added, lineDiff.removed, lineDiff.unchanged, txtDiff.added, txtDiff.removed, txtDiff.unchanged)
        }
        return (true, lineDiff.added, lineDiff.removed, lineDiff.unchanged, nil, nil, 0)
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return refs.count }
    var target: (pid: Int32, windowTitle: String?) { lock.lock(); defer { lock.unlock() }; return (snapPid, snapWinTitle) }
}
private func axLineSignature(_ line: String, stripRef: Bool) -> String {
    guard stripRef, line.hasPrefix("e"), let sp = line.firstIndex(of: " ") else { return line }
    return String(line[line.index(after: sp)...])
}
private func computeCompactLineDiff(prev: [String], cur: [String], stripRef: Bool) -> (added: [String], removed: [String], unchanged: Int) {
    var prevCounts: [String: Int] = [:]
    for p in prev { prevCounts[axLineSignature(p, stripRef: stripRef), default: 0] += 1 }
    var added: [String] = [], unchanged = 0, curCounts: [String: Int] = [:]
    for c in cur {
        let sig = axLineSignature(c, stripRef: stripRef)
        curCounts[sig, default: 0] += 1
        if let rem = prevCounts[sig], rem > 0 { prevCounts[sig] = rem - 1; unchanged += 1 } else { added.append(c) }
    }
    var removed: [String] = []
    for p in prev {
        let sig = axLineSignature(p, stripRef: stripRef)
        if let rem = curCounts[sig], rem > 0 { curCounts[sig] = rem - 1 } else { removed.append(p) }
    }
    return (added, removed, unchanged)
}
private func shortAxRole(_ role: String) -> String {
    switch role {
    case "AXStaticText": return "Text"
    case "AXPopUpButton": return "PopUp"
    case "AXRadioButton": return "Radio"
    case "AXTextField": return "TextField"
    case "AXTextArea": return "TextArea"
    case "AXComboBox": return "ComboBox"
    default: return role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
    }
}
private func formatAxLine(_ node: [String: Any]) -> String {
    let ref = (node["ref"] as? String) ?? "", role = shortAxRole((node["role"] as? String) ?? "")
    let title = (node["title"] as? String) ?? (node["description"] as? String)
    let val = node["value"] as? String
    var parts: [String] = []
    if !ref.isEmpty { parts.append(ref) }
    if !role.isEmpty { parts.append(role) }
    if let t = title, !t.isEmpty { parts.append("\"\(t.replacingOccurrences(of: "\"", with: "'"))\"") }
    if let v = val, !v.isEmpty, v != title { parts.append("=\(v.count > 48 ? String(v.prefix(47)) + "…" : v)") }
    if let cx = node["cx"] as? Int, let cy = node["cy"] as? Int { parts.append("@\(cx),\(cy)") }
    if (node["focused"] as? Bool) == true { parts.append("[focused]") }
    if (node["enabled"] as? Bool) == false { parts.append("[disabled]") }
    return parts.joined(separator: " ")
}
private func formatAxLines(_ nodes: [[String: Any]]) -> [String] { nodes.map(formatAxLine) }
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
private struct AxNode { var role = "", subrole = "", title: String?, desc: String?, enabled: Bool?, focused: Bool?, frame: [String: Int]?, value: String?, children: [AXUIElement]?, visibleChildren: [AXUIElement]? }
private let _walkAttrs = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute] as CFArray
private let _walkAttrsWithKids = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute, kAXChildrenAttribute, kAXVisibleChildrenAttribute] as CFArray
private func fetchAxNode(_ el: AXUIElement, kids: Bool) -> AxNode {
    func s(_ v: AnyObject?) -> String? { (v as? String) ?? (v as? NSNumber)?.stringValue }
    var cf: CFArray?, n = AxNode()
    if AXUIElementCopyMultipleAttributeValues(el, kids ? _walkAttrsWithKids : _walkAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &cf) == .success, let a = cf as? [AnyObject], a.count >= 9 {
        n = AxNode(role: (a[0] as? String) ?? "", subrole: (a[1] as? String) ?? "", title: s(a[2]), desc: s(a[3]), enabled: (a[4] as? NSNumber)?.boolValue, focused: (a[5] as? NSNumber)?.boolValue, frame: axFrame(a[6], a[7]), value: s(a[8]), children: kids && a.count > 9 ? (a[9] as? [AXUIElement]) : nil, visibleChildren: kids && a.count > 10 ? (a[10] as? [AXUIElement]) : nil)
    } else {
        let at = fetchBatchAx(el, includeChildren: kids)
        n = AxNode(role: at.role, subrole: at.subrole, title: at.title, desc: at.desc, enabled: at.enabled, focused: at.focused, frame: at.frame, value: nil, children: at.children, visibleChildren: nil)
        if at.role != "AXSecureTextField" && at.subrole != "AXSecureTextField" { n.value = axStr(el, kAXValueAttribute) }
    }
    if n.role == "AXSecureTextField" || n.subrole == "AXSecureTextField" { n.value = nil }
    return n
}
private func collectAxTree(pid: Int32, windowTitle: String?, query: String?, maxDepth: Int, maxNodes: Int, interactiveOnly: Bool, includeActions: Bool = true) -> (nodes: [[String: Any]], map: [String: AXUIElement], manualAx: Bool) {
    let appEl = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(appEl, 0.5)
    var manualAx = false
    if isChromiumOrElectron(pid: pid) { manualAx = enableManualAccessibilityIfNeeded(appEl: appEl, pid: pid) }
    func runWalk() -> ([[String: Any]], [String: AXUIElement]) {
        var roots: [AXUIElement] = [appEl]
        if let wins = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !wins.isEmpty {
            if let wt = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !wt.isEmpty {
                let m = wins.filter { (axStr($0, kAXTitleAttribute) ?? "").lowercased().contains(wt) }; roots = m.isEmpty ? [wins[0]] : m
            } else { roots = Array(wins.prefix(3)) }
        }
        let qn = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "", hardMax = min(maxNodes, 500)
        var nodes: [[String: Any]] = [], map: [String: AXUIElement] = [:], nextId = 1
        func walk(_ el: AXUIElement, depth: Int, prefetched: AxNode? = nil) {
            if nodes.count >= hardMax || depth > maxDepth { return }
            let wantKids = depth < maxDepth, at = prefetched ?? fetchAxNode(el, kids: wantKids), role = at.role
            var title = clipStr(at.title), kidNodes: [AxNode] = []; let desc = clipStr(at.desc)
            let isSec = (role == "AXSecureTextField") || (at.subrole == "AXSecureTextField")
            let valStr: String? = isSec ? "[REDACTED]" : ((!isSec && (_valueBearingRoles.contains(role) || (!qn.isEmpty && !_containerRoles.contains(role)))) ? clipStr(at.value, limit: 100) : nil)
            if title == nil && desc == nil && _foldableRoles.contains(role), let kids = at.children {
                for c in kids.prefix(4) {
                    let k = fetchAxNode(c, kids: depth + 1 < maxDepth); kidNodes.append(k)
                    if k.role == "AXStaticText", let t = clipStr(k.value ?? k.title) { title = t; break }
                }
            }
            let hasTxt = (title != nil || desc != nil || valStr != nil)
            let matchQ = qn.isEmpty || (title?.lowercased().contains(qn) ?? false) || (desc?.lowercased().contains(qn) ?? false) || (valStr?.lowercased().contains(qn) ?? false) || role.lowercased().contains(qn)
            let acts = (includeActions && !(role == "AXStaticText" && hasTxt) && !(interactiveOnly && qn.isEmpty && _containerRoles.contains(role)) && (qn.isEmpty || matchQ)) ? axActions(el) : []
            let nonEmptyShell = !(_prunableEmptyRoles.contains(role) && !hasTxt)
            let keep = !qn.isEmpty ? (matchQ && (hasTxt || !acts.isEmpty || !interactiveOnly)) : (interactiveOnly ? (nonEmptyShell && ((_interactiveRoles.contains(role) && (hasTxt || !acts.isEmpty)) || (!acts.isEmpty && role != "AXWindow"))) : true)
            if keep {
                let ref = "e\(nextId)"; nextId += 1; map[ref] = el
                var item: [String: Any] = ["ref": ref, "role": role]
                if let t = title { item["title"] = t }; if let d = desc { item["description"] = d }; if let v = valStr { item["value"] = v }
                if let en = at.enabled { item["enabled"] = en }; if let f = at.focused { item["focused"] = f }
                if let fr = at.frame { item["frame"] = fr; if let fx = fr["x"], let fy = fr["y"], let fw = fr["w"], let fh = fr["h"], fw > 0, fh > 0 { item["cx"] = fx + fw / 2; item["cy"] = fy + fh / 2 } }
                if !acts.isEmpty { item["actions"] = acts }
                nodes.append(item)
            }
            if wantKids && nodes.count < hardMax {
                for (i, child) in ((_visibleChildRoles.contains(role) ? at.visibleChildren : nil) ?? at.children ?? []).enumerated() {
                    if nodes.count >= hardMax { break }; walk(child, depth: depth + 1, prefetched: i < kidNodes.count ? kidNodes[i] : nil)
                }
            }
        }
        for r in roots { if nodes.count >= hardMax { break }; walk(r, depth: 0) }
        return (nodes, map)
    }
    var (nodes, map) = runWalk()
    gStateLock.lock(); let optedIn = gManualAxPids.contains(pid); gStateLock.unlock()
    if nodes.count < min(3, maxNodes) && !manualAx && !optedIn && enableManualAccessibilityIfNeeded(appEl: appEl, pid: pid) {
        manualAx = true; Thread.sleep(forTimeInterval: 0.06); (nodes, map) = runWalk()
    }
    return (nodes, map, manualAx)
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
private func runConfirmGate(label: String, detail: String, action: String, frame: [String: Int]?, allowLlmConfirm: Bool, ctx: ClientContext) -> ToolRes? {
    if allowLlmConfirm { return nil }
    let cid = String(UUID().uuidString.prefix(8)).lowercased(), timeoutSec = min(60, max(0.2, ctx.envConfirmTimeoutSec ?? 20))
    var gateEv: [String: Any] = ["event": "confirm_gate", "confirmId": cid, "title": label, "detail": detail, "duration": timeoutSec]
    if let fr = frame, let fx = fr["x"], let fy = fr["y"], let fw = fr["w"], let fh = fr["h"] { gateEv["x"] = Double(fx); gateEv["y"] = Double(fy); gateEv["w"] = Double(fw); gateEv["h"] = Double(fh) }
    let decPath = "\(gCacheDir)/confirm-\(cid).json"; unlink(decPath)
    func deny(_ extra: [String: Any], _ msg: String) -> ToolRes {
        var info: [String: Any] = ["ok": false, "needsPhysicalConfirmation": true, "action": action, "elementTitle": label]
        for (k, v) in extra { info[k] = v }; return (false, info, msg)
    }
    guard (ctx.envConfirmGate ?? true) && emitHudEvent(gateEv, ctx: ctx, ensureRunning: true, waitSocketMs: 150) else {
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
private func isDestructiveText(_ t: String) -> Bool { let low = t.lowercased(); return _destructiveKeywords.contains { low.contains($0) } }
private func checkDestructiveKey(pid: Int32, chord: (flags: CGEventFlags, keyCode: CGKeyCode), ctx: ClientContext) -> ToolRes? {
    if chord.keyCode == 51, chord.flags.contains(.maskCommand), chord.flags.contains(.maskShift) || chord.flags.contains(.maskAlternate), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" {
        return runConfirmGate(label: "清倒废纸篓 / 立即删除", detail: "BG key", action: "key", frame: nil, allowLlmConfirm: false, ctx: ctx)
    }
    guard chord.keyCode == 36 || chord.keyCode == 49, AXIsProcessTrusted() else { return nil }
    let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.5); var targets: [AXUIElement] = []
    if let f = axAttr(app, kAXFocusedUIElementAttribute), ["AXButton", "AXMenuItem"].contains(axStr(f as! AXUIElement, kAXRoleAttribute) ?? "") { targets.append(f as! AXUIElement) }
    if chord.keyCode == 36, let w = axAttr(app, kAXFocusedWindowAttribute) ?? axAttr(app, kAXMainWindowAttribute), let d = axAttr(w as! AXUIElement, kAXDefaultButtonAttribute) { targets.append(d as! AXUIElement) }
    for el in targets {
        let at = fetchBatchAx(el, includeChildren: true), (hay, label) = destructiveTextHaystack(el, at: at)
        if isDestructiveText(hay) { return runConfirmGate(label: label, detail: "BG key", action: "key", frame: at.frame, allowLlmConfirm: false, ctx: ctx) }
    }
    return nil
}
private func checkDestructiveAtPoint(_ pt: CGPoint, pid: Int32, action: String, ctx: ClientContext) -> ToolRes? {
    guard AXIsProcessTrusted() else { return nil }
    var hit: AXUIElement?; guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(pt.x), Float(pt.y), &hit) == .success, var cur = hit else { return nil }
    for _ in 0..<3 {
        let at = fetchBatchAx(cur, includeChildren: true), (hay, label) = destructiveTextHaystack(cur, at: at)
        if isDestructiveText(hay) { return runConfirmGate(label: label, detail: "BG \(action)", action: action, frame: at.frame, allowLlmConfirm: false, ctx: ctx) }
        guard let parent = axAttr(cur, kAXParentAttribute) else { break }; cur = (parent as! AXUIElement)
    }
    return nil
}
private func previewBlocked(mode: String, action: String, title: String, extra: [String: Any], rect: (Double, Double, Double, Double)?, ctx: ClientContext) -> ToolRes {
    let isG = (mode == "guide")
    if let r = rect { emitHudEvent(["event": "annotate", "x": r.0, "y": r.1, "w": r.2, "h": r.3, "title": title, "style": isG ? "pulse" : "box", "duration": 4.0, "clear": false], ctx: ctx, ensureRunning: true, waitSocketMs: 120) }
    var info: [String: Any] = ["ok": true, "mode": mode, "action": action, "executed": false, isG ? "guided" : "dryRun": true]
    for (k, v) in extra { info[k] = v }; return (true, info, nil)
}

// MARK: - Background Input, CGEvent Tagging & Polite Yield
private func humanIdleSeconds() -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) }
private func politeYieldIfUserActive(_ ctx: ClientContext) {
    if ctx.envPoliteYield == false { return }
    let thresh = ctx.envPoliteYieldSec ?? 0.8
    let maxW = ctx.envPoliteYieldMaxSec ?? 2.0, now = CFAbsoluteTimeGetCurrent()
    if now - gCoordinator.lastAgentInputAt <= thresh { return }
    let dl = now + maxW; var noted = false
    while CFAbsoluteTimeGetCurrent() < dl && humanIdleSeconds() < thresh {
        if CFAbsoluteTimeGetCurrent() - gCoordinator.lastAgentInputAt <= thresh { return }
        if !noted { noted = true; emitHudEvent(["event": "action", "action": "yield", "title": "⏸️ 礼让用户操作", "status": "active"], ctx: ctx) }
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
private func tagAgentEvent(_ ev: CGEvent) { ev.setIntegerValueField(.eventSourceUserData, value: gAgentEventMagic) }
private func postEv(_ ev: CGEvent, _ pid: pid_t, _ fg: Bool) { tagAgentEvent(ev); if fg { ev.post(tap: .cghidEventTap); gCoordinator.recordAgentInput() } else { ev.postToPid(pid) } }
private func resolvePt(_ a: [String: Any], _ w: WindowRecord?) -> CGPoint? { guard let x = a.dbl("x"), let y = a.dbl("y"), abs(x) < 1e6, abs(y) < 1e6 else { return nil }; return (a.low("coord_space", "screen") == "window" && w != nil) ? CGPoint(x: w!.bounds.origin.x + x, y: w!.bounds.origin.y + y) : CGPoint(x: x, y: y) }
private let _remoteDesktopHints = ["vnc", "xquartz", "x11", "citrix", "remote desktop", "windows app", "nomachine", "parsec", "moonlight", "rustdesk", "anydesk", "teamviewer", "vmware", "parallels", "utm", "qemu"]
private func isRemoteDesktopApp(pid: pid_t, appName: String) -> Bool {
    let app = NSRunningApplication(processIdentifier: pid)
    let hay = "\(appName.lowercased()) \((app?.localizedName ?? "").lowercased()) \((app?.bundleIdentifier ?? "").lowercased())"
    return _remoteDesktopHints.contains(where: { hay.contains($0) }) || loadCustomRemoteApps().contains(where: { hay.contains($0) })
}
private let _asciiScancodeMap: [UInt8: (CGKeyCode, Bool)] = {
    var m: [UInt8: (CGKeyCode, Bool)] = [:]
    let pairs: [(Character, CGKeyCode, Bool)] = [
        ("a",0,false),("A",0,true),("s",1,false),("S",1,true),("d",2,false),("D",2,true),("f",3,false),("F",3,true),
        ("h",4,false),("H",4,true),("g",5,false),("G",5,true),("z",6,false),("Z",6,true),("x",7,false),("X",7,true),
        ("c",8,false),("C",8,true),("v",9,false),("V",9,true),("b",11,false),("B",11,true),("q",12,false),("Q",12,true),
        ("w",13,false),("W",13,true),("e",14,false),("E",14,true),("r",15,false),("R",15,true),("y",16,false),("Y",16,true),
        ("t",17,false),("T",17,true),("1",18,false),("!",18,true),("2",19,false),("@",19,true),("3",20,false),("#",20,true),
        ("4",21,false),("$",21,true),("6",22,false),("^",22,true),("5",23,false),("%",23,true),("=",24,false),("+",24,true),
        ("9",25,false),("(",25,true),("7",26,false),("&",26,true),("-",27,false),("_",27,true),("8",28,false),("*",28,true),
        ("0",29,false),(")",29,true),("]",30,false),("}",30,true),("o",31,false),("O",31,true),("u",32,false),("U",32,true),
        ("[",33,false),("{",33,true),("i",34,false),("I",34,true),("p",35,false),("P",35,true),("\n",36,false),
        ("l",37,false),("L",37,true),("j",38,false),("J",38,true),("'",39,false),("\"",39,true),("k",40,false),("K",40,true),
        (";",41,false),(":",41,true),("\\",42,false),("|",42,true),(",",43,false),("<",43,true),("/",44,false),("?",44,true),
        ("n",45,false),("N",45,true),("m",46,false),("M",46,true),(".",47,false),(">",47,true),("\t",48,false),(" ",49,false),
        ("`",50,false),("~",50,true)
    ]
    for (ch, kc, sh) in pairs { if let b = ch.asciiValue { m[b] = (kc, sh) } }
    return m
}()
private func encodeAsciiScancodes(_ text: String) -> [(keyCode: CGKeyCode, shift: Bool)]? {
    let norm = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    var out: [(CGKeyCode, Bool)] = []; out.reserveCapacity(norm.utf8.count)
    for b in norm.utf8 {
        guard let mapped = _asciiScancodeMap[b] else { return nil }
        out.append(mapped)
    }
    return out
}
private func runOnMainSync<T>(_ body: () -> T) -> T? {
    if Thread.isMainThread { return body() }
    guard gMainQueueRunning else { return nil }
    return DispatchQueue.main.sync(execute: body)
}
private func switchToAsciiInputSourceTemporarily() -> TISInputSource? {
    guard let prev = runOnMainSync({ () -> TISInputSource? in
        guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        if let asciiProp = TISGetInputSourceProperty(cur, kTISPropertyInputSourceIsASCIICapable),
           CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(asciiProp).takeUnretainedValue()) {
            return nil
        }
        guard let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() else { return nil }
        if TISSelectInputSource(ascii) == noErr { return cur }
        return nil
    }) else { return nil }
    return prev
}
private func restoreInputSource(_ src: TISInputSource?) {
    guard let s = src else { return }
    _ = runOnMainSync { _ = TISSelectInputSource(s) }
}
private func utf16Chunks(_ text: String) -> [[UInt16]] {
    let u16 = Array(text.utf16); var i = 0, out: [[UInt16]] = []
    while i < u16.count {
        var end = min(i + 16, u16.count)
        if end < u16.count && end > i + 1 && (0xD800...0xDBFF).contains(u16[end - 1]) { end -= 1 }
        out.append(Array(u16[i..<end])); i = end
    }
    return out
}
private func performBgInput(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let action = args.low("action"); guard !action.isEmpty else { return (false, [:], "Missing required parameter: action") }
    let exPid = args.i32("pid"), exWid = args.int("window_id"), appN = args["app"] as? String, fg = args.bool("fallback_foreground"), execMode = readExecMode(ctx)
    if execMode == "background" && fg { return (false, ["ok": false, "blockedByMode": "background", "action": action], "Foreground fallback is blocked in 'background' mode") }
    let winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: exPid), pidInfo = resolveRunningPid(appName: appN, explicitPid: exPid ?? winRec?.pid)
    guard let tPid = pidInfo?.pid ?? winRec?.pid else { return (false, [:], "Target application/pid not found") }
    let tApp = pidInfo?.app ?? winRec?.app ?? "pid:\(tPid)", wid = exWid ?? winRec?.windowId ?? 0
    if execMode == "guide" || execMode == "dry_run" {
        let rect: (Double, Double, Double, Double)? = resolvePt(args, winRec).map { ($0.x - 22, $0.y - 22, 44, 44) } ?? winRec.map { (Double($0.bounds.origin.x), Double($0.bounds.origin.y), Double($0.bounds.width), Double($0.bounds.height)) }
        var extra: [String: Any] = ["app": tApp, "pid": Int(tPid)]; if let r = rect { extra["previewBounds"] = ["x": Int(round(r.0)), "y": Int(round(r.1)), "w": Int(round(r.2)), "h": Int(round(r.3))] }
        return previewBlocked(mode: execMode, action: action, title: execMode == "guide" ? "👆 请手动 \(action) · \(tApp)" : "🧪 预演 \(action) · \(tApp)", extra: extra, rect: rect, ctx: ctx)
    }
    // L3 lease conflict check -> L2 foreground lease (if fg) -> L1 PID FIFO lock
    if let blocked = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: fg, pids: [tPid], windowId: wid > 0 ? wid : nil, waitMs: ctx.lockTimeoutMs) { return blocked }
    var fgToken: String? = nil
    if fg {
        let fgRes = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: true, restoreCursor: true, waitMs: ctx.lockTimeoutMs)
        if let err = fgRes.error { return err }
        fgToken = fgRes.token
    }
    defer { if let tok = fgToken { gCoordinator.releaseForeground(clientId: ctx.clientId, token: tok) } }
    let pidRes = gCoordinator.acquirePidLocks(clientId: ctx.clientId, pids: [tPid], waitMs: ctx.lockTimeoutMs)
    if let err = pidRes.error { return err }
    defer { gCoordinator.releasePidLocks(clientId: ctx.clientId, pids: pidRes.acquired) }
    gCoordinator.beginMutatingOp(clientId: ctx.clientId); defer { gCoordinator.endMutatingOp(clientId: ctx.clientId) }

    if (action == "click" || action == "double_click"), let pt = resolvePt(args, winRec), let blocked = checkDestructiveAtPoint(pt, pid: tPid, action: action, ctx: ctx) { return blocked }
    let chord = action == "key" ? parseKeyChord(args["keys"] as? String ?? "") : (action == "type" && (args["text"] as? String ?? "").contains(where: \.isNewline) ? (flags: [], keyCode: 36) : nil)
    if let c = chord, let blocked = checkDestructiveKey(pid: tPid, chord: c, ctx: ctx) { return blocked }
    if fg, let o = NSRunningApplication(processIdentifier: tPid), NSWorkspace.shared.frontmostApplication?.processIdentifier != tPid {
        o.activate(options: []); Thread.sleep(forTimeInterval: 0.08)
    }
    if isAbortActive() { return abortResult() }
    markGuiActivity(); invalidateWindowListCache(); let modeStr = fg ? "foreground_polite" : "background_pid", speed = readActionSpeed(ctx)
    let holdSec = speed == "fast" ? 0.005 : (speed == "slow" ? 0.030 : 0.015)
    switch action {
    case "click", "double_click", "right_click":
        guard let pt = resolvePt(args, winRec) else { return (false, [:], "Missing x/y coordinates for \(action)") }
        if fg { gCoordinator.updateExpectedCursor(pt, clientId: ctx.clientId) }
        if speed == "slow" { emitHudEvent(["event": "annotate", "x": pt.x - 18, "y": pt.y - 18, "w": 36, "h": 36, "title": "👁️ 即将\(action) · \(tApp)", "style": "pulse", "duration": 0.9, "clear": false], ctx: ctx, ensureRunning: true); Thread.sleep(forTimeInterval: 0.25) }
        let isR = (action == "right_click"), clicks = (action == "double_click") ? 2 : 1
        let dnT: CGEventType = isR ? .rightMouseDown : .leftMouseDown, upT: CGEventType = isR ? .rightMouseUp : .leftMouseUp, btn: CGMouseButton = isR ? .right : .left
        for cs in 1...clicks {
            guard let dn = CGEvent(mouseEventSource: nil, mouseType: dnT, mouseCursorPosition: pt, mouseButton: btn), let up = CGEvent(mouseEventSource: nil, mouseType: upT, mouseCursorPosition: pt, mouseButton: btn) else { return (false, [:], "Failed to create CGEvent") }
            dn.setIntegerValueField(.mouseEventClickState, value: Int64(cs)); up.setIntegerValueField(.mouseEventClickState, value: Int64(cs))
            attachWindowFields(dn, wid); attachWindowFields(up, wid); postEv(dn, tPid, fg); Thread.sleep(forTimeInterval: holdSec); postEv(up, tPid, fg)
            if cs < clicks { Thread.sleep(forTimeInterval: 0.04) }
        }
        emitHudEvent(["event": "action", "action": action, "title": "⚡ 后台\(isR ? "右键" : (clicks == 2 ? "双击" : "点击"))", "detail": "\(tApp) (\(Int(round(pt.x))), \(Int(round(pt.y))))", "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
        return (true, ["ok": true, "action": action, "pid": Int(tPid), "app": tApp, "windowId": wid, "x": pt.x, "y": pt.y, "mode": modeStr, "actionSpeed": speed], nil)
    case "scroll":
        let dy = Int32(clamping: args.int("delta_y") ?? -3), dx = Int32(clamping: args.int("delta_x") ?? 0)
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return (false, [:], "Failed to create scroll CGEvent") }
        if let pt = resolvePt(args, winRec) { ev.location = pt }; attachWindowFields(ev, wid); postEv(ev, tPid, fg)
        emitHudEvent(["event": "action", "action": "scroll", "title": "↕️ 后台滚动", "detail": tApp, "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
        return (true, ["ok": true, "action": "scroll", "pid": Int(tPid), "app": tApp, "deltaY": Int(dy), "deltaX": Int(dx)], nil)
    case "type":
        guard let text = args["text"] as? String else { return (false, [:], "Missing text parameter for type action") }
        let reqMode = args.low("key_mode", "auto"), isRemote = isRemoteDesktopApp(pid: tPid, appName: tApp)
        let asciiSeq = encodeAsciiScancodes(text)
        let typingMode: String = {
            if reqMode == "scancode" { return asciiSeq != nil ? "scancode" : "unicode" }
            if reqMode == "paste" { return fg ? "paste" : "unicode" }
            if reqMode == "unicode" { return "unicode" }
            if isRemote {
                if asciiSeq != nil && text.count <= 160 { return "scancode" }
                if fg { return "paste" }
            }
            return "unicode"
        }()
        if typingMode == "scancode", let seq = asciiSeq {
            let prevIme = fg ? switchToAsciiInputSourceTemporarily() : nil
            if prevIme != nil { Thread.sleep(forTimeInterval: 0.015) }
            var shiftHeld = false
            defer {
                if shiftHeld, let su = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false) { su.flags = []; postEv(su, tPid, fg) }
                restoreInputSource(prevIme)
            }
            let stepUs: useconds_t = speed == "fast" ? 1000 : (speed == "slow" ? 12000 : 2000)
            for item in seq {
                if isAbortActive() { return abortResult() }
                if item.shift != shiftHeld {
                    if let sev = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: item.shift) {
                        sev.flags = item.shift ? [.maskShift] : []; postEv(sev, tPid, fg)
                    }
                    shiftHeld = item.shift
                    usleep(800)
                }
                guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: item.keyCode, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: item.keyCode, keyDown: false) else { return (false, [:], "Failed to create keyboard CGEvent") }
                let fl: CGEventFlags = shiftHeld ? [.maskShift] : []
                dn.flags = fl; up.flags = fl
                postEv(dn, tPid, fg); postEv(up, tPid, fg)
                usleep(stepUs)
            }
            emitHudEvent(["event": "action", "action": "type", "title": "⌨️ 硬件键码输入", "detail": "\(tApp) · \(text.count) 字符", "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
            return (true, ["ok": true, "action": action, "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr, "typingMode": "scancode", "imeGuarded": prevIme != nil], nil)
        }
        if typingMode == "paste" {
            let pb = NSPasteboard.general
            let prevStr = pb.string(forType: .string)
            pb.clearContents(); pb.setString(text, forType: .string)
            defer {
                Thread.sleep(forTimeInterval: 0.18)
                pb.clearContents()
                if let ps = prevStr { pb.setString(ps, forType: .string) }
            }
            let pasteChord = parseKeyChord(args.str("paste_keys") ?? "cmd+v") ?? (flags: [.maskCommand], keyCode: 9)
            guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: pasteChord.keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: pasteChord.keyCode, keyDown: false) else { return (false, [:], "Failed to create paste CGEvent") }
            dn.flags = pasteChord.flags; up.flags = []; postEv(dn, tPid, fg); Thread.sleep(forTimeInterval: 0.015); postEv(up, tPid, fg)
            emitHudEvent(["event": "action", "action": "paste", "title": "📋 瞬时粘贴输入", "detail": "\(tApp) · \(text.count) 字符", "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
            return (true, ["ok": true, "action": action, "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr, "typingMode": "paste"], nil)
        }
        for var sl in utf16Chunks(text) {
            if isAbortActive() { return abortResult() }
            guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return (false, [:], "Failed to create keyboard CGEvent") }
            dn.flags = []; up.flags = []; sl.withUnsafeMutableBufferPointer { dn.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress); up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
            postEv(dn, tPid, fg); postEv(up, tPid, fg)
        }
        emitHudEvent(["event": "action", "action": "type", "title": "⌨️ 后台输入", "detail": "\(tApp) · \(text.count) 字符", "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
        return (true, ["ok": true, "action": action, "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr, "typingMode": "unicode"], nil)
    case "key":
        guard let keys = args["keys"] as? String, let ch = parseKeyChord(keys) else { return (false, [:], "Invalid or missing keys parameter") }
        guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: ch.keyCode, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: ch.keyCode, keyDown: false) else { return (false, [:], "Failed to create keyboard CGEvent") }
        dn.flags = ch.flags; up.flags = []; postEv(dn, tPid, fg); Thread.sleep(forTimeInterval: 0.015); postEv(up, tPid, fg)
        emitHudEvent(["event": "action", "action": "hotkey", "title": "⌨️ 后台按键", "detail": tApp, "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
        return (true, ["ok": true, "action": "key", "pid": Int(tPid), "app": tApp, "keys": keys, "mode": modeStr], nil)
    default: return (false, [:], "Unsupported bg_input action: \(action)")
    }
}
private func performAxAction(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let action = args.low("action", "press"), execMode = readExecMode(ctx)
    let explicitPid = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid"))?.pid
    let lockPid = explicitPid ?? (ctx.axStore.target.pid > 0 ? ctx.axStore.target.pid : nil)
    let isPreview = (execMode == "guide" || execMode == "dry_run")
    if !isPreview, let lp = lockPid {
        if let blocked = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: false, pids: [lp], windowId: nil, waitMs: ctx.lockTimeoutMs) { return blocked }
    }
    var heldPids: [Int32] = []
    if !isPreview, let lp = lockPid {
        let lr = gCoordinator.acquirePidLocks(clientId: ctx.clientId, pids: [lp], waitMs: ctx.lockTimeoutMs)
        if let err = lr.error { return err }
        heldPids = lr.acquired
    }
    defer { gCoordinator.releasePidLocks(clientId: ctx.clientId, pids: heldPids) }
    if !isPreview { gCoordinator.beginMutatingOp(clientId: ctx.clientId) }
    defer { if !isPreview { gCoordinator.endMutatingOp(clientId: ctx.clientId) } }

    var targetEl: AXUIElement?
    if let ref = args["ref"] as? String, !ref.isEmpty {
        targetEl = ctx.axStore.get(ref, expectedPid: explicitPid)
        guard targetEl != nil else { return (false, [:], "Unknown or expired AX ref '\(ref)'. Call ax_tree first.") }
    } else {
        guard let pInfo = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid")), let q = args.str("query"), !q.isEmpty else { return (false, [:], "Provide either 'ref' or ('app'/'pid' + 'query')") }
        let (nodes, map, _) = collectAxTree(pid: pInfo.pid, windowTitle: args["window_title"] as? String, query: q, maxDepth: 6, maxNodes: (args.str("role") ?? "").isEmpty ? 1 : 20, interactiveOnly: false, includeActions: false)
        if let rf = args.str("role"), !rf.isEmpty {
            guard let m = nodes.first(where: { ($0["role"] as? String) == rf }), let ref = m["ref"] as? String else { return (false, [:], "No matching AX element for query '\(q)' with role '\(rf)'") }
            targetEl = map[ref]
        } else { targetEl = map["e1"] }
        guard targetEl != nil else { return (false, [:], "No matching AX element for query '\(q)'") }
    }
    guard let el = targetEl else { return (false, [:], "AX element missing") }
    let at = fetchBatchAx(el, includeChildren: action == "press" || action == "confirm")
    if execMode == "guide" || execMode == "dry_run" {
        let lbl = clipStr(at.title) ?? clipStr(at.desc) ?? (at.role.isEmpty ? action : at.role)
        let rect = at.frame.flatMap { f in f["x"].flatMap { x in f["y"].flatMap { y in f["w"].flatMap { w in f["h"].map { (Double(x), Double(y), Double(w), Double($0)) } } } } }
        var extra: [String: Any] = ["elementTitle": lbl]; if let fr = at.frame { extra["frame"] = fr }
        return previewBlocked(mode: execMode, action: action, title: execMode == "guide" ? "👆 请手动操作：\(lbl)" : "🧪 预演 \(action)：\(lbl)", extra: extra, rect: rect, ctx: ctx)
    }
    if action == "press" || action == "confirm" {
        let (hay, lbl) = destructiveTextHaystack(el, at: at), allowLlm = ctx.envAllowLlmConfirm && args.bool("confirmed")
        if isDestructiveText(hay), let blocked = runConfirmGate(label: lbl, detail: "AX \(action)", action: action, frame: at.frame, allowLlmConfirm: allowLlm, ctx: ctx) { return blocked }
    }
    markGuiActivity(); invalidateWindowListCache()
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
    var ev: [String: Any] = ["event": "action", "action": hAct, "title": hTitle, "status": "active", "quiet": true]; if let d = hDet { ev["detail"] = d }; emitHudEvent(ev, ctx: ctx, ensureRunning: true)
    return err == .success ? (true, ["ok": true, "action": action, "role": at.role], nil) : (false, ["ok": false, "action": action, "axError": Int(err.rawValue)], "AX action '\(action)' failed with AXError \(err.rawValue)")
}

// MARK: - MCP Tools: annotate, wait_for_change, capture, status, lease, batch
private func runAnnotateTool(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if args.bool("clear") { return (true, ["ok": true, "clear": true, "delivered": emitHudEvent(["event": "annotate", "clear": true], ctx: ctx)], nil) }
    guard let x = args.dbl("x"), let y = args.dbl("y"), let w = args.dbl("width") ?? args.dbl("w"), let h = args.dbl("height") ?? args.dbl("h"), w > 0, h > 0 else { return (false, [:], "Provide valid x, y, width, height (>0) or clear: true") }
    let rs = args.low("style", "box"), style = (rs == "circle" || rs == "pulse") ? rs : "box", dur = min(15, max(0.5, args.dbl("duration_sec") ?? 4)), lbl = clipStr(args["label"] as? String, limit: 80)
    var ev: [String: Any] = ["event": "annotate", "x": x, "y": y, "w": w, "h": h, "style": style, "duration": dur, "clear": false]; if let l = lbl { ev["title"] = l }
    var info: [String: Any] = ["ok": true, "clear": false, "delivered": emitHudEvent(ev, ctx: ctx, ensureRunning: true, waitSocketMs: 120), "style": style, "durationSec": dur, "bounds": ["x": x, "y": y, "width": w, "height": h]]
    if let l = lbl { info["label"] = l }; return (true, info, nil)
}
private func runLeaseTool(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    let action = args.low("action")
    switch action {
    case "list":
        return (true, gCoordinator.listLeases(callerClientId: ctx.clientId), nil)
    case "acquire":
        let rawScope = args.low("scope")
        let exWid = args.int("window_id"), exPid = args.i32("pid"), appN = args.str("app")
        let scope = !rawScope.isEmpty ? rawScope : (exWid != nil ? "window" : "app")
        guard ["app", "window", "foreground"].contains(scope) else { return (false, [:], "Invalid lease scope '\(scope)'; expected app, window, or foreground") }
        var pid: Int32 = 0, wid = exWid ?? 0, appName = appN ?? ""
        if scope != "foreground" {
            let winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: exPid)
            let pInfo = resolveRunningPid(appName: appN, explicitPid: exPid ?? winRec?.pid)
            pid = pInfo?.pid ?? winRec?.pid ?? 0
            if wid == 0, scope == "window" { wid = winRec?.windowId ?? 0 }
            appName = pInfo?.app ?? winRec?.app ?? appName
            guard pid > 0 || wid > 0 else { return (false, [:], "Target app/pid/window_id not found for \(scope) lease") }
        }
        let ttl = args.dbl("ttl_sec") ?? 15.0, waitMs = min(30000, max(0, args.int("wait_ms") ?? 5000))
        return gCoordinator.acquireLease(clientId: ctx.clientId, scope: scope, pid: pid, windowId: wid, app: appName, ttlSec: ttl, waitMs: waitMs, reason: args.str("reason"))
    case "renew":
        guard let lid = args.str("lease_id"), !lid.isEmpty else { return (false, [:], "Missing required parameter: lease_id") }
        return gCoordinator.renewLease(clientId: ctx.clientId, leaseId: lid, ttlSec: args.dbl("ttl_sec") ?? 15.0)
    case "release":
        let lid = args.str("lease_id"), sc = args.low("scope")
        let pInfo = resolveRunningPid(appName: args.str("app"), explicitPid: args.i32("pid"))
        return gCoordinator.releaseLease(clientId: ctx.clientId, leaseId: lid, scope: sc.isEmpty ? nil : sc, pid: pInfo?.pid ?? args.i32("pid"), windowId: args.int("window_id"))
    default:
        return (false, [:], "Unsupported lease action '\(action)'; expected acquire, renew, release, or list")
    }
}
private func waitTarget(_ args: [String: Any]) -> (winRec: WindowRecord?, wid: Int?, disp: Int, region: [String: Any]?) {
    let exWid = args.int("window_id"), appN = args.str("app")
    let rec = (exWid != nil || !(appN ?? "").isEmpty) ? resolveWindowRecord(appName: appN, windowId: exWid, pid: nil) : nil
    return (rec, exWid ?? rec?.windowId, args.int("display") ?? 1, args["region"] as? [String: Any])
}
private func sampleFrame(_ t: (winRec: WindowRecord?, wid: Int?, disp: Int, region: [String: Any]?)) -> FrameSample? {
    let targetKey = t.wid.map { "win:\($0)" } ?? "disp:\(t.disp)"
    if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess(), !isStreamCooling(targetKey, CFAbsoluteTimeGetCurrent()) {
        if let s = WarmStreamManager.shared.grabSample(windowId: t.wid, winRec: t.winRec, displayIndex: t.disp, region: t.region) { return s }
        markStreamCooldown(targetKey)
    }
    guard let raw = captureRawCGImage(windowId: t.wid, winRec: t.winRec, displayIndex: t.disp, format: "jpeg", scale: 1.0, allowStatic: true) else { return nil }
    let h = computeDHash(cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: t.region, maxWidth: nil).image)
    return FrameSample(dhash: h, exact: h, pw: raw.image.width, ph: raw.image.height)
}
private typealias WaitBaseline = (wid: Int?, disp: Int, sample: FrameSample)
private func captureWaitBaseline(_ args: [String: Any]) -> WaitBaseline? { let t = waitTarget(args); return sampleFrame(t).map { (t.wid, t.disp, $0) } }
private func runWaitForChangeStep(_ args: [String: Any], baseline: WaitBaseline? = nil) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let toMs = min(10000, max(100, args.int("timeout_ms") ?? 2500)), stMs = min(2000, max(0, args.int("settle_ms") ?? 150)), poMs = min(500, max(20, args.int("poll_ms") ?? 40)), minH = min(32, max(1, args.int("min_hamming") ?? 3))
    let allowMinor = args.int("min_hamming") == nil, minorAfter = 0.8, target = waitTarget(args)
    let pre = baseline.flatMap { $0.wid == target.wid && $0.disp == target.disp ? $0.sample : nil }
    guard let base = pre ?? sampleFrame(target) else { return (false, ["ok": false], "Unable to capture baseline frame") }
    var prev = base, saw = false, minor = false, settled = false; let t0 = CFAbsoluteTimeGetCurrent(); var lastCh = t0, lastExact = t0
    while (CFAbsoluteTimeGetCurrent() - t0) < Double(toMs) / 1000 {
        if isAbortActive() { return abortResult() }
        Thread.sleep(forTimeInterval: Double(poMs) / 1000); guard let cur = sampleFrame(target) else { continue }; let now = CFAbsoluteTimeGetCurrent()
        let sameSize = cur.pw == base.pw && cur.ph == base.ph
        if cur.exact != prev.exact { lastExact = now }
        if !saw {
            if hammingDistance(cur.dhash, base.dhash) >= minH { saw = true; lastCh = now; if stMs == 0 { prev = cur; settled = true; break } }
            else if allowMinor, sameSize, cur.exact != base.exact, now - t0 >= minorAfter, now - lastExact >= Double(stMs) / 1000 { saw = true; minor = true; settled = true; prev = cur; break }
        }
        else if hammingDistance(cur.dhash, prev.dhash) > 1 { lastCh = now }
        else if (now - lastCh) >= Double(stMs) / 1000 { prev = cur; settled = true; break }
        prev = cur
    }
    var info: [String: Any] = ["ok": true, "changed": saw, "settled": settled, "timedOut": !settled, "waitedMs": msSince(t0), "settleMs": stMs, "frameHash": dHashHex(prev.dhash)]
    if saw { info["changeScale"] = minor ? "minor" : "major" }
    return (true, info, nil)
}
private func compactAxNodes(_ nodes: [[String: Any]], verbose: Bool) -> [[String: Any]] {
    if verbose { return nodes }
    return nodes.map { n in
        var o = n
        if (o["enabled"] as? Bool) == true { o["enabled"] = nil }; if (o["focused"] as? Bool) == false { o["focused"] = nil }
        if o["cx"] != nil { o["frame"] = nil }
        if let a = o["actions"] as? [String] { let k = a.filter { $0 != "AXShowMenu" && $0 != "AXScrollToVisible" && !$0.contains("\n") }; o["actions"] = k.isEmpty ? nil : k }
        return o
    }
}
private func screenTextLines(_ hits: [OcrHit]) -> [String] { hits.map { "\($0.text.count > 80 ? $0.text.prefix(80) + "…" : $0.text) @\($0.cx),\($0.cy)" } }
private func observeFrontmost() -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let fm = NSWorkspace.shared.frontmostApplication else { return (false, [:], "No frontmost app") }
    let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [], screen = displayInfoForIndex(1)?.bounds ?? .zero
    let rects = raw.compactMap { w -> CGRect? in
        guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == fm.processIdentifier, (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0, let b = w[kCGWindowBounds as String] as? [String: Any] else { return nil }
        let r = CGRect(x: b.dbl("X") ?? 0, y: b.dbl("Y") ?? 0, width: b.dbl("Width") ?? 0, height: b.dbl("Height") ?? 0).intersection(screen); return r.width >= 40 && r.height >= 40 ? r : nil
    }
    var args: [String: Any] = [:]
    if let f = rects.first { let u = rects.dropFirst().reduce(f) { $0.union($1) }; args["region"] = ["x": Double(u.minX - screen.minX), "y": Double(u.minY - screen.minY), "width": Double(u.width), "height": Double(u.height)] }
    let target = waitTarget(args), t0 = CFAbsoluteTimeGetCurrent()
    var last = sampleFrame(target)?.dhash, stable = false
    while !stable, CFAbsoluteTimeGetCurrent() - t0 < 0.55 {
        Thread.sleep(forTimeInterval: 0.045)
        let cur = sampleFrame(target)?.dhash
        stable = (cur != nil && last != nil && hammingDistance(cur!, last!) <= 1)
        last = cur
    }
    var ocrArgs = args; ocrArgs["max_width"] = 1440
    guard let r = captureAndOcrTarget(ocrArgs, preferWarm: true) else { return (false, [:], "Unable to capture the frontmost app") }
    return (true, ["ok": true, "app": fm.localizedName ?? "", "settled": stable, "screenText": screenTextLines(r.hits), "elapsedMs": msSince(t0)], nil)
}
private func observeTree(pid: Int32, windowTitle: String?, maxNodes: Int, ctx: ClientContext, useDiff: Bool = true) -> [String: Any] {
    let t0 = CFAbsoluteTimeGetCurrent(); var last = "", nodes: [[String: Any]] = [], map: [String: AXUIElement] = [:], stable = false, pass = 0
    repeat {
        Thread.sleep(forTimeInterval: pass == 0 ? 0.04 : 0.05); if isAbortActive() { break }
        pass += 1
        (nodes, map, _) = collectAxTree(pid: pid, windowTitle: windowTitle, query: nil, maxDepth: 6, maxNodes: maxNodes, interactiveOnly: true, includeActions: false)
        if pass == 1 && nodes.isEmpty { stable = true; break }
        let sig = nodes.map { n in ["role", "title", "description", "value", "enabled", "focused", "cx", "cy"].map { k in n[k].map { "\($0)" } ?? "" }.joined(separator: "\u{1}") }.joined(separator: "\u{2}")
        stable = sig == last; last = sig
    } while !stable && CFAbsoluteTimeGetCurrent() - t0 < 0.6
    ctx.axStore.replaceSnapshot(map, pid: pid, windowTitle: windowTitle)
    let compactLines = formatAxLines(nodes)
    var sText: [String]? = nil
    if isChromiumOrElectron(pid: pid) || nodes.filter({ $0["title"] != nil || $0["description"] != nil || $0["value"] != nil }).count < 8, let w = resolveWindowRecord(appName: nil, windowId: nil, pid: pid), let r = captureAndOcrTarget(["window_id": w.windowId, "max_width": 1440], preferWarm: true) { sText = screenTextLines(r.hits) }
    let obsKey = "\(pid):\(windowTitle ?? "")"
    var out: [String: Any] = ["pid": Int(pid), "count": nodes.count, "settled": stable]
    if useDiff {
        let d = ctx.axStore.diffAndUpdateObservation(key: obsKey, lines: compactLines, screenText: sText)
        if d.isDiff {
            out["diff"] = true; out["addedLines"] = d.addedLines; out["removedLines"] = d.removedLines; out["unchangedLines"] = d.unchangedLines
            if let at = d.addedText, let rt = d.removedText { out["addedText"] = at; out["removedText"] = rt; out["unchangedText"] = d.unchangedText }
        } else {
            out["lines"] = compactLines
            if let st = sText { out["screenText"] = st }
        }
    } else {
        ctx.axStore.seedObservation(key: obsKey, lines: compactLines, screenText: sText)
        out["lines"] = compactLines
        if let st = sText { out["screenText"] = st }
    }
    out["elapsedMs"] = msSince(t0); return out
}
private func observeAfter(_ args: [String: Any], ctx: ClientContext) -> [String: Any]? {
    let mode = readExecMode(ctx); guard mode != "guide", mode != "dry_run", !isAbortActive() else { return nil }
    let t = ctx.axStore.target, explicit = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid"))?.pid
    guard let pid = explicit ?? (t.pid > 0 ? t.pid : nil) else { return nil }
    return observeTree(pid: pid, windowTitle: (args["window_title"] as? String) ?? (pid == t.pid ? t.windowTitle : nil), maxNodes: min(200, max(1, args.int("observe_max_nodes") ?? 60)), ctx: ctx, useDiff: args.bool("observe_diff", true))
}
private func runOpenAppStep(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let app = args.str("app"), !app.isEmpty else { return (false, [:], "Missing required parameter: app") }
    let target = args.str("url") ?? args.str("path"), waitMs = min(8000, max(0, args.int("wait_ms") ?? 1200)), t0 = CFAbsoluteTimeGetCurrent()
    let mode = readExecMode(ctx)
    if mode == "guide" || mode == "dry_run" { return previewBlocked(mode: mode, action: "open_app", title: "", extra: ["app": app], rect: nil, ctx: ctx) }
    let needsFg = (mode != "background")
    let existingPid = resolveRunningPid(appName: app, explicitPid: nil)?.pid
    if let blocked = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: needsFg, pids: existingPid.map { [$0] } ?? [], windowId: nil, waitMs: ctx.lockTimeoutMs) { return blocked }
    var fgToken: String? = nil
    if needsFg {
        let fgRes = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: false, restoreCursor: false, waitMs: ctx.lockTimeoutMs)
        if let err = fgRes.error { return err }
        fgToken = fgRes.token
    }
    defer { if let tok = fgToken { gCoordinator.releaseForeground(clientId: ctx.clientId, token: tok, restoreOnEmpty: false) } }
    let pidRes = gCoordinator.acquirePidLocks(clientId: ctx.clientId, pids: existingPid.map { [$0] } ?? [], waitMs: ctx.lockTimeoutMs)
    if let err = pidRes.error { return err }
    defer { gCoordinator.releasePidLocks(clientId: ctx.clientId, pids: pidRes.acquired) }
    gCoordinator.beginMutatingOp(clientId: ctx.clientId); defer { gCoordinator.endMutatingOp(clientId: ctx.clientId) }

    var oArgs = (mode == "background" ? ["-g"] : []) + ["-a", app]; if let t = target, !t.isEmpty { oArgs.append(t) }
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = oArgs; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run(); p.waitUntilExit() } catch { return (false, ["ok": false, "app": app], "Failed to run /usr/bin/open: \(error.localizedDescription)") }
    guard p.terminationStatus == 0 else { return (false, ["ok": false, "app": app, "exitCode": Int(p.terminationStatus)], "open -a '\(app)' exited with status \(p.terminationStatus)") }
    if needsFg { gCoordinator.recordAgentInput() }
    invalidateWindowListCache()
    var win: WindowRecord? = resolveWindowRecord(appName: app, windowId: nil, pid: nil)
    if waitMs > 0 {
        let dl = t0 + Double(waitMs) / 1000
        while win == nil && CFAbsoluteTimeGetCurrent() < dl {
            if isAbortActive() { return abortResult() }
            Thread.sleep(forTimeInterval: 0.06); invalidateWindowListCache(); win = resolveWindowRecord(appName: app, windowId: nil, pid: nil)
        }
    }
    var info: [String: Any] = ["ok": true, "app": win?.app ?? app, "waitedMs": msSince(t0)]
    if let w = win { info["windowId"] = w.windowId; info["pid"] = Int(w.pid); info["windowTitle"] = w.title; info["bounds"] = w.boundsDict }
    emitHudEvent(["event": "action", "action": "app", "title": "🪟 唤起应用", "detail": win?.app ?? app, "status": "active", "quiet": true], ctx: ctx, ensureRunning: true)
    return (true, info, nil)
}
private func runWaitForElementStep(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let q = args.str("query"), !q.isEmpty else { return (false, [:], "Missing required parameter: query") }
    guard let pi = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid")) else { return (false, [:], "Target app/pid not running") }
    let wt = args["window_title"] as? String, rf = args.str("role"), toMs = min(10000, max(100, args.int("timeout_ms") ?? 3000)), poMs = min(500, max(40, args.int("poll_ms") ?? 80))
    let t0 = CFAbsoluteTimeGetCurrent()
    while true {
        if isAbortActive() { return abortResult() }
        let (nodes, map, _) = collectAxTree(pid: pi.pid, windowTitle: wt, query: q, maxDepth: 6, maxNodes: (rf ?? "").isEmpty ? 1 : 30, interactiveOnly: false, includeActions: false)
        let match = (rf != nil && !rf!.isEmpty) ? nodes.first(where: { ($0["role"] as? String) == rf }) : nodes.first
        if let m = match, let ref = m["ref"] as? String {
            ctx.axStore.replaceSnapshot(map, pid: pi.pid, windowTitle: wt)
            var info: [String: Any] = ["ok": true, "found": true, "ref": ref, "pid": Int(pi.pid), "app": pi.app, "role": m["role"] as? String ?? "", "waitedMs": msSince(t0)]
            if let t = m["title"] { info["title"] = t }; if let cx = m["cx"] { info["cx"] = cx }; if let cy = m["cy"] { info["cy"] = cy }; if let fr = m["frame"] { info["frame"] = fr }
            return (true, info, nil)
        }
        if (CFAbsoluteTimeGetCurrent() - t0) >= Double(toMs) / 1000 { break }
        Thread.sleep(forTimeInterval: Double(poMs) / 1000)
    }
    return (false, ["ok": false, "found": false, "timedOut": true, "query": q, "waitedMs": msSince(t0)], "Element '\(q)' not found within \(toMs)ms")
}
private func captureAndOcrTarget(_ args: [String: Any], preferWarm: Bool = false, queryHint: String? = nil) -> (hits: [OcrHit], winRec: WindowRecord?, tWid: Int?, disp: Int, ocrMs: Int, backend: String, blank: Bool)? {
    let exWid = args.int("window_id"), appN = args.str("app"), disp = args.int("display") ?? 1, reg = args["region"] as? [String: Any]
    var winRec: WindowRecord? = nil, tWid = exWid
    if exWid != nil || !(appN ?? "").isEmpty {
        winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: nil); tWid = exWid ?? winRec?.windowId
        if tWid == nil { return nil }
    }
    let ocrMw = args.int("max_width") ?? 1600
    guard let raw = captureRawCGImage(windowId: tWid, winRec: winRec, displayIndex: disp, format: "jpeg", scale: 1.0, maxWidth: reg == nil ? ocrMw : nil, allowStatic: preferWarm, preferWarm: preferWarm) else { return nil }
    let crop = cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: ocrMw)
    let hb = computeDHashAndBlank(crop.image)
    let baseOrigin = winRec?.bounds.origin ?? displayInfoForIndex(disp)?.bounds.origin ?? .zero
    let ox = Double(baseOrigin.x) + Double(crop.regionOrigin?["x"] ?? 0)
    let oy = Double(baseOrigin.y) + Double(crop.regionOrigin?["y"] ?? 0)
    let tOcr = CFAbsoluteTimeGetCurrent(), maxItems = args.int("ocr_max") ?? 200
    var hits: [OcrHit] = []
    if !hb.blank {
        let asciiHint = queryHint.map { !$0.isEmpty && $0.utf8.allSatisfy { $0 < 128 } } ?? false
        let appFast = (queryHint == nil) && (args["ocr_fast"] == nil) && prefersFastAsciiOcr(pid: winRec?.pid, appName: winRec?.app ?? appN)
        let wantFast = args.bool("ocr_fast") || asciiHint || appFast
        if wantFast {
            hits = runVisionOcr(crop.image, logicalW: crop.lw, logicalH: crop.lh, originX: ox, originY: oy, fast: true, maxItems: maxItems)
            if !args.bool("ocr_fast"), let qh = queryHint, matchOcrHit(hits, query: qh, exact: args.bool("exact") || !preferWarm) == nil {
                hits = runVisionOcr(crop.image, logicalW: crop.lw, logicalH: crop.lh, originX: ox, originY: oy, fast: false, maxItems: maxItems)
            }
        } else {
            hits = runVisionOcr(crop.image, logicalW: crop.lw, logicalH: crop.lh, originX: ox, originY: oy, fast: false, maxItems: maxItems)
        }
    }
    return (hits, winRec, tWid, disp, msSince(tOcr), raw.backend, hb.blank)
}
private func runWaitForTextStep(_ args: [String: Any]) -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let q = args.str("query"), !q.isEmpty else { return (false, [:], "Missing required parameter: query") }
    let exact = args.bool("exact"), occ = args.int("occurrence") ?? 0, toMs = min(10000, max(100, args.int("timeout_ms") ?? 3000)), poMs = min(800, max(80, args.int("poll_ms") ?? 150))
    let t0 = CFAbsoluteTimeGetCurrent()
    while true {
        if isAbortActive() { return abortResult() }
        if let res = captureAndOcrTarget(args, preferWarm: true, queryHint: q), let hit = matchOcrHit(res.hits, query: q, exact: exact, occurrence: occ) {
            return (true, ["ok": true, "found": true, "text": hit.text, "cx": hit.cx, "cy": hit.cy, "frame": hit.frame, "confidence": hit.confidence, "ocrMs": res.ocrMs, "waitedMs": msSince(t0)], nil)
        }
        if (CFAbsoluteTimeGetCurrent() - t0) >= Double(toMs) / 1000 { break }
        Thread.sleep(forTimeInterval: Double(poMs) / 1000)
    }
    return (false, ["ok": false, "found": false, "timedOut": true, "query": q, "waitedMs": msSince(t0)], "Text '\(q)' not found on screen within \(toMs)ms")
}
private func runClickTextStep(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let q = args.str("query"), !q.isEmpty else { return (false, [:], "Missing required parameter: query") }
    guard let res = captureAndOcrTarget(args, preferWarm: false, queryHint: q) else { return (false, [:], "Unable to capture target for click_text") }
    if res.blank { return (false, ["ok": false, "blankFrame": true], "Captured frame is blank/occluded; bring window forward via open_app or capture display instead") }
    guard let hit = matchOcrHit(res.hits, query: q, exact: args.bool("exact"), occurrence: args.int("occurrence") ?? 0) else {
        return (false, ["ok": false, "query": q, "ocrCount": res.hits.count, "ocrMs": res.ocrMs], "Text '\(q)' not found via Vision OCR (scanned \(res.hits.count) text boxes)")
    }
    let act = args.low("action", "click"); let safeAct = (act == "double_click" || act == "right_click") ? act : "click"
    let hay = hit.text.lowercased()
    if isDestructiveText(hay), let blocked = runConfirmGate(label: hit.text, detail: "OCR \(safeAct)", action: safeAct, frame: hit.frame, allowLlmConfirm: false, ctx: ctx) { return blocked }
    var bgArgs: [String: Any] = ["action": safeAct, "x": Double(hit.cx), "y": Double(hit.cy), "coord_space": "screen"]
    if let app = args["app"] { bgArgs["app"] = app }; if let pid = args["pid"] { bgArgs["pid"] = pid } else if let w = res.winRec { bgArgs["pid"] = Int(w.pid) }
    if let wid = res.tWid { bgArgs["window_id"] = wid }; if args["fallback_foreground"] != nil { bgArgs["fallback_foreground"] = args["fallback_foreground"] }
    if bgArgs["pid"] == nil && bgArgs["app"] == nil, let fm = NSWorkspace.shared.frontmostApplication { bgArgs["pid"] = Int(fm.processIdentifier) }
    let r = performBgInput(bgArgs, ctx: ctx)
    var info = r.info; info["matchedText"] = hit.text; info["cx"] = hit.cx; info["cy"] = hit.cy; info["frame"] = hit.frame; info["ocrMs"] = res.ocrMs
    return (r.ok, info, r.error)
}

// MARK: - Local Grayscale NCC Template Matching, Mini-DSL Steps & Parameterized Recipes
private func renderGrayPixels(_ img: CGImage, width: Int, height: Int) -> [UInt8]? {
    guard width > 0, height > 0 else { return nil }
    var buf = [UInt8](repeating: 0, count: width * height)
    let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
        guard let base = ptr.baseAddress, let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: gGraySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.interpolationQuality = .medium; ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
    }
    return ok ? buf : nil
}
private func matchTemplateGray(haystack h: [UInt8], hw: Int, hh: Int, needle n: [UInt8], nw: Int, nh: Int, minScore: Double = 0.85) -> (score: Double, x: Int, y: Int)? {
    guard nw >= 4, nh >= 4, hw >= nw, hh >= nh, h.count >= hw * hh, n.count >= nw * nh else { return nil }
    struct NeedleStats { let cnt: Double, nMean: Double, nVar: Double }
    func precomputeNeedle(_ step: Int) -> NeedleStats {
        var s = 0, sq = 0, c = 0, ty = 0
        while ty < nh {
            let nRow = ty * nw; var tx = 0
            while tx < nw {
                let nv = Int(n[nRow + tx])
                s += nv; sq += nv * nv; c += 1
                tx += step
            }
            ty += step
        }
        let cd = Double(c), sd = Double(s), m = cd > 0 ? sd / cd : 0.0
        return NeedleStats(cnt: cd, nMean: m, nVar: Double(sq) - sd * m)
    }
    let coarseStep = (nw >= 12 && nh >= 12) ? 2 : 1, scanStep = (hw >= 80 && hh >= 80) ? 2 : 1
    let fineStats = precomputeNeedle(1)
    let coarseStats = (coarseStep == 1) ? fineStats : precomputeNeedle(coarseStep)
    let nUniform = fineStats.nVar < 1.0
    var best: (score: Double, x: Int, y: Int)? = nil
    h.withUnsafeBufferPointer { hp in
        n.withUnsafeBufferPointer { np in
            func evalSad(_ ox: Int, _ oy: Int, step: Int, cnt: Double) -> Double {
                var sad = 0, ty = 0
                while ty < nh {
                    let hRow = (oy + ty) * hw + ox, nRow = ty * nw; var tx = 0
                    while tx < nw {
                        let d = Int(hp[hRow + tx]) - Int(np[nRow + tx])
                        sad += d >= 0 ? d : -d
                        tx += step
                    }
                    ty += step
                }
                return max(0.0, 1.0 - (Double(sad) / cnt) / 255.0)
            }
            func evalAt(_ ox: Int, _ oy: Int, step: Int, st: NeedleStats) -> Double {
                if st.cnt <= 0 { return -1.0 }
                if nUniform { return evalSad(ox, oy, step: step, cnt: st.cnt) }
                if st.nVar < 1.0 { return evalSad(ox, oy, step: step, cnt: st.cnt) * 0.5 }
                var hSum = 0, hSq = 0, dot = 0, ty = 0
                while ty < nh {
                    let hRow = (oy + ty) * hw + ox, nRow = ty * nw; var tx = 0
                    while tx < nw {
                        let hv = Int(hp[hRow + tx]), nv = Int(np[nRow + tx])
                        hSum += hv; hSq += hv * hv; dot += hv * nv
                        tx += step
                    }
                    ty += step
                }
                let hSumD = Double(hSum), hm = hSumD / st.cnt
                let hvVar = Double(hSq) - hSumD * hm
                if hvVar < 1.0 { return evalSad(ox, oy, step: step, cnt: st.cnt) * 0.5 }
                return (Double(dot) - st.cnt * st.nMean * hm) / sqrt(st.nVar * hvVar)
            }
            var top: [(score: Double, x: Int, y: Int)] = []
            let maxX = hw - nw, maxY = hh - nh, coarseMin = max(0.55, minScore - 0.18)
            var oy = 0
            while oy <= maxY {
                var ox = 0
                while ox <= maxX {
                    let sc = evalAt(ox, oy, step: coarseStep, st: coarseStats)
                    if sc >= coarseMin {
                        if top.count < 5 { top.append((sc, ox, oy)); top.sort { $0.score > $1.score } }
                        else if sc > top[top.count - 1].score { top[top.count - 1] = (sc, ox, oy); top.sort { $0.score > $1.score } }
                    }
                    ox += scanStep
                }
                oy += scanStep
            }
            var visited = Set<Int>()
            for cand in top {
                for dy in -scanStep...scanStep {
                    let y = cand.y + dy; if y < 0 || y > maxY { continue }
                    for dx in -scanStep...scanStep {
                        let x = cand.x + dx; if x < 0 || x > maxX { continue }
                        if !visited.insert(y * hw + x).inserted { continue }
                        let sc = evalAt(x, y, step: 1, st: fineStats)
                        if best == nil || sc > best!.score { best = (sc, x, y) }
                    }
                }
            }
        }
    }
    guard let b = best, b.score >= minScore else { return nil }
    return b
}
private func isValidSafeAssetName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 64, !name.contains(".."), !name.contains("/"), !name.contains("\\") else { return false }
    guard let first = name.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
    return name.unicodeScalars.allSatisfy { allowed.contains($0) }
}
private func configSubdir(_ ctx: ClientContext, _ sub: String) -> String {
    let base = (ctx.configFile as NSString).deletingLastPathComponent
    return "\(base)/\(sub)"
}
private func loadTemplateImage(_ rawSpec: String, ctx: ClientContext) -> (image: CGImage, path: String)? {
    let spec = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !spec.isEmpty else { return nil }
    let path: String
    if spec.contains("/") || spec.hasPrefix("~") {
        path = (spec as NSString).expandingTildeInPath
    } else if isValidSafeAssetName(spec) {
        let dir = configSubdir(ctx, "templates")
        let p1 = "\(dir)/\(spec)", p2 = "\(dir)/\(spec).png", p3 = "\(dir)/\(spec).jpg"
        path = FileManager.default.fileExists(atPath: p1) ? p1 : (FileManager.default.fileExists(atPath: p2) ? p2 : p3)
    } else { return nil }
    guard FileManager.default.fileExists(atPath: path), let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    return (img, path)
}
private func runClickTemplateStep(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    let mode = readExecMode(ctx)
    guard let tplSpec = args.str("template"), !tplSpec.isEmpty else { return (false, [:], "Missing required parameter: template") }
    guard let tpl = loadTemplateImage(tplSpec, ctx: ctx) else {
        if mode == "dry_run" || mode == "guide" { return previewBlocked(mode: mode, action: "click_template", title: "🧪 预演 click_template：\(tplSpec)", extra: ["template": tplSpec], rect: nil, ctx: ctx) }
        return (false, ["ok": false, "template": tplSpec], "Template image not found or unreadable: \(tplSpec)")
    }
    let exWid = args.int("window_id"), appN = args.str("app"), disp = args.int("display") ?? 1, reg = args["region"] as? [String: Any]
    var winRec: WindowRecord? = nil, tWid = exWid
    if exWid != nil || !(appN ?? "").isEmpty {
        winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: args.i32("pid")); tWid = exWid ?? winRec?.windowId
        if tWid == nil { return (false, ["ok": false], "No window found for template match") }
    }
    guard let raw = captureRawCGImage(windowId: tWid, winRec: winRec, displayIndex: disp, format: "jpeg", scale: 1.0, maxWidth: nil, allowStatic: true, preferWarm: true) else {
        return (false, ["ok": false], "Unable to capture target for click_template")
    }
    let crop = cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: nil)
    let tplScale = max(1.0, args.dbl("template_scale") ?? 1.0)
    let nw = max(4, Int(round(Double(tpl.image.width) / tplScale))), nh = max(4, Int(round(Double(tpl.image.height) / tplScale)))
    let tMatch = CFAbsoluteTimeGetCurrent()
    guard let hGray = renderGrayPixels(crop.image, width: crop.lw, height: crop.lh), let nGray = renderGrayPixels(tpl.image, width: nw, height: nh) else {
        return (false, ["ok": false], "Failed to rasterize grayscale buffers for template match")
    }
    let minScore = min(0.99, max(0.5, args.dbl("min_score") ?? 0.85))
    guard let hit = matchTemplateGray(haystack: hGray, hw: crop.lw, hh: crop.lh, needle: nGray, nw: nw, nh: nh, minScore: minScore) else {
        return (false, ["ok": false, "matched": false, "template": tplSpec, "matchMs": msSince(tMatch)], "Template '\(tplSpec)' not found (min_score=\(minScore))")
    }
    let baseOrigin = winRec?.bounds.origin ?? displayInfoForIndex(disp)?.bounds.origin ?? .zero
    let ox = Double(baseOrigin.x) + Double(crop.regionOrigin?["x"] ?? 0)
    let oy = Double(baseOrigin.y) + Double(crop.regionOrigin?["y"] ?? 0)
    let fx = Int(round(ox)) + hit.x, fy = Int(round(oy)) + hit.y, cx = fx + nw / 2, cy = fy + nh / 2
    let act = args.low("action", "click"), safeAct = (act == "double_click" || act == "right_click") ? act : "click"
    var bgArgs: [String: Any] = ["action": safeAct, "x": Double(cx), "y": Double(cy), "coord_space": "screen"]
    if let app = args["app"] { bgArgs["app"] = app }; if let pid = args["pid"] { bgArgs["pid"] = pid } else if let w = winRec { bgArgs["pid"] = Int(w.pid) }
    if let wid = tWid { bgArgs["window_id"] = wid }; if args["fallback_foreground"] != nil { bgArgs["fallback_foreground"] = args["fallback_foreground"] }
    if bgArgs["pid"] == nil && bgArgs["app"] == nil, let fm = NSWorkspace.shared.frontmostApplication { bgArgs["pid"] = Int(fm.processIdentifier) }
    let r = performBgInput(bgArgs, ctx: ctx)
    var info = r.info; info["matched"] = true; info["template"] = tplSpec; info["score"] = round(hit.score * 1000) / 1000; info["cx"] = cx; info["cy"] = cy; info["frame"] = ["x": fx, "y": fy, "w": nw, "h": nh]; info["matchMs"] = msSince(tMatch)
    return (r.ok, info, r.error)
}
private func runSmartClickStep(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let q = args.str("query"), !q.isEmpty else { return (false, [:], "Missing required parameter: query") }
    let act = args.low("action", "click")
    let tryAx = (act == "click" || act == "press" || act == "confirm") && (args["app"] != nil || args["pid"] != nil || args["window_id"] != nil)
    if tryAx {
        var axArgs: [String: Any] = ["action": act == "confirm" ? "confirm" : "press", "query": q]
        if let app = args["app"] { axArgs["app"] = app }
        if let pid = args["pid"] { axArgs["pid"] = pid }
        else if let wid = args.int("window_id"), let w = resolveWindowRecord(appName: nil, windowId: wid, pid: nil) { axArgs["pid"] = Int(w.pid) }
        if let wt = args["window_title"] { axArgs["window_title"] = wt }
        if let role = args["role"] { axArgs["role"] = role }
        let axRes = performAxAction(axArgs, ctx: ctx)
        if axRes.ok || (axRes.info["aborted"] as? Bool) == true || (axRes.info["needsConfirmation"] as? Bool) == true || (axRes.info["guided"] as? Bool) == true || (axRes.info["dryRun"] as? Bool) == true {
            var info = axRes.info; info["strategy"] = "ax"; return (axRes.ok, info, axRes.error)
        }
    }
    let ocrRes = runClickTextStep(args, ctx: ctx)
    var info = ocrRes.info; info["strategy"] = "ocr"; if tryAx { info["axFallback"] = true }
    return (ocrRes.ok, info, ocrRes.error)
}
private func runScrollUntilStep(_ args: [String: Any], ctx: ClientContext) -> ToolRes {
    if isAbortActive() { return abortResult() }
    guard let q = args.str("query"), !q.isEmpty else { return (false, [:], "Missing required parameter: query") }
    let mode = readExecMode(ctx)
    if mode == "guide" || mode == "dry_run" {
        return previewBlocked(mode: mode, action: "scroll_until", title: "🧪 预演 scroll_until：\(q)", extra: ["query": q, "maxScrolls": min(20, max(1, args.int("max_scrolls") ?? 8))], rect: nil, ctx: ctx)
    }
    let maxScrolls = min(20, max(1, args.int("max_scrolls") ?? 8)), delayMs = min(1000, max(40, args.int("delay_ms") ?? 140))
    let dir = args.low("direction", "down"), mag = abs(args.int("delta") ?? 5), wantClick = args.bool("click", false), exact = args.bool("exact")
    let dy = dir == "up" ? mag : (dir == "down" ? -mag : 0), dx = dir == "left" ? mag : (dir == "right" ? -mag : 0)
    let pi = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid"))
    let wt = args["window_title"] as? String, role = args.str("role"), t0 = CFAbsoluteTimeGetCurrent()
    let target = waitTarget(args); var prevHash: UInt64? = nil, unchangedStreak = 0
    for stepIdx in 0...maxScrolls {
        if isAbortActive() { return abortResult() }
        if let p = pi {
            let (nodes, map, _) = collectAxTree(pid: p.pid, windowTitle: wt, query: q, maxDepth: 6, maxNodes: 15, interactiveOnly: false, includeActions: false)
            let match = (role != nil && !role!.isEmpty) ? nodes.first(where: { ($0["role"] as? String) == role }) : nodes.first
            if let m = match, let ref = m["ref"] as? String {
                ctx.axStore.replaceSnapshot(map, pid: p.pid, windowTitle: wt)
                var info: [String: Any] = ["ok": true, "found": true, "strategy": "ax", "scrolls": stepIdx, "ref": ref, "waitedMs": msSince(t0)]
                if let t = m["title"] { info["title"] = t }; if let cx = m["cx"] { info["cx"] = cx }; if let cy = m["cy"] { info["cy"] = cy }
                if wantClick {
                    let cr = performAxAction(["ref": ref, "pid": Int(p.pid), "action": "press"], ctx: ctx)
                    info["clicked"] = cr.ok; if let err = cr.error { info["clickError"] = err }
                    return (cr.ok, info, cr.error)
                }
                return (true, info, nil)
            }
        }
        if let ocr = captureAndOcrTarget(args, preferWarm: true, queryHint: q), let hit = matchOcrHit(ocr.hits, query: q, exact: exact, occurrence: args.int("occurrence") ?? 0) {
            var info: [String: Any] = ["ok": true, "found": true, "strategy": "ocr", "scrolls": stepIdx, "matchedText": hit.text, "cx": hit.cx, "cy": hit.cy, "frame": hit.frame, "waitedMs": msSince(t0)]
            if wantClick {
                var bgArgs: [String: Any] = ["action": "click", "x": Double(hit.cx), "y": Double(hit.cy), "coord_space": "screen"]
                if let app = args["app"] { bgArgs["app"] = app }; if let pid = args["pid"] { bgArgs["pid"] = pid } else if let w = ocr.winRec { bgArgs["pid"] = Int(w.pid) }
                if let wid = ocr.tWid { bgArgs["window_id"] = wid }; if args["fallback_foreground"] != nil { bgArgs["fallback_foreground"] = args["fallback_foreground"] }
                let cr = performBgInput(bgArgs, ctx: ctx)
                info["clicked"] = cr.ok; if let err = cr.error { info["clickError"] = err }
                return (cr.ok, info, cr.error)
            }
            return (true, info, nil)
        }
        if stepIdx == maxScrolls { break }
        let curHash = sampleFrame(target)?.dhash
        if let ch = curHash, let ph = prevHash, hammingDistance(ch, ph) == 0 { unchangedStreak += 1; if unchangedStreak >= 2 { return (false, ["ok": false, "found": false, "endOfScroll": true, "scrolls": stepIdx, "query": q, "waitedMs": msSince(t0)], "Reached end of scroll without finding '\(q)'") } }
        else { unchangedStreak = 0 }
        prevHash = curHash
        var scArgs: [String: Any] = ["action": "scroll", "delta_y": dy, "delta_x": dx]
        if let app = args["app"] { scArgs["app"] = app }; if let pid = args["pid"] { scArgs["pid"] = pid }
        if let wid = args["window_id"] { scArgs["window_id"] = wid }; if let x = args["x"] { scArgs["x"] = x }; if let y = args["y"] { scArgs["y"] = y }
        if args["fallback_foreground"] != nil { scArgs["fallback_foreground"] = args["fallback_foreground"] }
        let sr = performBgInput(scArgs, ctx: ctx)
        if !sr.ok { return sr }
        Thread.sleep(forTimeInterval: Double(delayMs) / 1000)
    }
    return (false, ["ok": false, "found": false, "scrolls": maxScrolls, "query": q, "waitedMs": msSince(t0)], "Target '\(q)' not found after \(maxScrolls) scrolls")
}
private func interpolateParams(_ value: Any, params: [String: Any]) -> Any {
    if params.isEmpty { return value }
    if let s = value as? String {
        var out = s
        for (k, v) in params { out = out.replacingOccurrences(of: "{{\(k)}}", with: "\(v)") }
        return out
    }
    if let arr = value as? [Any] { return arr.map { interpolateParams($0, params: params) } }
    if let dict = value as? [String: Any] {
        var out: [String: Any] = [:]; for (k, v) in dict { out[k] = interpolateParams(v, params: params) }; return out
    }
    return value
}
private func saveRecipeFile(name: String, description: String?, steps: [[String: Any]], actionSpeed: String?, pauseOnMove: Bool?, ctx: ClientContext) -> ToolRes {
    guard isValidSafeAssetName(name) else { return (false, ["ok": false], "Invalid recipe name '\(name)'; use [A-Za-z0-9._-] (max 64 chars)") }
    guard !steps.isEmpty else { return (false, ["ok": false], "Cannot save empty recipe '\(name)'") }
    let dir = configSubdir(ctx, "recipes")
    do {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true); chmod(dir, 0o700)
        var doc: [String: Any] = ["name": name, "steps": steps, "updatedAt": Int(Date().timeIntervalSince1970)]
        if let d = description, !d.isEmpty { doc["description"] = d }
        if let sp = actionSpeed, !sp.isEmpty { doc["action_speed"] = sp }
        if let pm = pauseOnMove { doc["pause_on_mouse_move"] = pm }
        let fp = "\(dir)/\(name).json"
        try Data((jsonString(doc) + "\n").utf8).write(to: URL(fileURLWithPath: fp), options: .atomic); chmod(fp, 0o600)
        return (true, ["ok": true, "savedRecipe": name, "stepCount": steps.count, "path": fp], nil)
    } catch { return (false, ["ok": false], "Failed to save recipe '\(name)': \(error.localizedDescription)") }
}
private func loadRecipeFile(name: String, ctx: ClientContext) -> (doc: [String: Any]?, error: String?) {
    guard isValidSafeAssetName(name) else { return (nil, "Invalid recipe name '\(name)'") }
    let fp = "\(configSubdir(ctx, "recipes"))/\(name).json"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: fp)), let doc = parseJSONObject(data) else { return (nil, "Recipe '\(name)' not found") }
    return (doc, nil)
}
private func listRecipeFiles(ctx: ClientContext) -> [[String: Any]] {
    let dir = configSubdir(ctx, "recipes")
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
    return entries.filter { $0.hasSuffix(".json") }.sorted().compactMap { fn in
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(fn)")), let o = parseJSONObject(d) else { return nil }
        var item: [String: Any] = ["name": (o["name"] as? String) ?? String(fn.dropLast(5)), "stepCount": (o["steps"] as? [[String: Any]])?.count ?? 0]
        if let desc = o["description"] as? String { item["description"] = desc }
        return item
    }
}
private func deleteRecipeFile(name: String, ctx: ClientContext) -> ToolRes {
    guard isValidSafeAssetName(name) else { return (false, ["ok": false], "Invalid recipe name '\(name)'") }
    let fp = "\(configSubdir(ctx, "recipes"))/\(name).json"
    guard FileManager.default.fileExists(atPath: fp) else { return (false, ["ok": false], "Recipe '\(name)' not found") }
    do { try FileManager.default.removeItem(atPath: fp); return (true, ["ok": true, "deletedRecipe": name], nil) }
    catch { return (false, ["ok": false], "Failed to delete recipe '\(name)': \(error.localizedDescription)") }
}
private func flattenBatchSteps(_ steps: [[String: Any]], depth: Int = 0) -> [[String: Any]] {
    guard depth < 4 else { return [] }
    var out: [[String: Any]] = []
    for s in steps {
        out.append(s)
        let sa = s["args"] as? [String: Any] ?? s
        if let fb = s["fallback"] as? [String: Any] { out.append(contentsOf: flattenBatchSteps([fb], depth: depth + 1)) }
        if let th = sa["then"] as? [[String: Any]] { out.append(contentsOf: flattenBatchSteps(th, depth: depth + 1)) }
        if let el = sa["else"] as? [[String: Any]] { out.append(contentsOf: flattenBatchSteps(el, depth: depth + 1)) }
    }
    return out
}
private func runCaptureTool(_ args: [String: Any], ctx: ClientContext, preferWarm: Bool = false) -> (content: [[String: Any]], isError: Bool) {
    let t0 = CFAbsoluteTimeGetCurrent(), exWid = args.int("window_id"), appN = args.str("app"), disp = args.int("display") ?? 1
    let fmt = (args.low("format", "jpeg") == "png") ? "png" : "jpeg", qual = args.dbl("quality") ?? 0.78, scale = args.dbl("scale") ?? 1.0
    let reg = args["region"] as? [String: Any], mw = args.int("max_width"), skipUnc = args.bool("skip_if_unchanged"), som = args.bool("som"), somMax = min(150, max(5, args.int("som_max_nodes") ?? 60)), saveP = args.str("save_path")
    let wantOcrOnly = args.bool("ocr_only"), wantText = !som && !wantOcrOnly && !args.bool("ocr") && args.bool("text", ctx.envCaptureText ?? true), wantOcr = wantOcrOnly || wantText || args.bool("ocr"), ocrMax = min(250, max(5, args.int("ocr_max") ?? (wantText ? 200 : 80)))
    var winRec: WindowRecord? = nil, tWid = exWid
    if exWid != nil || !(appN ?? "").isEmpty {
        winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: nil); tWid = exWid ?? winRec?.windowId
        if tWid == nil { return ([["type": "text", "text": jsonString(["ok": false, "error": "No window found for app '\(appN ?? "")'"])]], true) }
    }
    guard let raw = captureRawCGImage(windowId: tWid, winRec: winRec, displayIndex: disp, format: fmt, scale: scale, maxWidth: (reg == nil && (!wantOcr || wantOcrOnly)) ? (wantOcrOnly ? (mw ?? 1600) : mw) : nil, allowStatic: false, preferWarm: preferWarm) else {
        return ([["type": "text", "text": jsonString(["ok": false, "error": "Capture failed on all backends"])]], true)
    }
    let cropOnly = cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: som ? nil : mw)
    let hb = computeDHashAndBlank(cropOnly.image), hash = hb.hash, regTag = cropOnly.regionOrigin.map { "\($0["x"] ?? 0),\($0["y"] ?? 0),\(cropOnly.lw)x\(cropOnly.lh)" } ?? "full"
    let somPid = som ? (winRec?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier) : nil
    let maySkip = skipUnc && (!som || ctx.axStore.matches(pid: somPid, windowTitle: winRec?.title))
    let cropExact = contentHashImage(cropOnly.image)
    let hSt = ctx.frameHashCache.check(key: "\(tWid.map { "win:\($0)" } ?? "disp:\(disp)"):\(regTag):\(mw ?? 0):som=\(som ? 1 : 0)", hash: hash, exact: cropExact, mayskip: maySkip)
    var meta: [String: Any] = ["ok": true, "backend": raw.backend, "format": fmt, "logicalWidth": cropOnly.lw, "logicalHeight": cropOnly.lh, "frameHash": dHashHex(hash), "changed": hSt.changed]
    if hb.blank { meta["blankFrame"] = true; meta["hint"] = "Captured frame is uniform/blank (window may be off-space or occluded); bring it forward via open -a or capture display instead." }
    if let wid = tWid { meta["windowId"] = wid }; if let ro = cropOnly.regionOrigin { meta["regionOrigin"] = ro }
    if let w = winRec { meta["pid"] = Int(w.pid); meta["app"] = w.app; meta["bounds"] = w.boundsDict } else { meta["display"] = disp }
    if maySkip && !hSt.changed {
        if hSt.contentChanged { meta["contentChanged"] = true; meta["hint"] = "Small pixel changes since the last image you received; capture without skip_if_unchanged (or with region) to see them." }
        meta["pixelWidth"] = cropOnly.image.width; meta["pixelHeight"] = cropOnly.image.height
        meta["scaleX"] = round(Double(cropOnly.image.width) / Double(cropOnly.lw) * 1000) / 1000; meta["scaleY"] = round(Double(cropOnly.image.height) / Double(cropOnly.lh) * 1000) / 1000
        meta["skippedImage"] = true; meta["sizeBytes"] = 0; meta["elapsedMs"] = msSince(t0)
        return ([["type": "text", "text": jsonString(meta)]], false)
    }
    var finalImg = cropOnly.image
    var preEncoded: Data? = nil
    let baseOrigin: CGPoint = (wantOcr || som) ? (winRec?.bounds.origin ?? displayInfoForIndex(disp)?.bounds.origin ?? .zero) : .zero
    let oxCap = Double(baseOrigin.x) + Double(cropOnly.regionOrigin?["x"] ?? 0)
    let oyCap = Double(baseOrigin.y) + Double(cropOnly.regionOrigin?["y"] ?? 0)
    if wantOcr {
        // Only prepare a separate OCR image after the unchanged-frame early return.
        // A 1600px output already has the OCR resolution and an exact hash.
        let ocrWidth = 1600
        let needsOcrResize = !som && !hb.blank && (cropOnly.image.width > ocrWidth ||
            (cropOnly.image.width < ocrWidth && mw.map { raw.image.width > $0 } == true))
        let srcOcr = needsOcrResize
            ? cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: ocrWidth).image
            : cropOnly.image
        let tOcr = CFAbsoluteTimeGetCurrent()
        let useFastOcr = args["ocr_fast"] != nil ? args.bool("ocr_fast") : prefersFastAsciiOcr(pid: winRec?.pid, appName: winRec?.app ?? appN)
        let preHash = needsOcrResize ? nil : cropExact
        if !wantOcrOnly && !som {
            let grp = DispatchGroup()
            var encOut: Data? = nil
            grp.enter()
            DispatchQueue.global(qos: .userInitiated).async { encOut = encodeCGImage(finalImg, format: fmt, quality: qual); grp.leave() }
            let ocrHits = hb.blank ? [] : runVisionOcr(srcOcr, logicalW: cropOnly.lw, logicalH: cropOnly.lh, originX: oxCap, originY: oyCap, fast: useFastOcr, maxItems: ocrMax, precomputedHash: preHash)
            grp.wait(); preEncoded = encOut
            meta["ocrMs"] = msSince(tOcr)
            if wantText { meta["screenText"] = screenTextLines(ocrHits) } else { meta["ocr"] = true; meta["ocrCount"] = ocrHits.count; meta["ocrElements"] = ocrHitsToDicts(ocrHits) }
        } else {
            let ocrHits = hb.blank ? [] : runVisionOcr(srcOcr, logicalW: cropOnly.lw, logicalH: cropOnly.lh, originX: oxCap, originY: oyCap, fast: useFastOcr, maxItems: ocrMax, precomputedHash: preHash)
            meta["ocrMs"] = msSince(tOcr)
            if wantText { meta["screenText"] = screenTextLines(ocrHits) } else { meta["ocr"] = true; meta["ocrCount"] = ocrHits.count; meta["ocrElements"] = ocrHitsToDicts(ocrHits) }
        }
    }
    if som {
        meta["som"] = true
        if let pid = somPid, pid > 0 {
            let (axNodes, axMap, _) = collectAxTree(pid: pid, windowTitle: winRec?.title, query: nil, maxDepth: 6, maxNodes: somMax, interactiveOnly: true, includeActions: false)
            ctx.axStore.replaceSnapshot(axMap, pid: pid, windowTitle: winRec?.title)
            let proc = cropResizeAndSom(raw.image, logicalW: raw.lw, logicalH: raw.lh, region: reg, maxWidth: mw, somNodes: axNodes, capOriginX: Double(baseOrigin.x), capOriginY: Double(baseOrigin.y))
            finalImg = proc.image; meta["somCount"] = proc.drawn.count; meta["somElements"] = proc.drawn
        } else { meta["somCount"] = 0; meta["somElements"] = [] }
    }
    meta["pixelWidth"] = finalImg.width; meta["pixelHeight"] = finalImg.height
    meta["scaleX"] = round(Double(finalImg.width) / Double(cropOnly.lw) * 1000) / 1000; meta["scaleY"] = round(Double(finalImg.height) / Double(cropOnly.lh) * 1000) / 1000
    if wantOcrOnly {
        meta["ocrOnly"] = true; meta["skippedImage"] = true; meta["sizeBytes"] = 0; meta["elapsedMs"] = msSince(t0)
        return ([["type": "text", "text": jsonString(meta)]], false)
    }
    guard let enc = preEncoded ?? encodeCGImage(finalImg, format: fmt, quality: qual) else { return ([["type": "text", "text": jsonString(["ok": false, "error": "CGImage encode failed"])]], true) }
    if let sp = saveP, !sp.isEmpty {
        let exp = (sp as NSString).expandingTildeInPath
        do { try FileManager.default.createDirectory(atPath: (exp as NSString).deletingLastPathComponent, withIntermediateDirectories: true); try enc.write(to: URL(fileURLWithPath: exp)); chmod(exp, 0o600); meta["savedPath"] = sp }
        catch { meta["saveError"] = error.localizedDescription }
    }
    meta["sizeBytes"] = enc.count; meta["elapsedMs"] = msSince(t0)
    emitHudEvent(["event": "capture_flash", "title": "📸 后台抓帧", "detail": winRec?.app ?? "显示器 \(disp)", "status": "active", "quiet": true], ctx: ctx)
    return ([["type": "image", "data": enc.base64EncodedString(), "mimeType": fmt == "png" ? "image/png" : "image/jpeg"], ["type": "text", "text": jsonString(meta)]], false)
}
private func buildStatusDict(_ ctx: ClientContext) -> [String: Any] {
    var sck = false, warm = false, warmCount = 0
    if #available(macOS 14.0, *) { sck = true; warmCount = WarmStreamManager.shared.activeStreamCount; warm = warmCount > 0 }
    let m = gCoordinator.brokerMetrics()
    return [
        "ok": true, "version": "2.3.0", "execMode": readExecMode(ctx), "actionSpeed": readActionSpeed(ctx),
        "axTrusted": AXIsProcessTrusted(), "screenCaptureAccess": CGPreflightScreenCaptureAccess(),
        "screenCaptureKitAvailable": sck, "warmStreamActive": warm, "warmStreamCount": warmCount,
        "skyLightAvailable": gSkyLightAvailable, "virtualDisplayAvailable": gVirtualDisplayAvailable,
        "aborted": isAbortActive(), "cachedAxNodes": ctx.axStore.count,
        "idleSeconds": round(humanIdleSeconds() * 100) / 100,
        "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "",
        "brokerMode": gIsBrokerDaemon, "brokerPid": Int(getpid()), "clientId": ctx.clientId,
        "connectedClients": m.connectedClients, "activeMutatingOps": m.activeMutatingOps,
        "activeForeground": m.activeForeground, "foregroundQueueDepth": m.fgQueueDepth,
        "activeLeases": m.activeLeases, "activePidLocks": m.activePidLocks,
        "foregroundHandoffCount": m.fgHandoffCount, "lastAgentInputAgeMs": m.lastAgentInputAgeMs,
    ]
}
private func executeTool(name: String, args: [String: Any], ctx: ClientContext) -> (content: [[String: Any]], isError: Bool) {
    gCoordinator.touchActivity()
    func wrap(_ r: ToolRes) -> ([[String: Any]], Bool) { var p = r.info; if let e = r.error { p["error"] = e }; return ([["type": "text", "text": jsonString(p)]], !r.ok) }
    switch name {
    case "status": if args.bool("clear_abort") { clearAbortFlag() }; return ([["type": "text", "text": jsonString(buildStatusDict(ctx))]], false)
    case "lease": return wrap(runLeaseTool(args, ctx: ctx))
    case "windows":
        let t0 = CFAbsoluteTimeGetCurrent(), incAll = args.bool("include_all")
        let allRaw = listAppWindows(appFilter: args["app"] as? String, onScreenOnly: false, includeAll: true)
        let kept = incAll ? allRaw : allRaw.filter { !isGhostWindow($0) }
        let finalWins = (kept.isEmpty && !(args["app"] as? String ?? "").isEmpty) ? allRaw : kept
        let list: [[String: Any]] = finalWins.map { w in ["windowId": w.windowId, "pid": Int(w.pid), "app": w.app, "title": w.title, "bounds": w.boundsDict, "layer": w.layer, "isOnScreen": w.isOnScreen] }
        return ([["type": "text", "text": jsonString(["ok": true, "count": list.count, "filteredOut": max(0, allRaw.count - list.count), "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "", "elapsedMs": msSince(t0), "windows": list])]], false)
    case "capture": return runCaptureTool(args, ctx: ctx)
    case "ax_tree":
        let t0 = CFAbsoluteTimeGetCurrent(); guard let pi = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid")) else { return ([["type": "text", "text": jsonString(["ok": false, "error": "Target app/pid not running"])]], true) }
        let wantLines = args.low("format", "json") == "lines"
        let wt = args["window_title"] as? String, (nodes, map, manualAx) = collectAxTree(pid: pi.pid, windowTitle: wt, query: args["query"] as? String, maxDepth: min(12, max(1, args.int("max_depth") ?? 6)), maxNodes: min(500, max(1, args.int("max_nodes") ?? 80)), interactiveOnly: args.bool("interactive_only", true), includeActions: !wantLines)
        ctx.axStore.replaceSnapshot(map, pid: pi.pid, windowTitle: wt)
        let compactLines = formatAxLines(nodes)
        if args["query"] == nil { ctx.axStore.seedObservation(key: "\(pi.pid):\(wt ?? "")", lines: compactLines, screenText: nil) }
        var out: [String: Any] = ["ok": true, "pid": Int(pi.pid), "app": pi.app, "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "", "manualAxEnabled": manualAx, "count": nodes.count, "elapsedMs": msSince(t0)]
        if wantLines { out["lines"] = compactLines } else { out["nodes"] = compactAxNodes(nodes, verbose: args.bool("verbose")) }
        if let w = resolveWindowRecord(appName: pi.app, windowId: nil, pid: pi.pid) { out["windowId"] = w.windowId; out["windowTitle"] = w.title; out["bounds"] = w.boundsDict }
        return ([["type": "text", "text": jsonString(out)]], false)
    case "ax_action", "bg_input":
        let execMode = readExecMode(ctx)
        let obsPid: Int32? = {
            if let p = resolveRunningPid(appName: args["app"] as? String, explicitPid: args.i32("pid"))?.pid { return p }
            if let wid = args.int("window_id"), let w = resolveWindowRecord(appName: nil, windowId: wid, pid: nil) { return w.pid }
            let t = ctx.axStore.target.pid; return t > 0 ? t : nil
        }()
        // Acquire L3 -> L2 (if fg in drive mode) -> L1 in strict lock order; release L2 right after input, keep L1 through observeAfter!
        var outerFgToken: String? = nil
        var outerPids: [Int32] = []
        let needFg = (name == "bg_input" && args.bool("fallback_foreground"))
        if execMode != "guide" && execMode != "dry_run" && !(needFg && execMode == "background"), let p = obsPid {
            if let blocked = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: needFg, pids: [p], windowId: args.int("window_id"), waitMs: ctx.lockTimeoutMs) { return wrap(blocked) }
            if needFg {
                let fgRes = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: true, restoreCursor: true, waitMs: ctx.lockTimeoutMs)
                if let err = fgRes.error { return wrap(err) }
                outerFgToken = fgRes.token
            }
            let lr = gCoordinator.acquirePidLocks(clientId: ctx.clientId, pids: [p], waitMs: ctx.lockTimeoutMs)
            if let err = lr.error {
                if let tok = outerFgToken { gCoordinator.releaseForeground(clientId: ctx.clientId, token: tok); outerFgToken = nil }
                return wrap(err)
            }
            outerPids = lr.acquired
        }
        defer {
            if let tok = outerFgToken { gCoordinator.releaseForeground(clientId: ctx.clientId, token: tok) }
            gCoordinator.releasePidLocks(clientId: ctx.clientId, pids: outerPids)
        }
        var r = name == "ax_action" ? performAxAction(args, ctx: ctx) : performBgInput(args, ctx: ctx)
        if let tok = outerFgToken { gCoordinator.releaseForeground(clientId: ctx.clientId, token: tok); outerFgToken = nil }
        if r.ok, args.bool("observe", true), let tree = observeAfter(args, ctx: ctx) { r.info["tree"] = tree }
        return wrap(r)
    case "annotate": return wrap(runAnnotateTool(args, ctx: ctx))
    case "observe_front": return wrap(observeFrontmost())
    case "batch":
        let t0 = CFAbsoluteTimeGetCurrent()
        let recipeAct = args.low("recipe_action")
        if recipeAct == "list" {
            let list = listRecipeFiles(ctx: ctx)
            return ([["type": "text", "text": jsonString(["ok": true, "count": list.count, "recipes": list])]], false)
        }
        if recipeAct == "delete" {
            guard let rn = args.str("recipe"), !rn.isEmpty else { return wrap((false, ["ok": false], "Missing 'recipe' name for delete")) }
            return wrap(deleteRecipeFile(name: rn, ctx: ctx))
        }
        if isAbortActive() { return wrap(abortResult()) }; markGuiActivity(); invalidateWindowListCache()
        var steps = args["steps"] as? [[String: Any]] ?? [], recipeName = args.str("recipe"), recipeDoc: [String: Any]? = nil
        if let saveName = args.str("save_recipe"), !saveName.isEmpty {
            let sr = saveRecipeFile(name: saveName, description: args.str("recipe_description"), steps: steps, actionSpeed: args.str("action_speed"), pauseOnMove: args["pause_on_mouse_move"] as? Bool, ctx: ctx)
            if !sr.ok || args.bool("save_only") { return wrap(sr) }
        }
        if let rn = recipeName, !rn.isEmpty, steps.isEmpty {
            let loaded = loadRecipeFile(name: rn, ctx: ctx)
            guard let doc = loaded.doc, let rSteps = doc["steps"] as? [[String: Any]] else { return wrap((false, ["ok": false, "recipe": rn], loaded.error ?? "Recipe '\(rn)' not found")) }
            recipeDoc = doc
            let params = args["params"] as? [String: Any] ?? [:]
            steps = (interpolateParams(rSteps, params: params) as? [[String: Any]]) ?? rSteps
        }
        let allSteps = flattenBatchSteps(steps)
        let stopOnErr = args.bool("stop_on_error", true)
        let reqSp = args.low("action_speed").isEmpty ? (recipeDoc?.low("action_speed") ?? "") : args.low("action_speed")
        let speed = _validActionSpeeds.contains(reqSp) ? reqSp : readActionSpeed(ctx)
        let paceSec = speed == "fast" ? 0.0 : (speed == "slow" ? 0.35 : 0.02)
        let execMode = readExecMode(ctx)
        let isPreview = (execMode == "guide" || execMode == "dry_run")
        let fgTools: Set<String> = ["bg_input", "click_text", "smart_click", "scroll_until", "click_template"]
        let actTools: Set<String> = ["ax_action", "bg_input", "click_text", "smart_click", "scroll_until", "click_template", "open_app"]
        let batchNeedsFg = !isPreview && execMode != "background" && allSteps.contains { s in
            let tl = s.low("tool"), sa = s["args"] as? [String: Any] ?? s
            return (fgTools.contains(tl) && sa.bool("fallback_foreground")) || (tl == "open_app")
        }
        let batchHasOpenApp = allSteps.contains { $0.low("tool") == "open_app" }
        let batchPids: [Int32] = {
            if isPreview { return [] }
            var pids: [Int32] = []
            for s in allSteps {
                let tl = s.low("tool"), sa = s["args"] as? [String: Any] ?? s
                guard actTools.contains(tl) else { continue }
                if let p = resolveRunningPid(appName: sa["app"] as? String, explicitPid: sa.i32("pid"))?.pid { pids.append(p) }
                else if let wid = sa.int("window_id"), let w = resolveWindowRecord(appName: nil, windowId: wid, pid: nil) { pids.append(w.pid) }
                else if tl == "ax_action", sa.str("ref") != nil, ctx.axStore.target.pid > 0 { pids.append(ctx.axStore.target.pid) }
            }
            return Array(Set(pids)).sorted()
        }()
        if !isPreview {
            if let blocked = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: batchNeedsFg, pids: batchPids, windowId: nil, waitMs: ctx.lockTimeoutMs) { return wrap(blocked) }
        }
        var batchFgToken: String? = nil
        if batchNeedsFg {
            let fgRes = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: !batchHasOpenApp, restoreCursor: !batchHasOpenApp, waitMs: ctx.lockTimeoutMs)
            if let err = fgRes.error { return wrap(err) }
            batchFgToken = fgRes.token
        }
        defer { if let tok = batchFgToken { gCoordinator.releaseForeground(clientId: ctx.clientId, token: tok, restoreOnEmpty: !batchHasOpenApp) } }
        var batchHeldPids: [Int32] = []
        if !batchPids.isEmpty {
            let lr = gCoordinator.acquirePidLocks(clientId: ctx.clientId, pids: batchPids, waitMs: ctx.lockTimeoutMs)
            if let err = lr.error { return wrap(err) }
            batchHeldPids = lr.acquired
        }
        defer { gCoordinator.releasePidLocks(clientId: ctx.clientId, pids: batchHeldPids) }
        if !isPreview { gCoordinator.beginMutatingOp(clientId: ctx.clientId) }
        defer { if !isPreview { gCoordinator.endMutatingOp(clientId: ctx.clientId) } }

        let pauseOnMove = (args["pause_on_mouse_move"] as? Bool) ?? (recipeDoc?["pause_on_mouse_move"] as? Bool) ?? allSteps.contains { ($0["args"] as? [String: Any] ?? $0).bool("fallback_foreground") }
        var expCur = CGEvent(source: nil)?.location, anyFail = false, paused = false, aborted = false, sawWait = false, baseline: WaitBaseline? = nil, observeArgs = args, firstFailStep: Int? = nil
        func runSingleStep(_ step: [String: Any], nextStep: [String: Any]?, depth: Int) -> ToolRes {
            let tool = step.low("tool"), sa = step["args"] as? [String: Any] ?? step
            if tool == "sleep" { let ms = min(5000, max(0, sa.int("ms") ?? 100)); Thread.sleep(forTimeInterval: Double(ms) / 1000); return (true, ["ms": ms], nil) }
            if tool == "wait_for_change" || tool == "wait_for_text" || tool == "scroll_until" { sawWait = true }
            for k in ["app", "pid", "window_title"] where sa[k] != nil && tool != "annotate" { if k != "window_title" { observeArgs["app"] = sa["app"]; observeArgs["pid"] = sa["pid"] }; observeArgs[k] = sa[k] }
            if actTools.contains(tool), let ns = nextStep, ns.low("tool") == "wait_for_change" { baseline = captureWaitBaseline(ns["args"] as? [String: Any] ?? ns) }
            let r: ToolRes
            switch tool {
            case "ax_action": r = performAxAction(sa, ctx: ctx)
            case "bg_input": r = performBgInput(sa, ctx: ctx)
            case "wait_for_change": r = runWaitForChangeStep(sa, baseline: baseline); baseline = nil
            case "annotate": r = runAnnotateTool(sa, ctx: ctx)
            case "open_app": r = runOpenAppStep(sa, ctx: ctx)
            case "wait_for_element": r = runWaitForElementStep(sa, ctx: ctx)
            case "wait_for_text": r = runWaitForTextStep(sa)
            case "click_text": r = runClickTextStep(sa, ctx: ctx)
            case "smart_click": r = runSmartClickStep(sa, ctx: ctx)
            case "scroll_until": r = runScrollUntilStep(sa, ctx: ctx)
            case "click_template": r = runClickTemplateStep(sa, ctx: ctx)
            case "if_element", "if_text":
                guard depth < 3 else { return (false, ["ok": false], "Max conditional nesting depth (3) exceeded") }
                let q = sa.str("query") ?? ""
                var matched = false
                if !q.isEmpty {
                    if tool == "if_element" {
                        if let pi = resolveRunningPid(appName: sa["app"] as? String, explicitPid: sa.i32("pid")) {
                            let (nodes, map, _) = collectAxTree(pid: pi.pid, windowTitle: sa["window_title"] as? String, query: q, maxDepth: 6, maxNodes: 20, interactiveOnly: false, includeActions: false)
                            let rf = sa.str("role")
                            matched = (rf != nil && !rf!.isEmpty) ? nodes.contains(where: { ($0["role"] as? String) == rf }) : !nodes.isEmpty
                            if matched { ctx.axStore.replaceSnapshot(map, pid: pi.pid, windowTitle: sa["window_title"] as? String) }
                        }
                    } else {
                        if let res = captureAndOcrTarget(sa, preferWarm: true, queryHint: q) { matched = matchOcrHit(res.hits, query: q, exact: sa.bool("exact")) != nil }
                    }
                }
                let branch = matched ? "then" : ((sa["else"] as? [[String: Any]]) != nil ? "else" : "none")
                let subSteps = (matched ? sa["then"] : sa["else"]) as? [[String: Any]] ?? []
                let sub = runStepList(subSteps, depth: depth + 1)
                var info: [String: Any] = ["ok": !sub.failed, "matched": matched, "branch": branch, "subResults": sub.results]
                if sub.aborted { info["aborted"] = true }
                r = (!sub.failed, info, sub.failed ? "Conditional branch '\(branch)' failed" : nil)
            default: r = (false, [:], "Unsupported batch step '\(tool)'")
            }
            if pauseOnMove && fgTools.contains(tool) && sa.bool("fallback_foreground") { expCur = CGEvent(source: nil)?.location }
            return r
        }
        func runStepList(_ list: [[String: Any]], depth: Int) -> (results: [[String: Any]], failed: Bool, aborted: Bool) {
            var resList: [[String: Any]] = [], localFail = false, localAbort = false
            for (idx, step) in list.enumerated() {
                if isAbortActive() { localFail = true; localAbort = true; aborted = true; resList.append(["step": idx, "tool": "abort_guard", "ok": false, "aborted": true, "error": "Aborted by user double-Esc kill switch"]); break }
                if pauseOnMove, (depth > 0 || idx > 0), let exp = expCur, let cur = CGEvent(source: nil)?.location, hypot(cur.x - exp.x, cur.y - exp.y) > 25 {
                    localFail = true; paused = true; emitHudEvent(["event": "action", "action": "yield", "title": "✋ 检测到鼠标接管，已暂停", "status": "warning"], ctx: ctx, ensureRunning: true)
                    resList.append(["step": idx, "tool": "takeover_guard", "ok": false, "pausedByHuman": true, "error": "Paused: user moved physical mouse"]); break
                }
                let tool = step.low("tool")
                if idx > 0 && paceSec > 0 && actTools.contains(tool) { Thread.sleep(forTimeInterval: paceSec) }
                let nextSt = (idx + 1 < list.count) ? list[idx + 1] : nil
                var r = runSingleStep(step, nextStep: nextSt, depth: depth)
                var e = r.info; e["step"] = idx; e["tool"] = tool; e["ok"] = r.ok; if let err = r.error { e["error"] = err }
                let isHardBlock = (r.info["aborted"] as? Bool) == true || (r.info["needsConfirmation"] as? Bool) == true || r.info["blockedByMode"] != nil || paused
                if !r.ok && !isHardBlock, let fb = step["fallback"] as? [String: Any] {
                    let primaryErr = r.error ?? "Primary step failed"
                    let fr = runSingleStep(fb, nextStep: nextSt, depth: depth + 1)
                    var fe = fr.info; fe["step"] = idx; fe["tool"] = tool; fe["ok"] = fr.ok; fe["usedFallback"] = true; fe["fallbackTool"] = fb.low("tool"); fe["primaryError"] = primaryErr
                    if let ferr = fr.error { fe["error"] = ferr }
                    r = fr; e = fe
                }
                if (r.info["aborted"] as? Bool) == true { aborted = true; localAbort = true }
                if !r.ok && step.bool("optional") && !aborted && !paused {
                    e["skippedOptional"] = true; e["ok"] = true; resList.append(e); continue
                }
                resList.append(e)
                if !r.ok {
                    localFail = true; if depth == 0 && firstFailStep == nil { firstFailStep = idx }
                    if stopOnErr || aborted || paused { break }
                }
            }
            return (resList, localFail, localAbort)
        }
        let execOut = runStepList(steps, depth: 0)
        let results = execOut.results; anyFail = execOut.failed
        var content: [[String: Any]] = [], capSum: [String: Any]? = nil
        if !paused && !aborted, let capCfg = args["capture_after"] as? [String: Any] {
            let dMs = min(3000, max(0, capCfg.int("delay_ms") ?? ((results.last?["settled"] as? Bool) == true || (results.last?["found"] as? Bool) == true ? 0 : 150))); if dMs > 0 { Thread.sleep(forTimeInterval: Double(dMs) / 1000) }
            for item in runCaptureTool(capCfg, ctx: ctx, preferWarm: sawWait).content {
                if (item["type"] as? String) == "image" { content.append(item) }
                else if let txt = item["text"] as? String, let d = txt.data(using: .utf8), let o = parseJSONObject(d) { capSum = o }
            }
        }
        var sum: [String: Any] = ["ok": !anyFail, "actionSpeed": speed, "completedSteps": results.count, "totalSteps": steps.count, "elapsedMs": msSince(t0), "results": results]
        if let rn = recipeName, !rn.isEmpty { sum["recipe"] = rn }
        if let fs = firstFailStep { sum["failedStep"] = fs }
        if paused { sum["pausedByHuman"] = true }; if aborted { sum["aborted"] = true }; if let cs = capSum { sum["capture"] = cs }
        let acted = allSteps.contains { actTools.contains($0.low("tool")) }
        let wantSelfHealObs = anyFail && recipeName != nil && !isPreview
        if (args.bool("observe", acted && capSum == nil) || wantSelfHealObs), !paused, !aborted, let tree = observeAfter(observeArgs, ctx: ctx) { sum["tree"] = tree }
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
    toolSchema("windows", "Fast (<10ms) CGWindowList query returning real app window IDs, PIDs, apps, titles, and bounds (ghost overlays filtered by default).", ["app": prop("string", "Optional app/title filter."), "include_all": prop("boolean", "Include system ghost/menubar windows (default false).")]),
    toolSchema("capture", "Capture a window or display. The reply lists the visible text as screenText (\"label @x,y\", screen points), so when your target is listed act on it right away; open the image only for icons, layout or colors. After an action, use that action's reply instead of capturing again.", [
        "app": prop("string", "Target app."), "window_id": prop("integer", "Explicit CGWindowID."), "display": prop("integer", "1-based display index."),
        "format": prop("string", "Output format.", ["jpeg","png"]), "quality": prop("number", "JPEG quality 0.1-1.0."), "scale": prop("number", "Scale relative to logical pts."),
        "region": prop("object", "Logical crop {x,y,width,height}.", nil, ["properties": ["x":["type":"number"],"y":["type":"number"],"width":["type":"number"],"height":["type":"number"]]]),
        "max_width": prop("integer", "Pixel width cap (160-4096)."), "skip_if_unchanged": prop("boolean", "Omit image if dHash unchanged."),
        "som": prop("boolean", "Set-of-Mark AX overlay."), "som_max_nodes": prop("integer", "Max SoM nodes (cap 150)."),
        "text": prop("boolean", "Include screenText (default true; false saves the OCR time when only the picture matters)."),
        "ocr": prop("boolean", "Attach offline Apple Vision ANE OCR text boxes + cx/cy."), "ocr_only": prop("boolean", "Return OCR text+coords JSON only (0 image bytes, skips read_file)."),
        "ocr_fast": prop("boolean", "Use fast English-only Vision OCR."), "ocr_max": prop("integer", "Max OCR items (default 80, cap 250)."),
        "save_path": prop("string", "Optional output file path."),
    ]),
    toolSchema("ax_tree", "Inspect sparse AXUIElement tree without stealing focus; returns per-client isolated refs (e1, e2, ...). Use format='lines' for ultra-compact token-saving output.", [
        "app": prop("string", "Target app or bundle ID."), "pid": prop("integer", "Explicit PID."), "window_title": prop("string", "Window title filter."),
        "query": prop("string", "Substring filter."), "max_depth": prop("integer", "Max depth (default 6)."), "max_nodes": prop("integer", "Max nodes (default 80, cap 500)."),
        "interactive_only": prop("boolean", "Filter interactive elements (default true)."), "verbose": prop("boolean", "Include frame, default states and menu actions (default false: enabled=true, focused=false and frame are omitted; use cx/cy)."),
        "format": prop("string", "Output format: 'lines' ('e1 Button \"Save\" @x,y', ~65% fewer tokens) or 'json' (default).", ["json", "lines"]),
    ]),
    toolSchema("ax_action", "Zero-focus AXUIElement action (press/set_value/confirm/show_menu/focus/raise) with physical Confirm Gate and per-app concurrency serialization.", [
        "ref": prop("string", "AX ref from ax_tree."), "app": prop("string", "Target app."), "pid": prop("integer", "Target PID."),
        "window_title": prop("string", "Window title filter."), "query": prop("string", "Query when ref omitted."), "role": prop("string", "AX role filter."),
        "action": prop("string", "AX action.", ["press","set_value","confirm","show_menu","focus","raise"]), "value": prop("string", "Value for set_value."), "confirmed": prop("boolean", "Legacy opt-in flag."),
        "observe": prop("boolean", "Return the settled UI after the action: compact lines (or incremental diff) plus screenText for web/Electron/canvas (default true)."),
        "observe_diff": prop("boolean", "Return incremental UI diff vs previous snapshot of same app (default true; false for full compact lines)."),
    ], ["action"]),
    toolSchema("bg_input", "Route clicks, scrolls, Unicode typing, or key chords to a background app PID without hijacking cursor (multi-agent FIFO scheduled).", [
        "app": prop("string", "Target app."), "pid": prop("integer", "Target PID."), "window_id": prop("integer", "Target CGWindowID."),
        "action": prop("string", "Input action.", ["click","double_click","right_click","scroll","type","key"]),
        "x": prop("number", "X coord."), "y": prop("number", "Y coord."), "coord_space": prop("string", "Coordinate origin.", ["screen","window"]),
        "text": prop("string", "Text for type."), "key_mode": prop("string", "Typing strategy: 'auto' (hardware scancode for <=160-char ASCII in VNC/X11/remote desktop, paste for longer, unicode for native apps), 'scancode', 'paste', or 'unicode'.", ["auto","scancode","paste","unicode"]),
        "keys": prop("string", "Key chord."), "delta_y": prop("integer", "Vertical scroll."), "delta_x": prop("integer", "Horizontal scroll."),
        "fallback_foreground": prop("boolean", "Polite foreground fallback (serialized via L2 ForegroundLease with queue handoff)."), "observe": prop("boolean", "Return the settled UI after the action (default true)."),
        "observe_diff": prop("boolean", "Return incremental UI diff vs previous snapshot of same app (default true)."),
    ], ["action"]),
    toolSchema("batch", "Run a whole Mini-DSL sequence or saved parameterized recipe in 1 LLM round-trip. Supports smart_click (AX->OCR), scroll_until, if_element, if_text, click_template, per-step optional/fallback, and save_recipe/recipe.", [
        "steps": prop("array", "Ordered list of {tool, args, optional?, fallback?}.", nil, ["items": ["type": "object", "required": ["tool"], "properties": [
            "tool": prop("string", "Step type.", ["open_app","wait_for_element","wait_for_text","wait_for_change","click_text","smart_click","scroll_until","if_element","if_text","click_template","ax_action","bg_input","annotate","sleep"]),
            "args": prop("object", "Step params: smart_click {app?,query,role?,exact?}; scroll_until {app?,query,direction?,max_scrolls?,click?}; if_element/if_text {app?,query,then:[...],else?:[...]}; click_template {template,app?,min_score?}; open_app/wait_*/click_text/ax_action/bg_input/sleep."),
            "optional": prop("boolean", "Ignore failure on this step (e.g. optional popup) and continue."),
            "fallback": prop("object", "Fallback {tool, args} executed in-place if this step fails."),
        ]]]),
        "recipe": prop("string", "Run a saved parameterized recipe by name (from ~/.config/antigravity-mac-control/recipes/<name>.json)."),
        "params": prop("object", "Key-value map substituted into {{key}} placeholders when running a recipe."),
        "save_recipe": prop("string", "Save 'steps' as a reusable recipe under this name."),
        "save_only": prop("boolean", "When true with save_recipe, save without executing steps."),
        "recipe_description": prop("string", "Optional short description stored with save_recipe."),
        "recipe_action": prop("string", "Manage saved recipes: 'list' or 'delete' (with recipe name).", ["list", "delete"]),
        "stop_on_error": prop("boolean", "Stop on first error."), "pause_on_mouse_move": prop("boolean", "Pause on >25pt human mouse move."),
        "action_speed": prop("string", "Optional hand speed pacing override.", ["slow","balanced","fast"]),
        "capture_after": prop("object", "Optional capture config + delay_ms."), "observe": prop("boolean", "Return the settled UI after all steps (default true unless capture_after is set)."),
        "observe_diff": prop("boolean", "Return incremental UI diff vs previous snapshot (default true)."),
    ]),
    toolSchema("annotate", "Draw non-intrusive HUD highlight/callout (box/circle/pulse + label) without clicking.", [
        "x": prop("number", "Top-left X."), "y": prop("number", "Top-left Y."), "width": prop("number", "Width."), "height": prop("number", "Height."),
        "label": prop("string", "Optional label."), "style": prop("string", "Style.", ["box","circle","pulse"]), "duration_sec": prop("number", "Duration (0.5-15s)."), "clear": prop("boolean", "Clear annotations."),
    ]),
    toolSchema("lease", "Optional L3 short-TTL exclusive lease on an app, window, or foreground across multi-turn workflows (auto-expires and auto-releases on disconnect).", [
        "action": prop("string", "Lease operation.", ["acquire", "renew", "release", "list"]),
        "scope": prop("string", "Lease scope (default app, or window when window_id given).", ["app", "window", "foreground"]),
        "app": prop("string", "Target app name or bundle ID."), "pid": prop("integer", "Target PID."), "window_id": prop("integer", "Target CGWindowID."),
        "ttl_sec": prop("number", "Lease TTL in seconds (default 15, max 60)."), "wait_ms": prop("integer", "Max wait if another agent holds a conflicting lease (default 5000, max 30000)."),
        "lease_id": prop("string", "Lease ID for renew or release."), "reason": prop("string", "Optional short workflow label."),
    ], ["action"]),
    toolSchema("status", "Inspect native engine capabilities, permissions, warm streams, broker/multi-agent concurrency state, abort flag, idle time, and cached AX nodes.", ["clear_abort": prop("boolean", "Clear abort flag.")]),
]

// MARK: - Cursor StdioFramer & Unix Socket NDJSON Transport
private enum WireStyle { case ndjson, contentLength }
private let gSepCRLF = Data([13, 10, 13, 10]), gSepLF = Data([10, 10]), gMaxFrameBytes = 64 * 1024 * 1024
private final class StdioFramer {
    private let fd: Int32
    private var buf = Data(), pos = 0, scanPos = 0, pendingBody: (start: Int, end: Int)? = nil, chunk = [UInt8](repeating: 0, count: 65536)
    init(fd: Int32 = STDIN_FILENO) { self.fd = fd }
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
            var n: Int; repeat { n = Darwin.read(fd, &chunk, chunk.count) } while n < 0 && errno == EINTR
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
private final class SocketLineReader {
    private let fd: Int32; private var buf = Data(), pos = 0, scanPos = 0, chunk = [UInt8](repeating: 0, count: 65536)
    init(fd: Int32) { self.fd = fd }
    func readLineData() -> Data? {
        while true {
            if let nl = buf[scanPos...].firstIndex(of: 10) {
                let line = buf[pos..<nl]; pos = nl + 1; scanPos = pos
                if pos >= buf.count { buf.removeAll(keepingCapacity: true); pos = 0; scanPos = 0 }
                else if pos > 65536 { buf.removeSubrange(0..<pos); scanPos = max(0, scanPos - pos); pos = 0 }
                if !line.isEmpty { return Data(line) }
                continue
            }
            scanPos = buf.count
            if buf.count - pos > gMaxFrameBytes { return nil }
            var n: Int; repeat { n = Darwin.read(fd, &chunk, chunk.count) } while n < 0 && errno == EINTR
            if n <= 0 {
                if pos < buf.count { let rem = Data(buf[pos...]); buf.removeAll(); pos = 0; scanPos = 0; return rem.isEmpty ? nil : rem }
                return nil
            }
            buf.append(chunk, count: n)
        }
    }
}
@discardableResult
private func writeAllFd(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { ptr in
        guard let base = ptr.baseAddress else { return true }; var w = 0
        while w < data.count {
            let n = Darwin.write(fd, base.advanced(by: w), data.count - w)
            if n < 0 { if errno == EINTR { continue }; return false }
            if n == 0 { return false }
            w += n
        }
        return true
    }
}
private func writeAll(_ data: Data) { _ = writeAllFd(STDOUT_FILENO, data) }
@discardableResult
private func writeMessage(_ obj: [String: Any], style: WireStyle, fd: Int32 = STDOUT_FILENO) -> Bool {
    guard let body = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return false }
    return writeFrame(body, style: style, fd: fd)
}

@discardableResult
private func writeFrame(_ body: Data, style: WireStyle, fd: Int32) -> Bool {
    if style == .contentLength { return writeAllFd(fd, Data("Content-Length: \(body.count)\r\n\r\n".utf8)) && writeAllFd(fd, body) }
    return writeAllFd(fd, body) && writeAllFd(fd, Data([10]))
}

private func buildRpcResponse(_ msg: [String: Any], ctx: ClientContext, shutdownHook: (() -> Void)? = nil) -> [String: Any]? {
    let method = msg["method"] as? String ?? ""
    guard let idVal = msg["id"], !(idVal is NSNull) else { return nil }
    let params = msg["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
        if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() { Task.detached(priority: .utility) { _ = try? await buildSCFilter(windowId: nil, displayIndex: 1, scale: 1.0) } }
        return ["jsonrpc": "2.0", "id": idVal, "result": [
            "protocolVersion": (params["protocolVersion"] as? String) ?? "2024-11-05",
            "capabilities": ["tools": [:]], "serverInfo": ["name": "mac-control-native", "version": "2.3.0"],
            "instructions": "Every model turn costs seconds, every local step milliseconds. Plan several steps and send them as one batch. Action replies already show the resulting UI (tree / screenText with coordinates): continue from them instead of taking another screenshot or opening the image file. Multiple agents share one broker safely (L0 parallel reads, L1 per-app FIFO locks, L2 foreground micro-transactions); use lease() only when holding exclusive multi-turn control of a shared app."
        ]]
    case "ping": return ["jsonrpc": "2.0", "id": idVal, "result": [:]]
    case "tools/list": return ["jsonrpc": "2.0", "id": idVal, "result": ["tools": _toolSchemas]]
    case "tools/call":
        let r = executeTool(name: params.str("name") ?? "", args: params["arguments"] as? [String: Any] ?? [:], ctx: ctx)
        return ["jsonrpc": "2.0", "id": idVal, "result": ["content": r.content, "isError": r.isError]]
    case "broker/status":
        let m = gCoordinator.brokerMetrics()
        return ["jsonrpc": "2.0", "id": idVal, "result": [
            "ok": true, "brokerPid": Int(getpid()), "binSig": gBinarySignature, "clientId": ctx.clientId,
            "connectedClients": m.connectedClients, "activeMutatingOps": m.activeMutatingOps,
            "activeForeground": m.activeForeground, "foregroundQueueDepth": m.fgQueueDepth,
            "activeLeases": m.activeLeases, "activePidLocks": m.activePidLocks,
            "foregroundHandoffCount": m.fgHandoffCount, "lastAgentInputAgeMs": m.lastAgentInputAgeMs,
        ]]
    case "broker/record_input":
        gCoordinator.recordAgentInput()
        return ["jsonrpc": "2.0", "id": idVal, "result": ["ok": true]]
    case "broker/fg_acquire":
        let waitMs = min(30000, max(0, params.int("wait_ms") ?? ctx.lockTimeoutMs))
        let restoreApp = params.bool("restore_app", false), restoreCursor = params.bool("restore_cursor", false)
        let skipYield = params.bool("skip_yield", false)
        if let blocked = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: true, pids: [], windowId: nil, waitMs: waitMs) {
            var res = blocked.info; if let e = blocked.error { res["error"] = e }
            return ["jsonrpc": "2.0", "id": idVal, "result": res]
        }
        let fg = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: restoreApp, restoreCursor: restoreCursor, waitMs: waitMs, skipYield: skipYield)
        if let err = fg.error {
            var res = err.info; if let e = err.error { res["error"] = e }
            return ["jsonrpc": "2.0", "id": idVal, "result": res]
        }
        gCoordinator.beginMutatingOp(clientId: ctx.clientId)
        return ["jsonrpc": "2.0", "id": idVal, "result": ["ok": true, "token": fg.token ?? "", "handedOff": fg.handedOff]]
    case "broker/fg_release":
        let released = gCoordinator.releaseForeground(clientId: ctx.clientId, token: params.str("token"), restoreOnEmpty: params.bool("restore_on_empty", false))
        if released { gCoordinator.endMutatingOp(clientId: ctx.clientId) }
        return ["jsonrpc": "2.0", "id": idVal, "result": ["ok": true, "released": released]]
    case "broker/shutdown":
        let m = gCoordinator.brokerMetrics()
        if params.bool("force") || (m.connectedClients <= 1 && m.activeLeases == 0 && m.activeMutatingOps == 0 && !m.activeForeground) {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) { shutdownHook?() }
            return ["jsonrpc": "2.0", "id": idVal, "result": ["ok": true, "stopping": true]]
        }
        return ["jsonrpc": "2.0", "id": idVal, "result": ["ok": false, "stopping": false, "connectedClients": m.connectedClients, "activeLeases": m.activeLeases, "activeMutatingOps": m.activeMutatingOps, "activeForeground": m.activeForeground]]
    default:
        return ["jsonrpc": "2.0", "id": idVal, "error": ["code": -32601, "message": "Method not found: \(method)"]]
    }
}

// MARK: - Persistent Broker Daemon & Thin MCP Client Shim
private func connectUnixStream(_ path: String) -> (fd: Int32, err: Int32) {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0); guard fd >= 0 else { return (-1, errno) }
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); let cs = path.utf8CString
    guard cs.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return (-1, ENAMETOOLONG) }
    withUnsafeMutableBytes(of: &addr.sun_path) { d in cs.withUnsafeBytes { d.copyMemory(from: $0) } }
    let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    if rc == 0 { return (fd, 0) }
    let e = errno; close(fd); return (-1, e)
}

private func runBrokerServer() -> Never {
    gIsBrokerDaemon = true; ensureCacheDirReady()
    let lockFd = open(gBrokerLockPath, O_WRONLY | O_CREAT, 0o600)
    guard lockFd >= 0, flock(lockFd, LOCK_EX | LOCK_NB) == 0 else { exit(0) }
    chmod(gBrokerLockPath, 0o600)

    unlink(gBrokerSocketPath)
    let srvFd = socket(AF_UNIX, SOCK_STREAM, 0); guard srvFd >= 0 else { exit(1) }
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX); let cs = gBrokerSocketPath.utf8CString
    guard cs.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(srvFd); exit(1) }
    withUnsafeMutableBytes(of: &addr.sun_path) { d in cs.withUnsafeBytes { d.copyMemory(from: $0) } }
    let oldMask = umask(0o077)
    let bindRc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(srvFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    umask(oldMask)
    guard bindRc == 0, Darwin.listen(srvFd, 64) == 0 else { close(srvFd); exit(1) }
    chmod(gBrokerSocketPath, 0o600)

    let pidStr = "\(getpid())\n"; try? pidStr.write(toFile: gBrokerPidPath, atomically: true, encoding: .utf8); chmod(gBrokerPidPath, 0o600)
    let meta = jsonString(["pid": Int(getpid()), "binSig": gBinarySignature, "socketPath": gBrokerSocketPath, "startedAt": Int(Date().timeIntervalSince1970)]) + "\n"
    try? meta.write(toFile: gBrokerMetaPath, atomically: true, encoding: .utf8); chmod(gBrokerMetaPath, 0o600)

    let shutdownLock = NSLock(); var shuttingDown = false
    let cleanupAndExit: () -> Void = {
        shutdownLock.lock(); if shuttingDown { shutdownLock.unlock(); return }; shuttingDown = true; shutdownLock.unlock()
        unlink(gBrokerSocketPath); unlink(gBrokerPidPath); unlink(gBrokerMetaPath)
        close(srvFd); close(lockFd)
        if #available(macOS 14.0, *) { WarmStreamManager.shared.stopActiveStream() }
        _exit(0)
    }

    let ctrlQueue = DispatchQueue(label: "mac-control.broker.control", qos: .userInteractive)
    signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: ctrlQueue)
    sigTerm.setEventHandler(handler: cleanupAndExit); sigTerm.resume()
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: ctrlQueue)
    sigInt.setEventHandler(handler: cleanupAndExit); sigInt.resume()

    let idleSec = max(1.0, Double(envStr("MAC_CONTROL_BROKER_IDLE_SEC") ?? "") ?? 300.0)
    let watchdog = DispatchSource.makeTimerSource(queue: ctrlQueue)
    watchdog.schedule(deadline: .now() + 1.0, repeating: 1.0)
    watchdog.setEventHandler {
        let m = gCoordinator.brokerMetrics()
        if m.connectedClients == 0 && m.activeLeases == 0 {
            if access(gBrokerSocketPath, F_OK) != 0 || m.idleForSec >= idleSec { cleanupAndExit() }
        }
    }
    watchdog.resume()
    gBrokerSources = [sigTerm, sigInt, watchdog]

    if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() {
        Task.detached(priority: .utility) { _ = try? await buildSCFilter(windowId: nil, displayIndex: 1, scale: 1.0) }
    }

    gMainQueueRunning = true
    DispatchQueue(label: "mac-control.broker.accept", qos: .userInteractive).async {
        var clientSeq: UInt64 = 0
        while true {
            let cfd = Darwin.accept(srvFd, nil, nil)
            if cfd < 0 { if errno == EINTR { continue }; break }
            var noSigPipe: Int32 = 1; setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            clientSeq &+= 1; let defaultCid = "c-\(clientSeq)"
            DispatchQueue.global(qos: .userInitiated).async {
                var ctx = ClientContext.fromProcessEnv(clientId: defaultCid)
                var registered = false
                let reader = SocketLineReader(fd: cfd)
                defer {
                    if registered { gCoordinator.unregisterClient(ctx.clientId) }
                    close(cfd)
                }
                while let line = reader.readLineData() {
                    autoreleasepool {
                        guard let obj = parseJSONObject(line) else { return }
                        let method = obj["method"] as? String ?? ""
                        if method == "broker/hello" {
                            if registered { gCoordinator.unregisterClient(ctx.clientId) }
                            let params = obj["params"] as? [String: Any] ?? [:]
                            ctx = ClientContext.fromHello(params, fallbackClientId: defaultCid)
                            gCoordinator.registerClient(ctx); registered = true
                            let m = gCoordinator.brokerMetrics()
                            if let idVal = obj["id"] {
                                writeMessage(["jsonrpc": "2.0", "id": idVal, "result": [
                                    "ok": true, "clientId": ctx.clientId, "brokerPid": Int(getpid()), "binSig": gBinarySignature,
                                    "connectedClients": m.connectedClients, "activeLeases": m.activeLeases,
                                    "activeMutatingOps": m.activeMutatingOps, "activeForeground": m.activeForeground
                                ]], style: .ndjson, fd: cfd)
                            }
                            return
                        }
                        if !registered { gCoordinator.registerClient(ctx); registered = true }
                        if let resp = buildRpcResponse(obj, ctx: ctx, shutdownHook: cleanupAndExit) {
                            writeMessage(resp, style: .ndjson, fd: cfd)
                        }
                    }
                }
            }
        }
        cleanupAndExit()
    }
    dispatchMain()
}

private func spawnBrokerDetached() {
    ensureCacheDirReady()
    let exePath = CommandLine.arguments.first ?? "\(gCacheDir)/MacControlEngine"
    let p = Process(); p.executableURL = URL(fileURLWithPath: exePath); p.arguments = ["--broker"]
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    var env: [String: String] = [:]
    for k in ["HOME", "PATH", "USER", "TMPDIR", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "MAC_CONTROL_SCRIPTS_DIR", "MAC_CONTROL_BIN_HASH", "MAC_CONTROL_BROKER_IDLE_SEC"] {
        if let v = ProcessInfo.processInfo.environment[k] { env[k] = v }
    }
    p.environment = env
    try? p.run()
}

private func connectOrStartBroker() -> Int32? {
    let first = connectUnixStream(gBrokerSocketPath)
    if first.fd >= 0 { return first.fd }
    if first.err == EPERM || first.err == EACCES { return nil } // Sandbox denies AF_UNIX connect -> silent standalone fallback

    ensureCacheDirReady()
    let slFd = open(gBrokerStartLockPath, O_WRONLY | O_CREAT, 0o600)
    if slFd >= 0 { _ = flock(slFd, LOCK_EX) }
    defer { if slFd >= 0 { _ = flock(slFd, LOCK_UN); close(slFd) } }

    let second = connectUnixStream(gBrokerSocketPath)
    if second.fd >= 0 { return second.fd }
    if second.err == EPERM || second.err == EACCES { return nil }

    spawnBrokerDetached()
    let dl = CFAbsoluteTimeGetCurrent() + 2.0; var delay = 0.008
    while CFAbsoluteTimeGetCurrent() < dl {
        let attempt = connectUnixStream(gBrokerSocketPath)
        if attempt.fd >= 0 { return attempt.fd }
        if attempt.err == EPERM || attempt.err == EACCES { return nil }
        Thread.sleep(forTimeInterval: delay); delay = min(0.04, delay * 1.5)
    }
    return nil
}

private func idKey(_ idVal: Any?) -> String? {
    guard let v = idVal, !(v is NSNull) else { return nil }
    if let s = v as? String { return "s:\(s)" }
    if let n = v as? NSNumber { return "n:\(n.stringValue)" }
    return nil
}

private let gIdKeyPat = Data([34, 105, 100, 34]) // "id"
private func fastExtractReplyIdKey(_ data: Data) -> String? {
    guard data.count > 8192, data.startIndex == 0, data.first == 123, data.last == 125 else { return nil }
    func scanRange(_ range: Range<Int>) -> String? {
        var pos = range.lowerBound
        while pos < range.upperBound, let hit = data.range(of: gIdKeyPat, in: pos..<range.upperBound) {
            pos = hit.upperBound
            var prev = hit.lowerBound - 1
            while prev >= range.lowerBound && (data[prev] == 32 || data[prev] == 9 || data[prev] == 10 || data[prev] == 13) { prev -= 1 }
            guard prev >= range.lowerBound && (data[prev] == 123 || data[prev] == 44) else { continue }
            var i = hit.upperBound
            while i < range.upperBound && (data[i] == 32 || data[i] == 9 || data[i] == 10 || data[i] == 13) { i += 1 }
            guard i < range.upperBound && data[i] == 58 else { continue }
            i += 1
            while i < range.upperBound && (data[i] == 32 || data[i] == 9 || data[i] == 10 || data[i] == 13) { i += 1 }
            guard i < range.upperBound else { return nil }
            if data[i] == 34 {
                let start = i + 1
                var j = start
                while j < range.upperBound && data[j] != 34 {
                    if data[j] == 92 { return nil }
                    j += 1
                }
                guard j < range.upperBound, let s = String(data: data[start..<j], encoding: .utf8) else { return nil }
                return "s:\(s)"
            } else if data[i] == 45 || (data[i] >= 48 && data[i] <= 57) {
                let start = i
                if data[i] == 45 { i += 1 }
                let digStart = i
                while i < range.upperBound && data[i] >= 48 && data[i] <= 57 { i += 1 }
                guard i > digStart, i < range.upperBound else { return nil }
                let term = data[i]
                if term == 44 || term == 125 || term == 32 || term == 9 || term == 10 || term == 13 {
                    guard let numStr = String(data: data[start..<i], encoding: .utf8) else { return nil }
                    return "n:\(numStr)"
                }
                return nil
            }
            return nil
        }
        return nil
    }
    return scanRange(0..<min(4096, data.count)) ?? scanRange(max(0, data.count - 4096)..<data.count)
}

private func performBrokerHello(fd: Int32, reader: SocketLineReader, clientId: String) -> [String: Any]? {
    let hello: [String: Any] = ["jsonrpc": "2.0", "id": "_hello", "method": "broker/hello", "params": [
        "clientId": clientId, "pid": Int(getpid()), "binSig": gBinarySignature, "env": ClientContext.processEnvDict()
    ]]
    writeMessage(hello, style: .ndjson, fd: fd)
    guard let line = reader.readLineData(), let resp = parseJSONObject(line) else { return nil }
    return resp["result"] as? [String: Any]
}

private func openBrokerSession(clientId: String, allowRecycle: Bool) -> (fd: Int32, reader: SocketLineReader)? {
    guard var fd = connectOrStartBroker() else { return nil }
    var noSigPipe: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var reader = SocketLineReader(fd: fd)
    guard let ack = performBrokerHello(fd: fd, reader: reader, clientId: clientId) else { close(fd); return nil }

    // Transparently recycle an idle broker after binary rebuild, waiting deterministically for old broker EOF
    if allowRecycle, let runningSig = ack.str("binSig"), runningSig != gBinarySignature,
       (ack.int("connectedClients") ?? 2) <= 1, (ack.int("activeLeases") ?? 1) == 0,
       (ack.int("activeMutatingOps") ?? 1) == 0, !ack.bool("activeForeground") {
        writeMessage(["jsonrpc": "2.0", "id": "_shut", "method": "broker/shutdown", "params": [:]], style: .ndjson, fd: fd)
        let shutRes = reader.readLineData().flatMap { parseJSONObject($0)?["result"] as? [String: Any] }
        if shutRes?.bool("stopping") == true {
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            while reader.readLineData() != nil {} // Wait until old broker actually closes & unlinks broker.sock
            close(fd)
            guard let fd2 = connectOrStartBroker() else { return nil }
            setsockopt(fd2, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let reader2 = SocketLineReader(fd: fd2)
            guard performBrokerHello(fd: fd2, reader: reader2, clientId: clientId) != nil else { close(fd2); return nil }
            fd = fd2; reader = reader2
        }
    }
    return (fd, reader)
}

private func runThinClientOrFallback() -> Bool {
    let cid = envStr("MAC_CONTROL_AGENT_ID").map { "\($0)-\(getpid())" } ?? "cli-\(getpid())-\(String(UUID().uuidString.prefix(6)).lowercased())"
    guard let initial = openBrokerSession(clientId: cid, allowRecycle: true) else { return false }

    let stateLock = NSLock(), stdoutLock = NSLock()
    var curFd: Int32 = initial.fd, brokerAlive = true, stdinClosed = false
    var curDoneSem = DispatchSemaphore(value: 0)
    var inFlight: [String: (id: Any, style: WireStyle, written: Bool)] = [:], lastStyle: WireStyle = .ndjson

    func emitStdout(_ obj: [String: Any], style: WireStyle) {
        stdoutLock.lock(); writeMessage(obj, style: style, fd: STDOUT_FILENO); stdoutLock.unlock()
    }

    func launchReader(fd: Int32, reader: SocketLineReader, doneSem: DispatchSemaphore) {
        DispatchQueue.global(qos: .userInteractive).async {
            while let line = reader.readLineData() {
                autoreleasepool {
                    let k: String?
                    if let fastK = fastExtractReplyIdKey(line) {
                        k = fastK
                    } else {
                        guard let obj = parseJSONObject(line) else { return }
                        k = idKey(obj["id"])
                    }
                    stateLock.lock(); let st = k.flatMap { inFlight.removeValue(forKey: $0)?.style } ?? lastStyle; stateLock.unlock()
                    // The broker already serialized the response, including any base64 image.
                    stdoutLock.lock()
                    defer { stdoutLock.unlock() }
                    writeFrame(line, style: st, fd: STDOUT_FILENO)
                }
            }
            var orphaned: [(id: Any, style: WireStyle)] = []
            stateLock.lock()
            if curFd == fd {
                brokerAlive = false
                if !stdinClosed {
                    for (k, v) in inFlight where v.written {
                        orphaned.append((v.id, v.style)); inFlight.removeValue(forKey: k)
                    }
                }
            }
            stateLock.unlock()
            for item in orphaned {
                emitStdout(["jsonrpc": "2.0", "id": item.id, "error": ["code": -32000, "message": "Broker disconnected mid-request; retry will auto-reconnect"]], style: item.style)
            }
            doneSem.signal()
        }
    }

    launchReader(fd: initial.fd, reader: initial.reader, doneSem: curDoneSem)

    func ensureBrokerFd() -> Int32? {
        stateLock.lock()
        if brokerAlive && curFd >= 0 { let f = curFd; stateLock.unlock(); return f }
        let oldFd = curFd, oldSem = curDoneSem
        curFd = -1
        stateLock.unlock()
        if oldFd >= 0 { Darwin.shutdown(oldFd, SHUT_RDWR); oldSem.wait(); close(oldFd) }
        guard let next = openBrokerSession(clientId: cid, allowRecycle: false) else { return nil }
        let nextSem = DispatchSemaphore(value: 0)
        stateLock.lock(); curFd = next.fd; curDoneSem = nextSem; brokerAlive = true; stateLock.unlock()
        launchReader(fd: next.fd, reader: next.reader, doneSem: nextSem)
        return next.fd
    }

    let framer = StdioFramer()
    while let frame = framer.readNextMessage() {
        autoreleasepool {
            guard let obj = parseJSONObject(frame.data) else { return }
            let k = idKey(obj["id"])
            var sent = false
            for attempt in 0..<2 {
                guard let fd = ensureBrokerFd() else { break }
                stateLock.lock()
                lastStyle = frame.style
                if let key = k, let rawId = obj["id"] { inFlight[key] = (rawId, frame.style, false) }
                stateLock.unlock()
                let wrote = writeMessage(obj, style: .ndjson, fd: fd)
                stateLock.lock()
                if wrote {
                    if let key = k {
                        if var entry = inFlight[key] {
                            if curFd == fd && brokerAlive {
                                entry.written = true; inFlight[key] = entry; sent = true
                            } else {
                                inFlight.removeValue(forKey: key) // reader hit EOF before answering; retry on fresh broker
                            }
                        } else {
                            sent = true // already answered by reader before lock acquired
                        }
                    } else {
                        sent = true
                    }
                } else {
                    if let key = k { inFlight.removeValue(forKey: key) }
                    if curFd == fd { brokerAlive = false }
                }
                stateLock.unlock()
                if sent || attempt == 1 { break }
            }
            if !sent, let rawId = obj["id"], !(rawId is NSNull) {
                emitStdout(["jsonrpc": "2.0", "id": rawId, "error": ["code": -32000, "message": "Broker unavailable and reconnect failed"]], style: frame.style)
            }
        }
    }

    stateLock.lock(); stdinClosed = true; let finalFd = curFd; let finalSem = curDoneSem; curFd = -1; stateLock.unlock()
    if finalFd >= 0 {
        Darwin.shutdown(finalFd, SHUT_WR)
        finalSem.wait()
        close(finalFd)
    }
    return true
}

// MARK: - Entrypoint
signal(SIGPIPE, SIG_IGN)
private let gArgs = Set(CommandLine.arguments.dropFirst())
if gArgs.contains("--self-test") {
    let ctx = ClientContext.fromProcessEnv(clientId: "self-test")
    writeAll(Data((jsonString(["ok": true, "status": buildStatusDict(ctx), "windowCount": listAppWindows(appFilter: nil, onScreenOnly: false).count, "toolCount": _toolSchemas.count]) + "\n").utf8)); exit(0)
}
if gArgs.contains("--warm-ocr") {
    if let ctx = makeBGRXContext(320, 80) {
        ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 80))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Warm 预热" as NSString).draw(at: NSPoint(x: 20, y: 24), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
        if let img = ctx.makeImage() { for fast in [false, true] { _ = runVisionOcr(img, logicalW: 320, logicalH: 80, fast: fast) } }
    }
    exit(0)
}
if gArgs.contains("--eval") {
    let frames = FrameHashCache()
    while let l = readLine(), let q = parseJSONObject(Data(l.utf8)) {
        var out: Any = NSNull()
        switch q.low("fn") {
        case "chunks": out = utf16Chunks(q["text"] as? String ?? "")
        case "crop": let c = computeCropRect(q.int("w") ?? 1, q.int("h") ?? 1, q.int("lw") ?? 1, q.int("lh") ?? 1, q["region"] as? [String: Any]); if let r = c.pxRect { out = [r.minX, r.minY, r.width, r.height] }
        case "frame": let r = frames.check(key: "k", hash: UInt64(q.str("hash") ?? "", radix: 16) ?? 0, exact: UInt64(q.str("hash") ?? "", radix: 16), mayskip: q.bool("skip")); out = [r.changed, r.contentChanged]
        case "destructive": out = isDestructiveText(q["text"] as? String ?? "")
        case "match": out = matchOcrHit((q["texts"] as? [String] ?? []).enumerated().map { OcrHit(text: $1, cx: $0, cy: 0, frame: [:], confidence: 1) }, query: q["query"] as? String ?? "", exact: q.bool("exact"))?.cx ?? -1
        case "compact": out = compactAxNodes(q["nodes"] as? [[String: Any]] ?? [], verbose: q.bool("verbose"))
        case "ax_lines": out = formatAxLines(q["nodes"] as? [[String: Any]] ?? [])
        case "obs_diff":
            let d = computeCompactLineDiff(prev: q["prev"] as? [String] ?? [], cur: q["cur"] as? [String] ?? [], stripRef: q.bool("strip_ref", true))
            out = ["added": d.added, "removed": d.removed, "unchanged": d.unchanged]
        case "interpolate": out = interpolateParams(q["value"] ?? "", params: q["params"] as? [String: Any] ?? [:])
        case "template_match":
            let h = (q["haystack"] as? [Int] ?? []).map { UInt8(clamping: $0) }, n = (q["needle"] as? [Int] ?? []).map { UInt8(clamping: $0) }
            if let hit = matchTemplateGray(haystack: h, hw: q.int("hw") ?? 0, hh: q.int("hh") ?? 0, needle: n, nw: q.int("nw") ?? 0, nh: q.int("nh") ?? 0, minScore: q.dbl("min_score") ?? 0.85) {
                out = ["matched": true, "score": round(hit.score * 1000) / 1000, "x": hit.x, "y": hit.y]
            } else { out = ["matched": false] }
        case "scancode":
            if let seq = encodeAsciiScancodes(q["text"] as? String ?? "") { out = seq.map { ["kc": Int($0.keyCode), "sh": $0.shift] } }
            else { out = NSNull() }
        case "is_remote_desktop": out = isRemoteDesktopApp(pid: 0, appName: q["app"] as? String ?? "")
        case "lease_conflict":
            let a = LeaseSpec(scope: q.low("scope_a"), pid: q.i32("pid_a") ?? 0, windowId: q.int("wid_a") ?? 0)
            let b = LeaseSpec(scope: q.low("scope_b"), pid: q.i32("pid_b") ?? 0, windowId: q.int("wid_b") ?? 0)
            out = leasesConflict(a, b)
        default: break
        }
        print(jsonString(["out": out]))
    }
    exit(0)
}
if gArgs.contains("--broker") { runBrokerServer() }

private let useBroker = !gArgs.contains("--standalone") && !["0", "false", "off", "no"].contains(envLow("MAC_CONTROL_BROKER"))
if useBroker && runThinClientOrFallback() { exit(0) }

// Standalone stdio fallback (used when MAC_CONTROL_BROKER=0, --standalone, or sandbox blocks AF_UNIX)
private let standaloneCtx = ClientContext.fromProcessEnv(clientId: "standalone")
gCoordinator.registerClient(standaloneCtx)
private let framer = StdioFramer()
while let frame = framer.readNextMessage() {
    autoreleasepool {
        if let obj = parseJSONObject(frame.data), let resp = buildRpcResponse(obj, ctx: standaloneCtx) {
            writeMessage(resp, style: frame.style)
        }
    }
}
gCoordinator.unregisterClient(standaloneCtx.clientId)
