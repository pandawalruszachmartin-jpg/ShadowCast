import SwiftUI

/// ShadowCast — mirror this iPhone's screen to a Chromecast on the same Wi-Fi.
///
/// Personal-use app. Architecture (see ../DESIGN_MVP_PLAN.md in the parent
/// project folder): ScreenCaptureKit captures in-process on iOS 27, the app
/// encodes H.264/AAC, muxes MPEG-TS HLS segments, serves them from a tiny
/// local HTTP server, and the Chromecast pulls the stream.
@main
struct ShadowCastApp: App {
    @StateObject private var captureManager = CaptureManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(captureManager)
                .preferredColorScheme(.dark)
        }
    }
}
