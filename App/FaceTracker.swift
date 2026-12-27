import CoreVideo
import ImageIO
import SwiftUI
import Vision

/// Finds faces in the decoded pictures, on its own thread. It skips pictures while busy,
/// so it never slows the video down. Everything stays on the phone.
final class FaceFinder {
    /// Boxes in the picture as seen on the screen before the 9:16 cut: 0...1, origin top left.
    var onResult: ([CGRect], [CGRect], String?) -> Void = { _, _, _ in }   // faces, upper bodies, error

    private let queue = DispatchQueue(label: "osmo.faces", qos: .userInitiated)
    private let lock = NSLock()
    private var enabled = false, busy = false
    private var turns = 0
    private var last = 0.0

    func set(enabled on: Bool, turns t: Int) {
        lock.lock()
        enabled = on
        turns = t & 3
        lock.unlock()
    }

    /// Called on the decoder's thread for every picture.
    func offer(_ picture: CVPixelBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard enabled, !busy, now - last >= 0.07 else { lock.unlock(); return }
        busy = true
        last = now
        let t = turns
        lock.unlock()
        queue.async { [self] in
            autoreleasepool { find(picture, t) }
            lock.lock()
            busy = false
            lock.unlock()
        }
    }

    private func find(_ picture: CVPixelBuffer, _ turns: Int) {
        let orientation: CGImagePropertyOrientation = [.up, .right, .down, .left][turns]
        let handler = VNImageRequestHandler(cvPixelBuffer: picture, orientation: orientation, options: [:])
        func screen(_ b: CGRect) -> CGRect { CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height) }
        do {
            let faces = VNDetectFaceRectanglesRequest()
            try handler.perform([faces])
            let found = (faces.results ?? []).map { screen($0.boundingBox) }
            var bodies: [CGRect] = []
            if found.isEmpty {      // turned away: the upper body still shows where the head is
                let people = VNDetectHumanRectanglesRequest()
                people.upperBodyOnly = true
                try handler.perform([people])
                bodies = (people.results ?? []).map { screen($0.boundingBox) }
            }
            onResult(found, bodies, nil)
        } catch {
            onResult([], [], error.localizedDescription)
        }
    }
}

/// Changes about 12 times a second; separate so it does not redraw the whole screen.
final class FaceBoxes: ObservableObject {
    @Published var faces: [CGRect] = []
    @Published var target: CGRect?
}

/// Turns the distance between the face and its place in the frame into gimbal speed.
/// The gains were simulated with 0.25-0.6 s of video delay, without lasting oscillation.
struct Chase {
    var fast = false
    private var sum = CGPoint.zero
    private var speed = CGPoint.zero

    init(fast: Bool = false) { self.fast = fast }

    mutating func stop() {
        sum = .zero
        speed = .zero
    }

    /// Error in degrees, speed in degrees/s.
    mutating func step(_ error: CGPoint, _ dt: CGFloat) -> CGPoint {
        axis(\.x, error.x, dt)
        axis(\.y, error.y, dt)
        return speed
    }

    private mutating func axis(_ a: WritableKeyPath<CGPoint, CGFloat>, _ raw: CGFloat, _ dt: CGFloat) {
        let gain: CGFloat = fast ? 1.3 : 0.8
        let build: CGFloat = fast ? 0.5 : 0.2
        let e: CGFloat = abs(raw) <= 0.8 ? 0 : raw - (raw < 0 ? -0.8 : 0.8)   // ignores tiny shakes
        let s: CGFloat = e == 0 ? sum[keyPath: a] * 0.9 : sum[keyPath: a] + build * e * dt
        sum[keyPath: a] = max(-20, min(20, s))
        let wanted = max(-25, min(25, gain * e + sum[keyPath: a]))
        let change = max(-60 * dt, min(60 * dt, wanted - speed[keyPath: a]))
        speed[keyPath: a] += change
    }
}

@MainActor
final class FaceTracker: ObservableObject {
    @Published private(set) var on = false
    @Published private(set) var locked = false
    @Published private(set) var error = ""
    @Published var fast = UserDefaults.standard.bool(forKey: "trackFast") {
        didSet {
            UserDefaults.standard.set(fast, forKey: "trackFast")
            chase = Chase(fast: fast)
        }
    }
    /// Where the middle of the face should be, from the top of the frame.
    @Published var high = UserDefaults.standard.object(forKey: "trackHigh") as? Bool ?? true {
        didSet { UserDefaults.standard.set(high, forKey: "trackHigh") }
    }

    let boxes = FaceBoxes()
    let finder = FaceFinder()
    /// Speed for the gimbal in 0.1 degree/s, along the screen's axes: right, down.
    var steer: (Double, Double) -> Void = { _, _ in }

    private var turns = 0
    private var target: CGRect?
    private var seenAt = 0.0, stepAt = 0.0
    private var chase = Chase(fast: UserDefaults.standard.bool(forKey: "trackFast"))

    init() {
        finder.onResult = { [weak self] faces, bodies, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.update(faces, bodies, error) }
            }
        }
    }

    func set(_ enable: Bool) {
        guard enable != on else { return }
        on = enable
        forget()
        error = ""
        finder.set(enabled: enable, turns: turns)
        if !enable { steer(0, 0) }
    }

    func set(turns t: Int) {
        guard t & 3 != turns else { return }
        turns = t & 3
        forget()                 // the old position means nothing in the turned picture
        finder.set(enabled: on, turns: turns)
        if on { steer(0, 0) }
    }

    private func forget() {
        target = nil
        locked = false
        chase.stop()
        boxes.faces = []
        boxes.target = nil
    }

    /// Follows the face at this point of the uncut picture.
    func pick(_ p: CGPoint) -> Bool {
        guard on, let f = boxes.faces.first(where: { $0.insetBy(dx: -0.03, dy: -0.03).contains(p) }) else { return false }
        target = f
        seenAt = ProcessInfo.processInfo.systemUptime
        chase.stop()
        boxes.target = f
        return true
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat { hypot(a.midX - b.midX, a.midY - b.midY) }

    private func choose(_ faces: [CGRect], _ bodies: [CGRect], _ now: Double) -> CGRect? {
        guard let old = target, now - seenAt < 2 else {
            return faces.max { $0.width * $0.height < $1.width * $1.height }     // the closest person
        }
        let reach = max(0.15, old.width * 1.5)
        if let f = faces.min(by: { Self.distance($0, old) < Self.distance($1, old) }), Self.distance(f, old) < reach { return f }
        // The head sits in the top middle part of the upper body.
        let heads = bodies.map { b in
            CGRect(x: b.midX - old.width / 2, y: b.minY + b.height * 0.05, width: old.width, height: old.height)
        }
        if let h = heads.min(by: { Self.distance($0, old) < Self.distance($1, old) }), Self.distance(h, old) < reach { return h }
        return nil
    }

    func update(_ faces: [CGRect], _ bodies: [CGRect], _ problem: String?) {
        guard on else { return }
        if let problem, error != problem { error = problem }
        if problem == nil, !error.isEmpty { error = "" }
        let now = ProcessInfo.processInfo.systemUptime
        boxes.faces = faces
        guard let f = choose(faces, bodies, now) else {
            boxes.target = nil
            if now - seenAt > 0.4 {      // a short gap keeps the last speed
                if locked { locked = false }
                chase.stop()
                steer(0, 0)
            }
            return
        }
        target = f
        seenAt = now
        boxes.target = f
        if !locked { locked = true }
        // Approximate field of view of the X3 video picture; only sets how strong the reaction is.
        let wide: CGFloat = 84, narrow: CGFloat = 53
        let sideways = turns & 1 == 1
        let e = CGPoint(x: (f.midX - 0.5) * (sideways ? narrow : wide),
                        y: (f.midY - (high ? 0.38 : 0.5)) * (sideways ? wide : narrow))
        let dt = min(0.2, max(0.02, now - stepAt))     // since the last picture with a face
        stepAt = now
        let v = chase.step(e, CGFloat(dt))
        steer(Double(v.x) * 10, Double(v.y) * 10)
    }
}

/// Yellow corners on the followed face, thin frames on the others.
struct FaceOverlay: View {
    @ObservedObject var boxes: FaceBoxes
    let cut: Bool        // the 9:16 cut is shown

    static let cutWidth: CGFloat = 81.0 / 256.0

    /// Uncut picture to screen and back.
    static func shown(_ r: CGRect, cut: Bool) -> CGRect {
        cut ? CGRect(x: (r.minX - (1 - cutWidth) / 2) / cutWidth, y: r.minY, width: r.width / cutWidth, height: r.height) : r
    }
    static func source(_ p: CGPoint, cut: Bool) -> CGPoint {
        cut ? CGPoint(x: p.x * cutWidth + (1 - cutWidth) / 2, y: p.y) : p
    }

    var body: some View {
        GeometryReader { g in
            let others = boxes.faces.filter { $0 != boxes.target }
            Path { p in
                for f in others { p.addRoundedRect(in: place(f, g.size), cornerSize: CGSize(width: 8, height: 8)) }
            }
            .stroke(.white.opacity(0.7), lineWidth: 1)
            if let t = boxes.target {
                Corners().stroke(Theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    .frame(width: place(t, g.size).width, height: place(t, g.size).height)
                    .position(x: place(t, g.size).midX, y: place(t, g.size).midY)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }

    private func place(_ f: CGRect, _ s: CGSize) -> CGRect {
        let r = Self.shown(f, cut: cut)
        return CGRect(x: r.minX * s.width, y: r.minY * s.height, width: r.width * s.width, height: r.height * s.height)
    }
}

struct Corners: Shape {
    func path(in r: CGRect) -> Path {
        let l = min(r.width, r.height) * 0.25
        var p = Path()
        for (x, y, dx, dy) in [(r.minX, r.minY, l, l), (r.maxX, r.minY, -l, l), (r.maxX, r.maxY, -l, -l), (r.minX, r.maxY, l, -l)] {
            p.move(to: CGPoint(x: x + dx, y: y))
            p.addLine(to: CGPoint(x: x, y: y))
            p.addLine(to: CGPoint(x: x, y: y + dy))
        }
        return p
    }
}
