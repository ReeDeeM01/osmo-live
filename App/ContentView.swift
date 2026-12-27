import Combine
import SwiftUI
import UniformTypeIdentifiers

private enum Panel: String { case exposure, color, gimbal, monitor, presets, format }

struct ContentView: View {
    @ObservedObject var stream: LiveStream
    @ObservedObject var camera: CameraControl
    @ObservedObject var luts: LutStore
    @ObservedObject var tracker: FaceTracker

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
    // The open tab of each panel; the launch argument -tab picks one for screenshots.
    @State private var exposureTab = ContentView.tab(["iso", "shutter", "ev"])
    @State private var colorTab = ContentView.tab(["wb", "profile", "lut"])
    @State private var gimbalTab = ContentView.tab(["track", "follow", "stick", "path"])
    @State private var tuning = Follow.medium      // slider positions
    @State private var controls = true
    @State private var importing = false
    @State private var naming = false
    @State private var presetName = ""
    @State private var drag = CGSize.zero
    @State private var noticeTask: Task<Void, Never>?
    @State private var notice = ""
    private let ticker = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private static func tab(_ ids: [String]) -> String {
        ids.first { $0 == UserDefaults.standard.string(forKey: "tab") } ?? ids[0]
    }

    private var turns: Int { turnMode < 0 ? camera.sideways : turnMode }
    private var options: ViewOptions {
        ViewOptions(turns: turns, crop: vertical, zebra: Float(zebra) / 100, falseColor: falseColor, lut: lut)
    }

    var body: some View {
        stage
        .onAppear {
            tracker.set(turns: turns)
            tracker.steer = { x, y in if drag == .zero, !camera.moving { push(x, y) } }
        }
        .onChange(of: turns) { tracker.set(turns: $0) }
        .onChange(of: camera.moving) { if $0 { tracker.set(false) } }
        .onChange(of: camera.online) { if !$0 { tracker.set(false) } }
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
                await camera.selfTest(tracker) { stream.setProxy($0, turns: turns) }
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

    private var stage: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                picture(in: geo.size).frame(width: geo.size.width, height: geo.size.height)
            }
            .ignoresSafeArea()
            if !stream.isLive || !stream.message.isEmpty {
                Text(stream.message)
                    .font(.system(size: 15, weight: .medium)).multilineTextAlignment(.center).padding(18)
                    .glass(RoundedRectangle(cornerRadius: 18, style: .continuous)).padding(30)
            }
            GeometryReader { geo in
                if controls { chrome(wide: geo.size.width > geo.size.height).transition(.opacity) }
                else if camera.recording {
                    recordBadge.frame(maxWidth: .infinity).padding(.top, 8)
                }
            }
        }
        .foregroundColor(.white)
        .animation(.easeOut(duration: 0.2), value: controls)
        .animation(.easeOut(duration: 0.2), value: panel)
        .animation(.easeOut(duration: 0.2), value: notice)
        .onChange(of: camera.followBusy) { if !$0, let f = camera.follow { tuning = f } }
        .onChange(of: camera.follow) { if let f = $0, !camera.followBusy { tuning = f } }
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
        let cut = vertical && turns % 2 == 0
        return MetalVideo(renderer: stream.renderer)
            .frame(width: width, height: width / aspect)
            .overlay {
                if tracker.on { FaceOverlay(boxes: tracker.boxes, cut: cut) }
                if tall, let z = SafeZone(rawValue: zone), z != .off { SafeZoneView(zone: z) }
                if grid {
                    ThirdsGrid().stroke(.black.opacity(0.4), lineWidth: 2.5)
                    ThirdsGrid().stroke(.white.opacity(0.7), lineWidth: 0.8)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { p in
                let q = FaceOverlay.source(CGPoint(x: p.x / width, y: p.y * aspect / width), cut: cut)
                if tracker.pick(q) { Haptic.thump(); return }
                if controls, panel != nil { panel = nil } else { controls.toggle() }
            }
    }

    // MARK: screen

    private func chrome(wide: Bool) -> some View {
        VStack(spacing: 10) {
            topBar
            HStack(alignment: .top) {
                if histogram { HistogramView(data: stream.histogram) }
                Spacer()
                if stream.proxyOn { badge("PROXY", .orange) }
                if tracker.on { trackBadge }
            }
            if !notice.isEmpty {
                Text(notice).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glass(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            Spacer(minLength: 0)
            if wide {
                HStack(alignment: .bottom, spacing: 16) {
                    Spacer(minLength: 0)
                    VStack(spacing: 8) { openPanel; if panel == nil { dock } }.frame(maxWidth: 460)
                    Spacer(minLength: 0)
                    VStack(spacing: 14) { stickButton; recordButton; photoButton }
                }
            } else {
                openPanel
                dock
                HStack {
                    photoButton
                    Spacer()
                    recordButton
                    Spacer()
                    stickButton
                }
                .padding(.horizontal, 26)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 12, weight: .bold)).monospacedDigit()
            .padding(.horizontal, 10).padding(.vertical, 5).background(color, in: Capsule())
    }

    /// Always visible while the gimbal may move by itself; a tap stops it.
    private var trackBadge: some View {
        Button { Haptic.thump(); tracker.set(false) } label: {
            Label(tracker.locked ? "Urmăresc" : "Caut fața", systemImage: "xmark")
                .font(.system(size: 12, weight: .bold)).foregroundColor(tracker.locked ? .black : .white)
                .padding(.horizontal, 12).frame(height: 32)
                .background { if tracker.locked { Capsule().fill(Theme.accent) } }
                .glass(Capsule())
        }
        .buttonStyle(PressStyle()).accessibilityLabel("Oprește urmărirea")
    }

    private var recordBadge: some View { badge("● \(clock(camera.recordSeconds))", .red) }

    private var cardText: String {
        switch camera.cardState {
        case nil: return "–"
        case 0?: return "\(camera.remaining / 60) min"
        case 1?: return "fără card"
        default: return "card?"
        }
    }

    private var batteryIcon: String {
        switch camera.battery ?? 100 {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }

    private var topBar: some View {
        ZStack {
            HStack(spacing: 12) {
                Label(camera.battery.map { "\($0)%" } ?? "–", systemImage: batteryIcon)
                    .foregroundColor((camera.battery ?? 100) <= 20 ? .red : .white)
                Spacer()
                if stream.isLive, stream.fps < 15 {
                    Image(systemName: "wifi.exclamationmark").foregroundColor(Theme.accent)
                        .accessibilityLabel("Imagine sacadată, \(stream.fps) cadre pe secundă")
                }
                Label(cardText, systemImage: "sdcard")
                    .foregroundColor(camera.cardState.map { $0 != 0 } == true ? .red : .white)
            }
            if camera.recording { recordBadge } else {
                Button { Haptic.tick(); toggle(.format) } label: {
                    HStack(spacing: 5) {
                        Text(camera.known ? camera.settings.formatLabel : "–")
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(panel == .format ? 180 : 0))
                    }
                    .foregroundColor(panel == .format ? Theme.accent : .white)
                    .padding(.horizontal, 14).frame(height: 32).glass(Capsule())
                }
                .buttonStyle(PressStyle()).accessibilityLabel("Rezoluție și cadre")
            }
        }
        .font(.system(size: 13, weight: .semibold)).monospacedDigit().lineLimit(1)
        .shadow(color: .black.opacity(0.6), radius: 3)
        .padding(.horizontal, 6).frame(height: 34)
    }

    private func toggle(_ p: Panel) { panel = panel == p ? nil : p }

    private var dock: some View {
        HStack(spacing: 0) {
            DockButton(icon: "camera.aperture", title: "Expunere", on: panel == .exposure) { toggle(.exposure) }
            DockButton(icon: "paintpalette", title: "Culoare", on: panel == .color) { toggle(.color) }
            DockButton(icon: "move.3d", title: "Gimbal", on: panel == .gimbal) { toggle(.gimbal) }
            DockButton(icon: "viewfinder", title: "Ecran", on: panel == .monitor) { toggle(.monitor) }
            DockButton(icon: "star", title: "Preseturi", on: panel == .presets) { toggle(.presets) }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .glass(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var photoButton: some View { RoundButton(icon: "camera", label: "Poză") { camera.takePhoto() } }

    private var recordButton: some View {
        RecordButton(recording: camera.recording, enabled: camera.online) { camera.toggleRecord() }
    }

    private var stickButton: some View {
        let on = panel == .gimbal && gimbalTab == "stick"
        return RoundButton(icon: "dpad", label: "Joystick", on: on) {
            if on { panel = nil } else { gimbalTab = "stick"; panel = .gimbal }
        }
    }

    // MARK: panels

    @ViewBuilder private var openPanel: some View {
        if let panel {
            VStack(spacing: 12) {
                switch panel {
                case .exposure: exposurePanel
                case .color: colorPanel
                case .gimbal: gimbalPanel
                case .monitor: monitorPanel
                case .presets: presetPanel
                case .format: formatPanel
                }
            }
            .padding(12)
            .glass(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func hint(_ t: String) -> some View {
        Text(t).font(.system(size: 12)).foregroundColor(Theme.dim).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    private func value(_ v: String) -> String { camera.known ? v : "–" }

    private var isoText: String {
        camera.settings.manual ? Codes.iso.first { $0.code == camera.settings.iso }?.label ?? "?" : "Auto"
    }
    private var wbText: String {
        camera.settings.wb == 6 ? "\(Int(camera.settings.kelvin) * 100)K" : Codes.wb.first { $0.code == camera.settings.wb }?.label ?? "?"
    }

    // Built step by step: long array sums are very slow to compile.
    private var isoChoices: [Choice] {
        let s = camera.settings
        var c: [Choice] = [Choice(id: "Auto", icon: "a.circle", on: !s.manual, action: { camera.setManual(false) })]
        for i in Codes.iso {
            c.append(Choice(id: i.label, on: s.manual && s.iso == i.code, action: { camera.setISO(i.code) }))
        }
        return c
    }

    private var shutterChoices: [Choice] {
        let s = camera.settings
        var c: [Choice] = [Choice(id: "Auto", icon: "a.circle", on: !s.manual, action: { camera.setManual(false) })]
        c.append(Choice(id: "180°", icon: "wand.and.stars", on: s.manual && camera.auto180, action: { camera.enable180() }))
        for x in Codes.shutters {
            let on = s.manual && !camera.auto180 && s.shutter == x
            c.append(Choice(id: "1/\(x)", on: on, action: { camera.setShutter(x) }))
        }
        return c
    }

    private var evChoices: [Choice] {
        let s = camera.settings
        var c: [Choice] = [Choice(id: "Blocare", icon: s.aeLock ? "lock.fill" : "lock.open", on: s.aeLock,
                                  action: { camera.setLock(!s.aeLock) })]
        for code in UInt8(10)...UInt8(22) {     // 16 = 0, steps of 1/3
            c.append(Choice(id: Codes.ev(code), on: s.ev == code, action: { camera.setEV(code) }))
        }
        return c
    }

    private static let wbIcons: [UInt8: String] = [0: "a.circle", 1: "sun.max", 2: "cloud", 4: "lightbulb", 5: "light.max"]

    private var wbChoices: [Choice] {
        let s = camera.settings
        var c: [Choice] = []
        for w in Codes.wb {
            c.append(Choice(id: w.label, icon: Self.wbIcons[w.code], on: s.wb == w.code, action: { camera.setWhiteBalance(w.code) }))
        }
        for k in Codes.kelvin {
            let on = s.wb == 6 && Int(s.kelvin) == k
            c.append(Choice(id: "\(k * 100)K", on: on, action: { camera.setWhiteBalance(6, kelvin: UInt8(k)) }))
        }
        return c
    }

    private var colorChoices: [Choice] {
        Codes.colors.map { p in
            Choice(id: p.label, on: camera.settings.color == p.code, action: { camera.setColor(p.code) })
        }
    }

    private var lutChoices: [Choice] {
        var c: [Choice] = [Choice(id: "Fără", on: lut.isEmpty, action: { lut = "" })]
        for l in luts.all { c.append(Choice(id: l.name, on: lut == l.name, action: { lut = l.name })) }
        c.append(Choice(id: "Import .cube", icon: "plus", action: { importing = true }))
        return c
    }

    private func fpsChoices(_ r: CodeLabel) -> [Choice] {
        r.fps.map { f in
            let on = camera.settings.resolution == r.code && camera.settings.fps == f
            return Choice(id: "\(Codes.fps[f] ?? 0)", on: on, action: { camera.setFormat(r.code, f) })
        }
    }

    private var presetChoices: [Choice] {
        var c: [Choice] = [Choice(id: "Salvează", icon: "plus", action: { presetName = ""; naming = true })]
        for p in camera.presets {
            c.append(Choice(id: p.name, icon: "star.fill",
                            remove: { camera.presets.removeAll { $0.id == p.id } },
                            action: { lut = p.lut; camera.apply(p) }))
        }
        return c
    }

    private var exposureTabs: [TabItem] {
        let s = camera.settings
        let shutter = s.manual ? "1/\(s.shutter)" : "Auto"
        let ev = s.manual ? "M" : Codes.ev(s.ev)
        return [TabItem(id: "iso", icon: "sun.max", title: "ISO", value: value(isoText)),
                TabItem(id: "shutter", icon: "timer", title: "Shutter", value: value(shutter)),
                TabItem(id: "ev", icon: "plusminus", title: "EV", value: value(ev))]
    }

    private var colorTabs: [TabItem] {
        let profile = Codes.colors.first { $0.code == camera.settings.color }?.label ?? "?"
        return [TabItem(id: "wb", icon: "thermometer.sun", title: "Alb", value: value(wbText)),
                TabItem(id: "profile", icon: "circle.lefthalf.filled", title: "Profil", value: value(profile)),
                TabItem(id: "lut", icon: "camera.filters", title: "LUT", value: lut.isEmpty ? "Fără" : lut)]
    }

    @ViewBuilder private var exposurePanel: some View {
        PanelTabs(items: exposureTabs, selected: $exposureTab)
        switch exposureTab {
        case "shutter": ChoiceStrip(choices: shutterChoices).id("shutter")
        case "ev":
            if camera.settings.manual { hint("EV se aplică doar pe expunere Auto") }
            else { ChoiceStrip(choices: evChoices).id("ev") }
        default: ChoiceStrip(choices: isoChoices).id("iso")
        }
    }

    @ViewBuilder private var colorPanel: some View {
        PanelTabs(items: colorTabs, selected: $colorTab)
        switch colorTab {
        case "profile": ChoiceStrip(choices: colorChoices).id("profile")
        case "lut":
            ChoiceStrip(choices: lutChoices).id("lut")
            hint("LUT-ul se vede doar pe telefon, nu în filmare")
        default: ChoiceStrip(choices: wbChoices).id("wb")
        }
    }

    @ViewBuilder private var formatPanel: some View {
        ForEach(Codes.resolutions, id: \.code) { r in
            HStack(spacing: 10) {
                Text(r.label).font(.system(size: 14, weight: .bold)).frame(width: 50, alignment: .leading)
                ChoiceStrip(choices: fpsChoices(r))
            }
        }
        hint("cadre pe secundă")
    }

    private func toggleZone(_ z: SafeZone) { zone = zone == z.rawValue ? SafeZone.off.rawValue : z.rawValue }

    @ViewBuilder private var monitorPanel: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 5), spacing: 7) {
            Tile(icon: "rectangle.portrait", title: "9:16", on: vertical) { vertical.toggle() }
            Tile(icon: "grid", title: "Grid", on: grid) { grid.toggle() }
            Tile(icon: "play.rectangle", title: "Reels", on: zone == SafeZone.reels.rawValue) { toggleZone(.reels) }
            Tile(icon: "music.note", title: "TikTok", on: zone == SafeZone.tiktok.rawValue) { toggleZone(.tiktok) }
            Tile(icon: "rotate.right", title: turnMode < 0 ? "Rotire auto" : "\(turnMode * 90)°", on: turnMode >= 0) {
                turnMode = turnMode >= 3 ? -1 : turnMode + 1
            }
            Tile(icon: "line.diagonal", title: zebra == 0 ? "Zebră" : "Zebră \(zebra)", on: zebra != 0) {
                zebra = zebra == 0 ? 95 : zebra == 95 ? 70 : 0
            }
            Tile(icon: "thermometer.medium", title: "False color", on: falseColor) { falseColor.toggle() }
            Tile(icon: "chart.bar.fill", title: "Histogramă", on: histogram) { histogram.toggle() }
            Tile(icon: "iphone", title: stream.proxyOn ? "Stop proxy" : "Proxy", on: stream.proxyOn) {
                stream.setProxy(!stream.proxyOn, turns: turns)
            }
            Tile(icon: "link", title: "Proxy + REC", on: autoProxy) { autoProxy.toggle() }
        }
    }

    @ViewBuilder private var presetPanel: some View {
        ChoiceStrip(choices: presetChoices)
        hint(camera.presets.isEmpty ? "Reglează camera, apoi salvează cu numele clientului"
                                    : "Atinge ca să aplici, ține apăsat ca să ștergi")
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
        push(shape(drag.width), shape(drag.height))
    }

    /// Gimbal speed along the screen's axes (right, down), 0.1 degree/s.
    private func push(_ x: Double, _ y: Double) {
        let raw: (Double, Double)
        switch turns & 3 {
        case 1: raw = (y, -x)
        case 2: raw = (-x, -y)
        case 3: raw = (-y, x)
        default: raw = (x, y)
        }
        camera.joystick(right: raw.0, up: -raw.1)
    }

    @ViewBuilder private var gimbalPanel: some View {
        PanelTabs(items: [
            TabItem(id: "track", icon: "face.dashed", title: "Față"),
            TabItem(id: "follow", icon: "figure.walk", title: "Follow"),
            TabItem(id: "stick", icon: "dpad", title: "Joystick"),
            TabItem(id: "path", icon: "point.topleft.down.curvedto.point.bottomright.up", title: "Traseu"),
        ], selected: $gimbalTab)
        switch gimbalTab {
        case "stick":
            ZStack {
                stick
                HStack {
                    Spacer()
                    RoundButton(icon: "scope", label: "Centrează gimbalul") { camera.center() }
                }
                .padding(.trailing, 8)
            }
        case "path": pathTab
        case "follow": followTab
        default: trackTab
        }
    }

    @ViewBuilder private var trackTab: some View {
        HStack(spacing: 7) {
            Tile(icon: "person.fill.viewfinder", title: tracker.on ? "Oprește" : "Urmărește", on: tracker.on) {
                if !tracker.on, !camera.online { show("Camera nu e conectată") }
                else if !tracker.on, camera.moving { show("Așteaptă să se termine traseul") }
                else { tracker.set(!tracker.on) }
            }
            Tile(icon: tracker.fast ? "hare.fill" : "tortoise.fill", title: tracker.fast ? "Rapid" : "Lin") { tracker.fast.toggle() }
            Tile(icon: tracker.high ? "align.vertical.top" : "align.vertical.center", title: tracker.high ? "Fața sus" : "Fața la mijloc") {
                tracker.high.toggle()
            }
        }
        hint(!tracker.error.isEmpty ? "Detectare: \(tracker.error)"
             : tracker.on ? "Atinge altă față ca să o urmărești pe ea" : "Gimbalul ține fața în cadru")
    }

    private func chooseFollow(_ f: Follow) { tuning = f; camera.setFollow(f) }

    private func tune(_ part: WritableKeyPath<Follow, Int>) -> Binding<Double> {
        Binding(get: { Double(tuning[keyPath: part]) }, set: { tuning[keyPath: part] = Int($0) })
    }

    @ViewBuilder private var followTab: some View {
        HStack(spacing: 7) {
            Tile(icon: "tortoise.fill", title: "Lent", on: camera.follow == .slow) { chooseFollow(.slow) }
            Tile(icon: "figure.walk", title: "Mediu", on: camera.follow == .medium) { chooseFollow(.medium) }
            Tile(icon: "hare.fill", title: "Rapid", on: camera.follow == .fast) { chooseFollow(.fast) }
        }
        VStack(spacing: 2) {
            LabeledSlider(icon: "speedometer", title: "Viteză", value: tune(\.speed), range: 1...100) { camera.setFollow(tuning) }
            LabeledSlider(icon: "waveform.path", title: "Accelerație", value: tune(\.accel), range: 1...30) { camera.setFollow(tuning) }
            LabeledSlider(icon: "hand.raised", title: "Zonă moartă", value: tune(\.deadband), range: 0...30, unit: "°") { camera.setFollow(tuning) }
        }
        .opacity(camera.follow == nil ? 0.4 : 1).disabled(camera.follow == nil)
        if camera.followBusy { hint("Se aplică…") }
        else if camera.follow == nil { hint("Aștept valorile de la gimbal") }
    }

    @ViewBuilder private var pathTab: some View {
        HStack(spacing: 7) {
            Tile(icon: camera.pointA == nil ? "a.circle" : "a.circle.fill", title: camera.pointA == nil ? "Salvează A" : "A salvat",
                 on: camera.pointA != nil) { camera.savePoint(first: true) }
            Tile(icon: camera.pointB == nil ? "b.circle" : "b.circle.fill", title: camera.pointB == nil ? "Salvează B" : "B salvat",
                 on: camera.pointB != nil) { camera.savePoint(first: false) }
            Tile(icon: "point.topleft.down.curvedto.point.bottomright.up", title: "Pornire lină", on: moveSmooth) { moveSmooth.toggle() }
            Tile(icon: "record.circle", title: "Cu REC", on: moveRecord) { moveRecord.toggle() }
        }
        LabeledSlider(icon: "timer", title: "Durată", value: $moveSeconds, range: 2...60, unit: " s")
        Button {
            Haptic.thump()
            if camera.moving { camera.haltMove() }
            else if camera.pointA == nil || camera.pointB == nil { show("Salvează întâi pozițiile A și B") }
            else { camera.runMove(seconds: moveSeconds, smooth: moveSmooth, record: moveRecord) }
        } label: {
            Label(camera.moving ? "Stop" : "Pornește A → B", systemImage: camera.moving ? "stop.fill" : "play.fill")
                .font(.system(size: 15, weight: .semibold)).foregroundColor(camera.moving ? .white : .black)
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(camera.moving ? Color.red : Theme.accent, in: Capsule())
        }
        .buttonStyle(PressStyle())
    }
}
