import SwiftUI
import UIKit

@main
struct JetlinkPhoneApp: App {
  @State private var app = AppModel.shared
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      RootView()
        .environment(app)
        .onAppear {
          app.launch()
          TouchObserver.install { app.noteTouch() }
          app.updateIdleTimer(forceRefresh: true)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
          app.sceneActive = phase == .active
          app.sceneInBackground = phase == .background
          if phase == .background && app.server.runState == .serving && !app.server.paused && !app.backgroundReady {
            app.server.note(.warning, "Jetpilot went to the background; the system suspends it there and the comma loses the big model. Keep Jetpilot on screen.")
          }
          if phase == .active {
            // Auto Dim counts its delay from here, not from frames that came
            // in while Jetpilot was in the background
            app.noteTouch()
            app.server.becameActive()
            app.device.refresh()
            app.network.refresh()
            app.localNetwork.check()
            app.retryCatalogIfEmpty()
          }
          app.sync()
          app.updateIdleTimer(forceRefresh: phase == .active)
        }
        .onChange(of: app.shouldKeepScreenAwake, initial: true) { _, awake in
          app.updateIdleTimer(forceRefresh: awake)
        }
        .onChange(of: app.settings.runInBackground) { app.sync() }
        .onChange(of: app.settings.liveActivity) { app.sync() }
        .onChange(of: app.network.addresses) { app.retryCatalogIfEmpty() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
          app.sceneActive = true
          app.sceneInBackground = false
          app.updateIdleTimer(forceRefresh: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in app.shutdown(reason: "iOS is ending the app (willTerminate)") }
        // Swiped away from the app switcher, iOS disconnects the scene and
        // then kills the app without willTerminate: end everything here, or
        // the Live Activity outlives the app.
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { _ in
          LiveActivityController.trace("scene disconnected")
          app.shutdown(reason: "the scene was disconnected (swiped away or ended by iOS)")
        }
    }
  }
}
