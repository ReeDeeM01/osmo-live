import AVFoundation
import Photos

/// Saves the received 720p stream as it is (no re-encoding, no sound).
/// Used only on the network thread, except for `finish`'s completion.
final class ProxyRecorder {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var last = CMTime.invalid
    let url: URL

    init(format: CMVideoFormatDescription, turns: Int) throws {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd_HHmmss"
        url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("proxy_\(stamp.string(from: Date())).mp4")
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let w = CGFloat(size.width), h = CGFloat(size.height)
        switch turns & 3 {
        case 1: input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        case 2: input.transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 3: input.transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        default: break
        }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    func append(_ sample: CMSampleBuffer) {
        let t = CMSampleBufferGetPresentationTimeStamp(sample)
        if last.isValid {
            guard t > last else { return }
        } else {
            writer.startSession(atSourceTime: t)
        }
        if input.isReadyForMoreMediaData, input.append(sample) { last = t }
    }

    func finish(_ done: @escaping (String) -> Void) {
        guard last.isValid, writer.status == .writing else {
            writer.cancelWriting()
            done("Proxy nesalvat: \(writer.error?.localizedDescription ?? "nu a venit niciun cadru cheie")")
            return
        }
        input.markAsFinished()
        writer.finishWriting { [writer, url] in
            guard writer.status == .completed else {
                done("Proxy nesalvat: \(writer.error?.localizedDescription ?? "eroare")")
                return
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    done("Proxy salvat în Fișiere > Osmo Live")
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }, completionHandler: { ok, error in
                    if ok { try? FileManager.default.removeItem(at: url) }
                    done(ok ? "Proxy salvat în Poze" : "Proxy în Fișiere (\(error?.localizedDescription ?? "Poze: eroare"))")
                })
            }
        }
    }
}
