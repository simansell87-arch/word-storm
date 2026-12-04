import SwiftUI
import AVFoundation

@main
struct WordStormApp: App {
    @Environment(\.scenePhase) private var phase

    init() {
        // Let the game's music play even when the device is on silent.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        GameServer.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            HostView()
                .ignoresSafeArea()
                .background(Color(red: 0.106, green: 0.090, blue: 0.251))
                .statusBarHidden()
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .onChange(of: phase) { newPhase in
            if newPhase == .active {
                // iOS shuts the listeners down in the background; bring them back when the app returns.
                GameServer.shared.start()
                UIApplication.shared.isIdleTimerDisabled = true
                try? AVAudioSession.sharedInstance().setActive(true)
                HostView.Coordinator.setAudio(playing: true)
            } else {
                // Minimised or covered: stop the music straight away.
                HostView.Coordinator.setAudio(playing: false)
                if newPhase == .background { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
            }
        }
    }
}
