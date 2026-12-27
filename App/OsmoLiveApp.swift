import SwiftUI

@main
struct OsmoLiveApp: App {
    @StateObject private var stream = LiveStream()
    @StateObject private var camera = CameraControl()
    @StateObject private var luts = LutStore()
    @StateObject private var tracker = FaceTracker()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView(stream: stream, camera: camera, luts: luts, tracker: tracker)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        }
        .onChange(of: phase) { newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                let finder = tracker.finder
                stream.onPicture = { finder.offer($0) }
                stream.start()
                camera.start()
            case .background:
                tracker.set(false)
                // iOS kills sockets in the background; release the camera cleanly.
                stream.stop()
                camera.stop()
            default:
                break
            }
        }
    }
}
