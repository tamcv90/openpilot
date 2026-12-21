import JetlinkKit
import JetlinkUI
import SwiftUI
import UIKit

/// Everything behind the Drive tab: the headroom, history, link, device and
/// power cards. Reached from the Drive toolbar so the driver's screen stays
/// about driving.
struct DiagnosticsScreen: View {
  @Environment(AppModel.self) private var app
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.dismiss) private var dismiss
  @Binding var tab: RootView.Tab

  var body: some View {
    let state = app.status
    let arrangement = self.arrangement
    let landscape = arrangement == .sideways
    NavigationStack {
      StatusContent(state: state, arrangement: arrangement, actions: actions)
        .navigationTitle("Diagnostics")
        .navigationSubtitle(state.subtitle)
        .toolbarTitleDisplayMode(landscape ? .inline : .large)
        .toolbar {
          ToolbarItem(placement: .topBarTrailing) {
            NavigationLink {
              LogsScreen()
            } label: {
              Label("Logs", systemImage: "doc.text")
            }
          }
          ToolbarItem(placement: .topBarLeading) {
            Button("Done") { dismiss() }
          }
        }
    }
    .sensoryFeedback(.impact, trigger: state.paused)
    .sensoryFeedback(trigger: state.link.state) { old, new in
      if new == .connected { return .success }
      if old == .connected { return .warning }
      return nil
    }
  }

  /// A short screen sets the cards side by side, as an iPhone on its side
  /// has it; a wide one in two columns, as an iPad has it; anything else,
  /// an iPhone upright or an iPad in a narrow window, in one.
  private var arrangement: StatusContent.Arrangement {
    if verticalSizeClass == .compact { return .sideways }
    return horizontalSizeClass == .regular ? .columns : .column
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
      stop: { app.server.pause(); app.sync() },
      setSpeed: { app.server.setSpeed($0) },
      retryLAN: { app.server.retryLAN() },
      switchToLAN: { app.server.switchToLAN(); app.sync() })
  }

  private func useDefault() {
    guard let row = app.models.rows.first(where: \.isDefault) else { return }
    app.models.use(row, confirmedInterruption: true)
  }

  /// A stopped server starts again; a failed model is asked for again.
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
    if let url = URL(string: UIApplication.openSettingsURLString) {
      UIApplication.shared.open(url)
    }
  }
}
