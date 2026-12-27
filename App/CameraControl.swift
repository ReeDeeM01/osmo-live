import SwiftUI
import UIKit

struct CodeLabel {
    let code: UInt8
    let label: String
    var fps: [UInt8] = []
}

enum Codes {
    private static func list(_ v: [(UInt8, String)]) -> [CodeLabel] { v.map { CodeLabel(code: $0.0, label: $0.1) } }
    static let iso = list([(3, "100"), (4, "200"), (5, "400"), (6, "800"), (7, "1600"), (8, "3200")])
    static let shutters = [25, 30, 50, 60, 100, 120, 200, 240, 400, 500, 1000, 2000]
    static let wb = list([(0, "Auto"), (1, "Soare"), (2, "Nori"), (4, "Bec"), (5, "Neon")])
    /// Found by trying every value on an X3; 23 is flat and desaturated (looks like
    /// D-Log), 6 has a brighter, softer curve (looks like D-Cinelike).
    static let colors = list([(0, "Normal"), (23, "Plat"), (6, "Soft")])
    static let kelvin = [28, 32, 36, 40, 44, 48, 52, 56, 60, 65]
    static let resolutions = [CodeLabel(code: 0x10, label: "4K", fps: [1, 2, 3]),
                              CodeLabel(code: 0x0A, label: "1080p", fps: [1, 2, 3, 4, 5, 6, 7]),
                              CodeLabel(code: 0x04, label: "720p", fps: [2, 3])]
    static let fps: [UInt8: Int] = [1: 24, 2: 25, 3: 30, 4: 48, 5: 50, 6: 60, 7: 120]

    /// Shutter closest to 180 degrees among the values the camera accepted.
    static func shutter180(_ fps: Int) -> Int {
        shutters.min { abs($0 - fps * 2) < abs($1 - fps * 2) } ?? 50
    }

    static func ev(_ code: UInt8) -> String {
        let third = Int(code) - 16
        if third == 0 { return "0" }
        let whole = abs(third) / 3, rest = ["", "⅓", "⅔"][abs(third) % 3]
        return (third < 0 ? "−" : "+") + (whole > 0 || rest.isEmpty ? "\(whole)" : "") + rest
    }
}

struct CameraSettings: Equatable {
    var workMode: UInt8 = 0          // 0 photo, 1 video
    var manual = false
    var iso: UInt8 = 0
    var shutter = 0                  // 1/x s
    var wb: UInt8 = 0
    var kelvin: UInt8 = 0            // in 100 K
    var ev: UInt8 = 16
    var aeLock = false
    var color: UInt8 = 0
    var resolution: UInt8 = 0
    var fps: UInt8 = 0
    var formatRest: [UInt8] = []     // field of view etc.; sent back unchanged

    var fpsValue: Int { Codes.fps[fps] ?? 0 }
    var formatLabel: String {
        let r = Codes.resolutions.first { $0.code == resolution }?.label ?? "?"
        return fpsValue > 0 ? "\(r) \(fpsValue)" : r
    }
}

struct Preset: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var manual: Bool
    var iso: UInt8
    var shutter: Int
    var auto180: Bool
    var wb: UInt8
    var kelvin: UInt8
    var ev: UInt8
    var resolution: UInt8
    var fps: UInt8
    var lut: String
    var color: UInt8?                // missing in presets saved by older versions
}

/// How the gimbal follows the handle, in the units used by DJI.
struct Follow: Codable, Equatable {
    var speed: Int        // 0-100, how fast it catches up with the handle
    var deadband: Int     // 0-90 degrees, handle movement that is ignored
    var accel: Int        // 0-30, how suddenly it starts and stops

    static let slow = Follow(speed: 20, deadband: 3, accel: 5)
    static let medium = Follow(speed: 50, deadband: 2, accel: 15)
    static let fast = Follow(speed: 100, deadband: 0, accel: 30)

    /// Reads push 04/24, a list of id, size, value. nil unless both axes are there.
    static func parse(_ d: [UInt8]) -> (yaw: Follow, pitch: Follow)? {
        var v: [UInt8: Int] = [:]
        var i = 0
        while i + 2 <= d.count {
            let n = Int(d[i + 1])
            guard n > 0, i + 2 + n <= d.count else { break }
            v[d[i]] = n == 1 ? Int(d[i + 2]) : Int(d[i + 2]) | Int(d[i + 3]) << 8
            i += 2 + n
        }
        guard let ys = v[2], let ps = v[3], let yd = v[4], let pd = v[5], let ya = v[14], let pa = v[15] else { return nil }
        return (Follow(speed: ys, deadband: yd, accel: ya), Follow(speed: ps, deadband: pd, accel: pa))
    }
}

private final class ControlBox {
    let status: (Int, String) -> Void
    let packet: (Int, Int, Int, Bool, Int, [UInt8]) -> Void
    let move: (Int, Int, String) -> Void
    init(status: @escaping (Int, String) -> Void, packet: @escaping (Int, Int, Int, Bool, Int, [UInt8]) -> Void,
         move: @escaping (Int, Int, String) -> Void) {
        self.status = status
        self.packet = packet
        self.move = move
    }
}

/// Camera and gimbal control. Every change is acknowledged and read back:
/// the screen shows what the camera reports, not what was asked.
@MainActor
final class CameraControl: ObservableObject {
    @Published private(set) var online = false
    @Published private(set) var settings = CameraSettings()
    @Published private(set) var known = false       // settings have been read
    @Published private(set) var battery: Int?
    @Published private(set) var cardState: Int?     // 0 = ready, nil = unknown
    @Published private(set) var freeMB = 0
    @Published private(set) var remaining = 0       // seconds of video left
    @Published private(set) var recording = false
    @Published private(set) var recordSeconds = 0
    @Published private(set) var sideways = 0        // turns needed when the Osmo is held vertically
    @Published private(set) var moving = false
    @Published private(set) var pointA: CGPoint?    // x = yaw, y = pitch, 0.1 degree
    @Published private(set) var pointB: CGPoint?
    @Published private(set) var follow: Follow?     // yaw, as reported by the gimbal
    @Published private(set) var followBusy = false
    @Published var notice = ""
    @Published var presets: [Preset] = [] { didSet { savePresets() } }
    @Published var auto180 = UserDefaults.standard.object(forKey: "auto180") as? Bool ?? true {
        didSet { UserDefaults.standard.set(auto180, forKey: "auto180") }
    }

    var onRecording: (Bool) -> Void = { _ in }

    private var ctl: OpaquePointer?
    private var retained: Unmanaged<ControlBox>?
    private var generation = 0
    private var pending: [Int: CheckedContinuation<[UInt8]?, Never>] = [:]
    private var moveWait: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var tail: Task<Void, Never>?
    private var poller: Task<Void, Never>?
    private var position: CGPoint?
    private var stopMove = false
    private var failures = 0
    private var followPitch: Follow?
    private var followCount = 0                     // reports received
    private var followWanted: Follow? = UserDefaults.standard.data(forKey: "follow")
        .flatMap { try? JSONDecoder().decode(Follow.self, from: $0) }

    init() {
        if let d = UserDefaults.standard.data(forKey: "presets"),
           let p = try? JSONDecoder().decode([Preset].self, from: d) { presets = p }
    }

    // MARK: connection

    func start() {
        guard ctl == nil else { return }
        generation += 1
        let id = generation
        let box = Self.makeBox(self, id)
        let ctx = Unmanaged.passRetained(box)
        retained = ctx
        let port = UserDefaults.standard.integer(forKey: "ctlport")
        ctl = Self.connect(UserDefaults.standard.string(forKey: "ctlhost") ?? "192.168.1.2",
                           Int32(port == 0 ? 5678 : port), ctx.toOpaque())
    }

    /// The callbacks run on the network thread, so they are built outside the main actor.
    nonisolated private static func makeBox(_ owner: CameraControl, _ id: Int) -> ControlBox {
        let hop: (@escaping @MainActor (CameraControl) -> Void) -> Void = { [weak owner] f in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let owner, owner.generation == id else { return }
                    f(owner)
                }
            }
        }
        return ControlBox(status: { state, detail in hop { $0.status(state, detail) } },
                          packet: { src, set, cmd, reply, seq, data in
                              hop { $0.packet(src, set, cmd, reply, seq, data) }
                          },
                          move: { move, state, detail in hop { $0.moveEnded(move, state, detail) } })
    }

    nonisolated private static func connect(_ host: String, _ port: Int32, _ ctx: UnsafeMutableRawPointer) -> OpaquePointer? {
        osmo_ctl_start(host, port, { ctx, state, detail in
            Unmanaged<ControlBox>.fromOpaque(ctx!).takeUnretainedValue()
                .status(Int(state), detail.map { String(cString: $0) } ?? "")
        }, { ctx, src, set, cmd, reply, seq, data, len in
            // Only what the app uses is passed on.
            let push = (src == 1 && set == 2 && cmd == 0x80) || (src == 4 && set == 4 && (cmd == 5 || cmd == 0x24))
                || (src == 9 && set == 5 && cmd == 6)
            guard push || reply != 0 else { return }
            Unmanaged<ControlBox>.fromOpaque(ctx!).takeUnretainedValue()
                .packet(Int(src), Int(set), Int(cmd), reply != 0, Int(seq),
                        Array(UnsafeBufferPointer(start: data, count: len)))
        }, { ctx, id, state, detail in
            Unmanaged<ControlBox>.fromOpaque(ctx!).takeUnretainedValue()
                .move(Int(id), Int(state), detail.map { String(cString: $0) } ?? "")
        }, ctx)
    }

    func stop() {
        guard let old = ctl, let box = retained else { return }
        generation += 1
        ctl = nil
        retained = nil
        offline()
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
        DispatchQueue.global().async {
            osmo_ctl_stop(old)
            box.release()
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    private func offline() {
        online = false
        known = false
        battery = nil
        cardState = nil
        position = nil
        follow = nil
        followPitch = nil
        poller?.cancel()
        poller = nil
        let p = pending, m = moveWait
        pending = [:]
        moveWait = [:]
        p.values.forEach { $0.resume(returning: nil) }
        m.values.forEach { $0.resume(returning: false) }
    }

    private func status(_ state: Int, _ detail: String) {
        if state == Int(OSMO_CTL_ONLINE) {
            online = true
            if let f = followWanted { applyFollow(f) }   // the gimbal may forget it when switched off
            poller = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.perform {}.value
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
        } else {
            offline()
            if detail.contains("illegal") { notice = "Mânerul refuză conexiunea: \(detail)" }
        }
    }

    private func packet(_ src: Int, _ set: Int, _ cmd: Int, _ reply: Bool, _ seq: Int, _ d: [UInt8]) {
        if reply {
            pending.removeValue(forKey: seq)?.resume(returning: d)
            return
        }
        func u32(_ i: Int) -> Int { Int(d[i]) | Int(d[i + 1]) << 8 | Int(d[i + 2]) << 16 | Int(d[i + 3]) << 24 }
        func i16(_ i: Int) -> Int { Int(Int16(bitPattern: UInt16(d[i]) | UInt16(d[i + 1]) << 8)) }
        func assign<T: Equatable>(_ path: ReferenceWritableKeyPath<CameraControl, T>, _ v: T) {
            if self[keyPath: path] != v { self[keyPath: path] = v }
        }
        if cmd == 0x80, d.count >= 31 {
            let flags = u32(0)
            assign(\.cardState, flags >> 9 & 1 == 1 ? flags >> 10 & 15 : 1)
            assign(\.freeMB, u32(9))
            assign(\.remaining, u32(17))
            assign(\.recordSeconds, Int(d[29]) | Int(d[30]) << 8)
            let rec = flags & 0x80 != 0
            if rec != recording {
                recording = rec
                onRecording(rec)
            }
        } else if src == 4, cmd == 0x24 {
            guard let f = Follow.parse(d) else { return }
            followCount += 1
            followPitch = f.pitch
            assign(\.follow, f.yaw)
        } else if src == 4, d.count >= 6 {
            position = CGPoint(x: i16(4), y: i16(0))
            let roll = i16(2)
            if abs(roll) > 550 { assign(\.sideways, roll < 0 ? 3 : 1) } else if abs(roll) < 350 { assign(\.sideways, 0) }
        } else if src == 9, let first = d.first, first <= 100 {
            assign(\.battery, Int(first))
        }
    }

    // MARK: requests

    private func ask(_ cmd: Int, _ data: [UInt8] = []) async -> [UInt8]? {
        guard let ctl else { return nil }
        return await reply(to: Int(osmo_ctl_send(ctl, 1, 2, Int32(cmd), data, data.count)))
    }

    private func reply(to seq: Int) async -> [UInt8]? {
        guard seq >= 0 else { return nil }
        return await withCheckedContinuation { c in
            pending[seq] = c
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.pending.removeValue(forKey: seq)?.resume(returning: nil)
            }
        }
    }

    private func get(_ cmd: Int, _ count: Int) async -> [UInt8]? {
        guard let r = await ask(cmd), r.first == 0, r.count > count else { return nil }
        return Array(r.dropFirst())
    }

    private func refresh() async {
        var s = settings
        if let r = await get(0x11, 1) { s.workMode = r[0] }
        if let r = await get(0x19, 2) { s.resolution = r[0]; s.fps = r[1]; s.formatRest = Array(r.dropFirst(2).prefix(3)) }
        if let r = await get(0x1F, 1) { s.manual = r[0] == 4 }
        if let r = await get(0x2B, 1) { s.iso = r[0] }
        if let r = await get(0x29, 3) { s.shutter = (Int(r[1]) | Int(r[2]) << 8) & 0x7FFF }
        if let r = await get(0x2D, 2) { s.wb = r[0]; s.kelvin = r[1] }
        if let r = await get(0x2F, 1) { s.ev = r[0] }
        if let r = await get(0x69, 1) { s.aeLock = r[0] != 0 }
        if let r = await get(0x43, 1) { s.color = r[0] }
        guard online else { return }
        if s != settings { settings = s }
        if !known { known = s.resolution != 0 }
    }

    /// Runs operations one after another; each ends by reading the settings back.
    @discardableResult
    private func perform(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
            await refresh()
        }
        tail = task
        return task
    }

    @discardableResult
    private func set(_ what: String, _ cmd: Int, _ data: [UInt8]) async -> Bool {
        guard online else { failures += 1; notice = "\(what): camera nu e conectată"; return false }
        guard let r = await ask(cmd, data) else { failures += 1; notice = "\(what): fără răspuns de la cameră"; return false }
        if r.first != 0 {
            failures += 1
            notice = "\(what): refuzat de cameră (cod \(String(r.first ?? 255, radix: 16)))"
            return false
        }
        return true
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func manualMode() async -> Bool {
        if settings.manual { return true }
        guard await set("Mod manual", 0x1E, [4, 0]) else { return false }
        await pause(0.4)
        settings.manual = true
        return true
    }

    private func sendShutter(_ x: Int) async {
        guard await manualMode() else { return }
        await set("Shutter 1/\(x)", 0x28, [1, UInt8(x & 0xFF), UInt8(x >> 8 | 0x80), 0])
    }

    // MARK: actions

    func setManual(_ on: Bool) {
        perform { [self] in
            await set(on ? "Mod manual" : "Mod auto", 0x1E, on ? [4, 0] : [1, 0])
            if on, auto180, settings.fpsValue > 0 {
                settings.manual = true
                await sendShutter(Codes.shutter180(settings.fpsValue))
            }
        }
    }

    func setISO(_ code: UInt8) {
        perform { [self] in if await manualMode() { await set("ISO", 0x2A, [code]) } }
    }

    func setShutter(_ x: Int) {
        auto180 = false
        perform { [self] in await sendShutter(x) }
    }

    func enable180() {
        auto180 = true
        perform { [self] in if settings.fpsValue > 0 { await sendShutter(Codes.shutter180(settings.fpsValue)) } }
    }

    func setWhiteBalance(_ code: UInt8, kelvin: UInt8? = nil) {
        perform { [self] in await set("WB", 0x2C, [code, kelvin ?? settings.kelvin]) }
    }

    func setEV(_ code: UInt8) { perform { [self] in await set("EV", 0x2E, [code]) } }

    func setColor(_ code: UInt8) { perform { [self] in await set("Culoare", 0x42, [code]) } }

    func setLock(_ on: Bool) { perform { [self] in await set("Blocare AE", 0x68, [on ? 1 : 0]) } }

    private func sendFormat(_ resolution: UInt8, _ fps: UInt8) async {
        guard !recording else { notice = "Oprește REC înainte să schimbi formatul"; return }
        guard settings.formatRest.count == 3 else { notice = "Format: încă nu am citit setările camerei"; return }
        guard await set("Format", 0x18, [resolution, fps] + settings.formatRest) else { return }
        await pause(0.5)
        await refresh()
        if settings.manual, auto180, settings.fpsValue > 0 { await sendShutter(Codes.shutter180(settings.fpsValue)) }
    }

    func setFormat(_ resolution: UInt8, _ fps: UInt8) { perform { [self] in await sendFormat(resolution, fps) } }

    private func cardReady() -> Bool {
        if cardState == 0 { return true }
        notice = cardState == nil ? "Camera nu e conectată" : cardState == 1 ? "Nu e card în Osmo" : "Card inutilizabil (stare \(cardState!))"
        return false
    }

    private func switchMode(_ mode: UInt8) async -> Bool {
        if settings.workMode == mode { return true }
        guard await set(mode == 1 ? "Mod video" : "Mod foto", 0x10, [mode]) else { return false }
        await pause(1.2)
        settings.workMode = mode
        return true
    }

    private func record(_ on: Bool) async {
        if on {
            guard cardReady(), await switchMode(1) else { return }
        }
        await set(on ? "REC" : "Stop REC", 0x02, [on ? 1 : 0])
        await pause(0.6)
    }

    func toggleRecord() {
        let on = !recording
        perform { [self] in if recording != on { await record(on) } }
    }

    func takePhoto() {
        perform { [self] in
            guard !recording else { notice = "Oprește REC înainte de poză"; return }
            guard cardReady(), await switchMode(0) else { return }
            if await set("Poză", 0x01, [1]) { notice = "Poză făcută" }
            await pause(2.5)
            _ = await switchMode(1)
        }
    }

    // MARK: presets

    private func savePresets() {
        if let d = try? JSONEncoder().encode(presets) { UserDefaults.standard.set(d, forKey: "presets") }
    }

    func savePreset(_ name: String, lut: String) {
        guard known else { notice = "Conectează camera, ca să salvez setările ei"; return }
        let s = settings
        let p = Preset(name: name, manual: s.manual, iso: s.iso, shutter: s.shutter, auto180: auto180, wb: s.wb,
                       kelvin: s.kelvin, ev: s.ev, resolution: s.resolution, fps: s.fps, lut: lut, color: s.color)
        if let i = presets.firstIndex(where: { $0.name == name }) { presets[i] = p } else { presets.append(p) }
        notice = "Salvat: \(name)"
    }

    func apply(_ p: Preset) {
        auto180 = p.auto180
        perform { [self] in
            guard online else { notice = "Camera nu e conectată"; return }
            let before = failures
            if recording { notice = "Oprește REC înainte de preset"; return }
            if settings.resolution != p.resolution || settings.fps != p.fps { await sendFormat(p.resolution, p.fps) }
            await set("WB", 0x2C, [p.wb, p.kelvin])
            if let c = p.color, c != settings.color { await set("Culoare", 0x42, [c]) }
            if p.manual {
                if await manualMode() {
                    if p.iso != 0 { await set("ISO", 0x2A, [p.iso]) }
                    let fps = Codes.fps[p.fps] ?? 0
                    let x = p.auto180 && fps > 0 ? Codes.shutter180(fps) : p.shutter
                    if x > 0 { await sendShutter(x) }
                }
            } else {
                await set("Mod auto", 0x1E, [1, 0])
                await pause(0.3)
                await set("EV", 0x2E, [p.ev])
            }
            if failures == before { notice = "Aplicat: \(p.name)" }
        }
    }

    // MARK: gimbal

    /// Speeds in 0.1 degree/s; call again at least every 0.3 s.
    func joystick(right: Double, up: Double) {
        guard let ctl, !moving else { return }
        osmo_ctl_speed(ctl, Int32(right), Int32(up))
    }

    func center() {
        guard let ctl, !moving else { return }
        osmo_ctl_center(ctl)
    }

    func setFollow(_ f: Follow) {
        followWanted = f
        if let d = try? JSONEncoder().encode(f) { UserDefaults.standard.set(d, forKey: "follow") }
        guard online else { notice = "Follow: se aplică la conectare"; return }
        applyFollow(f)
    }

    /// Sends the values and waits until the gimbal itself reports them. If it keeps
    /// the old ones, tries once more on profile 0, as the fixed profiles may be read-only.
    private func applyFollow(_ f: Follow) {
        followBusy = true
        perform { [self] in
            defer { followBusy = false }
            guard followWanted == f else { return }       // a newer choice is waiting
            var refused: UInt8?
            for profile in [-1, 0] {
                guard let ctl else { return }
                let r = await reply(to: Int(osmo_ctl_follow(ctl, Int32(profile), Int32(f.speed), Int32(f.deadband), Int32(f.accel))))
                refused = r?.first.flatMap { $0 == 0 ? nil : $0 }
                let seen = followCount
                for _ in 0..<20 {
                    await pause(0.2)
                    if followCount > seen, follow == f, followPitch == f { return }
                    guard online, followWanted == f else { return }
                }
            }
            notice = refused.map { "Follow: refuzat de gimbal (cod \(String($0, radix: 16)))" }
                ?? "Follow: gimbalul nu a preluat valorile"
        }
    }

    func savePoint(first: Bool) {
        guard let position else { notice = "Nu primesc poziția gimbalului"; return }
        if first { pointA = position } else { pointB = position }
    }

    private func moveEnded(_ id: Int, _ state: Int, _ detail: String) {
        if state != Int(OSMO_MOVE_DONE) && detail != "stopped" { notice = "Mișcare oprită: \(detail)" }
        moveWait.removeValue(forKey: id)?.resume(returning: state == Int(OSMO_MOVE_DONE))
    }

    private func move(to p: CGPoint, _ seconds: Double, _ curve: Int) async -> Bool {
        guard let ctl, !stopMove else { return false }
        let id = Int(osmo_ctl_move(ctl, Int32(p.x), Int32(p.y), seconds, Int32(curve)))
        guard id > 0 else { notice = "Gimbalul nu e gata"; return false }
        return await withCheckedContinuation { moveWait[id] = $0 }
    }

    /// Goes to A, optionally starts REC, then travels to B in `seconds`.
    func runMove(seconds: Double, smooth: Bool, record rec: Bool) {
        guard let a = pointA, let b = pointB, !moving else { return }
        moving = true
        stopMove = false
        Task {
            defer { moving = false }
            let smoothCurve = Int(OSMO_CURVE_SMOOTH)
            guard await move(to: a, 0, smoothCurve) else { return }
            await pause(0.7)
            let startRec = rec && !recording && !stopMove
            if startRec {
                await perform { [self] in await record(true) }.value
                guard recording else { return }
                await pause(0.5)
            }
            let ok = await move(to: b, seconds, smooth ? smoothCurve : Int(OSMO_CURVE_LINEAR))
            if startRec {
                await pause(0.5)
                await perform { [self] in await record(false) }.value
            }
            if ok { notice = "Mișcare terminată" }
        }
    }

    func haltMove() {
        stopMove = true
        if let ctl { osmo_ctl_halt(ctl) }
    }
}

#if DEBUG
extension CameraControl {
    /// Simulator only (-selftest YES): drives the real code against ci/fake_handle.py.
    func selfTest(_ tracker: FaceTracker, _ proxy: @escaping (Bool) -> Void) async {
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        while !known { await wait(0.2) }
        setISO(5)
        setWhiteBalance(6, kelvin: 56)
        setFormat(0x10, 2)
        setColor(23)
        setFollow(.slow)
        await wait(4)
        savePreset("KAN interior", lut: "")
        setISO(3)
        setWhiteBalance(0)
        setColor(0)
        await wait(2)
        if let p = presets.first { apply(p) }
        await wait(3)
        savePoint(first: true)
        for _ in 0..<10 { joystick(right: 200, up: 100); await wait(0.1) }
        await wait(1)
        savePoint(first: false)
        proxy(true)
        runMove(seconds: 3, smooth: true, record: true)
        while moving { await wait(0.2) }
        proxy(false)
        // A made-up face that stays in one place in the room: the picture moves with the gimbal.
        let from = position ?? .zero
        let face = CGPoint(x: from.x + 80, y: from.y + 60)
        tracker.set(true)
        for _ in 0..<100 {
            let p = position ?? .zero
            let c = CGPoint(x: 0.5 + (face.x - p.x) / 840, y: (tracker.high ? 0.38 : 0.5) - (face.y - p.y) / 530)
            tracker.update([CGRect(x: c.x - 0.05, y: c.y - 0.08, width: 0.1, height: 0.16)], [], nil)
            await wait(0.08)
        }
        let left = CGPoint(x: face.x - (position?.x ?? 999), y: face.y - (position?.y ?? 999))
        tracker.set(false)
        print("SELFTRACK \(abs(left.x) < 25 && abs(left.y) < 25 ? "ok" : "FAIL") left=\(left)")
        print("SELFTEST iso=\(settings.iso) shutter=\(settings.shutter) wb=\(settings.wb)/\(settings.kelvin) fmt=\(settings.formatLabel) color=\(settings.color) rec=\(recording) follow=\(follow.map { "\($0.speed)/\($0.deadband)/\($0.accel)" } ?? "-") A=\(String(describing: pointA)) B=\(String(describing: pointB)) notice=\(notice)")
    }
}
#endif
