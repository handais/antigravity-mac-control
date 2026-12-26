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

typealias Dict = [String: Any]
typealias ToolRes = (ok: Bool, info: Dict, error: String?)
typealias CfgVal = (enabled: Bool, mode: String, execMode: String, actionSpeed: String)
typealias WaitBaseline = (wid: Int?, disp: Int, sample: FrameSample)

extension NSLocking {
  func sync<T>(_ b: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try b() }
}
extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
extension Dictionary where Key == String, Value == Any {
  func s(_ k: String) -> String? { self[k] as? String }
  func str(_ k: String) -> String? { (self[k] as? String)?.trimmed }
  func low(_ k: String, _ fb: String = "") -> String { str(k)?.lowercased() ?? fb }
  func dbl(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
  func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
  func i32(_ k: String) -> Int32? { (self[k] as? NSNumber)?.int32Value }
  func bool(_ k: String, _ fb: Bool = false) -> Bool { (self[k] as? Bool) ?? fb }
  func dict(_ k: String) -> Dict? { self[k] as? Dict }
  func arr(_ k: String) -> [Dict]? { self[k] as? [Dict] }
  func clamp(_ k: String, _ lo: Int, _ hi: Int, _ fb: Int) -> Int { min(hi, max(lo, int(k) ?? fb)) }
  func clampD(_ k: String, _ lo: Double, _ hi: Double, _ fb: Double) -> Double {
    let v = dbl(k) ?? fb
    return v.isFinite ? min(hi, max(lo, v)) : fb
  }
}

let fm = FileManager.default, gStateLock = NSLock(), gRGBSpace = CGColorSpaceCreateDeviceRGB(), gGraySpace = CGColorSpaceCreateDeviceGray()
let gJpegUTI = UTType.jpeg.identifier as CFString, gPngUTI = UTType.png.identifier as CFString, gAgentEventMagic: Int64 = 0x4D434147
let _validExecModes: Set<String> = ["guide", "dry_run", "background", "drive"], _validActionSpeeds: Set<String> = ["slow", "balanced", "fast"]

func nowT() -> CFAbsoluteTime { CFAbsoluteTimeGetCurrent() }
func pause(_ s: Double) { Thread.sleep(forTimeInterval: s) }
func ir(_ v: Double) -> Int { v.isFinite ? Int(max(-1e15, min(1e15, v)).rounded()) : 0 }
func msSince(_ t: CFAbsoluteTime) -> Int { ir((nowT() - t) * 1000) }
var frontApp: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }
func withStateLock<T>(_ b: () -> T) -> T { gStateLock.sync(b) }
func dict(_ d: [String: Any?]) -> Dict { d.compactMapValues { $0 } }
func merge(_ base: Dict, _ extra: [String: Any?]) -> Dict { base.merging(dict(extra)) { _, v in v } }
func okRes(_ d: [String: Any?]) -> ToolRes { (true, merge(["ok": true], d), nil) }
func errRes(_ msg: String, _ d: [String: Any?] = [:]) -> ToolRes { (false, merge(["ok": false], d), msg) }
func jsonString(_ o: Any) -> String {
  (try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
}
func parseJSONObject(_ d: Data) -> Dict? { (try? JSONSerialization.jsonObject(with: d)) as? Dict }
func clipStr(_ s: String?, limit: Int = 120) -> String? {
  guard let t = s?.trimmed, !t.isEmpty else { return nil }
  return t.count <= limit ? t : String(t.prefix(limit - 1)) + "…"
}
func envStr(_ k: String) -> String? { let v = (ProcessInfo.processInfo.environment[k] ?? "").trimmed; return v.isEmpty ? nil : v }
func xdgPath(_ k: String, _ rel: String) -> String {
  var s = envStr(k) ?? "\(fm.homeDirectoryForCurrentUser.path)/\(rel)"
  while s.contains("//") { s = s.replacingOccurrences(of: "//", with: "/") }
  if s.count > 1 && s.hasSuffix("/") { s.removeLast() }
  return s == "/" ? "/antigravity-mac-control" : "\(s)/antigravity-mac-control"
}
func fnv1aHex(_ s: String) -> String {
  var h: UInt64 = 14695981039346656037
  for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
  return String(format: "%012llx", h & 0xFFFFFFFFFFFF)
}
func mkdir700(_ d: String) { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true); chmod(d, 0o700) }
func writePrivateFile(_ p: String, _ t: String) { try? Data(t.utf8).write(to: URL(fileURLWithPath: p), options: .atomic); chmod(p, 0o600) }
@discardableResult
func runProcess(_ bin: String, _ args: [String], env: [String: String]? = nil, wait: Bool = true) -> Int32? {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: bin); p.arguments = args
  p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
  if let e = env { p.environment = e }
  guard (try? p.run()) != nil else { return nil }
  if wait { p.waitUntilExit() }
  return wait ? p.terminationStatus : 0
}
func resolveSocketPath(_ name: String, hashIfShort: Bool = false) -> String {
  let direct = "\(gCacheDir)/\(name)"
  if direct.utf8.count < 100 { return direct }
  var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
  let len = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
  let base = (len > 1 && len < buf.count ? String(cString: buf) : NSTemporaryDirectory()).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  let shortDir = "/\(base)/ag-mc-\(getuid())"
  var st = stat()
  if lstat(shortDir, &st) == 0 && ((st.st_mode & S_IFMT) != S_IFDIR || (st.st_mode & S_IFMT) == S_IFLNK || st.st_uid != getuid()) { return direct }
  mkdir700(shortDir)
  return "\(shortDir)/\(hashIfShort ? "b-\(fnv1aHex(gCacheDir)).sock" : name)"
}
func openUnixSocket(_ path: String, type: Int32, bind: Bool, nonBlock: Bool = false) -> (fd: Int32, err: Int32) {
  if bind { unlink(path) }
  let fd = socket(AF_UNIX, type, 0)
  guard fd >= 0 else { return (-1, errno) }
  if nonBlock { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK) }
  var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
  let cs = path.utf8CString
  guard cs.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return (-1, ENAMETOOLONG) }
  withUnsafeMutableBytes(of: &addr.sun_path) { d in cs.withUnsafeBytes { d.copyMemory(from: $0) } }
  let oldM: mode_t = bind ? umask(0o077) : 0
  let sl = socklen_t(MemoryLayout<sockaddr_un>.size)
  let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind ? Darwin.bind(fd, $0, sl) : Darwin.connect(fd, $0, sl) } }
  if bind { umask(oldM) }
  if rc == 0 { if bind { chmod(path, 0o600) }; return (fd, 0) }
  let e = errno; close(fd); return (-1, e)
}
func setNoSigPipe(_ fd: Int32) { var one: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }

let gCacheDir = xdgPath("XDG_CACHE_HOME", ".cache"), gDefaultConfigFile = "\(xdgPath("XDG_CONFIG_HOME", ".config"))/hud.json"
let gAbortPath = "\(gCacheDir)/abort.flag", gActivityPath = "\(gCacheDir)/last-gui-activity"
let gScriptsDir = envStr("MAC_CONTROL_SCRIPTS_DIR"), gHudSocketPath = resolveSocketPath("hud.sock"), gBrokerSocketPath = resolveSocketPath("broker.sock", hashIfShort: true)
let gSkyLightAvailable: Bool = { guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return false }; dlclose(h); return true }()
let gVirtualDisplayAvailable = NSClassFromString("CGVirtualDisplay") != nil
let gBinarySignature: String = {
  if let h = envStr("MAC_CONTROL_BIN_HASH") { return h }
  var st = stat()
  return stat(CommandLine.arguments.first ?? "", &st) == 0 ? "\(st.st_ino)-\(st.st_size)-\(st.st_mtimespec.tv_sec)" : "2.3.0"
}()
var gAbortCheckAt: CFAbsoluteTime = 0, gAbortCached = false, gCacheDirReady = false, gLastActivityWrite: CFAbsoluteTime = 0, gLastHudSpawnTime: CFAbsoluteTime = 0, gHudFd: Int32 = -1
var gManualAxPids = Set<pid_t>(), gLastCapAtByTarget: [String: CFAbsoluteTime] = [:], gSckGlobalCooldownUntil: CFAbsoluteTime = 0, gStreamCooldownByTarget: [String: CFAbsoluteTime] = [:]
var gWinListCache: [Bool: (at: CFAbsoluteTime, records: [WindowRecord])] = [:], gIsBrokerDaemon = false, gMainQueueRunning = false, gBrokerSources: [AnyObject] = []

func isStreamCooling(_ k: String, _ now: CFAbsoluteTime) -> Bool {
  withStateLock { now < gSckGlobalCooldownUntil || (gStreamCooldownByTarget[k].map { now < $0 } ?? false) }
}
func markStreamCooldown(_ k: String, secs: Double = 60.0) {
  let now = nowT()
  withStateLock {
    if gStreamCooldownByTarget.count >= 32 { gStreamCooldownByTarget = gStreamCooldownByTarget.filter { now < $0.value } }
    gStreamCooldownByTarget[k] = now + secs
  }
}
func invalidateWindowListCache() { withStateLock { gWinListCache.removeAll(keepingCapacity: true) } }

final class LruCache<K: Hashable, V>: @unchecked Sendable {
  private final class Node { let k: K; var v: V; weak var prev: Node?; var next: Node?; init(_ k: K, _ v: V) { self.k = k; self.v = v } }
  private let lock = NSLock(), cap: Int
  private var map: [K: Node] = [:], head: Node?, tail: Node?
  init(cap: Int) { self.cap = max(1, cap) }
  private func detach(_ n: Node) {
    if let p = n.prev { p.next = n.next } else { head = n.next }
    if let nx = n.next { nx.prev = n.prev } else { tail = n.prev }
    n.prev = nil; n.next = nil
  }
  private func pushFront(_ n: Node) {
    n.next = head; head?.prev = n; head = n
    if tail == nil { tail = n }
  }
  func get(_ k: K) -> V? { lock.sync { guard let n = map[k] else { return nil }; detach(n); pushFront(n); return n.v } }
  func put(_ k: K, _ v: V) {
    lock.sync {
      if let n = map[k] { n.v = v; detach(n); pushFront(n); return }
      let n = Node(k, v); map[k] = n; pushFront(n)
      if map.count > cap, let old = tail { detach(old); map.removeValue(forKey: old.k) }
    }
  }
  func remove(_ k: K) { lock.sync { if let n = map.removeValue(forKey: k) { detach(n) } } }
}

final class ClientContext {
  static let envKeys = [
    "MAC_CONTROL_MODE", "MAC_CONTROL_ACTION_SPEED", "MAC_CONTROL_HUD", "MAC_CONTROL_HUD_MODE",
    "MAC_CONTROL_CAPTURE_TEXT", "MAC_CONTROL_POLITE_YIELD", "MAC_CONTROL_POLITE_YIELD_SEC",
    "MAC_CONTROL_POLITE_YIELD_MAX_SEC", "MAC_CONTROL_CONFIRM_GATE", "MAC_CONTROL_CONFIRM_TIMEOUT_SEC",
    "MAC_CONTROL_ALLOW_LLM_CONFIRM", "MAC_CONTROL_LOCK_TIMEOUT_MS", "MAC_CONTROL_AGENT_ID",
  ]
  let clientId: String, clientPid: Int32, configFile: String, env: [String: String], axStore = AxStore(), frameHashCache = FrameHashCache()
  init(clientId: String, clientPid: Int32, configFile: String, env: [String: String]) {
    (self.clientId, self.clientPid, self.configFile, self.env) = (clientId, clientPid, configFile, env)
  }
  static func fromProcessEnv(clientId: String = "standalone") -> ClientContext {
    ClientContext(clientId: clientId, clientPid: getpid(), configFile: gDefaultConfigFile, env: Dictionary(uniqueKeysWithValues: envKeys.compactMap { k in envStr(k).map { (k, $0) } }))
  }
  static func processEnvDict() -> Dict {
    var d: Dict = ["configFile": gDefaultConfigFile]
    for k in envKeys { if let v = envStr(k) { d[k] = v } }
    return d
  }
  static func fromHello(_ p: Dict, fallbackClientId: String) -> ClientContext {
    let raw = p.dict("env") ?? [:], m = Dictionary(uniqueKeysWithValues: envKeys.compactMap { k in raw.str(k).flatMap { $0.isEmpty ? nil : (k, $0) } })
    return ClientContext(clientId: p.str("clientId").flatMap { $0.isEmpty ? nil : $0 } ?? fallbackClientId, clientPid: p.i32("pid") ?? 0, configFile: raw.str("configFile").flatMap { $0.isEmpty ? nil : $0 } ?? gDefaultConfigFile, env: m)
  }
  func elow(_ k: String) -> String? { env[k]?.lowercased() }
  func eb(_ k: String) -> Bool? {
    guard let v = elow(k), !v.isEmpty else { return nil }
    return ["0", "false", "off", "no"].contains(v) ? false : (["1", "true", "on", "yes"].contains(v) ? true : nil)
  }
  func ed(_ k: String) -> Double? { env[k].flatMap(Double.init) }
  var lockTimeoutMs: Int { min(60000, max(100, env["MAC_CONTROL_LOCK_TIMEOUT_MS"].flatMap(Int.init) ?? 30000)) }
}

let gCfgCache = LruCache<String, (at: CFAbsoluteTime, sec: Int, nsec: Int, size: off_t, val: CfgVal)>(cap: 32)
func readConfigCached(for ctx: ClientContext) -> CfgVal {
  let path = ctx.configFile, now = nowT(), base: CfgVal
  if let h = gCfgCache.get(path), now - h.at < 0.25 && h.sec >= 0 { base = h.val } else {
    var st = stat(); let has = stat(path, &st) == 0
    if let h = gCfgCache.get(path), has && st.st_mtimespec.tv_sec == h.sec && st.st_mtimespec.tv_nsec == h.nsec && st.st_size == h.size {
      gCfgCache.put(path, (now, h.sec, h.nsec, h.size, h.val)); base = h.val
    } else {
      var v: CfgVal = (true, "full", "drive", "balanced")
      if has, let d = fm.contents(atPath: path), let o = parseJSONObject(d) {
        if let e = o["enabled"] as? Bool { v.enabled = e }
        if let m = o.s("mode"), m == "quiet" || m == "full" { v.mode = m }
        if _validExecModes.contains(o.low("execMode")) { v.execMode = o.low("execMode") }
        if _validActionSpeeds.contains(o.low("actionSpeed")) { v.actionSpeed = o.low("actionSpeed") }
        gCfgCache.put(path, (now, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size, v))
      } else { gCfgCache.put(path, (now, 0, 0, 0, v)) }
      base = v
    }
  }
  let em = ctx.elow("MAC_CONTROL_MODE").flatMap { _validExecModes.contains($0) ? $0 : nil }
  let sp = ctx.elow("MAC_CONTROL_ACTION_SPEED").flatMap { _validActionSpeeds.contains($0) ? $0 : nil }
  let hm = ctx.elow("MAC_CONTROL_HUD_MODE").flatMap { ($0 == "quiet" || $0 == "full") ? $0 : nil }
  return (ctx.eb("MAC_CONTROL_HUD") ?? base.enabled, hm ?? base.mode, em ?? base.execMode, sp ?? base.actionSpeed)
}
func isAbortActive(ttl: Double = 15.0) -> Bool {
  let now = nowT()
  if let c: Bool = withStateLock({ now - gAbortCheckAt < 0.05 ? gAbortCached : nil }) { return c }
  var st = stat(), active = false
  if stat(gAbortPath, &st) == 0 {
    let age = Date().timeIntervalSince1970 - (Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
    active = (age >= -0.5 && age <= ttl)
  }
  withStateLock { gAbortCheckAt = now; gAbortCached = active }
  return active
}
func clearAbortFlag() { unlink(gAbortPath); withStateLock { gAbortCheckAt = 0; gAbortCached = false } }
func ensureCacheDirReady() { if !withStateLock({ let r = gCacheDirReady; gCacheDirReady = true; return r }) { mkdir700(gCacheDir) } }
func markGuiActivity() {
  let now = nowT()
  if withStateLock({ let s = (now - gLastActivityWrite < 0.8) && access(gActivityPath, F_OK) == 0; if !s { gLastActivityWrite = now }; return s }) { return }
  ensureCacheDirReady()
  let fd = open(gActivityPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
  if fd >= 0 { _ = String(format: "%.3f\n", Date().timeIntervalSince1970).withCString { Darwin.write(fd, $0, strlen($0)) }; close(fd); chmod(gActivityPath, 0o600) }
}
func ensureHudRunningIfEnabled(_ ctx: ClientContext, waitSocketMs: Int = 0) {
  guard readConfigCached(for: ctx).enabled, access(gHudSocketPath, F_OK) != 0 else { return }
  let now = nowT()
  if withStateLock({ let s = (now - gLastHudSpawnTime) >= 10.0; if s { gLastHudSpawnTime = now }; return s }) && access(gHudSocketPath, F_OK) != 0 {
    if let sd = gScriptsDir, fm.fileExists(atPath: "\(sd)/hud.py") { runProcess("/usr/bin/python3", ["\(sd)/hud.py", "start"], wait: false) }
    else if let best = (try? fm.contentsOfDirectory(atPath: gCacheDir))?
      .filter({ $0.hasPrefix("mac-control-hud-") && !$0.contains(".tmp.") })
      .map({ "\(gCacheDir)/\($0)" }).filter({ fm.isExecutableFile(atPath: $0) })
      .max(by: { ((try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? .distantPast) < ((try? fm.attributesOfItem(atPath: $1)[.modificationDate] as? Date) ?? .distantPast) }) {
      runProcess(best, ["--socket", gHudSocketPath, "--pid", "\(gCacheDir)/hud.pid"], wait: false)
    }
  }
  if waitSocketMs > 0 { _ = pollUntil(timeoutMs: min(500, waitSocketMs), pollMs: 15, checkAbort: false) { access(gHudSocketPath, F_OK) == 0 ? okRes([:]) : nil } }
}
@discardableResult
func emitHudEvent(_ rawEvent: Dict, ctx: ClientContext, ensureRunning: Bool = false, waitSocketMs: Int = 0) -> Bool {
  let cfg = readConfigCached(for: ctx)
  guard cfg.enabled else { return false }
  if ensureRunning { ensureHudRunningIfEnabled(ctx, waitSocketMs: waitSocketMs) }
  var ev = rawEvent
  if cfg.mode == "quiet", ev["quiet"] == nil, ev.s("event") != "annotate" { ev["quiet"] = true }
  guard let data = try? JSONSerialization.data(withJSONObject: ev), data.count <= 1400 else { return false }
  return withStateLock {
    for _ in 0..<2 {
      if gHudFd < 0 { gHudFd = openUnixSocket(gHudSocketPath, type: SOCK_DGRAM, bind: false, nonBlock: true).fd }
      guard gHudFd >= 0 else { return false }
      if data.withUnsafeBytes({ Darwin.send(gHudFd, $0.baseAddress, $0.count, 0) }) > 0 { return true }
      close(gHudFd); gHudFd = -1
      if access(gHudSocketPath, F_OK) != 0 { return false }
    }
    return false
  }
}
func hudAct(_ action: String, _ title: String, _ detail: String? = nil, status: String = "active", quiet: Bool = true, ensure: Bool = true, ctx: ClientContext) {
  emitHudEvent(dict(["event": "action", "action": action, "title": title, "detail": detail, "status": status, "quiet": quiet ? true : nil]), ctx: ctx, ensureRunning: ensure)
}

struct LeaseSpec { let scope: String, pid: Int32, windowId: Int }
func leasesConflict(_ a: LeaseSpec, _ b: LeaseSpec) -> Bool {
  if a.scope == "foreground" || b.scope == "foreground" { return a.scope == "foreground" && b.scope == "foreground" }
  if a.scope == "app" && b.scope == "app" { return a.pid > 0 && a.pid == b.pid }
  if a.scope == "window" && b.scope == "window" {
    if a.windowId > 0 && b.windowId > 0 { return a.windowId == b.windowId }
    if a.pid > 0 && b.pid > 0 { return a.pid == b.pid }
    return a.windowId == 0 && b.windowId == 0 && a.pid == 0 && b.pid == 0
  }
  let (app, win) = a.scope == "app" ? (a, b) : (b, a)
  guard app.scope == "app", win.scope == "window", app.pid > 0 else { return false }
  return win.pid > 0 ? (app.pid == win.pid) : (win.windowId > 0)
}
struct CoordScope { var pids: Set<Int32> = [], hasFg = false, active = false }

final class MultiAgentCoordinator {
  static let shared = MultiAgentCoordinator()
  private struct LeaseRec {
    let leaseId: String, ownerClientId: String, scope: String, pid: Int32, windowId: Int, app: String, reason: String?
    var expiresAt: CFAbsoluteTime
    var spec: LeaseSpec { LeaseSpec(scope: scope, pid: pid, windowId: windowId) }
    func toDict(_ now: CFAbsoluteTime, renewed: Bool? = nil) -> Dict {
      dict(["ok": renewed != nil ? true : nil, "renewed": renewed, "leaseId": leaseId, "ownerClientId": ownerClientId, "scope": scope, "remainingMs": max(0, ir((expiresAt - now) * 1000)), "pid": pid > 0 ? Int(pid) : nil, "windowId": windowId > 0 ? windowId : nil, "app": app.isEmpty ? nil : app, "reason": (reason?.isEmpty == false) ? reason : nil])
    }
  }
  private struct PidLock { var owner: String? = nil, depth = 0, waitQ: [UInt64] = [] }
  private typealias Restore = (app: Bool, cur: Bool, prevApp: NSRunningApplication?, prevCur: CGPoint?, expCur: CGPoint?)
  private let cond = NSCondition()
  private var nextTk: UInt64 = 1, clients: [String: (pid: Int32, label: String?, at: CFAbsoluteTime)] = [:], leases: [LeaseRec] = [], pidLocks: [Int32: PidLock] = [:], mutOps: [String: Int] = [:]
  private var fgOwner: (cid: String, tok: String, depth: Int)? = nil, fgWaitQ: [UInt64] = [], fgBurst = false, fgSnapshotReady = false
  private var fgSavedApp: NSRunningApplication? = nil, fgSavedCur: CGPoint? = nil, fgExpCur: CGPoint? = nil, fgRestApp = true, fgRestCur = true, fgHandoffs = 0
  private var _lastInput: CFAbsoluteTime = 0, _lastAct: CFAbsoluteTime = nowT()

  var lastAgentInputAt: CFAbsoluteTime { cond.sync { _lastInput } }
  func recordAgentInput() { cond.sync { let t = nowT(); _lastInput = t; _lastAct = t } }
  func touchActivity() { cond.sync { _lastAct = nowT() } }
  func mutating(_ cid: String, _ d: Int) { cond.sync { let n = (mutOps[cid] ?? 0) + d; mutOps[cid] = n > 0 ? n : nil; _lastAct = nowT() } }
  func registerClient(_ ctx: ClientContext) { cond.sync { clients[ctx.clientId] = (ctx.clientPid, ctx.env["MAC_CONTROL_AGENT_ID"], nowT()); _lastAct = nowT() } }
  func updateExpectedCursor(_ pt: CGPoint, clientId: String) { cond.sync { if fgOwner?.cid == clientId { fgExpCur = pt } } }
  private func resetFgLocked() { (fgBurst, fgSnapshotReady, fgSavedApp, fgSavedCur, fgExpCur, fgRestApp, fgRestCur) = (false, false, nil, nil, nil, true, true) }
  private func clearPidLocked(_ p: Int32) { guard var s = pidLocks[p] else { return }; (s.owner, s.depth) = (nil, 0); pidLocks[p] = s.waitQ.isEmpty ? nil : s }
  private func pruneLocked(_ now: CFAbsoluteTime) { leases.removeAll { $0.expiresAt <= now } }
  private func conflictErr(_ b: LeaseRec, _ now: CFAbsoluteTime, _ msg: String) -> ToolRes {
    errRes(msg, ["leaseConflict": true, "holderClientId": b.ownerClientId, "scope": b.scope, "remainingMs": max(0, ir((b.expiresAt - now) * 1000))])
  }
  private func waitCond<T>(_ dl: CFAbsoluteTime, cap: Double = 0.025, _ step: (CFAbsoluteTime) -> (done: Bool, val: T, wake: CFAbsoluteTime)) -> T {
    while true {
      let now = nowT(); pruneLocked(now)
      let r = step(now)
      if r.done { return r.val }
      cond.wait(until: Date(timeIntervalSinceNow: min(cap, max(0.005, min(dl, r.wake) - now))))
    }
  }
  func unregisterClient(_ cid: String) {
    let restore: Restore? = cond.sync {
      clients[cid] = nil; mutOps[cid] = nil; leases.removeAll { $0.ownerClientId == cid }
      for (p, s) in pidLocks where s.owner == cid { clearPidLocked(p) }
      var info: Restore? = nil
      if fgOwner?.cid == cid {
        fgOwner = nil; _lastInput = nowT()
        if fgWaitQ.isEmpty || !fgSnapshotReady {
          if fgWaitQ.isEmpty && fgSnapshotReady { info = (fgRestApp, fgRestCur, fgSavedApp, fgSavedCur, fgExpCur) }
          resetFgLocked()
        }
      }
      _lastAct = nowT(); cond.broadcast(); return info
    }
    if let r = restore { performHumanRestore(r) }
  }
  func acquireLease(clientId: String, scope: String, pid: Int32, windowId: Int, app: String, ttlSec: Double, waitMs: Int, reason: String?) -> ToolRes {
    let spec = LeaseSpec(scope: scope, pid: pid, windowId: windowId), ttl = min(60.0, max(1.0, ttlSec)), dl = nowT() + Double(max(0, waitMs)) / 1000
    return cond.sync {
      waitCond(dl, cap: 0.03) { now in
        if let i = leases.firstIndex(where: { $0.ownerClientId == clientId && $0.scope == scope && $0.pid == pid && $0.windowId == windowId }) {
          leases[i].expiresAt = now + ttl; _lastAct = now; return (true, (true, leases[i].toDict(now, renewed: true), nil), dl)
        }
        let blks = leases.filter { $0.ownerClientId != clientId && leasesConflict($0.spec, spec) }
        let fgB = (scope == "foreground" && fgOwner != nil && fgOwner!.cid != clientId) ? fgOwner!.cid : nil
        let pidB = (scope != "foreground" && pid > 0 && pidLocks[pid]?.owner != nil && pidLocks[pid]?.owner != clientId) ? pidLocks[pid]?.owner : nil
        if blks.isEmpty && fgB == nil && pidB == nil {
          let rec = LeaseRec(leaseId: "ls-\(String(UUID().uuidString.prefix(8)).lowercased())", ownerClientId: clientId, scope: scope, pid: pid, windowId: windowId, app: app, reason: reason, expiresAt: now + ttl)
          leases.append(rec); _lastAct = now; return (true, (true, rec.toDict(now, renewed: false), nil), dl)
        }
        if isAbortActive() { return (true, abortResult(), dl) }
        if now >= dl {
          let tgt = app.isEmpty ? scope : app
          if let b = blks.first { return (true, conflictErr(b, now, "Target '\(tgt)' leased by \(b.ownerClientId)"), dl) }
          return (true, errRes("Target '\(tgt)' busy (\(fgB ?? pidB ?? "unknown"))", ["busy": true, "leaseConflict": true, "holderClientId": fgB ?? pidB ?? "unknown", "scope": scope]), dl)
        }
        return (false, (false, [:], nil), blks.map(\.expiresAt).min() ?? dl)
      }
    }
  }
  func renewLease(clientId: String, leaseId: String, ttlSec: Double) -> ToolRes {
    cond.sync {
      let now = nowT(); pruneLocked(now)
      guard let i = leases.firstIndex(where: { $0.leaseId == leaseId && $0.ownerClientId == clientId }) else { return errRes("Lease '\(leaseId)' not found or expired", ["leaseId": leaseId]) }
      leases[i].expiresAt = now + min(60.0, max(1.0, ttlSec)); _lastAct = now; return (true, leases[i].toDict(now, renewed: true), nil)
    }
  }
  func releaseLease(clientId: String, leaseId: String?, scope: String?, pid: Int32?, windowId: Int?) -> ToolRes {
    cond.sync {
      let now = nowT(); pruneLocked(now); let before = leases.count
      leases.removeAll { r in
        guard r.ownerClientId == clientId else { return false }
        if let l = leaseId, !l.isEmpty { return r.leaseId == l }
        return (scope.map { $0.isEmpty || r.scope == $0 } ?? true) && (pid.map { $0 <= 0 || r.pid == $0 } ?? true) && (windowId.map { $0 <= 0 || r.windowId == $0 } ?? true)
      }
      let rel = before - leases.count
      if rel > 0 { cond.broadcast() }
      _lastAct = now
      return okRes(["releasedCount": rel, "remainingClientLeases": leases.filter { $0.ownerClientId == clientId }.count])
    }
  }
  func listLeases(callerClientId: String) -> Dict {
    cond.sync { let now = nowT(); pruneLocked(now); let items = leases.map { $0.toDict(now) }; return ["ok": true, "clientId": callerClientId, "count": items.count, "leases": items] }
  }
  func waitForNoConflictingLease(clientId: String, needsForeground: Bool, pids: [Int32], windowId: Int?, waitMs: Int) -> ToolRes? {
    var checks: [LeaseSpec] = needsForeground ? [LeaseSpec(scope: "foreground", pid: 0, windowId: 0)] : []
    let vp = pids.filter { $0 > 0 }
    if let w = windowId, w > 0 { checks.append(LeaseSpec(scope: "window", pid: vp.first ?? 0, windowId: w)); checks += vp.dropFirst().map { LeaseSpec(scope: "app", pid: $0, windowId: 0) } }
    else { checks += vp.map { LeaseSpec(scope: "app", pid: $0, windowId: 0) } }
    if checks.isEmpty { return nil }
    let dl = nowT() + Double(max(0, waitMs)) / 1000
    return cond.sync {
      waitCond(dl, cap: 0.05) { now in
        guard let b = leases.first(where: { r in r.ownerClientId != clientId && checks.contains { leasesConflict(r.spec, $0) } }) else { return (true, nil, dl) }
        if isAbortActive() { return (true, abortResult(), dl) }
        if now >= dl { return (true, conflictErr(b, now, "Target leased by \(b.ownerClientId)"), dl) }
        return (false, nil, b.expiresAt)
      }
    }
  }
  func acquireForeground(clientId: String, ctx: ClientContext?, restoreApp: Bool, restoreCursor: Bool, waitMs: Int, skipYield: Bool = false) -> (token: String?, handedOff: Bool, error: ToolRes?) {
    let dl = nowT() + Double(max(0, waitMs)) / 1000
    let st: (tok: String?, done: Bool, ho: Bool, err: ToolRes?) = cond.sync {
      if let cur = fgOwner, cur.cid == clientId {
        fgOwner = (cur.cid, cur.tok, cur.depth + 1); fgRestApp = fgRestApp && restoreApp; fgRestCur = fgRestCur || restoreCursor
        return (cur.tok, true, false, nil)
      }
      let tk = nextTk; nextTk &+= 1; fgWaitQ.append(tk)
      return waitCond(dl) { now in
        if fgOwner == nil && fgWaitQ.first == tk {
          fgWaitQ.removeFirst()
          let tok = "fg-\(tk)", ho = fgBurst && fgSnapshotReady
          fgOwner = (clientId, tok, 1); fgBurst = true; _lastAct = now
          if ho { fgHandoffs += 1; fgRestApp = fgRestApp && restoreApp; fgRestCur = fgRestCur || restoreCursor; return (true, (tok, true, true, nil), dl) }
          (fgSnapshotReady, fgRestApp, fgRestCur, fgExpCur) = (false, restoreApp, restoreCursor, nil)
          return (true, (tok, false, false, nil), dl)
        }
        if isAbortActive() || now >= dl {
          fgWaitQ.removeAll { $0 == tk }; cond.broadcast()
          return (true, (nil, true, false, isAbortActive() ? abortResult() : errRes("Foreground lock timeout", ["busy": true, "lockLevel": "L2_foreground"])), dl)
        }
        return (false, (nil, false, false, nil), dl)
      }
    }
    if st.done { return (st.tok, st.ho, st.err) }
    guard let tok = st.tok else { return (nil, false, nil) }
    if !skipYield, let c = ctx { politeYieldIfUserActive(c) }
    if isAbortActive() { releaseForeground(clientId: clientId, token: tok, restoreOnEmpty: false, abortBeforeSnapshot: true); return (nil, false, abortResult()) }
    let sa = frontApp, sc = CGEvent(source: nil)?.location
    cond.sync { if fgOwner?.tok == tok { (fgSavedApp, fgSavedCur, fgSnapshotReady) = (sa, sc, true) } }
    return (tok, false, nil)
  }
  @discardableResult
  func releaseForeground(clientId: String, token: String?, restoreOnEmpty: Bool = true, abortBeforeSnapshot: Bool = false) -> Bool {
    let (ok, restore): (Bool, Restore?) = cond.sync {
      guard let cur = fgOwner, cur.cid == clientId, (token == nil || cur.tok == token) else { return (false, nil) }
      if cur.depth > 1 { fgOwner = (cur.cid, cur.tok, cur.depth - 1); return (true, nil) }
      fgOwner = nil; let t = nowT(); _lastInput = t; _lastAct = t
      var info: Restore? = nil
      if abortBeforeSnapshot || fgWaitQ.isEmpty {
        if !abortBeforeSnapshot && restoreOnEmpty && fgSnapshotReady { info = (fgRestApp, fgRestCur, fgSavedApp, fgSavedCur, fgExpCur) }
        resetFgLocked()
      }
      cond.broadcast(); return (true, info)
    }
    if let r = restore { performHumanRestore(r) }
    return ok
  }
  private func performHumanRestore(_ r: Restore) {
    if r.cur, let pt = r.prevCur, let cur = CGEvent(source: nil)?.location, !(r.expCur != nil && hypot(cur.x - r.expCur!.x, cur.y - r.expCur!.y) > 25) { CGWarpMouseCursorPosition(pt) }
    if r.app, let pa = r.prevApp, !pa.isTerminated, frontApp?.processIdentifier != pa.processIdentifier { pa.activate(options: []) }
    recordAgentInput()
  }
  func acquirePidLocks(clientId: String, pids: [Int32], waitMs: Int) -> (acquired: [Int32], error: ToolRes?) {
    let sorted = Array(Set(pids.filter { $0 > 0 })).sorted()
    if sorted.isEmpty { return ([], nil) }
    let dl = nowT() + Double(max(0, waitMs)) / 1000
    let (mode, held, preGot, toAcq): (Int, [Int32: Int], [Int32], [Int32]) = cond.sync {
      let h = Dictionary(uniqueKeysWithValues: pidLocks.compactMap { $0.value.owner == clientId ? ($0.key, $0.value.depth) : nil })
      let al = sorted.filter { h[$0] != nil }, nd = sorted.filter { h[$0] == nil }
      if nd.isEmpty || nd.allSatisfy({ let s = pidLocks[$0]; return s == nil || (s!.owner == nil && s!.waitQ.isEmpty) }) {
        for p in al { pidLocks[p]!.depth += 1 }
        for p in nd { pidLocks[p] = PidLock(owner: clientId, depth: 1, waitQ: []) }
        _lastAct = nowT(); return (0, h, sorted, [])
      }
      if h.isEmpty || nd[0] > (h.keys.max() ?? 0) { for p in al { pidLocks[p]!.depth += 1 }; return (1, h, al, nd) }
      for p in h.keys { clearPidLocked(p) }
      cond.broadcast()
      return (2, h, [], Array(Set(h.keys).union(sorted)).sorted())
    }
    if mode == 0 { return (preGot, nil) }
    var got = preGot
    for p in toAcq {
      let err: ToolRes? = cond.sync {
        var st = pidLocks[p] ?? PidLock()
        if st.owner == clientId { st.depth += 1; pidLocks[p] = st; return nil }
        let tk = nextTk; nextTk &+= 1; st.waitQ.append(tk); pidLocks[p] = st
        return waitCond(dl) { now in
          var cur = pidLocks[p] ?? PidLock()
          if cur.owner == nil && cur.waitQ.first == tk {
            cur.waitQ.removeFirst(); (cur.owner, cur.depth) = (clientId, 1); pidLocks[p] = cur; _lastAct = now; return (true, nil, dl)
          }
          if isAbortActive() || now >= dl {
            cur.waitQ.removeAll { $0 == tk }
            pidLocks[p] = (cur.owner == nil && cur.waitQ.isEmpty) ? nil : cur; cond.broadcast()
            return (true, isAbortActive() ? abortResult() : errRes("PID \(p) lock timeout", ["busy": true, "lockLevel": "L1_pid", "pid": Int(p)]), dl)
          }
          return (false, nil, dl)
        }
      }
      if let e = err { releasePidLocks(clientId: clientId, pids: got); return ([], e) }
      got.append(p)
    }
    if mode == 2 {
      let req = Set(sorted)
      cond.sync { for p in toAcq { if var s = pidLocks[p], s.owner == clientId { s.depth = (held[p] ?? 0) + (req.contains(p) ? 1 : 0); pidLocks[p] = s } } }
      return (sorted, nil)
    }
    return (got, nil)
  }
  func releasePidLocks(clientId: String, pids: [Int32]) {
    if pids.isEmpty { return }
    cond.sync {
      for p in pids.reversed() {
        guard var s = pidLocks[p], s.owner == clientId else { continue }
        if s.depth > 1 { s.depth -= 1; pidLocks[p] = s } else { clearPidLocked(p) }
      }
      cond.broadcast()
    }
  }
  func brokerMetrics() -> (clients: Int, mutOps: Int, activeFg: Bool, fgQ: Int, leases: Int, pidLocks: Int, handoffs: Int, idleSec: Double, inputAgeMs: Int) {
    cond.sync {
      let now = nowT(); pruneLocked(now)
      return (clients.count, mutOps.values.reduce(0, +), fgOwner != nil, fgWaitQ.count, leases.count, pidLocks.values.filter { $0.owner != nil }.count, fgHandoffs, max(0, now - _lastAct), _lastInput > 0 ? max(0, ir((now - _lastInput) * 1000)) : -1)
    }
  }
  func metricsDict(clientId: String, extra: Dict = [:]) -> Dict {
    let m = brokerMetrics()
    return merge(["ok": true, "brokerPid": Int(getpid()), "clientId": clientId, "connectedClients": m.clients, "activeMutatingOps": m.mutOps, "activeForeground": m.activeFg, "foregroundQueueDepth": m.fgQ, "activeLeases": m.leases, "activePidLocks": m.pidLocks, "foregroundHandoffCount": m.handoffs, "lastAgentInputAgeMs": m.inputAgeMs], extra)
  }
}
let gCoordinator = MultiAgentCoordinator.shared

func withCoordination(ctx: ClientContext, scope: CoordScope, pids: [Int32], windowId: Int? = nil, fg: Bool = false, restoreApp: Bool = true, restoreCursor: Bool = true, body: (CoordScope) -> ToolRes) -> ToolRes {
  let needPids = Array(Set(pids.filter { $0 > 0 && !scope.pids.contains($0) })).sorted(), needFg = fg && !scope.hasFg
  if needPids.isEmpty && !needFg && scope.active { return body(scope) }
  if (needFg || !needPids.isEmpty), let blk = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: needFg, pids: needPids, windowId: windowId, waitMs: ctx.lockTimeoutMs) { return blk }
  var fgTok: String? = nil, gotPids: [Int32] = []
  if needFg {
    let fr = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: restoreApp, restoreCursor: restoreCursor, waitMs: ctx.lockTimeoutMs)
    if let e = fr.error { return e }
    fgTok = fr.token
  }
  defer { if let t = fgTok { gCoordinator.releaseForeground(clientId: ctx.clientId, token: t, restoreOnEmpty: restoreApp || restoreCursor) } }
  if !needPids.isEmpty {
    let pr = gCoordinator.acquirePidLocks(clientId: ctx.clientId, pids: needPids, waitMs: ctx.lockTimeoutMs)
    if let e = pr.error { return e }
    gotPids = pr.acquired
  }
  defer { gCoordinator.releasePidLocks(clientId: ctx.clientId, pids: gotPids) }
  let didBegin = !scope.active
  if didBegin { gCoordinator.mutating(ctx.clientId, 1) }
  defer { if didBegin { gCoordinator.mutating(ctx.clientId, -1) } }
  var next = scope; next.pids.formUnion(gotPids); if needFg { next.hasFg = true }; next.active = true
  return body(next)
}

struct WindowRecord {
  let windowId: Int, pid: Int32, app: String, title: String, bounds: CGRect, layer: Int, isOnScreen: Bool
  var boundsDict: [String: Int] { ["x": ir(bounds.origin.x), "y": ir(bounds.origin.y), "width": ir(bounds.width), "height": ir(bounds.height)] }
}
struct CapTarget {
  let rec: WindowRecord?, wid: Int?, disp: Int, reg: Dict?
  var key: String { wid.map { "win:\($0)" } ?? "disp:\(disp)" }
  var origin: CGPoint { rec?.bounds.origin ?? displayInfo(disp)?.bounds.origin ?? .zero }
}
let _ghostApps: Set<String> = ["cursoruiviewservice", "autofill", "自动填充", "open and save panel service", "loginwindow", "window server", "dock", "control center", "控制中心", "notification center", "通知中心", "wallpaper", "spotlight", "聚焦"]
func parseWindowDict(_ item: Dict, needle: String = "") -> WindowRecord? {
  let layer = item.int(kCGWindowLayer as String) ?? 0, wid = item.int(kCGWindowNumber as String) ?? 0, pid = item.i32(kCGWindowOwnerPID as String) ?? 0
  guard layer == 0, wid > 0, pid > 0, let owner = item.s(kCGWindowOwnerName as String), !owner.isEmpty, let b = item.dict(kCGWindowBounds as String) else { return nil }
  let rect = CGRect(x: b.dbl("X") ?? 0, y: b.dbl("Y") ?? 0, width: b.dbl("Width") ?? 0, height: b.dbl("Height") ?? 0), title = item.s(kCGWindowName as String) ?? ""
  guard rect.width > 1, rect.height > 1, needle.isEmpty || owner.lowercased().contains(needle) || title.lowercased().contains(needle) else { return nil }
  return WindowRecord(windowId: wid, pid: pid, app: owner, title: title, bounds: rect, layer: layer, isOnScreen: (item[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true)
}
func isGhostWindow(_ w: WindowRecord) -> Bool {
  (w.bounds.height <= 36 && (w.bounds.width >= 600 || w.bounds.origin.y <= 2)) || (_ghostApps.contains(w.app.lowercased()) && w.title.isEmpty)
    || (w.title.isEmpty && ((w.bounds.width < 80 && w.bounds.height < 80) || (ir(w.bounds.origin.x) == 0 && ir(w.bounds.width) == 500 && ir(w.bounds.height) == 500)))
}
func listAppWindows(appFilter: String? = nil, onScreenOnly: Bool = true, includeAll: Bool = false) -> [WindowRecord] {
  let now = nowT(), all: [WindowRecord] = withStateLock { gWinListCache[onScreenOnly].flatMap { (now - $0.at) < 0.05 ? $0.records : nil } } ?? {
    let p = (CGWindowListCopyWindowInfo(onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.excludeDesktopElements], kCGNullWindowID) as? [Dict] ?? []).compactMap { parseWindowDict($0) }
    withStateLock { gWinListCache[onScreenOnly] = (now, p) }; return p
  }()
  let n = appFilter?.trimmed.lowercased() ?? "", parsed = n.isEmpty ? all : all.filter { $0.app.lowercased().contains(n) || $0.title.lowercased().contains(n) }
  if includeAll { return parsed }
  let kept = parsed.filter { !isGhostWindow($0) }
  return kept.isEmpty && !n.isEmpty ? parsed : kept
}
func resolveRunningPid(appName: String?, explicitPid: Int32?) -> (pid: Int32, app: String)? {
  if let p = explicitPid, p > 0 { return (p, NSRunningApplication(processIdentifier: p)?.localizedName ?? "pid:\(p)") }
  guard let raw = appName?.trimmed, !raw.isEmpty else { return nil }
  let n = raw.lowercased(), apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited || $0.localizedName != nil }
  if let m = apps.first(where: { ($0.localizedName ?? "").lowercased() == n || ($0.bundleIdentifier ?? "").lowercased() == n })
    ?? apps.first(where: { ($0.localizedName ?? "").lowercased().contains(n) || ($0.bundleIdentifier ?? "").lowercased().contains(n) }) {
    return (m.processIdentifier, m.localizedName ?? raw)
  }
  return listAppWindows(appFilter: raw, onScreenOnly: false).first.map { ($0.pid, $0.app) }
}
func pickMainWindow(_ ms: [WindowRecord]) -> WindowRecord? {
  let real = ms.filter { $0.bounds.width >= 100 && $0.bounds.height >= 100 }, pool = real.isEmpty ? ms : real
  let byA: (WindowRecord, WindowRecord) -> Bool = { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
  return pool.filter(\.isOnScreen).max(by: byA) ?? pool.max(by: byA)
}
func resolveWindowRecord(appName: String?, windowId: Int?, pid: Int32?) -> WindowRecord? {
  if let wid = windowId, wid > 0, let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(clamping: wid)) as? [Dict], let f = raw.first, let rec = parseWindowDict(f) { return rec }
  let all = listAppWindows(appFilter: nil, onScreenOnly: false)
  if let wid = windowId, let rec = all.first(where: { $0.windowId == wid }) { return rec }
  if let p = pid, p > 0 { return pickMainWindow(all.filter { $0.pid == p }) }
  guard let app = appName?.trimmed, !app.isEmpty else { return nil }
  let m = all.filter { $0.app.lowercased().contains(app.lowercased()) }
  return m.isEmpty ? resolveRunningPid(appName: app, explicitPid: nil).flatMap { r in pickMainWindow(all.filter { $0.pid == r.pid }) } : pickMainWindow(m)
}
func resolveTarget(_ args: Dict, usePid: Bool = false) -> (target: CapTarget, missingWin: Bool) {
  let exWid = args.int("window_id"), appN = args.str("app"), disp = args.int("display") ?? 1, reg = args.dict("region"), wants = exWid != nil || !(appN ?? "").isEmpty
  let rec = wants ? resolveWindowRecord(appName: appN, windowId: exWid, pid: usePid ? args.i32("pid") : nil) : nil, wid = exWid ?? rec?.windowId
  return (CapTarget(rec: rec, wid: wid, disp: disp, reg: reg), wants && wid == nil)
}

func makeBGRXContext(_ w: Int, _ h: Int) -> CGContext? {
  CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: gRGBSpace, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
}
func encodeCGImage(_ image: CGImage, format: String, quality: Double) -> Data? {
  let data = NSMutableData()
  guard let dest = CGImageDestinationCreateWithData(data, format == "png" ? gPngUTI : gJpegUTI, 1, nil) else { return nil }
  CGImageDestinationAddImage(dest, image, (format == "png" ? [:] : [kCGImageDestinationLossyCompressionQuality: max(0.1, min(1.0, quality))]) as CFDictionary)
  return CGImageDestinationFinalize(dest) ? (data as Data) : nil
}
func displayInfo(_ index: Int) -> (displayID: CGDirectDisplayID, bounds: CGRect, scale: Double)? {
  var count: UInt32 = 0, ids = [CGDirectDisplayID](repeating: 0, count: 16)
  guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return nil }
  let did = ids[max(1, min(Int(count), index)) - 1], b = CGDisplayBounds(did)
  return (did, b, CGDisplayCopyDisplayMode(did).flatMap { b.width > 0 ? Double($0.pixelWidth) / Double(b.width) : nil } ?? 1.0)
}
func dHashFromLuma(_ luma: [UInt8]) -> UInt64 {
  var h: UInt64 = 0
  for y in 0..<8 { for x in 0..<8 where luma[y * 9 + x] > luma[y * 9 + x + 1] { h |= (UInt64(1) << UInt64(y * 8 + x)) } }
  return h
}
func computeDHashAndBlank(_ image: CGImage) -> (hash: UInt64, blank: Bool) {
  guard let px = renderGrayPixels(image, width: 9, height: 8, interp: .low), let lo = px.min(), let hi = px.max() else { return (0, false) }
  return (dHashFromLuma(px), Int(hi) - Int(lo) <= 2)
}
struct FrameSample { let dhash: UInt64, exact: UInt64, pw: Int, ph: Int }
func hashStridedRows(_ base: UnsafeRawPointer, y0: Int, y1: Int, bpr: Int, xOff: Int, rowBytes: Int) -> UInt64 {
  func mix(_ p: UnsafeRawBufferPointer, _ seed: UInt64) -> UInt64 {
    var h = seed; let words = p.count / 8
    for i in 0..<words { h = (h ^ p.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* 1099511628211; h ^= h >> 32 }
    for i in (words * 8)..<p.count { h = (h ^ UInt64(p[i])) &* 1099511628211 }
    return h
  }
  let hPx = y1 - y0, step = hPx >= 1100 ? 4 : (hPx >= 480 ? 2 : 1)
  var h: UInt64 = 14695981039346656037, y = y0
  while y < y1 { h = mix(UnsafeRawBufferPointer(start: base + y * bpr + xOff, count: rowBytes), h); y += step }
  if step > 1, (y1 - 1 - y0) % step != 0 { h = mix(UnsafeRawBufferPointer(start: base + (y1 - 1) * bpr + xOff, count: rowBytes), h) }
  return h
}
func contentHashImage(_ image: CGImage) -> UInt64? {
  guard let d = image.dataProvider?.data as Data?, image.height > 0 else { return nil }
  let row = image.width * image.bitsPerPixel / 8, bpr = image.bytesPerRow
  guard d.count >= (image.height - 1) * bpr + row else { return nil }
  return d.withUnsafeBytes { p in p.baseAddress.map { hashStridedRows($0, y0: 0, y1: image.height, bpr: bpr, xOff: 0, rowBytes: row) } }
}
func samplePixelBuffer(_ pb: CVPixelBuffer, lw: Int, lh: Int, region: Dict?) -> FrameSample {
  CVPixelBufferLockBaseAddress(pb, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
  guard let base = CVPixelBufferGetBaseAddress(pb), pw > 0, ph > 0 else { return FrameSample(dhash: 0, exact: 0, pw: pw, ph: ph) }
  let full = CGRect(x: 0, y: 0, width: pw, height: ph), r = (computeCropRect(pw, ph, lw, lh, region).pxRect ?? full).intersection(full)
  let x0 = Int(r.minX), y0 = Int(r.minY), rw = Int(r.width), rh = Int(r.height), ptr = base.assumingMemoryBound(to: UInt8.self)
  var luma = [UInt8](repeating: 0, count: 72)
  for gy in 0..<8 {
    let rowOff = min(ph - 1, y0 + (gy * 2 + 1) * rh / 16) * bpr
    for gx in 0..<9 {
      let off = rowOff + min(pw - 1, x0 + (gx * 2 + 1) * rw / 18) * 4
      luma[gy * 9 + gx] = UInt8((Int(ptr[off]) * 29 + Int(ptr[off + 1]) * 150 + Int(ptr[off + 2]) * 77) >> 8)
    }
  }
  return FrameSample(dhash: dHashFromLuma(luma), exact: r.isEmpty ? 0 : hashStridedRows(base, y0: y0, y1: Int(r.maxY), bpr: bpr, xOff: x0 * 4, rowBytes: rw * 4), pw: pw, ph: ph)
}
func dHashHex(_ h: UInt64) -> String { String(format: "%016llx", h) }
func hamming(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
final class FrameHashCache {
  private let cache = LruCache<String, (hash: UInt64, exact: UInt64?)>(cap: 256)
  func check(key: String, hash: UInt64, exact: UInt64?, mayskip: Bool, threshold: Int = 2) -> (changed: Bool, contentChanged: Bool) {
    let ref = cache.get(key), changed = ref.map { hamming(hash, $0.hash) > threshold } ?? true
    if changed || !mayskip { cache.put(key, (hash, exact)) }
    return (changed, changed || ref?.exact != exact)
  }
}
func computeCropRect(_ imgW: Int, _ imgH: Int, _ lw: Int, _ lh: Int, _ region: Dict?) -> (pxRect: CGRect?, lw: Int, lh: Int, origin: [String: Int]?) {
  let oLW = max(1, lw), oLH = max(1, lh)
  guard imgW > 0, imgH > 0, let r = region, let rx0 = r.dbl("x"), let ry0 = r.dbl("y"), let rw0 = r.dbl("width"), let rh0 = r.dbl("height"),
        rx0.isFinite, ry0.isFinite, rw0.isFinite, rh0.isFinite, rw0 > 0, rh0 > 0 else { return (nil, oLW, oLH, nil) }
  let rx = max(0, min(Double(oLW - 1), rx0)), ry = max(0, min(Double(oLH - 1), ry0)), rw = max(1, min(Double(oLW) - rx, rw0)), rh = max(1, min(Double(oLH) - ry, rh0))
  let sx = Double(imgW) / Double(oLW), sy = Double(imgH) / Double(oLH), px = floor(rx * sx), py = floor(ry * sy)
  return (CGRect(x: px, y: py, width: min(Double(imgW) - px, max(1, round(rw * sx))), height: min(Double(imgH) - py, max(1, round(rh * sy)))), max(1, ir(rw)), max(1, ir(rh)), ["x": ir(px / sx), "y": ir(py / sy)])
}
let gSomColors: [(CGColor, CGColor)] = [(0.05, 0.65, 0.91), (0.96, 0.62, 0.04), (0.06, 0.73, 0.51), (0.96, 0.25, 0.37)].map {
  (NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 0.94).cgColor, NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 0.96).cgColor)
}
let gSomBorder = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 0.95).cgColor
let gSomAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.white]
func cropResizeAndSom(_ image: CGImage, lw: Int, lh: Int, region: Dict?, maxW: Int?, somNodes: [Dict]? = nil, origin: CGPoint = .zero) -> (image: CGImage, lw: Int, lh: Int, regOrigin: [String: Int]?, drawn: [Dict]) {
  let crop = computeCropRect(image.width, image.height, lw, lh, region), base = (crop.pxRect.flatMap { image.cropping(to: $0) }) ?? image
  var tw = base.width, th = base.height
  if let mw = maxW.map({ min(4096, max(160, $0)) }), tw > mw && th > 0 { (th, tw) = (max(1, ir(Double(th) * Double(mw) / Double(tw))), mw) }
  let nodes = somNodes ?? []
  guard (tw != base.width || th != base.height || somNodes != nil), tw > 0, th > 0, let ctx = makeBGRXContext(tw, th) else { return (base, crop.lw, crop.lh, crop.origin, []) }
  ctx.interpolationQuality = .medium; ctx.draw(base, in: CGRect(x: 0, y: 0, width: tw, height: th))
  var drawn: [Dict] = []
  if !nodes.isEmpty {
    let sx = Double(tw) / Double(crop.lw), sy = Double(th) / Double(crop.lh), ox = Double(origin.x) + Double(crop.origin?["x"] ?? 0), oy = Double(origin.y) + Double(crop.origin?["y"] ?? 0), area = Double(tw * th)
    var placed: [CGRect] = []
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    for (idx, n) in nodes.enumerated() {
      guard let ref = n.s("ref"), let fr = n["frame"] as? [String: Int], let fx = fr["x"], let fy = fr["y"], let fw = fr["w"], let fh = fr["h"], fw > 0, fh > 0 else { continue }
      let role = n.s("role") ?? "", label = n.s("title") ?? n.s("description"), rw = Double(fw) * sx, rh = Double(fh) * sy
      if ((role == "AXRow" || role == "AXCell") && label == nil && n["value"] == nil) || rw < 6 || rh < 6 || rw * rh > area * 0.55 || (rw > Double(tw) * 0.9 && rh > Double(th) * 0.9) { continue }
      let box = CGRect(x: (Double(fx) - ox) * sx, y: Double(th) - ((Double(fy) - oy) * sy + rh), width: rw, height: rh)
      guard box.intersects(CGRect(x: 0, y: 0, width: Double(tw), height: Double(th))) else { continue }
      ctx.setStrokeColor(gSomColors[idx % 4].0); ctx.setLineWidth(1.6); ctx.stroke(box.insetBy(dx: 0.8, dy: 0.8))
      let tag = ref as NSString, sz = tag.size(withAttributes: gSomAttrs), pW = ceil(sz.width) + 8, pH = ceil(sz.height) + 3
      let cands = [(box.minX, box.maxY - pH), (box.maxX - pW, box.maxY - pH), (box.minX, box.minY), (box.minX + pW + 2, box.maxY - pH), (box.minX, box.maxY - pH * 2 - 2)].map {
        CGRect(x: max(1, min(CGFloat(tw) - pW - 1, $0.0)), y: max(1, min(CGFloat(th) - pH - 1, $0.1)), width: pW, height: pH)
      }
      let badge = cands.first(where: { r in !placed.contains { $0.intersects(r) } }) ?? cands[0]
      placed.append(badge)
      ctx.setFillColor(gSomColors[idx % 4].1); ctx.fill(badge); ctx.setStrokeColor(gSomBorder); ctx.setLineWidth(1.0); ctx.stroke(badge)
      tag.draw(at: NSPoint(x: badge.minX + 4, y: badge.minY + 1.5), withAttributes: gSomAttrs)
      drawn.append(dict(["ref": ref, "role": role, "cx": fx + fw / 2, "cy": fy + fh / 2, "frame": fr, "title": label, "value": n.s("value")]))
    }
    NSGraphicsContext.restoreGraphicsState()
  }
  return (ctx.makeImage() ?? base, crop.lw, crop.lh, crop.origin, drawn)
}

struct OcrHit { let text: String, cx: Int, cy: Int, frame: [String: Int], confidence: Double }
final class OcrCache {
  private let cache = LruCache<String, [OcrHit]>(cap: 24)
  func get(_ k: String) -> [OcrHit]? { cache.get(k) }
  func put(_ k: String, _ h: [OcrHit]) { cache.put(k, h) }
}
let gOcrCache = OcrCache(), gRemoteAppsFile = "\(xdgPath("XDG_CONFIG_HOME", ".config"))/remote-apps.json"
let _asciiFastOcrHints = ["vnc", "xquartz", "x11", "terminal", "iterm", "warp", "ghostty", "alacritty", "kitty", "wezterm", "citrix", "remote desktop"]
let _remoteDesktopHints = ["vnc", "xquartz", "x11", "citrix", "remote desktop", "windows app", "nomachine", "parsec", "moonlight", "rustdesk", "anydesk", "teamviewer", "vmware", "parallels", "utm", "qemu"]
var gCustomRemoteAppsCache: (at: CFAbsoluteTime, items: [String]) = (0, [])
func loadCustomRemoteApps() -> [String] {
  let now = nowT(), cached = withStateLock { gCustomRemoteAppsCache }
  if now - cached.at < 5.0 { return cached.items }
  var out = (envStr("MAC_CONTROL_REMOTE_APPS") ?? "").split(separator: ",").map { String($0).trimmed.lowercased() }.filter { !$0.isEmpty }
  if let d = fm.contents(atPath: gRemoteAppsFile), let o = try? JSONSerialization.jsonObject(with: d) {
    out += ((o as? [String]) ?? ((o as? Dict)?["apps"] as? [String]) ?? []).map { $0.trimmed.lowercased() }.filter { !$0.isEmpty }
  }
  let uniq = Array(Set(out))
  withStateLock { gCustomRemoteAppsCache = (now, uniq) }
  return uniq
}
func matchAppHints(pid: pid_t?, appName: String?, hints: [String], includeCustom: Bool, fallbackFront: Bool = false) -> Bool {
  let app: NSRunningApplication? = (pid ?? 0) > 0 ? NSRunningApplication(processIdentifier: pid!) : ((fallbackFront && (appName ?? "").isEmpty) ? frontApp : nil)
  let hay = "\((appName ?? "").lowercased()) \((app?.localizedName ?? "").lowercased()) \((app?.bundleIdentifier ?? "").lowercased())"
  return hints.contains(where: { hay.contains($0) }) || (includeCustom && loadCustomRemoteApps().contains(where: { hay.contains($0) }))
}
func isRemoteDesktopApp(pid: pid_t, appName: String) -> Bool { matchAppHints(pid: pid, appName: appName, hints: _remoteDesktopHints, includeCustom: true) }
func runVisionOcr(_ image: CGImage, lw: Int, lh: Int, ox: Double = 0, oy: Double = 0, fast: Bool = false, maxItems: Int = 80, preHash: UInt64? = nil) -> [OcrHit] {
  let cacheKey = (preHash ?? contentHashImage(image)).map { "\($0):\(image.width)x\(image.height):\(lw)x\(lh):\(ox),\(oy):\(fast)" }
  if let k = cacheKey, let c = gOcrCache.get(k) { return Array(c.prefix(min(250, max(1, maxItems)))) }
  let req = VNRecognizeTextRequest()
  req.recognitionLevel = fast ? .fast : .accurate; req.usesLanguageCorrection = false; req.minimumTextHeight = 0.008
  if !fast { req.recognitionLanguages = ["zh-Hans", "en-US"] }
  guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])) != nil, let obs = req.results else { return [] }
  let dlw = Double(max(1, lw)), dlh = Double(max(1, lh))
  let hits: [OcrHit] = obs.compactMap { o -> OcrHit? in
    guard let cand = o.topCandidates(1).first, cand.confidence >= 0.30 else { return nil }
    let txt = cand.string.trimmed; guard !txt.isEmpty else { return nil }
    let bb = o.boundingBox, fx = ir(ox + Double(bb.origin.x) * dlw), fy = ir(oy + (1.0 - Double(bb.origin.y) - Double(bb.size.height)) * dlh)
    let fw = max(1, ir(Double(bb.size.width) * dlw)), fh = max(1, ir(Double(bb.size.height) * dlh))
    return OcrHit(text: txt, cx: fx + fw / 2, cy: fy + fh / 2, frame: ["x": fx, "y": fy, "w": fw, "h": fh], confidence: round(Double(cand.confidence) * 1000) / 1000)
  }.sorted { ($0.cy / 14) != ($1.cy / 14) ? ($0.cy / 14) < ($1.cy / 14) : $0.cx < $1.cx }
  if let k = cacheKey { gOcrCache.put(k, hits) }
  return Array(hits.prefix(min(250, max(1, maxItems))))
}
func matchOcrHit(_ hits: [OcrHit], query: String, exact: Bool = false, occurrence: Int = 0) -> OcrHit? {
  let q = query.trimmed.lowercased(); guard !q.isEmpty else { return nil }
  let ex = hits.filter { $0.text.lowercased() == q }
  if !ex.isEmpty { return ex[min(max(0, occurrence), ex.count - 1)] }
  guard !exact else { return nil }
  let sub = hits.filter { $0.text.lowercased().contains(q) }.sorted { $0.text.count != $1.text.count ? $0.text.count < $1.text.count : $0.cy < $1.cy }
  return sub.isEmpty ? nil : sub[min(max(0, occurrence), sub.count - 1)]
}

@available(macOS 14.0, *)
enum SCFilters {
  static let cache = LruCache<String, (f: SCContentFilter, lw: Int, lh: Int, sz: CGSize, at: CFAbsoluteTime)>(cap: 64)
  static func key(_ t: CapTarget) -> String { t.wid.map { "win:\($0)" } ?? "disp:\(displayInfo(t.disp)?.displayID ?? 0)" }
  static func build(_ t: CapTarget, scale: Double, maxW: Int? = nil) async throws -> (SCContentFilter, SCStreamConfiguration, Int, Int)? {
    let ck = key(t), curSz = t.wid != nil ? (t.rec ?? resolveWindowRecord(appName: nil, windowId: t.wid, pid: nil))?.bounds.size : displayInfo(t.disp)?.bounds.size
    let filter: SCContentFilter, lw: Int, lh: Int
    if let s = curSz, let it = cache.get(ck), nowT() - it.at < 60, it.sz == s { (filter, lw, lh) = (it.f, it.lw, it.lh) } else {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      if let wid = t.wid {
        guard let win = content.windows.first(where: { Int($0.windowID) == wid }) else { return nil }
        (filter, lw, lh) = (SCContentFilter(desktopIndependentWindow: win), max(1, ir(win.frame.width)), max(1, ir(win.frame.height)))
      } else {
        guard let d = displayInfo(t.disp).flatMap({ i in content.displays.first { $0.displayID == i.displayID } }) ?? content.displays.first else { return nil }
        (filter, lw, lh) = (SCContentFilter(display: d, excludingWindows: []), Int(d.width), Int(d.height))
      }
      if let s = curSz { cache.put(ck, (filter, lw, lh, s, nowT())) }
    }
    let eff = max(0.5, min(2.0, scale))
    var outW = max(1, ir(Double(lw) * eff)), outH = max(1, ir(Double(lh) * eff))
    if let mw = maxW.map({ min(4096, max(160, $0)) }), outW > mw { (outH, outW) = (max(1, ir(Double(outH) * Double(mw) / Double(outW))), mw) }
    let cfg = SCStreamConfiguration()
    cfg.showsCursor = false; cfg.minimumFrameInterval = CMTime(value: 1, timescale: 10); cfg.queueDepth = 3
    cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.width = outW; cfg.height = outH
    return (filter, cfg, lw, lh)
  }
}
@available(macOS 14.0, *)
final class CaptureBox: @unchecked Sendable { var image: CGImage?; var lw = 0, lh = 0 }
@available(macOS 14.0, *)
final class WarmStreamSlot: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let lock = NSLock(), sampleQ = DispatchQueue(label: "mac-control.scstream.output", qos: .userInteractive)
  private var activeKey: String?, stream: SCStream?, latestPB: CVPixelBuffer?, cachedCG: CGImage?, lw = 0, lh = 0, pxW = 0, firstSem: DispatchSemaphore?, idleWork: DispatchWorkItem?, gen: UInt64 = 0
  var lastUsedAt: CFAbsoluteTime = 0
  var isStreamActive: Bool { lock.sync { stream != nil } }
  private func resetLocked(bumpGen: Bool) -> (SCStream?, DispatchSemaphore?) {
    let r = (stream, firstSem); idleWork?.cancel()
    (activeKey, stream, latestPB, cachedCG, lw, lh, pxW, firstSem, idleWork) = (nil, nil, nil, nil, 0, 0, 0, nil, nil)
    if bumpGen { gen &+= 1 }
    return r
  }
  func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, CMSampleBufferIsValid(sb), let pb = CMSampleBufferGetImageBuffer(sb) else { return }
    if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[AnyHashable: Any]],
       let raw = atts.first?[SCStreamFrameInfo.status.rawValue as AnyHashable] as? Int, let fst = SCFrameStatus(rawValue: raw), fst != .complete { return }
    lock.sync { () -> DispatchSemaphore? in
      guard self.stream === s else { return nil }
      (latestPB, cachedCG, pxW) = (pb, nil, CVPixelBufferGetWidth(pb))
      let f = firstSem; firstSem = nil; return f
    }?.signal()
  }
  func stream(_ s: SCStream, didStopWithError error: Error) { lock.sync { self.stream === s ? resetLocked(bumpGen: true).1 : nil }?.signal() }
  private func scheduleIdleLocked() {
    idleWork?.cancel()
    let w = DispatchWorkItem { [weak self] in self?.stopActiveStream() }
    idleWork = w; DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: w)
  }
  func stopActiveStream() {
    let (oldS, sem) = lock.sync { resetLocked(bumpGen: true) }
    sem?.signal()
    if let s = oldS { Task { try? await s.stopCapture() } }
  }
  func ensureFrame(_ t: CapTarget, scale: Double, maxW: Int?, allowStatic: Bool, warmOnly: Bool = false) -> (pb: CVPixelBuffer, cg: CGImage?, lw: Int, lh: Int, warmHit: Bool)? {
    let eff = max(0.5, min(2.0, scale)), pfx = "\(t.key):", key = "\(pfx)\(ir(eff * 100))"
    let curWin = t.wid != nil ? (t.rec ?? resolveWindowRecord(appName: nil, windowId: t.wid, pid: nil)) : nil
    let prep: ((CVPixelBuffer, CGImage?, Int, Int, Bool)?, (SCStream?, DispatchSemaphore?, UInt64, DispatchSemaphore)?) = lock.sync {
      lastUsedAt = nowT()
      if stream != nil, let pb = latestPB,
         ((allowStatic && (activeKey?.hasPrefix(pfx) ?? false)) || (activeKey == key && pxW >= max(1, min(maxW ?? Int.max, ir(Double(lw) * eff)) - 2))),
         (t.wid == nil || (curWin.map { abs(ir($0.bounds.width) - lw) <= 1 && abs(ir($0.bounds.height) - lh) <= 1 } ?? false)) {
        scheduleIdleLocked(); return ((pb, cachedCG, lw, lh, true), nil)
      }
      if warmOnly { return (nil, nil) }
      let (oldS, prevSem) = resetLocked(bumpGen: true), sem = DispatchSemaphore(value: 0)
      (activeKey, firstSem) = (key, sem); return (nil, (oldS, prevSem, gen, sem))
    }
    if let hit = prep.0 { return hit }
    guard let (oldS, prevSem, myGen, sem) = prep.1 else { return nil }
    prevSem?.signal()
    Task {
      do {
        if let os = oldS { try? await os.stopCapture() }
        guard let (f, cfg, w, h) = try await SCFilters.build(t, scale: eff, maxW: (eff <= 1.05) ? 2560 : maxW) else {
          self.lock.sync { if self.gen == myGen { _ = self.resetLocked(bumpGen: false) } }; sem.signal(); return
        }
        let ns = SCStream(filter: f, configuration: cfg, delegate: self)
        try ns.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQ)
        guard self.lock.sync({ guard self.gen == myGen else { return false }; (self.stream, self.lw, self.lh, self.pxW) = (ns, w, h, cfg.width); return true }) else { sem.signal(); return }
        try await ns.startCapture()
        if !self.lock.sync({ self.gen == myGen && self.stream === ns }) { try? await ns.stopCapture() }
      } catch {
        SCFilters.cache.remove(SCFilters.key(t))
        self.lock.sync { if self.gen == myGen { _ = self.resetLocked(bumpGen: false) } }; sem.signal()
      }
    }
    _ = sem.wait(timeout: .now() + (t.wid != nil ? 0.5 : 0.8))
    let res: ((CVPixelBuffer, CGImage?, Int, Int, Bool)?, SCStream?) = lock.sync {
      if gen == myGen, let pb = latestPB { scheduleIdleLocked(); return ((pb, cachedCG, lw, lh, false), nil) }
      return (nil, gen == myGen ? resetLocked(bumpGen: true).0 : nil)
    }
    if let ss = res.1 { Task { try? await ss.stopCapture() } }
    return res.0
  }
  func grabImage(_ t: CapTarget, scale: Double, maxW: Int?, allowStatic: Bool = false, warmOnly: Bool = false) -> (image: CGImage, lw: Int, lh: Int, warmHit: Bool)? {
    guard let f = ensureFrame(t, scale: scale, maxW: maxW, allowStatic: allowStatic, warmOnly: warmOnly) else { return nil }
    if let cg = f.cg { return (cg, f.lw, f.lh, f.warmHit) }
    var out: CGImage?
    guard VTCreateCGImageFromCVPixelBuffer(f.pb, options: nil, imageOut: &out) == noErr, let img = out else { return nil }
    lock.sync { if latestPB === f.pb { cachedCG = img } }
    return (img, f.lw, f.lh, f.warmHit)
  }
}
@available(macOS 14.0, *)
final class WarmStreamManager: @unchecked Sendable {
  static let shared = WarmStreamManager()
  private let lock = NSLock()
  private var slots: [String: WarmStreamSlot] = [:]
  var activeStreamCount: Int { lock.sync { slots.values.filter(\.isStreamActive).count } }
  func slot(for t: CapTarget, create: Bool) -> WarmStreamSlot? {
    let (s, ev): (WarmStreamSlot?, WarmStreamSlot?) = lock.sync {
      if let ex = slots[t.key] { return (ex, nil) }
      guard create else { return (nil, nil) }
      let old = slots.count >= 6 ? slots.min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt }).flatMap({ slots.removeValue(forKey: $0.key) }) : nil
      let ns = WarmStreamSlot(); ns.lastUsedAt = nowT(); slots[t.key] = ns; return (ns, old)
    }
    ev?.stopActiveStream(); return s
  }
  func stopActiveStream() { lock.sync { let a = Array(slots.values); slots.removeAll(); return a }.forEach { $0.stopActiveStream() } }
}
func captureRawCGImage(_ t: CapTarget, format: String, scale: Double, maxW: Int? = nil, allowStatic: Bool = false, preferWarm: Bool = false) -> (image: CGImage, lw: Int, lh: Int, backend: String)? {
  let now = nowT(), (isRepeat, globalCooling, streamCooling) = withStateLock { () -> (Bool, Bool, Bool) in
    let rep = gLastCapAtByTarget[t.key].map { (now - $0) < 6.0 } ?? false, gc = now < gSckGlobalCooldownUntil
    if gLastCapAtByTarget.count >= 16 { gLastCapAtByTarget = gLastCapAtByTarget.filter { (now - $0.value) < 6.0 } }
    gLastCapAtByTarget[t.key] = now
    return (rep, gc, gc || (gStreamCooldownByTarget[t.key].map { now < $0 } ?? false))
  }
  if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess(), !globalCooling {
    if let w = WarmStreamManager.shared.slot(for: t, create: false)?.grabImage(t, scale: scale, maxW: maxW, allowStatic: allowStatic, warmOnly: true) { return (w.image, w.lw, w.lh, "scstream_warm") }
    if (preferWarm || isRepeat) && !streamCooling {
      if let w = WarmStreamManager.shared.slot(for: t, create: true)?.grabImage(t, scale: scale, maxW: maxW, allowStatic: allowStatic) { return (w.image, w.lw, w.lh, w.warmHit ? "scstream_warm" : "scstream_cold") }
      markStreamCooldown(t.key)
    }
    let box = CaptureBox(), sem = DispatchSemaphore(value: 0)
    Task {
      for _ in 0..<2 {
        if let (f, cfg, lw, lh) = try? await SCFilters.build(t, scale: scale, maxW: maxW), let img = try? await SCScreenshotManager.captureImage(contentFilter: f, configuration: cfg) {
          (box.image, box.lw, box.lh) = (img, lw, lh); break
        }
        SCFilters.cache.remove(SCFilters.key(t))
      }
      sem.signal()
    }
    if sem.wait(timeout: .now() + 1.0) != .timedOut, let img = box.image { return (img, box.lw, box.lh, "screencapturekit") }
    if t.wid == nil { withStateLock { gSckGlobalCooldownUntil = nowT() + 60.0 } } else { markStreamCooldown(t.key) }
  }
  let tmp = "\(NSTemporaryDirectory())mac-control-cap-\(UUID().uuidString).\(format == "png" ? "png" : "jpg")"
  defer { try? fm.removeItem(atPath: tmp) }
  let args = ["-x"] + (format != "png" ? ["-t", "jpg"] : []) + (t.wid.map { ["-o", "-l", "\($0)"] } ?? (t.disp > 1 ? ["-D", "\(t.disp)"] : [])) + [tmp]
  guard runProcess("/usr/sbin/screencapture", args) == 0, let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil), let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
  let dInfo = displayInfo(t.disp), lw: Int, lh: Int
  if let wid = t.wid {
    let rec = t.rec ?? resolveWindowRecord(appName: nil, windowId: wid, pid: nil), ds = max(1.0, dInfo?.scale ?? 1.0)
    (lw, lh) = (rec.map { max(1, ir($0.bounds.width)) } ?? max(1, ir(Double(cgImg.width) / ds)), rec.map { max(1, ir($0.bounds.height)) } ?? max(1, ir(Double(cgImg.height) / ds)))
  } else { (lw, lh) = (ir((dInfo.map { Double($0.bounds.width) }) ?? Double(cgImg.width)), ir((dInfo.map { Double($0.bounds.height) }) ?? Double(cgImg.height))) }
  var finalImg = cgImg
  if t.wid == nil && scale <= 1.05 && cgImg.width > lw && lw > 0 && lh > 0, let ctx = makeBGRXContext(lw, lh) {
    ctx.interpolationQuality = .medium; ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: lw, height: lh))
    if let s = ctx.makeImage() { finalImg = s }
  }
  return (finalImg, lw, lh, "screencapture")
}

let _interactiveRoles: Set<String> = ["AXButton", "AXTextField", "AXTextArea", "AXSecureTextField", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuItem", "AXMenuButton", "AXLink", "AXTab", "AXSlider", "AXDisclosureTriangle", "AXSwitch", "AXIncrementor", "AXSegmentedControl", "AXCell", "AXRow", "AXStaticText"]
let _valueRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXStaticText", "AXSlider", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXPopUpButton", "AXIncrementor", "AXCell"]
let _containerRoles: Set<String> = ["AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXToolbar", "AXWebArea", "AXGenericElement", "AXList", "AXTable", "AXOutline", "AXColumn", "AXScrollBar", "AXSplitter", "AXImage", "AXHeading"]
let _visChildRoles: Set<String> = ["AXScrollArea", "AXTable", "AXOutline", "AXList"], _foldRoles: Set<String> = ["AXButton", "AXMenuItem", "AXLink", "AXTab", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXSwitch", "AXRow", "AXCell"], _emptyRoles: Set<String> = ["AXRow", "AXCell", "AXStaticText"]
let _electronHints = ["chrome", "chromium", "edge", "arc", "brave", "vivaldi", "opera", "electron", "obsidian", "vscode", "code", "cursor", "slack", "discord", "notion", "feishu", "lark", "wechat", "dingtalk", "figma", "linear", "spotify"]
let _destructiveKeywords = ["永久删除", "彻底删除", "立即删除", "清空废纸篓", "清倒废纸篓", "确认支付", "立即付款", "确认转账", "抹掉所有", "恢复出厂", "格式化磁盘", "注销账号", "删除账号", "delete permanently", "permanently delete", "delete immediately", "empty trash", "empty bin", "confirm payment", "pay now", "erase all", "factory reset", "format disk", "delete account", "deactivate account"]
let _shortRoleMap = ["AXStaticText": "Text", "AXPopUpButton": "PopUp", "AXRadioButton": "Radio", "AXTextField": "TextField", "AXTextArea": "TextArea", "AXComboBox": "ComboBox"]
let _walkAttrs = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute] as CFArray
let _walkAttrsKids = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXValueAttribute, kAXChildrenAttribute, kAXVisibleChildrenAttribute] as CFArray

@discardableResult
func enableManualAx(_ appEl: AXUIElement, pid: Int32) -> Bool {
  if withStateLock({ if gManualAxPids.contains(pid) { return true }; if gManualAxPids.count > 128 { gManualAxPids.removeAll() }; gManualAxPids.insert(pid); return false }) { return true }
  return AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
    || AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success
}
final class AxStore {
  private var refs: [String: AXUIElement] = [:], snapPid: Int32 = 0, snapWin: String? = nil, lastObsKey = "", lastObsLines: [String] = [], lastObsText: [String] = []
  private let lock = NSLock()
  var count: Int { lock.sync { refs.count } }
  var target: (pid: Int32, windowTitle: String?) { lock.sync { (snapPid, snapWin) } }
  func replaceSnapshot(_ map: [String: AXUIElement], pid: Int32, windowTitle: String?) { lock.sync { (refs, snapPid, snapWin) = (map, pid, windowTitle) } }
  func get(_ ref: String, expectedPid: Int32? = nil) -> AXUIElement? { lock.sync { (expectedPid.map { $0 > 0 && snapPid > 0 && $0 != snapPid } ?? false) ? nil : refs[ref] } }
  func matches(pid: Int32?, windowTitle: String?) -> Bool { lock.sync { pid.map { $0 > 0 && !refs.isEmpty && snapPid == $0 && snapWin == windowTitle } ?? false } }
  func seedObservation(key: String, lines: [String], screenText: [String]?) {
    lock.sync {
      let changed = (lastObsKey != key)
      (lastObsKey, lastObsLines) = (key, lines)
      if let st = screenText { lastObsText = st } else if changed { lastObsText = [] }
    }
  }
  func diffAndUpdate(key: String, lines: [String], screenText: [String]?) -> (isDiff: Bool, addL: [String], remL: [String], uncL: Int, addT: [String]?, remT: [String]?, uncT: Int) {
    lock.sync {
      let same = (key == lastObsKey) && (!lastObsLines.isEmpty || !lastObsText.isEmpty), prevL = lastObsLines, prevT = lastObsText
      (lastObsKey, lastObsLines) = (key, lines)
      if let st = screenText { lastObsText = st } else if !same { lastObsText = [] }
      guard same else { return (false, lines, [], 0, screenText, nil, 0) }
      let ld = computeCompactLineDiff(prev: prevL, cur: lines, stripRef: true)
      guard let st = screenText else { return (true, ld.added, ld.removed, ld.unchanged, nil, nil, 0) }
      let td = computeCompactLineDiff(prev: prevT, cur: st, stripRef: false)
      return (true, ld.added, ld.removed, ld.unchanged, td.added, td.removed, td.unchanged)
    }
  }
}
func axLineSig(_ line: String, _ stripRef: Bool) -> String {
  if stripRef && line.hasPrefix("e"), let sp = line.firstIndex(of: " ") { return String(line[line.index(after: sp)...]) }
  return line
}
func computeCompactLineDiff(prev: [String], cur: [String], stripRef: Bool) -> (added: [String], removed: [String], unchanged: Int) {
  var prevC: [String: Int] = [:], curC: [String: Int] = [:], added: [String] = [], removed: [String] = [], unchanged = 0
  for p in prev { prevC[axLineSig(p, stripRef), default: 0] += 1 }
  for c in cur {
    let s = axLineSig(c, stripRef); curC[s, default: 0] += 1
    if let r = prevC[s], r > 0 { (prevC[s], unchanged) = (r - 1, unchanged + 1) } else { added.append(c) }
  }
  for p in prev { let s = axLineSig(p, stripRef); if let r = curC[s], r > 0 { curC[s] = r - 1 } else { removed.append(p) } }
  return (added, removed, unchanged)
}
func formatAxLines(_ nodes: [Dict]) -> [String] {
  nodes.map { n in
    let ref = n.s("ref") ?? "", rr = n.s("role") ?? "", role = _shortRoleMap[rr] ?? (rr.hasPrefix("AX") ? String(rr.dropFirst(2)) : rr)
    let title = n.s("title") ?? n.s("description"), val = n.s("value")
    let parts: [String?] = [
      ref.isEmpty ? nil : ref, role.isEmpty ? nil : role,
      title.flatMap { $0.isEmpty ? nil : "\"\($0.replacingOccurrences(of: "\"", with: "'"))\"" },
      val.flatMap { !$0.isEmpty && $0 != title ? "=\($0.count > 48 ? String($0.prefix(47)) + "…" : $0)" : nil },
      (n["cx"] as? Int).flatMap { cx in (n["cy"] as? Int).map { "@\(cx),\($0)" } },
      (n["focused"] as? Bool) == true ? "[focused]" : nil, (n["enabled"] as? Bool) == false ? "[disabled]" : nil,
    ]
    return parts.compactMap { $0 }.joined(separator: " ")
  }
}
func axAttr(_ el: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success ? v : nil }
func axStr(_ el: AXUIElement, _ a: String) -> String? { let v = axAttr(el, a); return (v as? String) ?? (v as? NSNumber)?.stringValue }
func axFrame(_ pObj: AnyObject?, _ sObj: AnyObject?) -> [String: Int]? {
  guard let po = pObj, let so = sObj, CFGetTypeID(po) == AXValueGetTypeID(), CFGetTypeID(so) == AXValueGetTypeID() else { return nil }
  var p = CGPoint.zero, s = CGSize.zero
  guard AXValueGetType(po as! AXValue) == .cgPoint, AXValueGetType(so as! AXValue) == .cgSize, AXValueGetValue(po as! AXValue, .cgPoint, &p), AXValueGetValue(so as! AXValue, .cgSize, &s) else { return nil }
  return ["x": ir(p.x), "y": ir(p.y), "w": ir(s.width), "h": ir(s.height)]
}
func axActions(_ el: AXUIElement) -> [String] { var n: CFArray?; return (AXUIElementCopyActionNames(el, &n) == .success ? n as? [String] : nil) ?? [] }
struct AxNode { var role = "", subrole = "", title: String?, desc: String?, enabled: Bool?, focused: Bool?, frame: [String: Int]?, value: String?, children: [AXUIElement]?, visibleChildren: [AXUIElement]? }
func fetchAx(_ el: AXUIElement, kids: Bool = false) -> AxNode {
  let s: (AnyObject?) -> String? = { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }
  var cf: CFArray?, n = AxNode()
  if AXUIElementCopyMultipleAttributeValues(el, kids ? _walkAttrsKids : _walkAttrs, AXCopyMultipleAttributeOptions(rawValue: 0), &cf) == .success, let a = cf as? [AnyObject], a.count >= 9 {
    n = AxNode(role: (a[0] as? String) ?? "", subrole: (a[1] as? String) ?? "", title: s(a[2]), desc: s(a[3]), enabled: (a[4] as? NSNumber)?.boolValue, focused: (a[5] as? NSNumber)?.boolValue, frame: axFrame(a[6], a[7]), value: s(a[8]), children: kids && a.count > 9 ? (a[9] as? [AXUIElement]) : nil, visibleChildren: kids && a.count > 10 ? (a[10] as? [AXUIElement]) : nil)
  } else {
    let at = AxNode(role: axStr(el, kAXRoleAttribute) ?? "", subrole: axStr(el, kAXSubroleAttribute) ?? "", title: axStr(el, kAXTitleAttribute), desc: axStr(el, kAXDescriptionAttribute), enabled: (axAttr(el, kAXEnabledAttribute) as? NSNumber)?.boolValue, focused: (axAttr(el, kAXFocusedAttribute) as? NSNumber)?.boolValue, frame: axFrame(axAttr(el, kAXPositionAttribute), axAttr(el, kAXSizeAttribute)), value: nil, children: kids ? (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) : nil, visibleChildren: nil)
    n = at
    if at.role != "AXSecureTextField" && at.subrole != "AXSecureTextField" { n.value = axStr(el, kAXValueAttribute) }
  }
  if n.role == "AXSecureTextField" || n.subrole == "AXSecureTextField" { n.value = nil }
  return n
}
func collectAxTree(pid: Int32, windowTitle: String?, query: String?, maxDepth: Int, maxNodes: Int, interactiveOnly: Bool, includeActions: Bool = true) -> (nodes: [Dict], map: [String: AXUIElement], manualAx: Bool) {
  let appEl = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(appEl, 0.5)
  var manualAx = matchAppHints(pid: pid, appName: nil, hints: _electronHints, includeCustom: false) ? enableManualAx(appEl, pid: pid) : false
  func runWalk() -> ([Dict], [String: AXUIElement]) {
    var roots: [AXUIElement] = [appEl]
    if let wins = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !wins.isEmpty {
      if let wt = windowTitle?.trimmed.lowercased(), !wt.isEmpty { let m = wins.filter { (axStr($0, kAXTitleAttribute) ?? "").lowercased().contains(wt) }; roots = m.isEmpty ? [wins[0]] : m }
      else { roots = Array(wins.prefix(3)) }
    }
    let qn = query?.trimmed.lowercased() ?? "", hardMax = min(maxNodes, 500)
    var nodes: [Dict] = [], map: [String: AXUIElement] = [:], nextId = 1
    func walk(_ el: AXUIElement, depth: Int, prefetched: AxNode? = nil) {
      if nodes.count >= hardMax || depth > maxDepth { return }
      let wantKids = depth < maxDepth, at = prefetched ?? fetchAx(el, kids: wantKids), role = at.role, desc = clipStr(at.desc)
      var title = clipStr(at.title), kidNodes: [AxNode] = []
      let isSec = (role == "AXSecureTextField") || (at.subrole == "AXSecureTextField")
      let valStr: String? = isSec ? "[REDACTED]" : ((_valueRoles.contains(role) || (!qn.isEmpty && !_containerRoles.contains(role))) ? clipStr(at.value, limit: 100) : nil)
      if title == nil && desc == nil && _foldRoles.contains(role), let kids = at.children {
        for c in kids.prefix(4) {
          let k = fetchAx(c, kids: depth + 1 < maxDepth); kidNodes.append(k)
          if k.role == "AXStaticText", let t = clipStr(k.value ?? k.title) { title = t; break }
        }
      }
      let hasTxt = (title != nil || desc != nil || valStr != nil)
      let matchQ = qn.isEmpty || (title?.lowercased().contains(qn) ?? false) || (desc?.lowercased().contains(qn) ?? false) || (valStr?.lowercased().contains(qn) ?? false) || role.lowercased().contains(qn)
      let acts = (includeActions && !(role == "AXStaticText" && hasTxt) && !(interactiveOnly && qn.isEmpty && _containerRoles.contains(role)) && (qn.isEmpty || matchQ)) ? axActions(el) : []
      let keep = !qn.isEmpty ? (matchQ && (hasTxt || !acts.isEmpty || !interactiveOnly)) : (interactiveOnly ? (!(_emptyRoles.contains(role) && !hasTxt) && ((_interactiveRoles.contains(role) && (hasTxt || !acts.isEmpty)) || (!acts.isEmpty && role != "AXWindow"))) : true)
      if keep {
        let ref = "e\(nextId)"; (nextId, map[ref]) = (nextId + 1, el)
        let cx = at.frame.flatMap { f in f["x"].flatMap { x in f["w"].flatMap { $0 > 0 ? x + $0 / 2 : nil } } }
        let cy = at.frame.flatMap { f in f["y"].flatMap { y in f["h"].flatMap { $0 > 0 ? y + $0 / 2 : nil } } }
        nodes.append(dict(["ref": ref, "role": role, "title": title, "description": desc, "value": valStr, "enabled": at.enabled, "focused": at.focused, "frame": at.frame, "cx": (cx != nil && cy != nil) ? cx : nil, "cy": (cx != nil && cy != nil) ? cy : nil, "actions": acts.isEmpty ? nil : acts]))
      }
      if wantKids && nodes.count < hardMax {
        for (i, ch) in ((_visChildRoles.contains(role) ? at.visibleChildren : nil) ?? at.children ?? []).enumerated() {
          if nodes.count >= hardMax { break }
          walk(ch, depth: depth + 1, prefetched: i < kidNodes.count ? kidNodes[i] : nil)
        }
      }
    }
    for r in roots where nodes.count < hardMax { walk(r, depth: 0) }
    return (nodes, map)
  }
  var (nodes, map) = runWalk()
  if nodes.count < min(3, maxNodes) && !manualAx && !withStateLock({ gManualAxPids.contains(pid) }) && enableManualAx(appEl, pid: pid) {
    manualAx = true; pause(0.06); (nodes, map) = runWalk()
  }
  return (nodes, map, manualAx)
}
func findAxMatch(pid: Int32, windowTitle: String?, query: String, role: String?, maxNodes: Int = 20) -> (node: Dict, ref: String, el: AXUIElement, map: [String: AXUIElement])? {
  let hasRole = !(role ?? "").isEmpty, (nodes, map, _) = collectAxTree(pid: pid, windowTitle: windowTitle, query: query, maxDepth: 6, maxNodes: hasRole ? maxNodes : 1, interactiveOnly: false, includeActions: false)
  guard let m = hasRole ? nodes.first(where: { $0.s("role") == role }) : nodes.first, let ref = m.s("ref"), let el = map[ref] else { return nil }
  return (m, ref, el, map)
}

func abortResult() -> ToolRes { errRes("Aborted by user double-Esc kill switch (call status(clear_abort: true) to resume)", ["aborted": true]) }
func isDestructiveText(_ t: String) -> Bool { let low = t.lowercased(); return _destructiveKeywords.contains { low.contains($0) } }
func destructiveTextHaystack(_ el: AXUIElement, at: AxNode) -> (haystack: String, label: String) {
  let val = (at.role == "AXSecureTextField" || at.subrole == "AXSecureTextField") ? nil : (at.value ?? axStr(el, kAXValueAttribute))
  var parts = [at.title, at.desc, axStr(el, kAXHelpAttribute), val].compactMap { $0?.trimmed }.filter { !$0.isEmpty }
  for c in (at.children ?? (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(6) where axStr(c, kAXRoleAttribute) == "AXStaticText" {
    if let t = (axStr(c, kAXValueAttribute) ?? axStr(c, kAXTitleAttribute))?.trimmed, !t.isEmpty { parts.append(t) }
  }
  return (parts.joined(separator: " ").lowercased(), clipStr(parts.first) ?? at.role)
}
func runConfirmGate(label: String, detail: String, action: String, frame: [String: Int]?, allowLlmConfirm: Bool, ctx: ClientContext) -> ToolRes? {
  if allowLlmConfirm { return nil }
  let cid = String(UUID().uuidString.prefix(8)).lowercased(), timeoutSec = min(60, max(0.2, ctx.ed("MAC_CONTROL_CONFIRM_TIMEOUT_SEC") ?? 20)), decPath = "\(gCacheDir)/confirm-\(cid).json"
  let gateEv = dict(["event": "confirm_gate", "confirmId": cid, "title": label, "detail": detail, "duration": timeoutSec, "x": frame?["x"].map(Double.init), "y": frame?["y"].map(Double.init), "w": frame?["w"].map(Double.init), "h": frame?["h"].map(Double.init)])
  unlink(decPath)
  let deny: ([String: Any?], String) -> ToolRes = { errRes($1, merge(["needsPhysicalConfirmation": true, "action": action, "elementTitle": label], $0)) }
  guard (ctx.env["MAC_CONTROL_CONFIRM_GATE"] != "0") && emitHudEvent(gateEv, ctx: ctx, ensureRunning: true, waitSocketMs: 150) else {
    return deny(["needsConfirmation": true, "hint": "Blocked fail-closed (HUD Confirm Gate unavailable)."], "Destructive action requires physical confirmation")
  }
  defer { unlink(decPath) }
  let res = pollUntil(timeoutMs: ir(timeoutSec * 1000), pollMs: 40, checkAbort: false) {
    if isAbortActive() { return deny(["aborted": true], "Aborted during confirmation gate") }
    if let d = fm.contents(atPath: decPath), let dec = parseJSONObject(d)?.low("decision") {
      return dec == "allow" ? okRes([:]) : deny(["deniedByUser": dec == "deny", "timedOut": dec == "timeout"], "Rejected by Confirm Gate (\(dec))")
    }
    return nil
  }
  if let r = res { return r.ok ? nil : r }
  return deny(["timedOut": true], "Timed out waiting for physical confirmation")
}
func gateAxEl(_ el: AXUIElement, _ at: AxNode?, detail: String, action: String, allowLlm: Bool = false, ctx: ClientContext) -> ToolRes? {
  let node = at ?? fetchAx(el, kids: true), (hay, lbl) = destructiveTextHaystack(el, at: node)
  return isDestructiveText(hay) ? runConfirmGate(label: lbl, detail: detail, action: action, frame: node.frame, allowLlmConfirm: allowLlm, ctx: ctx) : nil
}
func checkDestructiveKey(pid: Int32, chord: (flags: CGEventFlags, keyCode: CGKeyCode), ctx: ClientContext) -> ToolRes? {
  if chord.keyCode == 51, chord.flags.contains(.maskCommand), chord.flags.contains(.maskShift) || chord.flags.contains(.maskAlternate), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" {
    return runConfirmGate(label: "清倒废纸篓 / 立即删除", detail: "BG key", action: "key", frame: nil, allowLlmConfirm: false, ctx: ctx)
  }
  guard chord.keyCode == 36 || chord.keyCode == 49, AXIsProcessTrusted() else { return nil }
  let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 0.5)
  var targets: [AXUIElement] = []
  if let f = axAttr(app, kAXFocusedUIElementAttribute), ["AXButton", "AXMenuItem"].contains(axStr(f as! AXUIElement, kAXRoleAttribute) ?? "") { targets.append(f as! AXUIElement) }
  if chord.keyCode == 36, let w = axAttr(app, kAXFocusedWindowAttribute) ?? axAttr(app, kAXMainWindowAttribute), let d = axAttr(w as! AXUIElement, kAXDefaultButtonAttribute) { targets.append(d as! AXUIElement) }
  for el in targets { if let b = gateAxEl(el, nil, detail: "BG key", action: "key", ctx: ctx) { return b } }
  return nil
}
func checkDestructiveAtPoint(_ pt: CGPoint, pid: Int32, action: String, ctx: ClientContext) -> ToolRes? {
  guard AXIsProcessTrusted() else { return nil }
  var hit: AXUIElement?
  guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(pt.x), Float(pt.y), &hit) == .success, var cur = hit else { return nil }
  for _ in 0..<3 {
    if let b = gateAxEl(cur, nil, detail: "BG \(action)", action: action, ctx: ctx) { return b }
    guard let parent = axAttr(cur, kAXParentAttribute) else { break }
    cur = (parent as! AXUIElement)
  }
  return nil
}
func previewBlocked(mode: String, action: String, title: String, extra: Dict, rect: (Double, Double, Double, Double)?, ctx: ClientContext) -> ToolRes {
  let isG = (mode == "guide")
  if let r = rect { emitHudEvent(["event": "annotate", "x": r.0, "y": r.1, "w": r.2, "h": r.3, "title": title, "style": isG ? "pulse" : "box", "duration": 4.0, "clear": false], ctx: ctx, ensureRunning: true, waitSocketMs: 120) }
  return (true, merge(extra, ["ok": true, "mode": mode, "action": action, "executed": false, isG ? "guided" : "dryRun": true]), nil)
}

func humanIdleSeconds() -> Double { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) }
func politeYieldIfUserActive(_ ctx: ClientContext) {
  if ctx.eb("MAC_CONTROL_POLITE_YIELD") == false { return }
  let thresh = ctx.ed("MAC_CONTROL_POLITE_YIELD_SEC") ?? 0.8, maxW = ctx.ed("MAC_CONTROL_POLITE_YIELD_MAX_SEC") ?? 2.0, now = nowT()
  if now - gCoordinator.lastAgentInputAt <= thresh { return }
  let dl = now + maxW; var noted = false
  while nowT() < dl && humanIdleSeconds() < thresh {
    if nowT() - gCoordinator.lastAgentInputAt <= thresh { return }
    if !noted { noted = true; hudAct("yield", "⏸️ 礼让用户操作", quiet: false, ensure: false, ctx: ctx) }
    pause(0.15)
  }
}
let _asciiScancodeMap: [UInt8: (CGKeyCode, Bool)] = {
  let base = Array("asdfhgzxcv\0bqwert123465=97-80]ou[ip\nlj'k;\\,/nm.\t `"), shift = Array("ASDFHGZXCV\0BQWERT!@#$^%+(&_*)}OU{IP\0LJ\"K:|<?NM>\0\0~")
  var m: [UInt8: (CGKeyCode, Bool)] = [:]
  for i in 0..<base.count {
    if base[i] != "\0", let b = base[i].asciiValue { m[b] = (CGKeyCode(i), false) }
    if shift[i] != "\0", let b = shift[i].asciiValue { m[b] = (CGKeyCode(i), true) }
  }
  return m
}()
let _keyCodeMap: [String: CGKeyCode] = {
  var m: [String: CGKeyCode] = ["return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111, "left": 123, "arrow_left": 123, "right": 124, "arrow_right": 124, "down": 125, "arrow_down": 125, "up": 126, "arrow_up": 126]
  for (b, v) in _asciiScancodeMap where !v.1 && b >= 33 { m[String(UnicodeScalar(b))] = v.0 }
  return m
}()
func parseKeyChord(_ raw: String) -> (flags: CGEventFlags, keyCode: CGKeyCode)? {
  var flags: CGEventFlags = [], primary: CGKeyCode?
  let modMap: [String: CGEventFlags] = ["cmd": .maskCommand, "command": .maskCommand, "shift": .maskShift, "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate, "ctrl": .maskControl, "control": .maskControl, "fn": .maskSecondaryFn]
  for p in raw.split(whereSeparator: { $0 == "," || $0 == "+" }).map({ String($0).trimmed.lowercased() }) where !p.isEmpty {
    if let f = modMap[p] { flags.insert(f) } else if let kc = _keyCodeMap[p] { primary = kc }
  }
  return primary.map { (flags, $0) }
}
func encodeAsciiScancodes(_ text: String) -> [(keyCode: CGKeyCode, shift: Bool)]? {
  let norm = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
  var out: [(CGKeyCode, Bool)] = []; out.reserveCapacity(norm.utf8.count)
  for b in norm.utf8 { guard let m = _asciiScancodeMap[b] else { return nil }; out.append(m) }
  return out
}
func utf16Chunks(_ text: String) -> [[UInt16]] {
  let u16 = Array(text.utf16); var i = 0, out: [[UInt16]] = []
  while i < u16.count {
    var end = min(i + 16, u16.count)
    if end < u16.count && end > i + 1 && (0xD800...0xDBFF).contains(u16[end - 1]) { end -= 1 }
    out.append(Array(u16[i..<end])); i = end
  }
  return out
}
func runOnMainSync<T>(_ body: () -> T) -> T? { Thread.isMainThread ? body() : (gMainQueueRunning ? DispatchQueue.main.sync(execute: body) : nil) }
func switchToAsciiIme() -> TISInputSource? {
  runOnMainSync {
    guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
    if let p = TISGetInputSourceProperty(cur, kTISPropertyInputSourceIsASCIICapable), CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue()) { return nil }
    guard let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue(), TISSelectInputSource(ascii) == noErr else { return nil }
    return cur
  } ?? nil
}
func attachWindowFields(_ ev: CGEvent, _ wid: Int) { if wid > 0 { for raw: UInt32 in [51, 52] { if let f = CGEventField(rawValue: raw) { ev.setIntegerValueField(f, value: Int64(wid)) } } } }
func postEv(_ ev: CGEvent, _ pid: pid_t, _ fg: Bool) {
  ev.setIntegerValueField(.eventSourceUserData, value: gAgentEventMagic)
  if fg { ev.post(tap: .cghidEventTap); gCoordinator.recordAgentInput() } else { ev.postToPid(pid) }
}
func postKeyPair(_ kc: CGKeyCode, downFlags: CGEventFlags, upFlags: CGEventFlags, pid: pid_t, fg: Bool, holdSec: Double = 0) -> Bool {
  guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false) else { return false }
  (dn.flags, up.flags) = (downFlags, upFlags); postEv(dn, pid, fg)
  if holdSec > 0 { pause(holdSec) }
  postEv(up, pid, fg); return true
}
func resolvePt(_ a: Dict, _ w: WindowRecord?) -> CGPoint? {
  guard let x = a.dbl("x"), let y = a.dbl("y"), abs(x) < 1e6, abs(y) < 1e6 else { return nil }
  return (a.low("coord_space", "screen") == "window" && w != nil) ? CGPoint(x: w!.bounds.origin.x + x, y: w!.bounds.origin.y + y) : CGPoint(x: x, y: y)
}
func performBgInput(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  let action = args.low("action"); guard !action.isEmpty else { return errRes("Missing action") }
  let exPid = args.i32("pid"), exWid = args.int("window_id"), appN = args.s("app"), fg = args.bool("fallback_foreground"), cfg = readConfigCached(for: ctx), execMode = cfg.execMode
  if execMode == "background" && fg { return errRes("Foreground fallback blocked in 'background' mode", ["blockedByMode": "background", "action": action]) }
  let winRec = resolveWindowRecord(appName: appN, windowId: exWid, pid: exPid), pidInfo = resolveRunningPid(appName: appN, explicitPid: exPid ?? winRec?.pid)
  guard let tPid = pidInfo?.pid ?? winRec?.pid else { return errRes("Target application/pid not found") }
  let tApp = pidInfo?.app ?? winRec?.app ?? "pid:\(tPid)", wid = exWid ?? winRec?.windowId ?? 0
  if execMode == "guide" || execMode == "dry_run" {
    let rect: (Double, Double, Double, Double)? = resolvePt(args, winRec).map { ($0.x - 22, $0.y - 22, 44, 44) } ?? winRec.map { (Double($0.bounds.origin.x), Double($0.bounds.origin.y), Double($0.bounds.width), Double($0.bounds.height)) }
    return previewBlocked(mode: execMode, action: action, title: execMode == "guide" ? "👆 请手动 \(action) · \(tApp)" : "🧪 预演 \(action) · \(tApp)", extra: dict(["app": tApp, "pid": Int(tPid), "previewBounds": rect.map { ["x": ir($0.0), "y": ir($0.1), "w": ir($0.2), "h": ir($0.3)] }]), rect: rect, ctx: ctx)
  }
  return withCoordination(ctx: ctx, scope: scope, pids: [tPid], windowId: wid > 0 ? wid : nil, fg: fg) { _ in
    if (action == "click" || action == "double_click"), let pt = resolvePt(args, winRec), let b = checkDestructiveAtPoint(pt, pid: tPid, action: action, ctx: ctx) { return b }
    let chord = action == "key" ? parseKeyChord(args.s("keys") ?? "") : (action == "type" && (args.s("text") ?? "").contains(where: \.isNewline) ? (flags: [], keyCode: 36) : nil)
    if let c = chord, let b = checkDestructiveKey(pid: tPid, chord: c, ctx: ctx) { return b }
    if fg, let o = NSRunningApplication(processIdentifier: tPid), frontApp?.processIdentifier != tPid { o.activate(options: []); pause(0.08) }
    if isAbortActive() { return abortResult() }
    markGuiActivity(); invalidateWindowListCache()
    let modeStr = fg ? "foreground_polite" : "background_pid", speed = cfg.actionSpeed, holdSec = speed == "fast" ? 0.005 : (speed == "slow" ? 0.030 : 0.015)
    switch action {
    case "click", "double_click", "right_click":
      guard let pt = resolvePt(args, winRec) else { return errRes("Missing x/y for \(action)") }
      if fg { gCoordinator.updateExpectedCursor(pt, clientId: ctx.clientId) }
      if speed == "slow" { emitHudEvent(["event": "annotate", "x": pt.x - 18, "y": pt.y - 18, "w": 36, "h": 36, "title": "👁️ 即将\(action) · \(tApp)", "style": "pulse", "duration": 0.9, "clear": false], ctx: ctx, ensureRunning: true); pause(0.25) }
      let isR = (action == "right_click"), clicks = (action == "double_click") ? 2 : 1, btn: CGMouseButton = isR ? .right : .left
      for cs in 1...clicks {
        guard let dn = CGEvent(mouseEventSource: nil, mouseType: isR ? .rightMouseDown : .leftMouseDown, mouseCursorPosition: pt, mouseButton: btn),
              let up = CGEvent(mouseEventSource: nil, mouseType: isR ? .rightMouseUp : .leftMouseUp, mouseCursorPosition: pt, mouseButton: btn) else { return errRes("CGEvent failed") }
        for (ev, isUp) in [(dn, false), (up, true)] { ev.setIntegerValueField(.mouseEventClickState, value: Int64(cs)); attachWindowFields(ev, wid); if isUp { pause(holdSec) }; postEv(ev, tPid, fg) }
        if cs < clicks { pause(0.04) }
      }
      hudAct(action, "⚡ 后台\(isR ? "右键" : (clicks == 2 ? "双击" : "点击"))", "\(tApp) (\(ir(pt.x)), \(ir(pt.y)))", ctx: ctx)
      return okRes(["action": action, "pid": Int(tPid), "app": tApp, "windowId": wid, "x": pt.x, "y": pt.y, "mode": modeStr, "actionSpeed": speed])
    case "scroll":
      let dy = Int32(clamping: args.int("delta_y") ?? -3), dx = Int32(clamping: args.int("delta_x") ?? 0)
      guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return errRes("Scroll CGEvent failed") }
      if let pt = resolvePt(args, winRec) { ev.location = pt }
      attachWindowFields(ev, wid); postEv(ev, tPid, fg); hudAct("scroll", "↕️ 后台滚动", tApp, ctx: ctx)
      return okRes(["action": "scroll", "pid": Int(tPid), "app": tApp, "deltaY": Int(dy), "deltaX": Int(dx)])
    case "type":
      guard let text = args.s("text") else { return errRes("Missing text") }
      let req = args.low("key_mode", "auto"), seq = encodeAsciiScancodes(text)
      let tMode = req == "scancode" ? (seq != nil ? "scancode" : "unicode") : (req == "paste" ? (fg ? "paste" : "unicode") : (req == "unicode" ? "unicode" : (isRemoteDesktopApp(pid: tPid, appName: tApp) ? (seq != nil && text.count <= 160 ? "scancode" : (fg ? "paste" : "unicode")) : "unicode")))
      if tMode == "scancode", let seq = seq {
        let prevIme = fg ? switchToAsciiIme() : nil
        if prevIme != nil { pause(0.015) }
        var shiftHeld = false
        defer {
          if shiftHeld, let su = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false) { su.flags = []; postEv(su, tPid, fg) }
          if let s = prevIme { _ = runOnMainSync { _ = TISSelectInputSource(s) } }
        }
        let stepUs: useconds_t = speed == "fast" ? 1000 : (speed == "slow" ? 12000 : 2000)
        for item in seq {
          if isAbortActive() { return abortResult() }
          if item.shift != shiftHeld {
            if let sev = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: item.shift) { sev.flags = item.shift ? [.maskShift] : []; postEv(sev, tPid, fg) }
            shiftHeld = item.shift; usleep(800)
          }
          let fl: CGEventFlags = shiftHeld ? [.maskShift] : []
          guard postKeyPair(item.keyCode, downFlags: fl, upFlags: fl, pid: tPid, fg: fg) else { return errRes("Keyboard CGEvent failed") }
          usleep(stepUs)
        }
        hudAct("type", "⌨️ 硬件键码输入", "\(tApp) · \(text.count) 字符", ctx: ctx)
        return okRes(["action": action, "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr, "typingMode": "scancode", "imeGuarded": prevIme != nil])
      }
      if tMode == "paste" {
        let pb = NSPasteboard.general, prevStr = pb.string(forType: .string)
        pb.clearContents(); pb.setString(text, forType: .string)
        defer { pause(0.18); pb.clearContents(); if let ps = prevStr { pb.setString(ps, forType: .string) } }
        let ch = parseKeyChord(args.str("paste_keys") ?? "cmd+v") ?? (flags: [.maskCommand], keyCode: 9)
        guard postKeyPair(ch.keyCode, downFlags: ch.flags, upFlags: [], pid: tPid, fg: fg, holdSec: 0.015) else { return errRes("Paste CGEvent failed") }
        hudAct("paste", "📋 瞬时粘贴输入", "\(tApp) · \(text.count) 字符", ctx: ctx)
        return okRes(["action": action, "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr, "typingMode": "paste"])
      }
      for var sl in utf16Chunks(text) {
        if isAbortActive() { return abortResult() }
        guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true), let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return errRes("Keyboard CGEvent failed") }
        (dn.flags, up.flags) = ([], [])
        sl.withUnsafeMutableBufferPointer { dn.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress); up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        postEv(dn, tPid, fg); postEv(up, tPid, fg)
      }
      hudAct("type", "⌨️ 后台输入", "\(tApp) · \(text.count) 字符", ctx: ctx)
      return okRes(["action": action, "pid": Int(tPid), "app": tApp, "length": text.count, "mode": modeStr, "typingMode": "unicode"])
    case "key":
      guard let keys = args.s("keys"), let ch = parseKeyChord(keys) else { return errRes("Invalid or missing keys") }
      guard postKeyPair(ch.keyCode, downFlags: ch.flags, upFlags: [], pid: tPid, fg: fg, holdSec: 0.015) else { return errRes("Keyboard CGEvent failed") }
      hudAct("hotkey", "⌨️ 后台按键", tApp, ctx: ctx)
      return okRes(["action": "key", "pid": Int(tPid), "app": tApp, "keys": keys, "mode": modeStr])
    default: return errRes("Unsupported bg_input action: \(action)")
    }
  }
}

let _axPerformTable: [String: (cf: String, hAct: String, hTitle: String)] = ["press": (kAXPressAction, "perform_action", "⚡ 后台点击控件"), "confirm": (kAXConfirmAction, "perform_action", "⚡ 后台确认控件"), "show_menu": (kAXShowMenuAction, "menu", "⚡ 后台展开菜单"), "raise": (kAXRaiseAction, "window", "🪟 后台前置窗口")]
func performAxAction(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  let action = args.low("action", "press"), execMode = readConfigCached(for: ctx).execMode, isPreview = (execMode == "guide" || execMode == "dry_run")
  let explicitPid = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid"))?.pid, lockPid = explicitPid ?? (ctx.axStore.target.pid > 0 ? ctx.axStore.target.pid : nil)
  func runBody() -> ToolRes {
    let el: AXUIElement
    if let ref = args.s("ref"), !ref.isEmpty {
      guard let found = ctx.axStore.get(ref, expectedPid: explicitPid) else { return errRes("Unknown or expired AX ref '\(ref)'. Call ax_tree first.") }
      el = found
    } else {
      guard let pi = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid")), let q = args.str("query"), !q.isEmpty else { return errRes("Provide 'ref' or ('app'/'pid' + 'query')") }
      guard let hit = findAxMatch(pid: pi.pid, windowTitle: args.s("window_title"), query: q, role: args.str("role")) else { return errRes("No matching AX element for '\(q)'") }
      el = hit.el
    }
    let at = fetchAx(el, kids: action == "press" || action == "confirm")
    if isPreview {
      let lbl = clipStr(at.title) ?? clipStr(at.desc) ?? (at.role.isEmpty ? action : at.role)
      let rect = at.frame.flatMap { f in f["x"].flatMap { x in f["y"].flatMap { y in f["w"].flatMap { w in f["h"].map { (Double(x), Double(y), Double(w), Double($0)) } } } } }
      return previewBlocked(mode: execMode, action: action, title: execMode == "guide" ? "👆 请手动操作：\(lbl)" : "🧪 预演 \(action)：\(lbl)", extra: dict(["elementTitle": lbl, "frame": at.frame]), rect: rect, ctx: ctx)
    }
    if (action == "press" || action == "confirm"), let b = gateAxEl(el, at, detail: "AX \(action)", action: action, allowLlm: ctx.env["MAC_CONTROL_ALLOW_LLM_CONFIRM"] == "1" && args.bool("confirmed"), ctx: ctx) { return b }
    markGuiActivity(); invalidateWindowListCache()
    let err: AXError, hAct: String, hTitle: String; var hDet: String? = nil
    if let spec = _axPerformTable[action] { (err, hAct, hTitle) = (AXUIElementPerformAction(el, spec.cf as CFString), spec.hAct, spec.hTitle) }
    else if action == "focus" { (err, hAct, hTitle) = (AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue), "perform_action", "⚡ 后台聚焦控件") }
    else if action == "set_value" {
      guard let v = args.s("value") else { return errRes("Missing 'value' for set_value") }
      (err, hAct, hTitle, hDet) = (AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, v as CFString), "set_value", "⚡ 后台设值", "\(v.count) 字符")
    } else { return errRes("Unsupported ax_action '\(action)'") }
    hudAct(hAct, hTitle, hDet, ctx: ctx)
    return err == .success ? okRes(["action": action, "role": at.role]) : errRes("AX action '\(action)' failed (\(err.rawValue))", ["action": action, "axError": Int(err.rawValue)])
  }
  return isPreview ? runBody() : withCoordination(ctx: ctx, scope: scope, pids: lockPid.map { [$0] } ?? []) { _ in runBody() }
}

func runAnnotateTool(_ args: Dict, ctx: ClientContext) -> ToolRes {
  if args.bool("clear") { return okRes(["clear": true, "delivered": emitHudEvent(["event": "annotate", "clear": true], ctx: ctx)]) }
  guard let x = args.dbl("x"), let y = args.dbl("y"), let w = args.dbl("width") ?? args.dbl("w"), let h = args.dbl("height") ?? args.dbl("h"), w > 0, h > 0 else { return errRes("Provide valid x, y, width, height (>0) or clear: true") }
  let rs = args.low("style", "box"), style = (rs == "circle" || rs == "pulse") ? rs : "box", dur = args.clampD("duration_sec", 0.5, 15, 4), lbl = clipStr(args.s("label"), limit: 80)
  let del = emitHudEvent(dict(["event": "annotate", "x": x, "y": y, "w": w, "h": h, "style": style, "duration": dur, "clear": false, "title": lbl]), ctx: ctx, ensureRunning: true, waitSocketMs: 120)
  return okRes(["clear": false, "delivered": del, "style": style, "durationSec": dur, "bounds": ["x": x, "y": y, "width": w, "height": h], "label": lbl])
}
func runLeaseTool(_ args: Dict, ctx: ClientContext) -> ToolRes {
  switch args.low("action") {
  case "list": return (true, gCoordinator.listLeases(callerClientId: ctx.clientId), nil)
  case "acquire":
    let rs = args.low("scope"), exWid = args.int("window_id"), exPid = args.i32("pid"), appN = args.str("app"), scope = !rs.isEmpty ? rs : (exWid != nil ? "window" : "app")
    guard ["app", "window", "foreground"].contains(scope) else { return errRes("Invalid lease scope '\(scope)'") }
    var pid: Int32 = 0, wid = exWid ?? 0, appName = appN ?? ""
    if scope != "foreground" {
      let w = resolveWindowRecord(appName: appN, windowId: exWid, pid: exPid), p = resolveRunningPid(appName: appN, explicitPid: exPid ?? w?.pid)
      (pid, wid, appName) = (p?.pid ?? w?.pid ?? 0, (wid == 0 && scope == "window") ? (w?.windowId ?? 0) : wid, p?.app ?? w?.app ?? appName)
      guard (scope == "app" && pid > 0) || (scope == "window" && wid > 0) else { return errRes("Target not found for \(scope) lease") }
    }
    return gCoordinator.acquireLease(clientId: ctx.clientId, scope: scope, pid: pid, windowId: wid, app: appName, ttlSec: args.dbl("ttl_sec") ?? 15.0, waitMs: args.clamp("wait_ms", 0, 30000, 5000), reason: args.str("reason"))
  case "renew":
    guard let lid = args.str("lease_id"), !lid.isEmpty else { return errRes("Missing lease_id") }
    return gCoordinator.renewLease(clientId: ctx.clientId, leaseId: lid, ttlSec: args.dbl("ttl_sec") ?? 15.0)
  case "release":
    let sc = args.low("scope"), pi = resolveRunningPid(appName: args.str("app"), explicitPid: args.i32("pid"))
    return gCoordinator.releaseLease(clientId: ctx.clientId, leaseId: args.str("lease_id"), scope: sc.isEmpty ? nil : sc, pid: pi?.pid ?? args.i32("pid"), windowId: args.int("window_id"))
  default: return errRes("Unsupported lease action '\(args.low("action"))'")
  }
}
func sampleFrame(_ t: CapTarget) -> FrameSample? {
  if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess(), !isStreamCooling(t.key, nowT()) {
    if let f = WarmStreamManager.shared.slot(for: t, create: true)?.ensureFrame(t, scale: 1.0, maxW: nil, allowStatic: true) {
      return samplePixelBuffer(f.pb, lw: f.lw, lh: f.lh, region: t.reg)
    }
    markStreamCooldown(t.key)
  }
  guard let raw = captureRawCGImage(t, format: "jpeg", scale: 1.0, allowStatic: true) else { return nil }
  let h = computeDHashAndBlank(cropResizeAndSom(raw.image, lw: raw.lw, lh: raw.lh, region: t.reg, maxW: nil).image).hash
  return FrameSample(dhash: h, exact: h, pw: raw.image.width, ph: raw.image.height)
}
func captureWaitBaseline(_ args: Dict) -> WaitBaseline? { let t = resolveTarget(args).target; return sampleFrame(t).map { (t.wid, t.disp, $0) } }
func runWaitForChangeStep(_ args: Dict, baseline: WaitBaseline? = nil) -> ToolRes {
  if isAbortActive() { return abortResult() }
  let toMs = args.clamp("timeout_ms", 100, 10000, 2500), stMs = args.clamp("settle_ms", 0, 2000, 150), poMs = args.clamp("poll_ms", 20, 500, 40), minH = args.clamp("min_hamming", 1, 32, 3)
  let allowMinor = args.int("min_hamming") == nil, target = resolveTarget(args).target
  guard let base = baseline.flatMap({ $0.wid == target.wid && $0.disp == target.disp ? $0.sample : nil }) ?? sampleFrame(target) else { return errRes("Unable to capture baseline frame") }
  var prev = base, saw = false, minor = false, settled = false, lastCh = nowT(), lastExact = lastCh
  let t0 = lastCh
  while (nowT() - t0) < Double(toMs) / 1000 {
    if isAbortActive() { return abortResult() }
    pause(Double(poMs) / 1000)
    guard let cur = sampleFrame(target) else { continue }
    let now = nowT()
    if cur.exact != prev.exact { lastExact = now }
    if !saw {
      if hamming(cur.dhash, base.dhash) >= minH { (saw, lastCh) = (true, now); if stMs == 0 { (prev, settled) = (cur, true); break } }
      else if allowMinor, cur.pw == base.pw && cur.ph == base.ph, cur.exact != base.exact, now - t0 >= 0.8, now - lastExact >= Double(stMs) / 1000 { (saw, minor, settled, prev) = (true, true, true, cur); break }
    } else if hamming(cur.dhash, prev.dhash) > 1 { lastCh = now }
    else if (now - lastCh) >= Double(stMs) / 1000 { (prev, settled) = (cur, true); break }
    prev = cur
  }
  return okRes(["changed": saw, "settled": settled, "timedOut": !settled, "waitedMs": msSince(t0), "settleMs": stMs, "frameHash": dHashHex(prev.dhash), "changeScale": saw ? (minor ? "minor" : "major") : nil])
}
func compactAxNodes(_ nodes: [Dict], verbose: Bool) -> [Dict] {
  verbose ? nodes : nodes.map { n in
    var o = n
    if (o["enabled"] as? Bool) == true { o["enabled"] = nil }
    if (o["focused"] as? Bool) == false { o["focused"] = nil }
    if o["cx"] != nil { o["frame"] = nil }
    if let a = o["actions"] as? [String] { let k = a.filter { $0 != "AXShowMenu" && $0 != "AXScrollToVisible" && !$0.contains("\n") }; o["actions"] = k.isEmpty ? nil : k }
    return o
  }
}
func screenTextLines(_ hits: [OcrHit]) -> [String] { hits.map { "\($0.text.count > 80 ? $0.text.prefix(80) + "…" : $0.text) @\($0.cx),\($0.cy)" } }
func observeFrontmost() -> ToolRes {
  if isAbortActive() { return abortResult() }
  guard let app = frontApp else { return errRes("No frontmost app") }
  let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [Dict] ?? [], screen = displayInfo(1)?.bounds ?? .zero
  let rects = raw.compactMap { w -> CGRect? in
    guard w.i32(kCGWindowOwnerPID as String) == app.processIdentifier, (w.dbl(kCGWindowAlpha as String) ?? 1) > 0, let b = w.dict(kCGWindowBounds as String) else { return nil }
    let r = CGRect(x: b.dbl("X") ?? 0, y: b.dbl("Y") ?? 0, width: b.dbl("Width") ?? 0, height: b.dbl("Height") ?? 0).intersection(screen)
    return r.width >= 40 && r.height >= 40 ? r : nil
  }
  let region = rects.first.map { f -> Dict in let u = rects.dropFirst().reduce(f) { $0.union($1) }; return ["x": Double(u.minX - screen.minX), "y": Double(u.minY - screen.minY), "width": Double(u.width), "height": Double(u.height)] }
  let args = dict(["max_width": 1440, "region": region]), target = resolveTarget(args).target, t0 = nowT()
  var last = sampleFrame(target)?.dhash, stable = false
  while !stable, nowT() - t0 < 0.55 { pause(0.045); let cur = sampleFrame(target)?.dhash; (stable, last) = (cur != nil && last != nil && hamming(cur!, last!) <= 1, cur) }
  guard let r = captureAndOcrTarget(args, preferWarm: true) else { return errRes("Unable to capture frontmost app") }
  return okRes(["app": app.localizedName ?? "", "settled": stable, "screenText": screenTextLines(r.hits), "elapsedMs": msSince(t0)])
}
func observeAfter(_ args: Dict, ctx: ClientContext) -> Dict? {
  let mode = readConfigCached(for: ctx).execMode
  guard mode != "guide", mode != "dry_run", !isAbortActive() else { return nil }
  let t = ctx.axStore.target, explicit = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid"))?.pid
  guard let pid = explicit ?? (t.pid > 0 ? t.pid : nil) else { return nil }
  let wt = args.s("window_title") ?? (pid == t.pid ? t.windowTitle : nil), maxN = args.clamp("observe_max_nodes", 1, 200, 60), useDiff = args.bool("observe_diff", true), t0 = nowT()
  var last = "", nodes: [Dict] = [], map: [String: AXUIElement] = [:], stable = false, pass = 0
  repeat {
    pause(pass == 0 ? 0.04 : 0.05)
    if isAbortActive() { break }
    pass += 1
    (nodes, map, _) = collectAxTree(pid: pid, windowTitle: wt, query: nil, maxDepth: 6, maxNodes: maxN, interactiveOnly: true, includeActions: false)
    if pass == 1 && nodes.isEmpty { stable = true; break }
    let sig = nodes.map { n in ["role", "title", "description", "value", "enabled", "focused", "cx", "cy"].map { n[$0].map { "\($0)" } ?? "" }.joined(separator: "\u{1}") }.joined(separator: "\u{2}")
    (stable, last) = (sig == last, sig)
  } while !stable && nowT() - t0 < 0.6
  ctx.axStore.replaceSnapshot(map, pid: pid, windowTitle: wt)
  let lines = formatAxLines(nodes), lowAx = matchAppHints(pid: pid, appName: nil, hints: _electronHints, includeCustom: false) || nodes.filter({ $0["title"] != nil || $0["description"] != nil || $0["value"] != nil }).count < 8
  let sText: [String]? = lowAx ? resolveWindowRecord(appName: nil, windowId: nil, pid: pid).flatMap { captureAndOcrTarget(["window_id": $0.windowId, "max_width": 1440], preferWarm: true) }.map { screenTextLines($0.hits) } : nil
  let obsKey = "\(pid):\(wt ?? "")"
  if useDiff {
    let d = ctx.axStore.diffAndUpdate(key: obsKey, lines: lines, screenText: sText)
    if d.isDiff {
      return dict(["pid": Int(pid), "count": nodes.count, "settled": stable, "diff": true, "addedLines": d.addL, "removedLines": d.remL, "unchangedLines": d.uncL, "addedText": d.addT, "removedText": d.remT, "unchangedText": d.addT != nil ? d.uncT : nil, "elapsedMs": msSince(t0)])
    }
  } else { ctx.axStore.seedObservation(key: obsKey, lines: lines, screenText: sText) }
  return dict(["pid": Int(pid), "count": nodes.count, "settled": stable, "lines": lines, "screenText": sText, "elapsedMs": msSince(t0)])
}
func pollUntil(timeoutMs: Int, pollMs: Int, checkAbort: Bool = true, _ probe: () -> ToolRes?) -> ToolRes? {
  let t0 = nowT()
  while true {
    if checkAbort && isAbortActive() { return abortResult() }
    if let hit = probe() { return hit }
    if (nowT() - t0) >= Double(timeoutMs) / 1000 { return nil }
    pause(Double(pollMs) / 1000)
  }
}
func runOpenAppStep(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  guard let app = args.str("app"), !app.isEmpty else { return errRes("Missing app") }
  let target = args.str("url") ?? args.str("path"), waitMs = args.clamp("wait_ms", 0, 8000, 1200), t0 = nowT(), mode = readConfigCached(for: ctx).execMode
  if mode == "guide" || mode == "dry_run" { return previewBlocked(mode: mode, action: "open_app", title: "", extra: ["app": app], rect: nil, ctx: ctx) }
  let needsFg = (mode != "background"), existingPid = resolveRunningPid(appName: app, explicitPid: nil)?.pid
  return withCoordination(ctx: ctx, scope: scope, pids: existingPid.map { [$0] } ?? [], fg: needsFg, restoreApp: false, restoreCursor: false) { _ in
    let oArgs = (mode == "background" ? ["-g"] : []) + ["-a", app] + (target.flatMap { $0.isEmpty ? nil : ["--", $0] } ?? [])
    guard let status = runProcess("/usr/bin/open", oArgs) else { return errRes("Failed to run /usr/bin/open", ["app": app]) }
    guard status == 0 else { return errRes("open -a '\(app)' exited \(status)", ["app": app, "exitCode": Int(status)]) }
    if needsFg { gCoordinator.recordAgentInput() }
    invalidateWindowListCache()
    var win = resolveWindowRecord(appName: app, windowId: nil, pid: nil)
    if waitMs > 0 && win == nil, let ab = pollUntil(timeoutMs: waitMs, pollMs: 60, { invalidateWindowListCache(); win = resolveWindowRecord(appName: app, windowId: nil, pid: nil); return win != nil ? okRes([:]) : nil }), !ab.ok { return ab }
    hudAct("app", "🪟 唤起应用", win?.app ?? app, ctx: ctx)
    return okRes(["app": win?.app ?? app, "waitedMs": msSince(t0), "windowId": win?.windowId, "pid": win.map { Int($0.pid) }, "windowTitle": win?.title, "bounds": win?.boundsDict])
  }
}
func runWaitForElementStep(_ args: Dict, ctx: ClientContext) -> ToolRes {
  guard let q = args.str("query"), !q.isEmpty else { return errRes("Missing query") }
  guard let pi = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid")) else { return errRes("Target app/pid not running") }
  let wt = args.s("window_title"), rf = args.str("role"), toMs = args.clamp("timeout_ms", 100, 10000, 3000), poMs = args.clamp("poll_ms", 40, 500, 80), t0 = nowT()
  return pollUntil(timeoutMs: toMs, pollMs: poMs) {
    guard let h = findAxMatch(pid: pi.pid, windowTitle: wt, query: q, role: rf, maxNodes: 30) else { return nil }
    ctx.axStore.replaceSnapshot(h.map, pid: pi.pid, windowTitle: wt)
    return okRes(["found": true, "ref": h.ref, "pid": Int(pi.pid), "app": pi.app, "role": h.node.s("role") ?? "", "waitedMs": msSince(t0), "title": h.node["title"], "cx": h.node["cx"], "cy": h.node["cy"], "frame": h.node["frame"]])
  } ?? errRes("Element '\(q)' not found within \(toMs)ms", ["found": false, "timedOut": true, "query": q, "waitedMs": msSince(t0)])
}
func captureAndOcrTarget(_ args: Dict, preferWarm: Bool = false, queryHint: String? = nil) -> (hits: [OcrHit], target: CapTarget, ocrMs: Int, backend: String, blank: Bool, dhash: UInt64)? {
  let rt = resolveTarget(args); guard !rt.missingWin else { return nil }
  let t = rt.target, ocrMw = args.int("max_width") ?? 1600
  guard let raw = captureRawCGImage(t, format: "jpeg", scale: 1.0, maxW: t.reg == nil ? ocrMw : nil, allowStatic: preferWarm, preferWarm: preferWarm) else { return nil }
  let crop = cropResizeAndSom(raw.image, lw: raw.lw, lh: raw.lh, region: t.reg, maxW: ocrMw), hb = computeDHashAndBlank(crop.image), exactHash = hb.blank ? nil : contentHashImage(crop.image)
  let ox = Double(t.origin.x) + Double(crop.regOrigin?["x"] ?? 0), oy = Double(t.origin.y) + Double(crop.regOrigin?["y"] ?? 0), tOcr = nowT(), maxItems = args.int("ocr_max") ?? 200
  var hits: [OcrHit] = []
  if !hb.blank {
    let asciiHint = queryHint.map { !$0.isEmpty && $0.utf8.allSatisfy { $0 < 128 } } ?? false
    let appFast = (queryHint == nil) && (args["ocr_fast"] == nil) && matchAppHints(pid: t.rec?.pid, appName: t.rec?.app ?? args.str("app"), hints: _asciiFastOcrHints, includeCustom: true, fallbackFront: true)
    let tryFast = args.bool("ocr_fast") || asciiHint || appFast
    hits = runVisionOcr(crop.image, lw: crop.lw, lh: crop.lh, ox: ox, oy: oy, fast: tryFast, maxItems: maxItems, preHash: exactHash)
    if tryFast, !args.bool("ocr_fast"), let qh = queryHint, matchOcrHit(hits, query: qh, exact: args.bool("exact") || !preferWarm) == nil {
      hits = runVisionOcr(crop.image, lw: crop.lw, lh: crop.lh, ox: ox, oy: oy, fast: false, maxItems: maxItems, preHash: exactHash)
    }
  }
  return (hits, t, msSince(tOcr), raw.backend, hb.blank, hb.hash)
}
func clickScreenPoint(_ args: Dict, x: Int, y: Int, action: String, target: CapTarget, ctx: ClientContext, scope: CoordScope) -> ToolRes {
  let safeAct = (action == "double_click" || action == "right_click") ? action : "click"
  let pid: Any? = args["pid"] ?? target.rec.map { Int($0.pid) } ?? (args["app"] == nil ? frontApp.map { Int($0.processIdentifier) } : nil)
  return performBgInput(dict(["action": safeAct, "x": Double(x), "y": Double(y), "coord_space": "screen", "app": args["app"], "pid": pid, "window_id": target.wid, "fallback_foreground": args["fallback_foreground"]]), ctx: ctx, scope: scope)
}
func clickOcrHit(_ hit: OcrHit, args: Dict, detail: String, target: CapTarget, ctx: ClientContext, scope: CoordScope) -> ToolRes {
  let act = args.low("action", "click"), safeAct = (act == "double_click" || act == "right_click") ? act : "click"
  if isDestructiveText(hit.text), let b = runConfirmGate(label: hit.text, detail: detail, action: safeAct, frame: hit.frame, allowLlmConfirm: false, ctx: ctx) { return b }
  return clickScreenPoint(args, x: hit.cx, y: hit.cy, action: safeAct, target: target, ctx: ctx, scope: scope)
}
func runWaitForTextStep(_ args: Dict) -> ToolRes {
  guard let q = args.str("query"), !q.isEmpty else { return errRes("Missing query") }
  let exact = args.bool("exact"), occ = args.int("occurrence") ?? 0, toMs = args.clamp("timeout_ms", 100, 10000, 3000), poMs = args.clamp("poll_ms", 80, 800, 150), t0 = nowT()
  return pollUntil(timeoutMs: toMs, pollMs: poMs) {
    guard let r = captureAndOcrTarget(args, preferWarm: true, queryHint: q), let hit = matchOcrHit(r.hits, query: q, exact: exact, occurrence: occ) else { return nil }
    return okRes(["found": true, "text": hit.text, "cx": hit.cx, "cy": hit.cy, "frame": hit.frame, "confidence": hit.confidence, "ocrMs": r.ocrMs, "waitedMs": msSince(t0)])
  } ?? errRes("Text '\(q)' not found within \(toMs)ms", ["found": false, "timedOut": true, "query": q, "waitedMs": msSince(t0)])
}
func runClickTextStep(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  guard let q = args.str("query"), !q.isEmpty else { return errRes("Missing query") }
  guard let res = captureAndOcrTarget(args, preferWarm: false, queryHint: q) else { return errRes("Unable to capture target") }
  if res.blank { return errRes("Captured frame is blank/occluded", ["blankFrame": true]) }
  guard let hit = matchOcrHit(res.hits, query: q, exact: args.bool("exact"), occurrence: args.int("occurrence") ?? 0) else {
    return errRes("Text '\(q)' not found via OCR (\(res.hits.count) boxes)", ["query": q, "ocrCount": res.hits.count, "ocrMs": res.ocrMs])
  }
  let act = args.low("action", "click"), r = clickOcrHit(hit, args: args, detail: "OCR \((act == "double_click" || act == "right_click") ? act : "click")", target: res.target, ctx: ctx, scope: scope)
  return (r.ok, merge(r.info, ["matchedText": hit.text, "cx": hit.cx, "cy": hit.cy, "frame": hit.frame, "ocrMs": res.ocrMs]), r.error)
}

func renderGrayPixels(_ img: CGImage, width: Int, height: Int, interp: CGInterpolationQuality = .medium) -> [UInt8]? {
  guard width > 0, height > 0 else { return nil }
  var buf = [UInt8](repeating: 0, count: width * height)
  let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
    guard let base = ptr.baseAddress, let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: gGraySpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
    ctx.interpolationQuality = interp; ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
  }
  return ok ? buf : nil
}
func matchTemplateGray(haystack h: [UInt8], hw: Int, hh: Int, needle n: [UInt8], nw: Int, nh: Int, minScore: Double = 0.85) -> (score: Double, x: Int, y: Int)? {
  guard nw >= 4, nh >= 4, hw >= nw, hh >= nh, h.count >= hw * hh, n.count >= nw * nh else { return nil }
  func precomputeNeedle() -> (cnt: Double, mean: Double, nVar: Double, uni: Bool, mx: Int, my: Int, cq: [Double], nq: [Double], qE: Double, remV: Double, r2V: Double) {
    let cnt = Double(nw * nh), mx = nw / 2, my = nh / 2
    var s: Int64 = 0, sq: Int64 = 0, qs: [Int64] = [0, 0, 0, 0]
    for ty in 0..<nh { for tx in 0..<nw { let v = Int64(n[ty * nw + tx]); (s, sq) = (s + v, sq + v * v); qs[(ty < my ? 0 : 2) + (tx < mx ? 0 : 1)] += v } }
    let mean = Double(s) / cnt, nVar = max(0.0, Double(sq) - Double(s) * mean)
    let cq = [Double(mx * my), Double((nw - mx) * my), Double(mx * (nh - my)), Double((nw - mx) * (nh - my))]
    let nq = (0..<4).map { Double(qs[$0]) - cq[$0] * mean }, qE = (0..<4).reduce(0.0) { $0 + nq[$1] * nq[$1] / cq[$1] }
    var p2V = 0.0
    for ty in 0..<min(2, nh) { for tx in 0..<nw { let d = Double(n[ty * nw + tx]) - mean; p2V += d * d } }
    return (cnt, mean, nVar, nVar < 1.0, mx, my, cq, nq, qE, max(0.0, nVar - qE), max(0.0, nVar - p2V))
  }
  let st = precomputeNeedle(), stride = hw + 1
  var sat = [Int64](repeating: 0, count: stride * (hh + 1)), satSq = [Int64](repeating: 0, count: stride * (hh + 1))
  h.withUnsafeBufferPointer { hp in
    for y in 0..<hh {
      var rs: Int64 = 0, rsq: Int64 = 0
      let hr = y * hw, up = y * stride, dst = (y + 1) * stride
      for x in 0..<hw { let v = Int64(hp[hr + x]); (rs, rsq) = (rs + v, rsq + v * v); (sat[dst + x + 1], satSq[dst + x + 1]) = (sat[up + x + 1] + rs, satSq[up + x + 1] + rsq) }
    }
  }
  var best: (score: Double, x: Int, y: Int)? = nil, thresh = minScore
  h.withUnsafeBufferPointer { hp in n.withUnsafeBufferPointer { np in sat.withUnsafeBufferPointer { sp in satSq.withUnsafeBufferPointer { sqp in
    @inline(__always) func box(_ t: UnsafeBufferPointer<Int64>, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Int64 { t[y1 * stride + x1] - t[y0 * stride + x1] - t[y1 * stride + x0] + t[y0 * stride + x0] }
    func evalSad(_ ox: Int, _ oy: Int) -> Double {
      var sad = 0
      for ty in 0..<nh { for tx in 0..<nw { sad += abs(Int(hp[(oy + ty) * hw + ox + tx]) - Int(np[ty * nw + tx])) } }
      return max(0.0, 1.0 - (Double(sad) / st.cnt) / 255.0)
    }
    func consider(_ sc: Double, _ ox: Int, _ oy: Int) { if sc >= thresh && (best == nil || sc > best!.score) { (best, thresh) = ((sc, ox, oy), max(thresh, sc)) } }
    for oy in 0...(hh - nh) {
      for ox in 0...(hw - nw) {
        let hSum = box(sp, ox, oy, ox + nw, oy + nh), hSq = box(sqp, ox, oy, ox + nw, oy + nh), hm = Double(hSum) / st.cnt, hvVar = Double(hSq) - Double(hSum) * hm
        if st.uni { if 1.0 - abs(hm - st.mean) / 255.0 + 1e-9 >= thresh { consider(evalSad(ox, oy), ox, oy) }; continue }
        if hvVar < 1.0 { if 0.5 >= thresh { consider(evalSad(ox, oy) * 0.5, ox, oy) }; continue }
        let denom = sqrt(st.nVar * hvVar)
        if st.qE > 0 {
          let mx = ox + st.mx, my = oy + st.my
          let hs = [box(sp, ox, oy, mx, my), box(sp, mx, oy, ox + nw, my), box(sp, ox, my, mx, oy + nh), box(sp, mx, my, ox + nw, oy + nh)]
          var qDot = 0.0, hQE = 0.0
          for q in 0..<4 { let d = Double(hs[q]) - st.cq[q] * hm; qDot += d * st.nq[q] / st.cq[q]; hQE += d * d / st.cq[q] }
          if (qDot + sqrt(max(0.0, hvVar - hQE) * st.remV)) / denom + 1e-9 < thresh { continue }
        }
        var dot: Int64 = 0, startRow = 0
        if nh >= 6 {
          var pDot = 0.0, pHV = 0.0
          for ty in 0..<2 {
            let hr = (oy + ty) * hw + ox, nr = ty * nw
            for tx in 0..<nw { let hv = Int64(hp[hr + tx]), nv = Int64(np[nr + tx]), dh = Double(hv) - hm; (dot, pHV, pDot) = (dot + hv * nv, pHV + dh * dh, pDot + dh * (Double(nv) - st.mean)) }
          }
          if (pDot + sqrt(max(0.0, hvVar - pHV) * st.r2V)) / denom + 1e-9 < thresh { continue }
          startRow = 2
        }
        for ty in startRow..<nh { let hr = (oy + ty) * hw + ox, nr = ty * nw; for tx in 0..<nw { dot += Int64(hp[hr + tx]) * Int64(np[nr + tx]) } }
        consider((Double(dot) - Double(hSum) * st.mean) / denom, ox, oy)
      }
    }
  } } } }
  return best
}
func isValidSafeAssetName(_ name: String) -> Bool {
  guard !name.isEmpty, name.count <= 64, !name.contains(".."), !name.contains("/"), !name.contains("\\"), let first = name.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else { return false }
  let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
  return name.unicodeScalars.allSatisfy { allowed.contains($0) }
}
func configSubdir(_ ctx: ClientContext, _ sub: String) -> String { "\((ctx.configFile as NSString).deletingLastPathComponent)/\(sub)" }
let _allowedImgExts: Set<String> = ["png", "jpg", "jpeg", "tiff", "bmp", "webp"]
func loadTemplateImage(_ rawSpec: String, ctx: ClientContext) -> (image: CGImage, path: String)? {
  let spec = rawSpec.trimmed
  guard !spec.isEmpty, !spec.contains(".."), !spec.hasPrefix("~") else { return nil }
  let tplDir = configSubdir(ctx, "templates"), resTpl = URL(fileURLWithPath: tplDir).resolvingSymlinksInPath().path, pfx = resTpl.hasSuffix("/") ? resTpl : resTpl + "/"
  let cand: String
  if isValidSafeAssetName(spec) {
    let ps = ["\(tplDir)/\(spec)", "\(tplDir)/\(spec).png", "\(tplDir)/\(spec).jpg"]
    cand = ps.first(where: { fm.fileExists(atPath: $0) }) ?? ps[2]
  } else if spec.hasPrefix("/") { cand = spec } else { return nil }
  let canon = URL(fileURLWithPath: cand).resolvingSymlinksInPath().path
  guard canon.hasPrefix(pfx), _allowedImgExts.contains((canon as NSString).pathExtension.lowercased()), fm.fileExists(atPath: canon),
        let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: canon) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
  return (img, canon)
}
func runClickTemplateStep(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  let mode = readConfigCached(for: ctx).execMode
  guard let spec = args.str("template"), !spec.isEmpty else { return errRes("Missing template") }
  guard let tpl = loadTemplateImage(spec, ctx: ctx) else {
    if mode == "dry_run" || mode == "guide" { return previewBlocked(mode: mode, action: "click_template", title: "🧪 预演 click_template：\(spec)", extra: ["template": spec], rect: nil, ctx: ctx) }
    return errRes("Template not found: \(spec)", ["template": spec])
  }
  let rt = resolveTarget(args, usePid: true); if rt.missingWin { return errRes("No window found") }
  let t = rt.target
  guard let raw = captureRawCGImage(t, format: "jpeg", scale: 1.0, allowStatic: true, preferWarm: true) else { return errRes("Unable to capture target") }
  let crop = cropResizeAndSom(raw.image, lw: raw.lw, lh: raw.lh, region: t.reg, maxW: nil), sc = max(1.0, args.dbl("template_scale") ?? 1.0), nw = max(4, ir(Double(tpl.image.width) / sc)), nh = max(4, ir(Double(tpl.image.height) / sc)), tM = nowT()
  guard let hG = renderGrayPixels(crop.image, width: crop.lw, height: crop.lh), let nG = renderGrayPixels(tpl.image, width: nw, height: nh) else { return errRes("Grayscale rasterization failed") }
  let minSc = args.clampD("min_score", 0.5, 0.99, 0.85)
  guard let hit = matchTemplateGray(haystack: hG, hw: crop.lw, hh: crop.lh, needle: nG, nw: nw, nh: nh, minScore: minSc) else {
    return errRes("Template '\(spec)' not found", ["matched": false, "template": spec, "matchMs": msSince(tM)])
  }
  let fx = ir(Double(t.origin.x) + Double(crop.regOrigin?["x"] ?? 0)) + hit.x, fy = ir(Double(t.origin.y) + Double(crop.regOrigin?["y"] ?? 0)) + hit.y
  let cx = fx + nw / 2, cy = fy + nh / 2, r = clickScreenPoint(args, x: cx, y: cy, action: args.low("action", "click"), target: t, ctx: ctx, scope: scope)
  return (r.ok, merge(r.info, ["matched": true, "template": spec, "score": round(hit.score * 1000) / 1000, "cx": cx, "cy": cy, "frame": ["x": fx, "y": fy, "w": nw, "h": nh], "matchMs": msSince(tM)]), r.error)
}
func runSmartClickStep(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  guard let q = args.str("query"), !q.isEmpty else { return errRes("Missing query") }
  let act = args.low("action", "click"), tryAx = (act == "click" || act == "press" || act == "confirm") && (args["app"] != nil || args["pid"] != nil || args["window_id"] != nil)
  if tryAx {
    let pid: Any? = args["pid"] ?? args.int("window_id").flatMap { resolveWindowRecord(appName: nil, windowId: $0, pid: nil).map { Int($0.pid) } }
    let axR = performAxAction(dict(["action": act == "confirm" ? "confirm" : "press", "query": q, "app": args["app"], "pid": pid, "window_title": args["window_title"], "role": args["role"]]), ctx: ctx, scope: scope)
    if axR.ok || (axR.info["aborted"] as? Bool) == true || (axR.info["needsConfirmation"] as? Bool) == true || (axR.info["guided"] as? Bool) == true || (axR.info["dryRun"] as? Bool) == true {
      return (axR.ok, merge(axR.info, ["strategy": "ax"]), axR.error)
    }
  }
  let ocrR = runClickTextStep(args, ctx: ctx, scope: scope)
  return (ocrR.ok, merge(ocrR.info, ["strategy": "ocr", "axFallback": tryAx ? true : nil]), ocrR.error)
}
func runScrollUntilStep(_ args: Dict, ctx: ClientContext, scope: CoordScope = CoordScope()) -> ToolRes {
  if isAbortActive() { return abortResult() }
  guard let q = args.str("query"), !q.isEmpty else { return errRes("Missing query") }
  let mode = readConfigCached(for: ctx).execMode, maxS = args.clamp("max_scrolls", 1, 20, 8)
  if mode == "guide" || mode == "dry_run" { return previewBlocked(mode: mode, action: "scroll_until", title: "🧪 预演 scroll_until：\(q)", extra: ["query": q, "maxScrolls": maxS], rect: nil, ctx: ctx) }
  let delayMs = args.clamp("delay_ms", 40, 1000, 140), dir = args.low("direction", "down"), mag = abs(args.int("delta") ?? 5), wantClick = args.bool("click"), exact = args.bool("exact")
  let dy = dir == "up" ? mag : (dir == "down" ? -mag : 0), dx = dir == "left" ? mag : (dir == "right" ? -mag : 0)
  let pi = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid")), wt = args.s("window_title"), role = args.str("role"), t0 = nowT(), target = resolveTarget(args).target
  var prevH: UInt64? = nil, streak = 0
  for idx in 0...maxS {
    if isAbortActive() { return abortResult() }
    if let p = pi, let h = findAxMatch(pid: p.pid, windowTitle: wt, query: q, role: role, maxNodes: 15) {
      ctx.axStore.replaceSnapshot(h.map, pid: p.pid, windowTitle: wt)
      let base = dict(["ok": true, "found": true, "strategy": "ax", "scrolls": idx, "ref": h.ref, "waitedMs": msSince(t0), "title": h.node["title"], "cx": h.node["cx"], "cy": h.node["cy"]])
      guard wantClick else { return (true, base, nil) }
      let cr = performAxAction(["ref": h.ref, "pid": Int(p.pid), "action": "press"], ctx: ctx, scope: scope)
      return (cr.ok, merge(base, ["clicked": cr.ok, "clickError": cr.error]), cr.error)
    }
    let ocr = captureAndOcrTarget(args, preferWarm: true, queryHint: q)
    if let ocr = ocr, let hit = matchOcrHit(ocr.hits, query: q, exact: exact, occurrence: args.int("occurrence") ?? 0) {
      let base: Dict = ["ok": true, "found": true, "strategy": "ocr", "scrolls": idx, "matchedText": hit.text, "cx": hit.cx, "cy": hit.cy, "frame": hit.frame, "waitedMs": msSince(t0)]
      guard wantClick else { return (true, base, nil) }
      let cr = clickOcrHit(hit, args: args, detail: "OCR scroll_until click", target: ocr.target, ctx: ctx, scope: scope)
      return (cr.ok, merge(base, ["clicked": cr.ok, "clickError": cr.error, "needsPhysicalConfirmation": cr.info["needsPhysicalConfirmation"], "needsConfirmation": cr.info["needsConfirmation"], "aborted": cr.info["aborted"], "deniedByUser": cr.info["deniedByUser"], "timedOut": cr.info["timedOut"]]), cr.error)
    }
    if idx == maxS { break }
    let curH = ocr?.dhash ?? sampleFrame(target)?.dhash
    if let ch = curH, let ph = prevH, hamming(ch, ph) == 0 {
      streak += 1
      if streak >= 2 { return errRes("Reached end of scroll without '\(q)'", ["found": false, "endOfScroll": true, "scrolls": idx, "query": q, "waitedMs": msSince(t0)]) }
    } else { streak = 0 }
    prevH = curH
    let sr = performBgInput(dict(["action": "scroll", "delta_y": dy, "delta_x": dx, "app": args["app"], "pid": args["pid"], "window_id": args["window_id"], "x": args["x"], "y": args["y"], "fallback_foreground": args["fallback_foreground"]]), ctx: ctx, scope: scope)
    if !sr.ok { return sr }
    pause(Double(delayMs) / 1000)
  }
  return errRes("Target '\(q)' not found after \(maxS) scrolls", ["found": false, "scrolls": maxS, "query": q, "waitedMs": msSince(t0)])
}
func interpolateParams(_ value: Any, params: Dict) -> Any {
  if params.isEmpty { return value }
  if let s = value as? String {
    var out = "", cur = s.startIndex
    while let open = s[cur...].range(of: "{{") {
      out += s[cur..<open.lowerBound]
      if let close = s[open.upperBound...].range(of: "}}") {
        let key = String(s[open.upperBound..<close.lowerBound])
        if !key.contains("{{"), let val = params[key] { (out, cur) = (out + "\(val)", close.upperBound); continue }
      }
      (out, cur) = (out + "{{", open.upperBound)
    }
    return out + s[cur...]
  }
  if let arr = value as? [Any] { return arr.map { interpolateParams($0, params: params) } }
  if let d = value as? Dict { return d.mapValues { interpolateParams($0, params: params) } }
  return value
}
func recipePath(_ name: String, _ ctx: ClientContext) -> String? { isValidSafeAssetName(name) ? "\(configSubdir(ctx, "recipes"))/\(name).json" : nil }
func flattenBatchSteps(_ steps: [Dict], depth: Int = 0) -> [Dict] {
  guard depth < 4 else { return [] }
  return steps.flatMap { s -> [Dict] in
    let sa = s.dict("args") ?? s
    return [s] + (s.dict("fallback").map { flattenBatchSteps([$0], depth: depth + 1) } ?? []) + (sa.arr("then").map { flattenBatchSteps($0, depth: depth + 1) } ?? []) + (sa.arr("else").map { flattenBatchSteps($0, depth: depth + 1) } ?? [])
  }
}

func runCaptureTool(_ args: Dict, ctx: ClientContext, preferWarm: Bool = false) -> (content: [Dict], isError: Bool) {
  let t0 = nowT(), rt = resolveTarget(args), t = rt.target, errOut: (String) -> ([Dict], Bool) = { ([["type": "text", "text": jsonString(["ok": false, "error": $0])]], true) }
  if rt.missingWin { return errOut("No window found for app '\(args.str("app") ?? "")'") }
  let fmt = (args.low("format", "jpeg") == "png") ? "png" : "jpeg", qual = args.dbl("quality") ?? 0.78, scale = args.dbl("scale") ?? 1.0
  let mw = args.int("max_width"), skipUnc = args.bool("skip_if_unchanged"), som = args.bool("som"), somMax = args.clamp("som_max_nodes", 5, 150, 60), saveP = args.str("save_path")
  let wantOcrOnly = args.bool("ocr_only"), wantText = !som && !wantOcrOnly && !args.bool("ocr") && args.bool("text", ctx.env["MAC_CONTROL_CAPTURE_TEXT"] != "0")
  let wantOcr = wantOcrOnly || wantText || args.bool("ocr"), ocrMax = args.clamp("ocr_max", 5, 250, wantText ? 200 : 80)
  guard let raw = captureRawCGImage(t, format: fmt, scale: scale, maxW: (t.reg == nil && (!wantOcr || wantOcrOnly)) ? (wantOcrOnly ? (mw ?? 1600) : mw) : nil, preferWarm: preferWarm) else { return errOut("Capture failed on all backends") }
  let crop = cropResizeAndSom(raw.image, lw: raw.lw, lh: raw.lh, region: t.reg, maxW: som ? nil : mw), hb = computeDHashAndBlank(crop.image)
  let regTag = crop.regOrigin.map { "\($0["x"] ?? 0),\($0["y"] ?? 0),\(crop.lw)x\(crop.lh)" } ?? "full", somPid = som ? (t.rec?.pid ?? frontApp?.processIdentifier) : nil
  let maySkip = skipUnc && (!som || ctx.axStore.matches(pid: somPid, windowTitle: t.rec?.title)), cropExact = contentHashImage(crop.image)
  let hSt = ctx.frameHashCache.check(key: "\(t.key):\(regTag):\(mw ?? 0):som=\(som ? 1 : 0)", hash: hb.hash, exact: cropExact, mayskip: maySkip)
  var meta = dict(["ok": true, "backend": raw.backend, "format": fmt, "logicalWidth": crop.lw, "logicalHeight": crop.lh, "frameHash": dHashHex(hb.hash), "changed": hSt.changed, "blankFrame": hb.blank ? true : nil, "hint": hb.blank ? "Captured frame is blank/occluded; bring window forward or capture display." : nil, "windowId": t.wid, "regionOrigin": crop.regOrigin, "pid": t.rec.map { Int($0.pid) }, "app": t.rec?.app, "bounds": t.rec?.boundsDict, "display": t.rec == nil ? t.disp : nil])
  func stamp(_ img: CGImage) { meta = merge(meta, ["pixelWidth": img.width, "pixelHeight": img.height, "scaleX": round(Double(img.width) / Double(crop.lw) * 1000) / 1000, "scaleY": round(Double(img.height) / Double(crop.lh) * 1000) / 1000]) }
  if maySkip && !hSt.changed {
    stamp(crop.image)
    meta = merge(meta, ["contentChanged": hSt.contentChanged ? true : nil, "hint": hSt.contentChanged ? "Small pixel changes; capture without skip_if_unchanged to see them." : nil, "skippedImage": true, "sizeBytes": 0, "elapsedMs": msSince(t0)])
    return ([["type": "text", "text": jsonString(meta)]], false)
  }
  var finalImg = crop.image, preEnc: Data? = nil
  let baseO = (wantOcr || som) ? t.origin : .zero, oxCap = Double(baseO.x) + Double(crop.regOrigin?["x"] ?? 0), oyCap = Double(baseO.y) + Double(crop.regOrigin?["y"] ?? 0)
  if wantOcr {
    let needRes = !som && !hb.blank && (crop.image.width > 1600 || (crop.image.width < 1600 && mw.map { raw.image.width > $0 } == true))
    let srcOcr = needRes ? cropResizeAndSom(raw.image, lw: raw.lw, lh: raw.lh, region: t.reg, maxW: 1600).image : crop.image
    let tOcr = nowT(), useFast = args["ocr_fast"] != nil ? args.bool("ocr_fast") : matchAppHints(pid: t.rec?.pid, appName: t.rec?.app ?? args.str("app"), hints: _asciiFastOcrHints, includeCustom: true, fallbackFront: true)
    let grp = (!wantOcrOnly && !som) ? DispatchGroup() : nil; var encOut: Data? = nil
    if let g = grp { g.enter(); DispatchQueue.global(qos: .userInitiated).async { encOut = encodeCGImage(finalImg, format: fmt, quality: qual); g.leave() } }
    let hits = hb.blank ? [] : runVisionOcr(srcOcr, lw: crop.lw, lh: crop.lh, ox: oxCap, oy: oyCap, fast: useFast, maxItems: ocrMax, preHash: needRes ? nil : cropExact)
    grp?.wait(); preEnc = encOut
    let ocrDicts: [Dict] = hits.map { ["text": $0.text, "cx": $0.cx, "cy": $0.cy, "frame": $0.frame, "confidence": $0.confidence] }
    meta = merge(meta, wantText ? ["ocrMs": msSince(tOcr), "screenText": screenTextLines(hits)] : ["ocrMs": msSince(tOcr), "ocr": true, "ocrCount": hits.count, "ocrElements": ocrDicts])
  }
  if som {
    if let pid = somPid, pid > 0 {
      let (axNodes, axMap, _) = collectAxTree(pid: pid, windowTitle: t.rec?.title, query: nil, maxDepth: 6, maxNodes: somMax, interactiveOnly: true, includeActions: false)
      ctx.axStore.replaceSnapshot(axMap, pid: pid, windowTitle: t.rec?.title)
      let proc = cropResizeAndSom(raw.image, lw: raw.lw, lh: raw.lh, region: t.reg, maxW: mw, somNodes: axNodes, origin: baseO)
      finalImg = proc.image; meta = merge(meta, ["som": true, "somCount": proc.drawn.count, "somElements": proc.drawn])
    } else { meta = merge(meta, ["som": true, "somCount": 0, "somElements": []]) }
  }
  stamp(finalImg)
  if wantOcrOnly { return ([["type": "text", "text": jsonString(merge(meta, ["ocrOnly": true, "skippedImage": true, "sizeBytes": 0, "elapsedMs": msSince(t0)]))]], false) }
  guard let enc = preEnc ?? encodeCGImage(finalImg, format: fmt, quality: qual) else { return errOut("CGImage encode failed") }
  if let sp = saveP, !sp.isEmpty {
    let exp = (sp as NSString).expandingTildeInPath
    do { try fm.createDirectory(atPath: (exp as NSString).deletingLastPathComponent, withIntermediateDirectories: true); try enc.write(to: URL(fileURLWithPath: exp)); chmod(exp, 0o600); meta["savedPath"] = sp }
    catch { meta["saveError"] = error.localizedDescription }
  }
  meta = merge(meta, ["sizeBytes": enc.count, "elapsedMs": msSince(t0)])
  emitHudEvent(["event": "capture_flash", "title": "📸 后台抓帧", "detail": t.rec?.app ?? "显示器 \(t.disp)", "status": "active", "quiet": true], ctx: ctx)
  return ([["type": "image", "data": enc.base64EncodedString(), "mimeType": fmt == "png" ? "image/png" : "image/jpeg"], ["type": "text", "text": jsonString(meta)]], false)
}
func buildStatusDict(_ ctx: ClientContext) -> Dict {
  var sck = false, warmCount = 0
  if #available(macOS 14.0, *) { (sck, warmCount) = (true, WarmStreamManager.shared.activeStreamCount) }
  let cfg = readConfigCached(for: ctx)
  return gCoordinator.metricsDict(clientId: ctx.clientId, extra: ["version": "2.3.0", "execMode": cfg.execMode, "actionSpeed": cfg.actionSpeed, "axTrusted": AXIsProcessTrusted(), "screenCaptureAccess": CGPreflightScreenCaptureAccess(), "screenCaptureKitAvailable": sck, "warmStreamActive": warmCount > 0, "warmStreamCount": warmCount, "skyLightAvailable": gSkyLightAvailable, "virtualDisplayAvailable": gVirtualDisplayAvailable, "aborted": isAbortActive(), "cachedAxNodes": ctx.axStore.count, "idleSeconds": round(humanIdleSeconds() * 100) / 100, "frontmostApp": frontApp?.localizedName ?? "", "brokerMode": gIsBrokerDaemon])
}
func executeTool(name: String, args: Dict, ctx: ClientContext) -> (content: [Dict], isError: Bool) {
  gCoordinator.touchActivity()
  let textRes: (Dict, Bool) -> ([Dict], Bool) = { ([["type": "text", "text": jsonString($0)]], $1) }
  let wrap: (ToolRes) -> ([Dict], Bool) = { textRes(merge($0.info, ["error": $0.error]), !$0.ok) }
  switch name {
  case "status": if args.bool("clear_abort") { clearAbortFlag() }; return textRes(buildStatusDict(ctx), false)
  case "lease": return wrap(runLeaseTool(args, ctx: ctx))
  case "windows":
    let t0 = nowT(), allRaw = listAppWindows(appFilter: args.s("app"), onScreenOnly: false, includeAll: true), kept = args.bool("include_all") ? allRaw : allRaw.filter { !isGhostWindow($0) }
    let list: [Dict] = ((kept.isEmpty && !(args.s("app") ?? "").isEmpty) ? allRaw : kept).map { ["windowId": $0.windowId, "pid": Int($0.pid), "app": $0.app, "title": $0.title, "bounds": $0.boundsDict, "layer": $0.layer, "isOnScreen": $0.isOnScreen] }
    return textRes(["ok": true, "count": list.count, "filteredOut": max(0, allRaw.count - list.count), "frontmostApp": frontApp?.localizedName ?? "", "elapsedMs": msSince(t0), "windows": list], false)
  case "capture": return runCaptureTool(args, ctx: ctx)
  case "ax_tree":
    let t0 = nowT()
    guard let pi = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid")) else { return textRes(["ok": false, "error": "Target app/pid not running"], true) }
    let wantLines = args.low("format", "json") == "lines", wt = args.s("window_title")
    let (nodes, map, manualAx) = collectAxTree(pid: pi.pid, windowTitle: wt, query: args.s("query"), maxDepth: args.clamp("max_depth", 1, 12, 6), maxNodes: args.clamp("max_nodes", 1, 500, 80), interactiveOnly: args.bool("interactive_only", true), includeActions: !wantLines)
    ctx.axStore.replaceSnapshot(map, pid: pi.pid, windowTitle: wt)
    let compactLines = formatAxLines(nodes)
    if args["query"] == nil { ctx.axStore.seedObservation(key: "\(pi.pid):\(wt ?? "")", lines: compactLines, screenText: nil) }
    let w = resolveWindowRecord(appName: pi.app, windowId: nil, pid: pi.pid)
    return textRes(dict(["ok": true, "pid": Int(pi.pid), "app": pi.app, "frontmostApp": frontApp?.localizedName ?? "", "manualAxEnabled": manualAx, "count": nodes.count, "elapsedMs": msSince(t0), "lines": wantLines ? compactLines : nil, "nodes": wantLines ? nil : compactAxNodes(nodes, verbose: args.bool("verbose")), "windowId": w?.windowId, "windowTitle": w?.title, "bounds": w?.boundsDict]), false)
  case "ax_action", "bg_input":
    let execMode = readConfigCached(for: ctx).execMode, needFg = (name == "bg_input" && args.bool("fallback_foreground"))
    let obsPid = resolveRunningPid(appName: args.s("app"), explicitPid: args.i32("pid"))?.pid ?? args.int("window_id").flatMap { resolveWindowRecord(appName: nil, windowId: $0, pid: nil)?.pid } ?? (ctx.axStore.target.pid > 0 ? ctx.axStore.target.pid : nil)
    let preLock = execMode != "guide" && execMode != "dry_run" && !(needFg && execMode == "background") && obsPid != nil
    return wrap(withCoordination(ctx: ctx, scope: CoordScope(), pids: preLock ? [obsPid!] : [], windowId: args.int("window_id"), fg: false) { sc in
      var r = name == "ax_action" ? performAxAction(args, ctx: ctx, scope: sc) : performBgInput(args, ctx: ctx, scope: sc)
      if r.ok, args.bool("observe", true), let tree = observeAfter(args, ctx: ctx) { r.info["tree"] = tree }
      return r
    })
  case "annotate": return wrap(runAnnotateTool(args, ctx: ctx))
  case "observe_front": return wrap(observeFrontmost())
  case "batch":
    let t0 = nowT(), recipeAct = args.low("recipe_action")
    if recipeAct == "list" {
      let dir = configSubdir(ctx, "recipes")
      let list: [Dict] = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.sorted().compactMap { fn in
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(fn)")), let o = parseJSONObject(d) else { return nil }
        return dict(["name": o.s("name") ?? String(fn.dropLast(5)), "stepCount": o.arr("steps")?.count ?? 0, "description": o.s("description")])
      }
      return textRes(["ok": true, "count": list.count, "recipes": list], false)
    }
    if recipeAct == "delete" {
      guard let rn = args.str("recipe"), let fp = recipePath(rn, ctx) else { return wrap(errRes("Invalid or missing recipe name")) }
      guard fm.fileExists(atPath: fp) else { return wrap(errRes("Recipe '\(rn)' not found")) }
      do { try fm.removeItem(atPath: fp); return wrap(okRes(["deletedRecipe": rn])) } catch { return wrap(errRes(error.localizedDescription)) }
    }
    if isAbortActive() { return wrap(abortResult()) }
    markGuiActivity(); invalidateWindowListCache()
    var steps = args.arr("steps") ?? [], recipeDoc: Dict? = nil
    let recipeName = args.str("recipe")
    if let saveName = args.str("save_recipe"), !saveName.isEmpty {
      guard let fp = recipePath(saveName, ctx), !steps.isEmpty else { return wrap(errRes("Invalid recipe name or empty steps")) }
      mkdir700(configSubdir(ctx, "recipes"))
      let doc = dict(["name": saveName, "steps": steps, "updatedAt": Int(Date().timeIntervalSince1970), "description": args.str("recipe_description").flatMap { $0.isEmpty ? nil : $0 }, "action_speed": args.str("action_speed").flatMap { $0.isEmpty ? nil : $0 }, "pause_on_mouse_move": args["pause_on_mouse_move"] as? Bool])
      do { try Data((jsonString(doc) + "\n").utf8).write(to: URL(fileURLWithPath: fp), options: .atomic); chmod(fp, 0o600) } catch { return wrap(errRes(error.localizedDescription)) }
      if args.bool("save_only") { return wrap(okRes(["savedRecipe": saveName, "stepCount": steps.count, "path": fp])) }
    }
    if let rn = recipeName, !rn.isEmpty, steps.isEmpty {
      guard let fp = recipePath(rn, ctx), let d = try? Data(contentsOf: URL(fileURLWithPath: fp)), let doc = parseJSONObject(d), let rSteps = doc.arr("steps") else {
        return wrap(errRes("Recipe '\(rn)' not found", ["recipe": rn]))
      }
      (recipeDoc, steps) = (doc, (interpolateParams(rSteps, params: args.dict("params") ?? [:]) as? [Dict]) ?? rSteps)
    }
    let allSteps = flattenBatchSteps(steps), stopOnErr = args.bool("stop_on_error", true), cfg = readConfigCached(for: ctx), execMode = cfg.execMode, isPreview = (execMode == "guide" || execMode == "dry_run")
    let reqSp = args.low("action_speed").isEmpty ? (recipeDoc?.low("action_speed") ?? "") : args.low("action_speed")
    let speed = _validActionSpeeds.contains(reqSp) ? reqSp : cfg.actionSpeed, paceSec = speed == "fast" ? 0.0 : (speed == "slow" ? 0.35 : 0.02)
    let fgTools: Set<String> = ["bg_input", "click_text", "smart_click", "scroll_until", "click_template"], actTools: Set<String> = ["ax_action", "bg_input", "click_text", "smart_click", "scroll_until", "click_template", "open_app"]
    let batchNeedsFg = !isPreview && execMode != "background" && allSteps.contains { let tl = $0.low("tool"), sa = $0.dict("args") ?? $0; return (fgTools.contains(tl) && sa.bool("fallback_foreground")) || tl == "open_app" }
    let batchHasOpenApp = allSteps.contains { $0.low("tool") == "open_app" }
    let batchPids: [Int32] = isPreview ? [] : Array(Set(allSteps.compactMap { s -> Int32? in
      let tl = s.low("tool"), sa = s.dict("args") ?? s
      guard actTools.contains(tl) else { return nil }
      return resolveRunningPid(appName: sa.s("app"), explicitPid: sa.i32("pid"))?.pid ?? sa.int("window_id").flatMap { resolveWindowRecord(appName: nil, windowId: $0, pid: nil)?.pid } ?? (tl == "ax_action" && sa.str("ref") != nil && ctx.axStore.target.pid > 0 ? ctx.axStore.target.pid : nil)
    })).sorted()
    var finalContent: [Dict] = [], finalIsErr = false
    let coordRes = withCoordination(ctx: ctx, scope: CoordScope(), pids: batchPids, fg: batchNeedsFg, restoreApp: !batchHasOpenApp, restoreCursor: !batchHasOpenApp) { batchScope in
      let pauseOnMove = (args["pause_on_mouse_move"] as? Bool) ?? (recipeDoc?["pause_on_mouse_move"] as? Bool) ?? allSteps.contains { ($0.dict("args") ?? $0).bool("fallback_foreground") }
      var expCur = CGEvent(source: nil)?.location, paused = false, aborted = false, sawWait = false, baseline: WaitBaseline? = nil, observeArgs = args, firstFailStep: Int? = nil
      func runSingleStep(_ step: Dict, nextStep: Dict?, depth: Int) -> ToolRes {
        let tool = step.low("tool"), sa = step.dict("args") ?? step
        if tool == "sleep" { let ms = sa.clamp("ms", 0, 5000, 100); pause(Double(ms) / 1000); return (true, ["ms": ms], nil) }
        if tool == "wait_for_change" || tool == "wait_for_text" || tool == "scroll_until" { sawWait = true }
        for k in ["app", "pid", "window_title"] where sa[k] != nil && tool != "annotate" { if k != "window_title" { (observeArgs["app"], observeArgs["pid"]) = (sa["app"], sa["pid"]) }; observeArgs[k] = sa[k] }
        if actTools.contains(tool), let ns = nextStep, ns.low("tool") == "wait_for_change" { baseline = captureWaitBaseline(ns.dict("args") ?? ns) }
        let r: ToolRes
        switch tool {
        case "ax_action": r = performAxAction(sa, ctx: ctx, scope: batchScope)
        case "bg_input": r = performBgInput(sa, ctx: ctx, scope: batchScope)
        case "wait_for_change": r = runWaitForChangeStep(sa, baseline: baseline); baseline = nil
        case "annotate": r = runAnnotateTool(sa, ctx: ctx)
        case "open_app": r = runOpenAppStep(sa, ctx: ctx, scope: batchScope)
        case "wait_for_element": r = runWaitForElementStep(sa, ctx: ctx)
        case "wait_for_text": r = runWaitForTextStep(sa)
        case "click_text": r = runClickTextStep(sa, ctx: ctx, scope: batchScope)
        case "smart_click": r = runSmartClickStep(sa, ctx: ctx, scope: batchScope)
        case "scroll_until": r = runScrollUntilStep(sa, ctx: ctx, scope: batchScope)
        case "click_template": r = runClickTemplateStep(sa, ctx: ctx, scope: batchScope)
        case "if_element", "if_text":
          guard depth < 3 else { return errRes("Max conditional nesting depth (3) exceeded") }
          let q = sa.str("query") ?? ""; var matched = false
          if !q.isEmpty {
            if tool == "if_element", let pi = resolveRunningPid(appName: sa.s("app"), explicitPid: sa.i32("pid")), let h = findAxMatch(pid: pi.pid, windowTitle: sa.s("window_title"), query: q, role: sa.str("role")) {
              matched = true; ctx.axStore.replaceSnapshot(h.map, pid: pi.pid, windowTitle: sa.s("window_title"))
            } else if tool == "if_text", let res = captureAndOcrTarget(sa, preferWarm: true, queryHint: q) { matched = matchOcrHit(res.hits, query: q, exact: sa.bool("exact")) != nil }
          }
          let branch = matched ? "then" : (sa.arr("else") != nil ? "else" : "none"), sub = runStepList((matched ? sa.arr("then") : sa.arr("else")) ?? [], depth: depth + 1)
          r = (!sub.failed, dict(["ok": !sub.failed, "matched": matched, "branch": branch, "subResults": sub.results, "aborted": sub.aborted ? true : nil]), sub.failed ? "Conditional branch '\(branch)' failed" : nil)
        default: r = errRes("Unsupported batch step '\(tool)'")
        }
        if pauseOnMove && fgTools.contains(tool) && sa.bool("fallback_foreground") { expCur = CGEvent(source: nil)?.location }
        return r
      }
      func runStepList(_ list: [Dict], depth: Int) -> (results: [Dict], failed: Bool, aborted: Bool) {
        var resList: [Dict] = [], localFail = false, localAbort = false
        for (idx, step) in list.enumerated() {
          if isAbortActive() { (localFail, localAbort, aborted) = (true, true, true); resList.append(["step": idx, "tool": "abort_guard", "ok": false, "aborted": true, "error": "Aborted"]); break }
          if pauseOnMove, (depth > 0 || idx > 0), let exp = expCur, let cur = CGEvent(source: nil)?.location, hypot(cur.x - exp.x, cur.y - exp.y) > 25 {
            (localFail, paused) = (true, true); hudAct("yield", "✋ 检测到鼠标接管，已暂停", status: "warning", quiet: false, ctx: ctx)
            resList.append(["step": idx, "tool": "takeover_guard", "ok": false, "pausedByHuman": true, "error": "Paused: mouse moved"]); break
          }
          let tool = step.low("tool"), nextSt = (idx + 1 < list.count) ? list[idx + 1] : nil
          if idx > 0 && paceSec > 0 && actTools.contains(tool) { pause(paceSec) }
          var r = runSingleStep(step, nextStep: nextSt, depth: depth), e = merge(r.info, ["step": idx, "tool": tool, "ok": r.ok, "error": r.error])
          if !r.ok && (r.info["aborted"] as? Bool) != true && (r.info["needsConfirmation"] as? Bool) != true && r.info["blockedByMode"] == nil && !paused, let fb = step.dict("fallback") {
            let pErr = r.error ?? "Primary failed", fr = runSingleStep(fb, nextStep: nextSt, depth: depth + 1)
            (r, e) = (fr, merge(fr.info, ["step": idx, "tool": tool, "ok": fr.ok, "usedFallback": true, "fallbackTool": fb.low("tool"), "primaryError": pErr, "error": fr.error]))
          }
          if (r.info["aborted"] as? Bool) == true { (aborted, localAbort) = (true, true) }
          if !r.ok && step.bool("optional") && !aborted && !paused { resList.append(merge(e, ["skippedOptional": true, "ok": true])); continue }
          resList.append(e)
          if !r.ok { localFail = true; if depth == 0 && firstFailStep == nil { firstFailStep = idx }; if stopOnErr || aborted || paused { break } }
        }
        return (resList, localFail, localAbort)
      }
      let execOut = runStepList(steps, depth: 0), results = execOut.results, anyFail = execOut.failed
      var content: [Dict] = [], capSum: Dict? = nil
      if !paused && !aborted, let capCfg = args.dict("capture_after") {
        let dMs = capCfg.clamp("delay_ms", 0, 3000, ((results.last?["settled"] as? Bool) == true || (results.last?["found"] as? Bool) == true) ? 0 : 150)
        if dMs > 0 { pause(Double(dMs) / 1000) }
        for item in runCaptureTool(capCfg, ctx: ctx, preferWarm: sawWait).content {
          if item.s("type") == "image" { content.append(item) }
          else if let txt = item.s("text"), let d = txt.data(using: .utf8), let o = parseJSONObject(d) { capSum = o }
        }
      }
      let acted = allSteps.contains { actTools.contains($0.low("tool")) }
      let tree = ((args.bool("observe", acted && capSum == nil) || (anyFail && recipeName != nil && !isPreview)) && !paused && !aborted) ? observeAfter(observeArgs, ctx: ctx) : nil
      let sum = dict(["ok": !anyFail, "actionSpeed": speed, "completedSteps": results.count, "totalSteps": steps.count, "elapsedMs": msSince(t0), "results": results, "recipe": (recipeName?.isEmpty == false) ? recipeName : nil, "failedStep": firstFailStep, "pausedByHuman": paused ? true : nil, "aborted": aborted ? true : nil, "capture": capSum, "tree": tree])
      content.append(["type": "text", "text": jsonString(sum)]); (finalContent, finalIsErr) = (content, anyFail); return (true, [:], nil)
    }
    return coordRes.ok ? (finalContent, finalIsErr) : wrap(coordRes)
  default: return textRes(["ok": false, "error": "Unknown tool: \(name)"], true)
  }
}

func sp(_ t: String, _ en: [String]? = nil, _ x: Dict = [:]) -> Dict {
  let tm = ["s": "string", "i": "integer", "n": "number", "b": "boolean", "o": "object", "a": "array"]
  return merge(dict(["type": tm[t] ?? t, "enum": en]), x)
}
func toolSchema(_ name: String, _ desc: String, _ props: Dict, _ req: [String] = []) -> Dict {
  ["name": name, "description": desc, "inputSchema": dict(["type": "object", "properties": props, "required": req.isEmpty ? nil : req])]
}
let _toolSchemas: [Dict] = [
  toolSchema("windows", "CGWindowList query returning window IDs, PIDs, apps, titles, bounds.", ["app": sp("s"), "include_all": sp("b")]),
  toolSchema("capture", "Capture window/display; includes screenText by default.", [
    "app": sp("s"), "window_id": sp("i"), "display": sp("i"), "format": sp("s", ["jpeg", "png"]), "quality": sp("n"), "scale": sp("n"),
    "region": sp("o", nil, ["properties": ["x": sp("n"), "y": sp("n"), "width": sp("n"), "height": sp("n")]]),
    "max_width": sp("i"), "skip_if_unchanged": sp("b"), "som": sp("b"), "som_max_nodes": sp("i"),
    "text": sp("b"), "ocr": sp("b"), "ocr_only": sp("b"), "ocr_fast": sp("b"), "ocr_max": sp("i"), "save_path": sp("s"),
  ]),
  toolSchema("ax_tree", "Inspect sparse AXUIElement tree without stealing focus.", [
    "app": sp("s"), "pid": sp("i"), "window_title": sp("s"), "query": sp("s"), "max_depth": sp("i"),
    "max_nodes": sp("i"), "interactive_only": sp("b"), "verbose": sp("b"), "format": sp("s", ["json", "lines"]),
  ]),
  toolSchema("ax_action", "Zero-focus AXUIElement action with Confirm Gate.", [
    "ref": sp("s"), "app": sp("s"), "pid": sp("i"), "window_title": sp("s"), "query": sp("s"), "role": sp("s"),
    "action": sp("s", ["press", "set_value", "confirm", "show_menu", "focus", "raise"]),
    "value": sp("s"), "confirmed": sp("b"), "observe": sp("b"), "observe_diff": sp("b"),
  ], ["action"]),
  toolSchema("bg_input", "Route clicks, scrolls, typing, or key chords to background PID.", [
    "app": sp("s"), "pid": sp("i"), "window_id": sp("i"), "action": sp("s", ["click", "double_click", "right_click", "scroll", "type", "key"]),
    "x": sp("n"), "y": sp("n"), "coord_space": sp("s", ["screen", "window"]), "text": sp("s"),
    "key_mode": sp("s", ["auto", "scancode", "paste", "unicode"]), "keys": sp("s"), "delta_y": sp("i"), "delta_x": sp("i"),
    "fallback_foreground": sp("b"), "observe": sp("b"), "observe_diff": sp("b"),
  ], ["action"]),
  toolSchema("batch", "Run Mini-DSL sequence or recipe in 1 round-trip.", [
    "steps": sp("a", nil, ["items": ["type": "object", "required": ["tool"], "properties": [
      "tool": sp("s", ["open_app", "wait_for_element", "wait_for_text", "wait_for_change", "click_text", "smart_click", "scroll_until", "if_element", "if_text", "click_template", "ax_action", "bg_input", "annotate", "sleep"]),
      "args": sp("o"), "optional": sp("b"), "fallback": sp("o"),
    ]]]),
    "recipe": sp("s"), "params": sp("o"), "save_recipe": sp("s"), "save_only": sp("b"), "recipe_description": sp("s"),
    "recipe_action": sp("s", ["list", "delete"]), "stop_on_error": sp("b"), "pause_on_mouse_move": sp("b"),
    "action_speed": sp("s", ["slow", "balanced", "fast"]), "capture_after": sp("o"), "observe": sp("b"), "observe_diff": sp("b"),
  ]),
  toolSchema("annotate", "Draw non-intrusive HUD highlight without clicking.", [
    "x": sp("n"), "y": sp("n"), "width": sp("n"), "height": sp("n"), "label": sp("s"),
    "style": sp("s", ["box", "circle", "pulse"]), "duration_sec": sp("n"), "clear": sp("b"),
  ]),
  toolSchema("lease", "L3 exclusive lease on app, window, or foreground.", [
    "action": sp("s", ["acquire", "renew", "release", "list"]), "scope": sp("s", ["app", "window", "foreground"]),
    "app": sp("s"), "pid": sp("i"), "window_id": sp("i"), "ttl_sec": sp("n"), "wait_ms": sp("i"), "lease_id": sp("s"), "reason": sp("s"),
  ], ["action"]),
  toolSchema("status", "Inspect capabilities, permissions, warm streams, broker concurrency, abort flag, and cached AX nodes.", ["clear_abort": sp("b")]),
]

enum WireStyle { case ndjson, contentLength }
let gSepCRLF = Data([13, 10, 13, 10]), gSepLF = Data([10, 10]), gMaxFrameBytes = 64 * 1024 * 1024, gMaxHeaderBytes = 16384
final class StdioFramer {
  private let fd: Int32
  private var buf = Data(), pos = 0, scanPos = 0, pendingBody: (start: Int, end: Int)? = nil, chunk = [UInt8](repeating: 0, count: 65536)
  init(fd: Int32 = STDIN_FILENO) { self.fd = fd }
  private func compact() {
    if pos >= buf.count { buf.removeAll(keepingCapacity: true); (pos, scanPos) = (0, 0) }
    else if pos > 65536 { buf.removeSubrange(0..<pos); (scanPos, pos) = (max(0, scanPos - pos), 0) }
  }
  private func pop(_ r: Range<Int>, advance: Int) -> Data {
    let out = buf.subdata(in: r); (pos, scanPos, pendingBody) = (advance, advance, nil); compact(); return out
  }
  private func readChunk() -> Int {
    var n: Int; repeat { n = Darwin.read(fd, &chunk, chunk.count) } while n < 0 && errno == EINTR
    if n > 0 { buf.append(chunk, count: n) }
    return n
  }
  func readLineData() -> Data? {
    while true {
      if let nl = buf[scanPos...].firstIndex(of: 10) {
        let line = pop(pos..<nl, advance: nl + 1)
        if !line.isEmpty { return line }
        continue
      }
      scanPos = buf.count
      if buf.count - pos > gMaxFrameBytes { return nil }
      if readChunk() <= 0 {
        guard pos < buf.count else { return nil }
        let rem = Data(buf[pos...]); buf.removeAll(); (pos, scanPos) = (0, 0); return rem.isEmpty ? nil : rem
      }
    }
  }
  private func isHeaderLine(_ slice: Data) -> Bool {
    var saw = false
    for b in slice {
      if b == 58 { return saw }
      if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 45 { saw = true } else { return false }
    }
    return false
  }
  func readNextMessage() -> (data: Data, style: WireStyle)? {
    while true {
      if let msg = tryPopFrame() { return msg }
      if readChunk() <= 0 {
        guard pos < buf.count else { return nil }
        let rem = buf[pos...].drop(while: { $0 == 10 || $0 == 13 || $0 == 32 || $0 == 9 })
        buf.removeAll(); (pos, scanPos) = (0, 0); return rem.isEmpty ? nil : (Data(rem), .ndjson)
      }
    }
  }
  private func tryPopFrame() -> (Data, WireStyle)? {
    if let p = pendingBody { return buf.count >= p.end ? (pop(p.start..<p.end, advance: p.end), .contentLength) : nil }
    while pos < buf.count && (buf[pos] == 10 || buf[pos] == 13) { pos += 1 }
    if scanPos < pos { scanPos = pos }
    guard let nl = buf[scanPos...].firstIndex(of: 10) else { scanPos = buf.count; return nil }
    if isHeaderLine(buf[pos..<nl]) {
      let lim = min(buf.count, pos + gMaxHeaderBytes + 4), rC = buf.range(of: gSepCRLF, in: pos..<lim), rL = buf.range(of: gSepLF, in: pos..<lim)
      guard let s = (rC != nil && rL != nil) ? (rC!.lowerBound <= rL!.lowerBound ? rC : rL) : (rC ?? rL) else {
        if buf.count - pos > gMaxHeaderBytes { buf.removeAll(); (pos, scanPos) = (0, 0) }
        return nil
      }
      var clen = -1
      for line in (String(data: buf[pos..<s.lowerBound], encoding: .utf8) ?? "").components(separatedBy: .newlines) where line.lowercased().hasPrefix("content-length:") {
        clen = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? -1
      }
      if clen < 0 || clen > gMaxFrameBytes { (pos, scanPos) = (s.upperBound, s.upperBound); compact(); return tryPopFrame() }
      let end = s.upperBound + clen
      if buf.count >= end { return (pop(s.upperBound..<end, advance: end), .contentLength) }
      pendingBody = (s.upperBound, end); return nil
    }
    let line = pop(pos..<nl, advance: nl + 1).drop(while: { $0 == 32 || $0 == 9 || $0 == 13 })
    return line.isEmpty ? tryPopFrame() : (Data(line), .ndjson)
  }
}
@discardableResult
func writeAllFd(_ fd: Int32, _ data: Data) -> Bool {
  data.withUnsafeBytes { ptr in
    guard let base = ptr.baseAddress else { return true }
    var w = 0
    while w < data.count {
      let n = Darwin.write(fd, base.advanced(by: w), data.count - w)
      if n < 0 { if errno == EINTR { continue }; return false }
      if n == 0 { return false }
      w += n
    }
    return true
  }
}
@discardableResult
func writeFrame(_ body: Data, style: WireStyle, fd: Int32 = STDOUT_FILENO) -> Bool {
  style == .contentLength ? (writeAllFd(fd, Data("Content-Length: \(body.count)\r\n\r\n".utf8)) && writeAllFd(fd, body)) : (writeAllFd(fd, body) && writeAllFd(fd, Data([10])))
}
@discardableResult
func writeMessage(_ obj: Dict, style: WireStyle, fd: Int32 = STDOUT_FILENO) -> Bool {
  (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])).map { writeFrame($0, style: style, fd: fd) } ?? false
}
func buildRpcResponse(_ msg: Dict, ctx: ClientContext, shutdownHook: (() -> Void)? = nil) -> Dict? {
  let method = msg.s("method") ?? ""
  guard let idVal = msg["id"], !(idVal is NSNull) else { return nil }
  let params = msg.dict("params") ?? [:], ok: (Dict) -> Dict = { ["jsonrpc": "2.0", "id": idVal, "result": $0] }
  switch method {
  case "initialize":
    if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() { Task.detached(priority: .utility) { _ = try? await SCFilters.build(CapTarget(rec: nil, wid: nil, disp: 1, reg: nil), scale: 1.0) } }
    return ok(["protocolVersion": params.s("protocolVersion") ?? "2024-11-05", "capabilities": ["tools": [:]], "serverInfo": ["name": "mac-control-native", "version": "2.3.0"], "instructions": "Batch steps together; replies include UI state. Broker coordinates multi-agent L0/L1/L2/L3 access."])
  case "ping": return ok([:])
  case "tools/list": return ok(["tools": _toolSchemas])
  case "tools/call":
    let r = executeTool(name: params.str("name") ?? "", args: params.dict("arguments") ?? [:], ctx: ctx)
    return ok(["content": r.content, "isError": r.isError])
  case "broker/status": return ok(gCoordinator.metricsDict(clientId: ctx.clientId, extra: ["binSig": gBinarySignature]))
  case "broker/record_input": gCoordinator.recordAgentInput(); return ok(["ok": true])
  case "broker/fg_acquire":
    let waitMs = params.clamp("wait_ms", 0, 30000, ctx.lockTimeoutMs)
    if let b = gCoordinator.waitForNoConflictingLease(clientId: ctx.clientId, needsForeground: true, pids: [], windowId: nil, waitMs: waitMs) { return ok(merge(b.info, ["error": b.error])) }
    let fg = gCoordinator.acquireForeground(clientId: ctx.clientId, ctx: ctx, restoreApp: params.bool("restore_app"), restoreCursor: params.bool("restore_cursor"), waitMs: waitMs, skipYield: params.bool("skip_yield"))
    if let err = fg.error { return ok(merge(err.info, ["error": err.error])) }
    gCoordinator.mutating(ctx.clientId, 1)
    return ok(["ok": true, "token": fg.token ?? "", "handedOff": fg.handedOff])
  case "broker/fg_release":
    let rel = gCoordinator.releaseForeground(clientId: ctx.clientId, token: params.str("token"), restoreOnEmpty: params.bool("restore_on_empty"))
    if rel { gCoordinator.mutating(ctx.clientId, -1) }
    return ok(["ok": true, "released": rel])
  case "broker/shutdown":
    let m = gCoordinator.brokerMetrics()
    if params.bool("force") || (m.clients <= 1 && m.leases == 0 && m.mutOps == 0 && !m.activeFg) {
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) { shutdownHook?() }
      return ok(["ok": true, "stopping": true])
    }
    return ok(["ok": false, "stopping": false, "connectedClients": m.clients, "activeLeases": m.leases, "activeMutatingOps": m.mutOps, "activeForeground": m.activeFg])
  default: return ["jsonrpc": "2.0", "id": idVal, "error": ["code": -32601, "message": "Method not found: \(method)"]]
  }
}

func idKey(_ idVal: Any?) -> String? {
  guard let v = idVal, !(v is NSNull) else { return nil }
  return (v as? String).map { "s:\($0)" } ?? (v as? NSNumber).map { "n:\($0.stringValue)" }
}
func fastExtractReplyIdKey(_ data: Data) -> String? {
  guard data.count > 8192, data.startIndex == 0, data.first == 123, data.last == 125 else { return nil }
  return data.withUnsafeBytes { raw -> String? in
    guard let base = raw.baseAddress else { return nil }
    let p = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: raw.count), n = p.count
    @inline(__always) func skipWS(_ i: inout Int) { while i < n && (p[i] == 32 || p[i] == 9 || p[i] == 10 || p[i] == 13) { i += 1 } }
    @inline(__always) func scanStr(_ i: inout Int) -> (start: Int, end: Int, esc: Bool)? {
      let s = i; i += 1; var esc = false
      while i < n {
        if p[i] == 34 { let e = i; i += 1; return (s, e, esc) }
        if p[i] == 92 { (esc, i) = (true, i + 2); continue }
        i += 1
      }
      return nil
    }
    func skipVal(_ i: inout Int) -> Bool {
      guard i < n else { return false }
      if p[i] == 34 { return scanStr(&i) != nil }
      if p[i] == 123 || p[i] == 91 {
        var depth = 1; i += 1
        while i < n && depth > 0 {
          if p[i] == 34 { guard scanStr(&i) != nil else { return false } }
          else { depth += (p[i] == 123 || p[i] == 91) ? 1 : ((p[i] == 125 || p[i] == 93) ? -1 : 0); i += 1 }
        }
        return depth == 0
      }
      while i < n && p[i] != 44 && p[i] != 125 && p[i] != 93 && p[i] != 32 && p[i] != 9 && p[i] != 10 && p[i] != 13 { i += 1 }
      return true
    }
    var i = 1
    while true {
      skipWS(&i)
      guard i < n, p[i] != 125, p[i] == 34, let k = scanStr(&i), !k.esc else { return nil }
      let isId = (k.end - (k.start + 1) == 2 && p[k.start + 1] == 105 && p[k.start + 2] == 100)
      skipWS(&i); guard i < n && p[i] == 58 else { return nil }; i += 1; skipWS(&i); guard i < n else { return nil }
      if isId {
        if p[i] == 34 {
          guard let sv = scanStr(&i) else { return nil }
          return !sv.esc ? String(data: data[(sv.start + 1)..<sv.end], encoding: .utf8).map { "s:\($0)" } : ((try? JSONSerialization.jsonObject(with: data[sv.start...sv.end], options: [.fragmentsAllowed])) as? String).map { "s:\($0)" }
        }
        guard p[i] == 45 || (p[i] >= 48 && p[i] <= 57) else { return nil }
        let vStart = i; if p[i] == 45 { i += 1 }; let dStart = i
        while i < n && p[i] >= 48 && p[i] <= 57 { i += 1 }
        guard i > dStart else { return nil }
        let pureInt = !(i < n && (p[i] == 46 || p[i] == 101 || p[i] == 69))
        if !pureInt { while i < n && p[i] != 44 && p[i] != 125 && p[i] != 32 && p[i] != 9 && p[i] != 10 && p[i] != 13 { i += 1 } }
        let fast = pureInt && (i - dStart) <= 18 && !(p[vStart] == 45 && i - dStart == 1 && p[dStart] == 48) && !(i - dStart > 1 && p[dStart] == 48)
        return fast ? String(data: data[vStart..<i], encoding: .utf8).map { "n:\($0)" } : (try? JSONSerialization.jsonObject(with: data[vStart..<i], options: [.fragmentsAllowed])).flatMap { idKey($0) }
      }
      guard skipVal(&i) else { return nil }
      skipWS(&i); if i < n && p[i] == 44 { i += 1; continue }; return nil
    }
  }
}
func runBrokerServer() -> Never {
  gIsBrokerDaemon = true; ensureCacheDirReady()
  let lockP = "\(gCacheDir)/broker.lock", pidP = "\(gCacheDir)/broker.pid", metaP = "\(gCacheDir)/broker.meta"
  let lockFd = open(lockP, O_WRONLY | O_CREAT, 0o600)
  guard lockFd >= 0, flock(lockFd, LOCK_EX | LOCK_NB) == 0 else { exit(0) }
  chmod(lockP, 0o600)
  let srv = openUnixSocket(gBrokerSocketPath, type: SOCK_STREAM, bind: true)
  guard srv.fd >= 0, Darwin.listen(srv.fd, 64) == 0 else { if srv.fd >= 0 { close(srv.fd) }; exit(1) }
  let srvFd = srv.fd, shutdownLock = NSLock(); var shuttingDown = false
  writePrivateFile(pidP, "\(getpid())\n")
  writePrivateFile(metaP, jsonString(["pid": Int(getpid()), "binSig": gBinarySignature, "socketPath": gBrokerSocketPath, "startedAt": Int(Date().timeIntervalSince1970)]) + "\n")
  let cleanupAndExit: () -> Void = {
    if shutdownLock.sync({ let d = shuttingDown; shuttingDown = true; return d }) { return }
    [gBrokerSocketPath, pidP, metaP].forEach { unlink($0) }; [srvFd, lockFd].forEach { close($0) }
    if #available(macOS 14.0, *) { WarmStreamManager.shared.stopActiveStream() }
    _exit(0)
  }
  let ctrlQ = DispatchQueue(label: "mac-control.broker.control", qos: .userInteractive), idleSec = max(1.0, Double(envStr("MAC_CONTROL_BROKER_IDLE_SEC") ?? "") ?? 300.0)
  var sources: [AnyObject] = [SIGTERM, SIGINT].map { sig in signal(sig, SIG_IGN); let src = DispatchSource.makeSignalSource(signal: sig, queue: ctrlQ); src.setEventHandler(handler: cleanupAndExit); src.resume(); return src }
  let wd = DispatchSource.makeTimerSource(queue: ctrlQ)
  wd.schedule(deadline: .now() + 1.0, repeating: 1.0)
  wd.setEventHandler { let m = gCoordinator.brokerMetrics(); if m.clients == 0 && m.leases == 0 && (access(gBrokerSocketPath, F_OK) != 0 || m.idleSec >= idleSec) { cleanupAndExit() } }
  wd.resume(); sources.append(wd); (gBrokerSources, gMainQueueRunning) = (sources, true)
  if #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() { Task.detached(priority: .utility) { _ = try? await SCFilters.build(CapTarget(rec: nil, wid: nil, disp: 1, reg: nil), scale: 1.0) } }
  DispatchQueue(label: "mac-control.broker.accept", qos: .userInteractive).async {
    var seq: UInt64 = 0
    while true {
      let cfd = Darwin.accept(srvFd, nil, nil)
      if cfd < 0 { if errno == EINTR { continue }; break }
      setNoSigPipe(cfd); seq &+= 1; let defaultCid = "c-\(seq)"
      DispatchQueue.global(qos: .userInitiated).async {
        var ctx = ClientContext.fromProcessEnv(clientId: defaultCid), registered = false
        let reader = StdioFramer(fd: cfd)
        defer { if registered { gCoordinator.unregisterClient(ctx.clientId) }; close(cfd) }
        while let line = reader.readLineData() {
          autoreleasepool {
            guard let obj = parseJSONObject(line) else { return }
            if obj.s("method") == "broker/hello" {
              if registered { gCoordinator.unregisterClient(ctx.clientId) }
              ctx = ClientContext.fromHello(obj.dict("params") ?? [:], fallbackClientId: defaultCid)
              gCoordinator.registerClient(ctx); registered = true
              if let idVal = obj["id"] {
                let m = gCoordinator.brokerMetrics()
                writeMessage(["jsonrpc": "2.0", "id": idVal, "result": ["ok": true, "clientId": ctx.clientId, "brokerPid": Int(getpid()), "binSig": gBinarySignature, "connectedClients": m.clients, "activeLeases": m.leases, "activeMutatingOps": m.mutOps, "activeForeground": m.activeFg]], style: .ndjson, fd: cfd)
              }
              return
            }
            if !registered { gCoordinator.registerClient(ctx); registered = true }
            if let resp = buildRpcResponse(obj, ctx: ctx, shutdownHook: cleanupAndExit) { writeMessage(resp, style: .ndjson, fd: cfd) }
          }
        }
      }
    }
    cleanupAndExit()
  }
  dispatchMain()
}
func connectOrStartBroker() -> Int32? {
  let tryConn: () -> (fd: Int32, perm: Bool) = { let r = openUnixSocket(gBrokerSocketPath, type: SOCK_STREAM, bind: false); return (r.fd, r.err == EPERM || r.err == EACCES) }
  let first = tryConn(); if first.fd >= 0 { return first.fd } else if first.perm { return nil }
  ensureCacheDirReady()
  let slFd = open("\(gCacheDir)/broker-start.lock", O_WRONLY | O_CREAT, 0o600)
  if slFd >= 0 { _ = flock(slFd, LOCK_EX) }
  defer { if slFd >= 0 { _ = flock(slFd, LOCK_UN); close(slFd) } }
  let second = tryConn(); if second.fd >= 0 { return second.fd } else if second.perm { return nil }
  let env = Dictionary(uniqueKeysWithValues: ["HOME", "PATH", "USER", "TMPDIR", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "MAC_CONTROL_SCRIPTS_DIR", "MAC_CONTROL_BIN_HASH", "MAC_CONTROL_BROKER_IDLE_SEC"].compactMap { k in ProcessInfo.processInfo.environment[k].map { (k, $0) } })
  runProcess(CommandLine.arguments.first ?? "\(gCacheDir)/MacControlEngine", ["--broker"], env: env, wait: false)
  let dl = nowT() + 2.0; var delay = 0.008
  while nowT() < dl {
    let a = tryConn(); if a.fd >= 0 { return a.fd } else if a.perm { return nil }
    pause(delay); delay = min(0.04, delay * 1.5)
  }
  return nil
}
func openBrokerSession(clientId: String, allowRecycle: Bool) -> (fd: Int32, reader: StdioFramer)? {
  func dial() -> (fd: Int32, reader: StdioFramer, ack: Dict)? {
    guard let fd = connectOrStartBroker() else { return nil }
    setNoSigPipe(fd); let reader = StdioFramer(fd: fd)
    writeMessage(["jsonrpc": "2.0", "id": "_hello", "method": "broker/hello", "params": ["clientId": clientId, "pid": Int(getpid()), "binSig": gBinarySignature, "env": ClientContext.processEnvDict()]], style: .ndjson, fd: fd)
    guard let line = reader.readLineData(), let ack = parseJSONObject(line)?.dict("result") else { close(fd); return nil }
    return (fd, reader, ack)
  }
  guard var sess = dial() else { return nil }
  if allowRecycle, let sig = sess.ack.str("binSig"), sig != gBinarySignature, (sess.ack.int("connectedClients") ?? 2) <= 1, (sess.ack.int("activeLeases") ?? 1) == 0, (sess.ack.int("activeMutatingOps") ?? 1) == 0, !sess.ack.bool("activeForeground") {
    writeMessage(["jsonrpc": "2.0", "id": "_shut", "method": "broker/shutdown", "params": [:]], style: .ndjson, fd: sess.fd)
    if sess.reader.readLineData().flatMap({ parseJSONObject($0)?.dict("result") })?.bool("stopping") == true {
      var tv = timeval(tv_sec: 1, tv_usec: 0); setsockopt(sess.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      while sess.reader.readLineData() != nil {}
      close(sess.fd); guard let next = dial() else { return nil }; sess = next
    }
  }
  return (sess.fd, sess.reader)
}
func runThinClientOrFallback() -> Bool {
  let cid = envStr("MAC_CONTROL_AGENT_ID").map { "\($0)-\(getpid())" } ?? "cli-\(getpid())-\(String(UUID().uuidString.prefix(6)).lowercased())"
  guard let initial = openBrokerSession(clientId: cid, allowRecycle: true) else { return false }
  let stateLock = NSLock(), stdoutLock = NSLock()
  var curFd: Int32 = initial.fd, brokerAlive = true, stdinClosed = false, curDoneSem = DispatchSemaphore(value: 0), inFlight: [String: (id: Any, style: WireStyle, written: Bool)] = [:], lastStyle: WireStyle = .ndjson
  func emitStdout(_ obj: Dict, style: WireStyle) { stdoutLock.sync { writeMessage(obj, style: style, fd: STDOUT_FILENO) } }
  func launchReader(fd: Int32, reader: StdioFramer, doneSem: DispatchSemaphore) {
    DispatchQueue.global(qos: .userInteractive).async {
      while let line = reader.readLineData() {
        autoreleasepool {
          let k = fastExtractReplyIdKey(line) ?? parseJSONObject(line).flatMap { idKey($0["id"]) }
          guard k != nil || parseJSONObject(line) != nil else { return }
          let st = stateLock.sync { k.flatMap { inFlight.removeValue(forKey: $0)?.style } ?? lastStyle }
          stdoutLock.sync { writeFrame(line, style: st, fd: STDOUT_FILENO) }
        }
      }
      let orphaned: [(id: Any, style: WireStyle)] = stateLock.sync {
        guard curFd == fd else { return [] }
        brokerAlive = false; guard !stdinClosed else { return [] }
        var out: [(Any, WireStyle)] = []
        for (k, v) in inFlight where v.written { out.append((v.id, v.style)); inFlight[k] = nil }
        return out
      }
      for it in orphaned { emitStdout(["jsonrpc": "2.0", "id": it.id, "error": ["code": -32000, "message": "Broker disconnected; retry will reconnect"]], style: it.style) }
      doneSem.signal()
    }
  }
  launchReader(fd: initial.fd, reader: initial.reader, doneSem: curDoneSem)
  func ensureBrokerFd() -> Int32? {
    let (live, oldFd, oldSem) = stateLock.sync { () -> (Int32?, Int32, DispatchSemaphore) in
      if brokerAlive && curFd >= 0 { return (curFd, -1, curDoneSem) }
      let r = (curFd, curDoneSem); curFd = -1; return (nil, r.0, r.1)
    }
    if let f = live { return f }
    if oldFd >= 0 { Darwin.shutdown(oldFd, SHUT_RDWR); oldSem.wait(); close(oldFd) }
    guard let next = openBrokerSession(clientId: cid, allowRecycle: false) else { return nil }
    let nextSem = DispatchSemaphore(value: 0)
    stateLock.sync { (curFd, curDoneSem, brokerAlive) = (next.fd, nextSem, true) }
    launchReader(fd: next.fd, reader: next.reader, doneSem: nextSem)
    return next.fd
  }
  let framer = StdioFramer()
  while let frame = framer.readNextMessage() {
    autoreleasepool {
      guard let obj = parseJSONObject(frame.data) else { return }
      let k = idKey(obj["id"]); var sent = false
      for attempt in 0..<2 {
        guard let fd = ensureBrokerFd() else { break }
        stateLock.sync { lastStyle = frame.style; if let key = k, let rawId = obj["id"] { inFlight[key] = (rawId, frame.style, false) } }
        let wrote = writeMessage(obj, style: .ndjson, fd: fd)
        sent = stateLock.sync {
          if wrote {
            guard let key = k, var e = inFlight[key] else { return true }
            if curFd == fd && brokerAlive { e.written = true; inFlight[key] = e; return true }
            inFlight[key] = nil; return false
          }
          if let key = k { inFlight[key] = nil }
          if curFd == fd { brokerAlive = false }
          return false
        }
        if sent || attempt == 1 { break }
      }
      if !sent, let rawId = obj["id"], !(rawId is NSNull) { emitStdout(["jsonrpc": "2.0", "id": rawId, "error": ["code": -32000, "message": "Broker unavailable"]], style: frame.style) }
    }
  }
  let (finalFd, finalSem) = stateLock.sync { stdinClosed = true; let r = (curFd, curDoneSem); curFd = -1; return r }
  if finalFd >= 0 { Darwin.shutdown(finalFd, SHUT_WR); finalSem.wait(); close(finalFd) }
  return true
}

signal(SIGPIPE, SIG_IGN)
let gArgs = Set(CommandLine.arguments.dropFirst())
if gArgs.contains("--self-test") {
  let ctx = ClientContext.fromProcessEnv(clientId: "self-test")
  _ = writeAllFd(STDOUT_FILENO, Data((jsonString(["ok": true, "status": buildStatusDict(ctx), "windowCount": listAppWindows(appFilter: nil, onScreenOnly: false).count, "toolCount": _toolSchemas.count]) + "\n").utf8))
  exit(0)
}
if gArgs.contains("--warm-ocr") {
  if let ctx = makeBGRXContext(320, 80) {
    ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 80))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    ("Warm 预热" as NSString).draw(at: NSPoint(x: 20, y: 24), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
    if let img = ctx.makeImage() { for fast in [false, true] { _ = runVisionOcr(img, lw: 320, lh: 80, fast: fast) } }
  }
  exit(0)
}
if gArgs.contains("--eval") {
  let frames = FrameHashCache()
  while let l = readLine(), let q = parseJSONObject(Data(l.utf8)) {
    var out: Any = NSNull()
    switch q.low("fn") {
    case "chunks": out = utf16Chunks(q.s("text") ?? "")
    case "crop": let c = computeCropRect(q.int("w") ?? 1, q.int("h") ?? 1, q.int("lw") ?? 1, q.int("lh") ?? 1, q.dict("region")); if let r = c.pxRect { out = [r.minX, r.minY, r.width, r.height] }
    case "frame": let h = UInt64(q.str("hash") ?? "", radix: 16); let r = frames.check(key: "k", hash: h ?? 0, exact: h, mayskip: q.bool("skip")); out = [r.changed, r.contentChanged]
    case "destructive": out = isDestructiveText(q.s("text") ?? "")
    case "match": out = matchOcrHit((q["texts"] as? [String] ?? []).enumerated().map { OcrHit(text: $1, cx: $0, cy: 0, frame: [:], confidence: 1) }, query: q.s("query") ?? "", exact: q.bool("exact"))?.cx ?? -1
    case "compact": out = compactAxNodes(q.arr("nodes") ?? [], verbose: q.bool("verbose"))
    case "ax_lines": out = formatAxLines(q.arr("nodes") ?? [])
    case "obs_diff": let d = computeCompactLineDiff(prev: q["prev"] as? [String] ?? [], cur: q["cur"] as? [String] ?? [], stripRef: q.bool("strip_ref", true)); out = ["added": d.added, "removed": d.removed, "unchanged": d.unchanged]
    case "interpolate": out = interpolateParams(q["value"] ?? "", params: q.dict("params") ?? [:])
    case "template_match":
      let h = (q["haystack"] as? [Int] ?? []).map { UInt8(clamping: $0) }, n = (q["needle"] as? [Int] ?? []).map { UInt8(clamping: $0) }
      out = matchTemplateGray(haystack: h, hw: q.int("hw") ?? 0, hh: q.int("hh") ?? 0, needle: n, nw: q.int("nw") ?? 0, nh: q.int("nh") ?? 0, minScore: q.dbl("min_score") ?? 0.85).map { ["matched": true, "score": round($0.score * 1000) / 1000, "x": $0.x, "y": $0.y] } ?? ["matched": false]
    case "scancode": out = encodeAsciiScancodes(q.s("text") ?? "").map { $0.map { ["kc": Int($0.keyCode), "sh": $0.shift] } } ?? NSNull()
    case "is_remote_desktop": out = isRemoteDesktopApp(pid: 0, appName: q.s("app") ?? "")
    case "lease_conflict": out = leasesConflict(LeaseSpec(scope: q.low("scope_a"), pid: q.i32("pid_a") ?? 0, windowId: q.int("wid_a") ?? 0), LeaseSpec(scope: q.low("scope_b"), pid: q.i32("pid_b") ?? 0, windowId: q.int("wid_b") ?? 0))
    case "reply_id": out = fastExtractReplyIdKey(Data((q.s("raw") ?? "").utf8)) ?? NSNull()
    default: break
    }
    print(jsonString(["out": out]))
  }
  exit(0)
}
if gArgs.contains("--broker") { runBrokerServer() }
let useBroker = !gArgs.contains("--standalone") && !["0", "false", "off", "no"].contains((envStr("MAC_CONTROL_BROKER") ?? "").lowercased())
if useBroker && runThinClientOrFallback() { exit(0) }
let standaloneCtx = ClientContext.fromProcessEnv(clientId: "standalone")
gCoordinator.registerClient(standaloneCtx)
let framer = StdioFramer()
while let frame = framer.readNextMessage() {
  autoreleasepool { if let obj = parseJSONObject(frame.data), let resp = buildRpcResponse(obj, ctx: standaloneCtx) { writeMessage(resp, style: frame.style) } }
}
gCoordinator.unregisterClient(standaloneCtx.clientId)
