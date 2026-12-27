import SwiftUI

@main
struct OsmoLiveApp: App {
    @StateObject private var stream = LiveStream()
    @StateObject private var camera = CameraControl()
    @StateObject private var luts = LutStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView(stream: stream, camera: camera, luts: luts)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        }
        .onChange(of: phase) { newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                stream.start()
                camera.start()
            case .background:
                // iOS kills sockets in the background; release the camera cleanly.
                stream.stop()
                camera.stop()
            default:
                break
            }
        }
    }
}
