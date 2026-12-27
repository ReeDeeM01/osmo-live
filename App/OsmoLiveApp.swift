import SwiftUI

@main
struct OsmoLiveApp: App {
    @StateObject private var stream = LiveStream()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView(stream: stream)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        }
        .onChange(of: phase) { newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                stream.start()
            case .background:
                // iOS kills sockets in the background; release the camera cleanly.
                stream.stop()
            default:
                break
            }
        }
    }
}
