import JetlinkKit
import JetlinkUI
import SwiftUI
import UIKit

/// The Drive tab: what the car is doing and the few controls a driver needs.
/// The headroom ring, history, power and device cards live in Diagnostics.
struct DriveScreen: View {
  @Environment(AppModel.self) private var app
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Binding var tab: RootView.Tab

  @State private var showDiagnostics = false
  @State private var confirmingStop = false

  var body: some View {
    let state = app.status
    let sideBySide = verticalSizeClass == .compact || horizontalSizeClass == .regular
    let landscape = verticalSizeClass == .compact

    NavigationStack {
      ScrollView {
        DriveContent(state: state, sideBySide: sideBySide, actions: actions,
                     setSpeed: { app.server.setSpeed($0) })
          .padding(.horizontal, 16)
          .padding(.top, 4)
          .padding(.bottom, 24)
          .frame(maxWidth: sideBySide ? 1100 : readableContentWidth)
          .frame(maxWidth: .infinity)
      }
      .background(Color.groupedBackground.ignoresSafeArea())
      .navigationTitle("Drive")
      .navigationSubtitle(state.subtitle)
      .toolbarTitleDisplayMode(landscape ? .inline : .large)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) { powerButton }
        ToolbarItemGroup(placement: .topBarTrailing) {
          Button {
            showDiagnostics = true
          } label: {
            Label("Diagnostics", systemImage: "waveform.path.ecg")
          }
          Button {
            app.drivingMode = true
          } label: {
            Label("Driving Mode", systemImage: "moon.fill")
          }
        }
      }
      .sheet(isPresented: $showDiagnostics) {
        DiagnosticsScreen(tab: $tab)
          .presentationDragIndicator(.visible)
      }
      .confirmationDialog("Stop Jetpilot?", isPresented: $confirmingStop, titleVisibility: .visible) {
        Button("Stop", role: .destructive) {
          app.server.pause()
          app.sync()
        }
      } message: {
        Text("The comma switches to its own model now, with a takeover alert.")
      }
    }
    .toolbarVisibility(landscape && !ThisDevice.isPad ? .hidden : .automatic, for: .tabBar)
    .sensoryFeedback(.impact, trigger: state.paused)
    .sensoryFeedback(trigger: state.link.state) { old, new in
      if new == .connected { return .success }
      if old == .connected { return .warning }
      return nil
    }
  }

  private var powerButton: some View {
    Button {
      if app.server.paused {
        app.server.resume()
        app.sync()
      } else if app.status.link.state == .connected {
        confirmingStop = true
      } else {
        app.server.pause()
        app.sync()
      }
    } label: {
      Label(app.server.paused ? "Start Jetpilot" : "Stop Jetpilot",
            systemImage: app.server.paused ? "play.fill" : "stop.fill")
    }
    .tint(app.server.paused ? .green : .red)
  }

  private var actions: StatusActions {
    StatusActions(
      useDefault: useDefault,
      openModels: { tab = .models },
      retry: retry,
      openSettings: openSettings,
      refreshCatalog: { app.models.refreshCatalog() },
      enterDrivingMode: { app.drivingMode = true },
      resume: {
        app.server.resume()
        app.sync()
      },
      stop: {
        app.server.pause()
        app.sync()
      },
      setSpeed: { app.server.setSpeed($0) },
      switchToLAN: { app.server.switchToLAN(); app.sync() })
  }

  private func useDefault() {
    guard let row = app.models.rows.first(where: \.isDefault) else { return }
    app.models.use(row, confirmedInterruption: true)
  }

  private func retry() {
    if case .failed = app.server.runState {
      app.server.restart()
    } else if let sha = app.server.engine.sha256, let row = app.models.rows.first(where: { $0.sha256 == sha }) {
      app.models.use(row, confirmedInterruption: true)
    } else {
      tab = .models
    }
  }

  private func openSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    UIApplication.shared.open(url)
  }
}

/// The cards of the Drive tab, as a function of a StatusState. Split out so
/// previews and snapshots can draw the complete screen without a live server.
struct DriveContent: View {
  let state: StatusState
  let sideBySide: Bool
  var actions = StatusActions()
  var setSpeed: (Int) -> Void = { _ in }

  private var showsDrive: Bool {
    guard state.drive != nil else { return false }
    switch state.hero {
    case .budget, .smallModel, .idle:
      return true
    default:
      return false
    }
  }

  var body: some View {
    if showsDrive, let drive = state.drive {
      if sideBySide {
        VStack(spacing: 16) {
          warningBanners
          smallModelBanner
          LANSwitchCard(state: state, actions: actions)
          HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 16) {
              DriveHeroCard(state: state, drive: drive, setSpeed: setSpeed)
              if drive.supportsSetSpeed { DriveSpeedCard(drive: drive, setSpeed: setSpeed) }
            }
            VStack(spacing: 16) {
              if let bar = drive.tireBar {
                TirePressureCard(bar: bar, warn: drive.tireWarn == true)
              }
              DriveConnectionCard(state: state)
            }
          }
        }
      } else {
        VStack(spacing: 16) {
          warningBanners
          smallModelBanner
          LANSwitchCard(state: state, actions: actions)
          DriveHeroCard(state: state, drive: drive, setSpeed: setSpeed)
          if drive.supportsSetSpeed { DriveSpeedCard(drive: drive, setSpeed: setSpeed) }
          if let bar = drive.tireBar {
            TirePressureCard(bar: bar, warn: drive.tireWarn == true)
          }
          DriveConnectionCard(state: state)
        }
      }
    } else {
      HeroCard(state: state, actions: actions)
    }
  }

  @ViewBuilder
  private var smallModelBanner: some View {
    if state.hero == .smallModel {
      banner("Small Model Driving", "The big model handed back. Cancel and re-engage to switch back.",
             symbol: "exclamationmark.triangle.fill")
    }
  }

  @ViewBuilder
  private var warningBanners: some View {
    if state.needsForeground || state.slowWarning != nil || state.storageWarning != nil {
      VStack(spacing: 8) {
        if state.needsForeground {
          banner("Keep Jetpilot on Screen",
                 "The big model stops while Jetpilot is in the background. Turn on Run in Background in Settings to keep it going.",
                 symbol: "exclamationmark.triangle.fill")
        }
        if let warning = state.slowWarning {
          banner("Big Model Running Slowly", warning, symbol: "exclamationmark.triangle.fill")
        }
        if let warning = state.storageWarning {
          banner("Low Storage", warning, symbol: "externaldrive.badge.exclamationmark")
        }
      }
    }
  }

  private func banner(_ title: String, _ detail: String, symbol: String) -> some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.semibold))
        Text(detail)
          .font(.footnote)
      }
    } icon: {
      Image(systemName: symbol)
    }
    .foregroundStyle(.white)
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(DrivePalette.orange, in: .rect(cornerRadius: 20, style: .continuous))
  }
}
