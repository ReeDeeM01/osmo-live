import Combine
import SwiftUI
import UniformTypeIdentifiers

private enum Panel: String { case iso, shutter, wb, ev, format, gimbal, view, presets }

struct ContentView: View {
    @ObservedObject var stream: LiveStream
    @ObservedObject var camera: CameraControl
    @ObservedObject var luts: LutStore

    @AppStorage("grid") private var grid = true
    @AppStorage("vertical") private var vertical = true
    @AppStorage("turnMode") private var turnMode = -1       // -1 = follow the Osmo
    @AppStorage("zone") private var zone = SafeZone.reels.rawValue
    @AppStorage("zebra") private var zebra = 0              // percent, 0 = off
    @AppStorage("falseColor") private var falseColor = false
    @AppStorage("histogram") private var histogram = false
    @AppStorage("lut") private var lut = ""
    @AppStorage("autoProxy") private var autoProxy = false
    @AppStorage("moveSeconds") private var moveSeconds = 6.0
    @AppStorage("moveSmooth") private var moveSmooth = true
    @AppStorage("moveRecord") private var moveRecord = false

    @State private var panel = Panel(rawValue: UserDefaults.standard.string(forKey: "panel") ?? "")
    @State private var controls = true
    @State private var importing = false
    @State private var naming = false
    @State private var presetName = ""
    @State private var drag = CGSize.zero
    @State private var noticeTask: Task<Void, Never>?
    @State private var notice = ""
    private let ticker = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var turns: Int { turnMode < 0 ? camera.sideways : turnMode }
    private var options: ViewOptions {
        ViewOptions(turns: turns, crop: vertical, zebra: Float(zebra) / 100, falseColor: falseColor, lut: lut)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                picture(in: geo.size).frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()
            if !stream.isLive || !stream.message.isEmpty {
                Text(stream.message)
                    .multilineTextAlignment(.center).padding(16)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12)).padding()
            }
            if controls {
                VStack(spacing: 8) {
                    topBar
                    HStack(alignment: .top) {
                        if histogram { HistogramView(data: stream.histogram) }
                        Spacer()
                        if stream.proxyOn { badge("PROXY", .orange) }
                    }
                    if !notice.isEmpty {
                        Text(notice).font(.footnote).padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.black.opacity(0.8), in: Capsule())
                    }
                    Spacer()
                    if panel == .gimbal { stick }
                    if let panel { panelView(panel) }
                    parameterBar
                    mainBar
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            } else if camera.recording {
                VStack { badge("REC \(clock(camera.recordSeconds))", .red); Spacer() }.padding(8)
            }
        }
        .onAppear { sync(); camera.onRecording = { on in if autoProxy { stream.setProxy(on, turns: turns) } } }
        .onChange(of: options) { _ in sync() }
        .onChange(of: histogram) { stream.setHistogram($0) }
        .onChange(of: camera.notice) { show($0); if !$0.isEmpty { camera.notice = "" } }
        .onChange(of: stream.notice) { show($0); if !$0.isEmpty { stream.notice = "" } }
        .onChange(of: luts.error) { if let e = $0 { show(e); luts.error = nil } }
        .onReceive(ticker) { _ in steer() }
        #if DEBUG
        .task {
            if UserDefaults.standard.bool(forKey: "selftest") {
                await camera.selfTest { stream.setProxy($0, turns: turns) }
                let d0 = stream.decoded, s0 = stream.drawn
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                print("SELFVIDEO decoded=\((stream.decoded - d0) / 6)fps drawn=\((stream.drawn - s0) / 6)fps errors=\(stream.errors) proxy=\(stream.proxyResult)")
            }
        }
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data]) {
            if case .success(let url) = $0 { luts.add(url) }
        }
        .alert("Salvează setările camerei", isPresented: $naming) {
            TextField("de ex. KAN interior", text: $presetName)
            Button("Salvează") {
                let n = presetName.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { camera.savePreset(n, lut: lut) }
            }
            Button("Renunță", role: .cancel) {}
        }
    }

    private func sync() {
        stream.setHistogram(histogram)
        stream.renderer.update(options, lut: luts.named(lut))
    }

    private func show(_ text: String) {
        guard !text.isEmpty else { return }
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { notice = "" }
        }
    }

    private func clock(_ s: Int) -> String { String(format: "%02d:%02d", s / 60, s % 60) }

    // MARK: picture

    private func picture(in area: CGSize) -> some View {
        let tall = turns % 2 != 0 || vertical
        let aspect: CGFloat = tall ? 9.0 / 16.0 : 16.0 / 9.0
        let width = min(area.width, area.height * aspect)
        return MetalVideo(renderer: stream.renderer)
            .frame(width: width, height: width / aspect)
            .overlay {
                if tall, let z = SafeZone(rawValue: zone), z != .off { SafeZoneView(zone: z) }
                if grid {
                    ThirdsGrid().stroke(.black.opacity(0.4), lineWidth: 2.5)
                    ThirdsGrid().stroke(.white.opacity(0.7), lineWidth: 0.8)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { controls.toggle() }
    }

    // MARK: bars

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption.bold()).monospacedDigit().padding(.horizontal, 9).padding(.vertical, 4)
            .background(color, in: Capsule())
    }

    private var cardText: String {
        switch camera.cardState {
        case nil: return "–"
        case 0?: return "\(camera.remaining / 60) min"
        case 1?: return "fără card"
        default: return "card?"
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Label(camera.battery.map { "\($0)%" } ?? "–", systemImage: "battery.75")
                .foregroundColor((camera.battery ?? 100) <= 20 ? .red : .white)
            Label(cardText, systemImage: "sdcard")
                .foregroundColor(camera.cardState.map { $0 != 0 } == true ? .red : .white)
            Spacer(minLength: 4)
            if camera.recording { badge("REC \(clock(camera.recordSeconds))", .red) }
            Spacer(minLength: 4)
            Button(camera.known ? camera.settings.formatLabel : "–") { toggle(.format) }
            Text("\(stream.fps) fps").foregroundColor(stream.errors > 0 ? .yellow : .gray)
        }
        .font(.caption.weight(.semibold)).monospacedDigit().foregroundColor(.white).lineLimit(1)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.black.opacity(0.6), in: Capsule())
    }

    private func toggle(_ p: Panel) { panel = panel == p ? nil : p }

    private func parameter(_ title: String, _ value: String, _ p: Panel) -> some View {
        Button { toggle(p) } label: {
            VStack(spacing: 1) {
                Text(title).font(.caption2).foregroundColor(.white.opacity(0.65))
                Text(camera.known ? value : "–").font(.subheadline.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(panel == p ? Color.blue.opacity(0.8) : .black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            .foregroundColor(.white)
        }
    }

    private var isoText: String {
        camera.settings.manual ? Codes.iso.first { $0.code == camera.settings.iso }?.label ?? "?" : "Auto"
    }
    private var wbText: String {
        camera.settings.wb == 6 ? "\(Int(camera.settings.kelvin) * 100)K" : Codes.wb.first { $0.code == camera.settings.wb }?.label ?? "?"
    }

    private var parameterBar: some View {
        HStack(spacing: 6) {
            parameter("ISO", isoText, .iso)
            parameter("SHUTTER", camera.settings.manual ? "1/\(camera.settings.shutter)" : "Auto", .shutter)
            parameter("WB", wbText, .wb)
            parameter("EV", camera.settings.manual ? "M" : Codes.ev(camera.settings.ev), .ev)
        }
    }

    private func tool(_ icon: String, _ p: Panel) -> some View {
        Button { toggle(p) } label: {
            Image(systemName: icon).font(.title3).frame(width: 50, height: 50)
                .background(panel == p ? Color.blue : .black.opacity(0.6), in: Circle()).foregroundColor(.white)
        }
    }

    private var mainBar: some View {
        HStack {
            tool("slider.horizontal.3", .view)
            Spacer()
            tool("star", .presets)
            Spacer()
            Button { camera.toggleRecord() } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 76, height: 76)
                    RoundedRectangle(cornerRadius: camera.recording ? 8 : 32).fill(.red)
                        .frame(width: camera.recording ? 34 : 64, height: camera.recording ? 34 : 64)
                }
                .opacity(camera.online ? 1 : 0.4)
            }
            .accessibilityLabel(camera.recording ? "Oprește REC" : "REC")
            Spacer()
            Button { camera.takePhoto() } label: {
                Image(systemName: "camera").font(.title3).frame(width: 50, height: 50)
                    .background(.black.opacity(0.6), in: Circle()).foregroundColor(.white)
            }
            Spacer()
            tool("move.3d", .gimbal)
        }
    }

    // MARK: panels

    private func row<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 7) { content() } }
    }

    private func caption(_ t: String) -> some View {
        Text(t).font(.caption2).foregroundColor(.white.opacity(0.65)).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func panelView(_ p: Panel) -> some View {
        VStack(spacing: 8) {
            switch p {
            case .iso:
                row {
                    Chip(text: "Auto", on: !camera.settings.manual) { camera.setManual(false) }
                    ForEach(Codes.iso, id: \.code) { i in
                        Chip(text: i.label, on: camera.settings.manual && camera.settings.iso == i.code) { camera.setISO(i.code) }
                    }
                }
            case .shutter:
                row {
                    Chip(text: "Auto", on: !camera.settings.manual) { camera.setManual(false) }
                    Chip(text: "180°", on: camera.settings.manual && camera.auto180) { camera.enable180() }
                    ForEach(Codes.shutters, id: \.self) { x in
                        Chip(text: "1/\(x)", on: camera.settings.manual && camera.settings.shutter == x) { camera.setShutter(x) }
                    }
                }
            case .wb:
                row {
                    ForEach(Codes.wb, id: \.code) { w in
                        Chip(text: w.label, on: camera.settings.wb == w.code) { camera.setWhiteBalance(w.code) }
                    }
                    ForEach(Codes.kelvin, id: \.self) { k in
                        Chip(text: "\(k * 100)K", on: camera.settings.wb == 6 && Int(camera.settings.kelvin) == k) {
                            camera.setWhiteBalance(6, kelvin: UInt8(k))
                        }
                    }
                }
            case .ev:
                if camera.settings.manual { caption("EV se aplică doar pe Auto") }
                row {
                    Chip(text: "Blocare AE", on: camera.settings.aeLock) { camera.setLock(!camera.settings.aeLock) }
                    ForEach([0, 1, 2, 3, 4, 5, 6, -1, -2, -3, -4, -5, -6], id: \.self) { e in
                        Chip(text: Codes.ev(UInt8(16 + e)), on: Int(camera.settings.ev) == 16 + e) { camera.setEV(UInt8(16 + e)) }
                    }
                }
            case .format: formatPanel
            case .gimbal: gimbalPanel
            case .view: viewPanel
            case .presets: presetPanel
            }
        }
        .padding(10)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 14))
    }

    private var formatPanel: some View {
        VStack(spacing: 7) {
            HStack {
                Text("Culoare").font(.caption.bold()).frame(width: 52, alignment: .leading)
                row {
                    ForEach(Codes.colors, id: \.code) { c in
                        Chip(text: c.label, on: camera.settings.color == c.code) { camera.setColor(c.code) }
                    }
                }
            }
            ForEach(Codes.resolutions, id: \.code) { r in
                HStack {
                    Text(r.label).font(.subheadline.bold()).frame(width: 52, alignment: .leading)
                    row {
                        ForEach(r.fps, id: \.self) { f in
                            Chip(text: "\(Codes.fps[f] ?? 0)", on: camera.settings.resolution == r.code && camera.settings.fps == f) {
                                camera.setFormat(r.code, f)
                            }
                        }
                    }
                }
            }
        }
    }

    private var viewPanel: some View {
        VStack(spacing: 7) {
            row {
                Chip(text: "9:16", on: vertical) { vertical.toggle() }
                Chip(text: "Grid", on: grid) { grid.toggle() }
                ForEach([SafeZone.reels, .tiktok], id: \.self) { z in
                    Chip(text: z.rawValue, on: zone == z.rawValue) { zone = zone == z.rawValue ? SafeZone.off.rawValue : z.rawValue }
                }
            }
            row {
                Chip(text: "Rotire auto", on: turnMode < 0) { turnMode = -1 }
                ForEach(0..<4, id: \.self) { t in Chip(text: "\(t * 90)°", on: turnMode == t) { turnMode = t } }
            }
            row {
                Chip(text: "Zebră 95", on: zebra == 95) { zebra = zebra == 95 ? 0 : 95 }
                Chip(text: "Zebră 70", on: zebra == 70) { zebra = zebra == 70 ? 0 : 70 }
                Chip(text: "False color", on: falseColor) { falseColor.toggle() }
                Chip(text: "Histogramă", on: histogram) { histogram.toggle() }
            }
            row {
                Chip(text: "Fără LUT", on: lut.isEmpty) { lut = "" }
                ForEach(luts.all, id: \.name) { l in Chip(text: l.name, on: lut == l.name) { lut = l.name } }
                Chip(text: "+ .cube") { importing = true }
            }
            row {
                Chip(text: stream.proxyOn ? "Oprește proxy" : "Proxy acum", on: stream.proxyOn) { stream.setProxy(!stream.proxyOn, turns: turns) }
                Chip(text: "Proxy odată cu REC", on: autoProxy) { autoProxy.toggle() }
            }
        }
    }

    private var presetPanel: some View {
        VStack(spacing: 7) {
            row {
                Chip(text: "+ Salvează setările") { presetName = ""; naming = true }
                ForEach(camera.presets) { p in
                    Chip(text: p.name) { lut = p.lut; camera.apply(p) }
                        .contextMenu {
                            Button("Șterge", role: .destructive) { camera.presets.removeAll { $0.id == p.id } }
                        }
                }
            }
            caption(camera.presets.isEmpty ? "Reglează camera, apoi salvează cu numele clientului"
                                           : "Atinge ca să aplici, ține apăsat ca să ștergi")
        }
    }

    // MARK: gimbal

    private var stick: some View {
        let radius: CGFloat = 65
        return ZStack {
            Circle().fill(.black.opacity(0.35))
            Circle().stroke(.white.opacity(0.6), lineWidth: 1.5)
            Circle().fill(.white.opacity(0.85)).frame(width: 48, height: 48).offset(drag)
        }
        .frame(width: radius * 2, height: radius * 2)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { g in
                let l = max(1, hypot(g.translation.width, g.translation.height) / radius)
                drag = CGSize(width: g.translation.width / l, height: g.translation.height / l)
            }
            .onEnded { _ in
                drag = .zero
                camera.joystick(right: 0, up: 0)
            })
        .onDisappear { drag = .zero }
    }

    /// Sends the stick position 10 times a second, turned into the camera's own axes.
    private func steer() {
        guard drag != .zero else { return }
        func shape(_ v: CGFloat) -> Double {
            let x = Double(v) / 65
            return abs(x) < 0.08 ? 0 : (x < 0 ? -1 : 1) * x * x * 250
        }
        let x = shape(drag.width), y = shape(drag.height)
        let raw: (Double, Double)
        switch turns & 3 {
        case 1: raw = (y, -x)
        case 2: raw = (-x, -y)
        case 3: raw = (-y, x)
        default: raw = (x, y)
        }
        camera.joystick(right: raw.0, up: -raw.1)
    }

    private var gimbalPanel: some View {
        VStack(spacing: 8) {
            row {
                Chip(text: "Centru") { camera.center() }
                Chip(text: camera.pointA == nil ? "Salvează A" : "A ✓", on: camera.pointA != nil) { camera.savePoint(first: true) }
                Chip(text: camera.pointB == nil ? "Salvează B" : "B ✓", on: camera.pointB != nil) { camera.savePoint(first: false) }
                Chip(text: "Lin", on: moveSmooth) { moveSmooth.toggle() }
                Chip(text: "Cu REC", on: moveRecord) { moveRecord.toggle() }
            }
            HStack {
                Slider(value: $moveSeconds, in: 2...60, step: 1)
                Text("\(Int(moveSeconds)) s").font(.subheadline).monospacedDigit().frame(width: 46)
                Chip(text: camera.moving ? "STOP" : "A → B", on: true) {
                    if camera.moving { camera.haltMove() }
                    else if camera.pointA == nil || camera.pointB == nil { show("Salvează întâi pozițiile A și B") }
                    else { camera.runMove(seconds: moveSeconds, smooth: moveSmooth, record: moveRecord) }
                }
            }
        }
    }
}
