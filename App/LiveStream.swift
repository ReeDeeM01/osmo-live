import AVFoundation
import SwiftUI
import UIKit
import VideoToolbox

/// Decodes access units. Called only from the core's network thread,
/// one session at a time; settings from the main thread go through the lock.
private final class FrameSink {
    private let onStatus: (Int, String) -> Void
    private let onPicture: (CVPixelBuffer) -> Void
    private let onHistogram: ([Float]) -> Void
    private let onProxy: (Bool, String) -> Void
    private var format: CMVideoFormatDescription?
    private var parameterSets = Data()
    private var decoder: VTDecompressionSession?
    private var needsKey = true
    private var proxy: ProxyRecorder?
    private var frames = 0

    private let lock = NSLock()
    private var shown = 0, failed = 0
    private var wantHistogram = false, wantProxy = false, proxyTurns = 0

    init(onStatus: @escaping (Int, String) -> Void, onPicture: @escaping (CVPixelBuffer) -> Void,
         onHistogram: @escaping ([Float]) -> Void, onProxy: @escaping (Bool, String) -> Void) {
        self.onStatus = onStatus
        self.onPicture = onPicture
        self.onHistogram = onHistogram
        self.onProxy = onProxy
    }

    private func locked<T>(_ f: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return f()
    }

    var counters: (shown: Int, failed: Int) { locked { (shown, failed) } }
    func setHistogram(_ on: Bool) { locked { wantHistogram = on } }
    func setProxy(_ on: Bool, turns: Int) { locked { wantProxy = on; proxyTurns = turns } }

    func status(_ state: Int, _ detail: String) {
        if state == Int(OSMO_CONNECTING) { reset() }
        if state == Int(OSMO_LOST) { endProxy() }
        onStatus(state, detail)
    }

    func reset() {
        needsKey = true
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
    }

    func endProxy() {
        guard let p = proxy else { return }
        proxy = nil
        locked { wantProxy = false }
        p.finish { [onProxy] text in onProxy(false, text) }
    }

    func frame(_ avcc: UnsafeBufferPointer<UInt8>, sps: UnsafeBufferPointer<UInt8>,
               pps: UnsafeBufferPointer<UInt8>, isKey: Bool) {
        if needsKey && !isKey { return }
        if isKey {
            var sets = Data(sps)
            sets.append(contentsOf: pps)
            if sets != parameterSets || format == nil || decoder == nil {
                endProxy()  // the file cannot change format midway
                reset()
                format = Self.makeFormat(sps: sps, pps: pps)
                parameterSets = sets
                makeDecoder()
            }
        }
        guard let format, let decoder, let sample = Self.makeSample(avcc, format: format, isKey: isKey) else {
            locked { failed += 1 }
            reset()
            return
        }
        needsKey = false
        record(sample, format, isKey)
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            self?.decoded(status, image)
        }
        if status != noErr {
            locked { failed += 1 }
            reset()
        }
    }

    private func record(_ sample: CMSampleBuffer, _ format: CMVideoFormatDescription, _ isKey: Bool) {
        let (want, turns) = locked { (wantProxy, proxyTurns) }
        if want && proxy == nil && isKey {
            do {
                proxy = try ProxyRecorder(format: format, turns: turns)
                onProxy(true, "")
            } catch {
                locked { wantProxy = false }
                onProxy(false, "Proxy: \(error.localizedDescription)")
            }
        }
        if !want { endProxy() }
        proxy?.append(sample)
    }

    private func decoded(_ status: OSStatus, _ image: CVImageBuffer?) {
        guard status == noErr, let image else {
            locked { failed += 1 }
            return
        }
        let histogram: Bool = locked {
            shown += 1
            frames += 1
            return wantHistogram && frames % 4 == 0
        }
        onPicture(image)
        if histogram { onHistogram(Self.histogram(image)) }
    }

    private static func histogram(_ b: CVPixelBuffer) -> [Float] {
        var bins = [Int](repeating: 0, count: 64)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        for y in stride(from: 0, to: CVPixelBufferGetHeightOfPlane(b, 0), by: 6) {
            for x in stride(from: 0, to: CVPixelBufferGetWidthOfPlane(b, 0), by: 6) {
                let v = (Int(base[y * row + x]) - 16) * 64 / 220
                bins[max(0, min(63, v))] += 1
            }
        }
        let top = Float(max(1, bins.max() ?? 1))
        return bins.map { (Float($0) / top).squareRoot() }
    }

    private func makeDecoder() {
        guard let format else { return }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()
        ]
        var out: VTDecompressionSession?
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                     imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                     decompressionSessionOut: &out)
        if let out { VTSessionSetProperty(out, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
        decoder = out
    }

    private static func makeFormat(sps: UnsafeBufferPointer<UInt8>,
                                   pps: UnsafeBufferPointer<UInt8>) -> CMVideoFormatDescription? {
        guard let s = sps.baseAddress, let p = pps.baseAddress else { return nil }
        var out: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: nil, parameterSetCount: 2, parameterSetPointers: [s, p],
            parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
            formatDescriptionOut: &out)
        return status == noErr ? out : nil
    }

    private static func makeSample(_ data: UnsafeBufferPointer<UInt8>, format: CMVideoFormatDescription,
                                   isKey: Bool) -> CMSampleBuffer? {
        guard let base = data.baseAddress else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block,
            CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: data.count) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample
        else { return nil }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(list) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(isKey ? kCFBooleanFalse : kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// Hands over only the newest picture, so a busy screen skips frames instead of
/// building up delay.
private final class LatestPicture {
    private let lock = NSLock()
    private var picture: CVPixelBuffer?

    /// True when the main thread has to be woken up.
    func put(_ p: CVPixelBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wake = picture == nil
        picture = p
        return wake
    }

    func take() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let p = picture
        picture = nil
        return p
    }
}

/// Changes 6 times a second; separate so it does not redraw the whole screen.
final class HistogramData: ObservableObject {
    @Published var bins: [Float] = []
}

final class LiveStream: ObservableObject {
    @Published private(set) var message = "Pornesc..."
    @Published private(set) var isLive = false
    @Published private(set) var fps = 0
    @Published private(set) var errors = 0
    @Published private(set) var proxyOn = false
    @Published var notice = ""
    private(set) var proxyResult = ""
    private(set) var drawn = 0          // pictures shown since the start
    var decoded: Int { sink?.counters.shown ?? 0 }

    let renderer = VideoRenderer()
    let histogram = HistogramData()
    var onPicture: (CVPixelBuffer) -> Void = { _ in }   // set before start; runs on the decoder's thread
    private let queue = DispatchQueue(label: "osmo.video")  // start/stop never overlap
    private var client: OpaquePointer?                       // only used on `queue`
    private var retained: Unmanaged<FrameSink>?              // only used on `queue`
    private var sink: FrameSink?
    private var running = false
    private var session = 0
    private var timer: Timer?
    private var lastShown = 0
    private var wantHistogram = false

    func start() {
        guard !running else { return }
        running = true
        session += 1
        let id = session
        let latest = LatestPicture()
        drawn = 0
        let watch = onPicture
        let sink = FrameSink(onStatus: { [weak self] state, detail in
            DispatchQueue.main.async {
                guard let self, self.session == id, self.running else { return }
                self.update(state, detail)
            }
        }, onPicture: { [weak self] picture in
            watch(picture)
            guard latest.put(picture) else { return }
            DispatchQueue.main.async {
                guard let newest = latest.take(), let self, self.running else { return }
                self.renderer.show(newest)
                self.drawn += 1
            }
        }, onHistogram: { [weak self] bins in
            DispatchQueue.main.async { self?.histogram.bins = bins }
        }, onProxy: { [weak self] on, text in
            DispatchQueue.main.async {
                self?.proxyOn = on
                if !text.isEmpty {
                    self?.notice = text
                    self?.proxyResult = text
                }
            }
        })
        sink.setHistogram(wantHistogram)
        self.sink = sink
        lastShown = 0
        let host = UserDefaults.standard.string(forKey: "host") ?? "192.168.1.3"
        let port = UserDefaults.standard.integer(forKey: "port")
        queue.async {
            let ctx = Unmanaged.passRetained(sink)
            self.retained = ctx
            self.client = osmo_start(host, Int32(port == 0 ? 9000 : port), { ctx, state, detail in
                Unmanaged<FrameSink>.fromOpaque(ctx!).takeUnretainedValue()
                    .status(Int(state), detail.map { String(cString: $0) } ?? "")
            }, { ctx, avcc, avccLen, sps, spsLen, pps, ppsLen, isKey in
                autoreleasepool {
                    Unmanaged<FrameSink>.fromOpaque(ctx!).takeUnretainedValue()
                        .frame(UnsafeBufferPointer(start: avcc, count: avccLen),
                               sps: UnsafeBufferPointer(start: sps, count: spsLen),
                               pps: UnsafeBufferPointer(start: pps, count: ppsLen), isKey: isKey != 0)
                }
            }, ctx.toOpaque())
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let c = self.sink?.counters else { return }
            let now = c.shown - self.lastShown
            self.lastShown = c.shown
            if self.fps != now { self.fps = now }
            if self.errors != c.failed { self.errors = c.failed }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        timer?.invalidate()
        isLive = false
        message = "Oprit"
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask {
            UIApplication.shared.endBackgroundTask(task)
        }
        let sink = self.sink
        queue.async {
            osmo_stop(self.client)
            self.client = nil
            sink?.endProxy()
            sink?.reset()
            self.retained?.release()
            self.retained = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    func setHistogram(_ on: Bool) {
        wantHistogram = on
        sink?.setHistogram(on)
    }

    func setProxy(_ on: Bool, turns: Int) {
        if on && !isLive { notice = "Proxy: nu am imagine"; return }
        sink?.setProxy(on, turns: turns)
        if on { notice = "Proxy pornește la următorul cadru cheie" }
    }

    private func update(_ state: Int, _ detail: String) {
        isLive = state == Int(OSMO_LIVE)
        switch state {
        case Int(OSMO_CONNECTING): message = "Mă conectez la cameră..."
        case Int(OSMO_NO_WIFI):
            message = "Conectează iPhone-ul la Wi-Fi-ul OSMO_...\n(Configurări > Wi-Fi)"
        case Int(OSMO_WAITING_KEY): message = "Conectat, aștept imaginea..."
        case Int(OSMO_LIVE): message = renderer.error ?? ""
        default: message = "Fără video, reîncerc...\n\(detail)"
        }
    }
}
