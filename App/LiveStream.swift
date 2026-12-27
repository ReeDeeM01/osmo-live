import AVFoundation
import SwiftUI
import UIKit

/// Turns access units into sample buffers and hands them to the display layer.
/// Called only from the core's network thread, one session at a time.
private final class FrameSink {
    let layer: AVSampleBufferDisplayLayer
    let onStatus: (Int, String) -> Void
    private var format: CMVideoFormatDescription?
    private var parameterSets = Data()
    private var needsKey = true
    private let lock = NSLock()
    private var shown = 0
    private var failed = 0

    init(layer: AVSampleBufferDisplayLayer, onStatus: @escaping (Int, String) -> Void) {
        self.layer = layer
        self.onStatus = onStatus
    }

    var counters: (shown: Int, failed: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (shown, failed)
    }

    private func count(ok: Bool) {
        lock.lock()
        if ok { shown += 1 } else { failed += 1 }
        lock.unlock()
    }

    func restart() { needsKey = true }

    func frame(_ avcc: UnsafeBufferPointer<UInt8>, sps: UnsafeBufferPointer<UInt8>,
               pps: UnsafeBufferPointer<UInt8>, isKey: Bool) {
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
            needsKey = true
            count(ok: false)
        }
        if needsKey && !isKey { return }
        if isKey {
            var sets = Data(sps)
            sets.append(contentsOf: pps)
            if sets != parameterSets || format == nil {
                format = Self.makeFormat(sps: sps, pps: pps)
                parameterSets = sets
            }
        }
        guard let format, let sample = Self.makeSample(avcc, format: format, isKey: isKey) else {
            needsKey = true
            count(ok: false)
            return
        }
        needsKey = false
        layer.enqueue(sample)
        count(ok: true)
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

        // Show each picture as soon as it is decoded: lowest delay.
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(list) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString, _ value: Bool) {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(key).toOpaque(),
                                     Unmanaged.passUnretained(value ? kCFBooleanTrue : kCFBooleanFalse).toOpaque())
            }
            set(kCMSampleAttachmentKey_DisplayImmediately, true)
            set(kCMSampleAttachmentKey_NotSync, !isKey)
        }
        return sample
    }

    func status(_ state: Int, _ detail: String) {
        if state == Int(OSMO_CONNECTING) { restart() }
        onStatus(state, detail)
    }
}

final class LiveStream: ObservableObject {
    @Published private(set) var message = "Pornesc..."
    @Published private(set) var isLive = false
    @Published private(set) var fps = 0
    @Published private(set) var errors = 0

    let layer = AVSampleBufferDisplayLayer()
    private let queue = DispatchQueue(label: "osmo.control")  // start/stop never overlap
    private var client: OpaquePointer?                         // only used on `queue`
    private var retained: Unmanaged<FrameSink>?                // only used on `queue`
    private var sink: FrameSink?
    private var running = false
    private var session = 0
    private var timer: Timer?
    private var lastShown = 0

    func start() {
        guard !running else { return }
        running = true
        session += 1
        let id = session
        let sink = FrameSink(layer: layer) { [weak self] state, detail in
            DispatchQueue.main.async {
                guard let self, self.session == id, self.running else { return }
                self.update(state, detail)
            }
        }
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
            self.fps = c.shown - self.lastShown
            self.lastShown = c.shown
            self.errors = c.failed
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
        queue.async {
            osmo_stop(self.client)
            self.client = nil
            self.retained?.release()
            self.retained = nil
            DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    private func update(_ state: Int, _ detail: String) {
        isLive = state == Int(OSMO_LIVE)
        switch state {
        case Int(OSMO_CONNECTING): message = "Mă conectez la cameră..."
        case Int(OSMO_NO_WIFI):
            message = "Conectează iPhone-ul la Wi-Fi-ul OSMO_...\n(Configurări > Wi-Fi)"
        case Int(OSMO_WAITING_KEY): message = "Conectat, aștept imaginea..."
        case Int(OSMO_LIVE): message = ""
        default: message = "Fără video, reîncerc...\n\(detail)"
        }
    }
}
