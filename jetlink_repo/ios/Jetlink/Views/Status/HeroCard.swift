import JetlinkKit
import JetlinkUI
import SwiftUI

/// What the Status tab's actions do, handed down from the screen.
struct StatusActions {
  var useDefault: () -> Void = {}
  var openModels: () -> Void = {}
  var retry: () -> Void = {}
  var openSettings: () -> Void = {}
  var refreshCatalog: () -> Void = {}
  var enterDrivingMode: () -> Void = {}
  var resume: () -> Void = {}
  var stop: () -> Void = {}
  var setSpeed: (Int) -> Void = { _ in }
  var retryLAN: () -> Void = {}
  var switchToLAN: () -> Void = {}
}

/// The Stop / Start switch, wide under the main card, in the same place and
/// size either way so the screen does not jump. Stop asks first with a comma
/// on the link, so a brush of the phone in its mount does not end the big
/// model mid-drive; Start does not.
struct StopButton: View {
  let state: StatusState
  var actions = StatusActions()
  @State private var confirming = false

  var body: some View {
    if state.paused {
      Button(action: actions.resume) {
        Label("Start Jetpilot", systemImage: "power")
          .font(.title3.weight(.semibold))
          .frame(maxWidth: .infinity, minHeight: 44)
      }
      .buttonStyle(.glassProminent)
    } else {
      stop
    }
  }

  private var stop: some View {
    Button(role: .destructive) {
      if state.link.state == .connected {
        confirming = true
      } else {
        actions.stop()
      }
    } label: {
      Label("Stop Jetpilot", systemImage: "power")
        .font(.title3.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(.glass)
    .tint(.red)
    .confirmationDialog("Stop Jetpilot?", isPresented: $confirming, titleVisibility: .visible) {
      Button("Stop", role: .destructive, action: actions.stop)
    } message: {
      Text("The comma switches to its own model now, with a takeover alert.")
    }
  }
}

/// The comma is on Wi-Fi while the phone also has the Ethernet cable: says so,
/// and moves the link with one tap. Not while openpilot is engaged, since the
/// reconnect hands back to the small model.
struct LANSwitchCard: View {
  let state: StatusState
  var actions = StatusActions()

  var body: some View {
    if state.canSwitchToLAN || state.switchingToLAN {
      let engaged = state.drive?.engaged == true
      VStack(alignment: .leading, spacing: 8) {
        Label(state.switchingToLAN ? "Switching to LAN…" : "Connected over Wi-Fi", systemImage: "wifi")
          .font(.headline)
          .foregroundStyle(.orange)
        Text(state.switchingToLAN
             ? "Waiting up to 15 seconds for the comma. Wi-Fi opens again if it does not come."
             : engaged ? "The LAN cable is also connected. Disengage openpilot to switch."
             : "The LAN cable is also connected.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
        if !state.switchingToLAN {
          Button {
            actions.switchToLAN()
          } label: {
            Label("Switch to LAN", systemImage: "cable.connector")
              .font(.headline)
              .frame(maxWidth: .infinity, minHeight: 36)
          }
          .buttonStyle(.borderedProminent)
          .disabled(engaged)
        }
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 20, style: .continuous))
    }
  }
}

/// The main card: the headroom while the comma is served, and otherwise
/// whatever stands between the comma and the big model.
struct HeroCard: View {
  let state: StatusState
  var compact = false
  var actions = StatusActions()

  var body: some View {
    switch state.hero {
    case .budget(let stats):
      if let hold = state.hold {
        commaMargin(hold)
          .animation(.smooth(duration: 0.8), value: hold.holdMs)
      } else {
        headroom(stats)
      }
    case .smallModel:
      smallModel
    case .idle:
      idle
    case .progress(let engine):
      progress(engine)
    case .waiting:
      if state.localNetworkDenied {
        blocked
      } else {
        waiting
      }
    case .noModel:
      noModel
    case .failed:
      failed
    case .paused:
      paused
    }
  }

  // MARK: paused

  private var paused: some View {
    card {
      ContentUnavailableView {
        Label("Jetpilot Stopped", systemImage: "power")
      } description: {
        Text("The comma uses its own model.")
      }
    }
  }

  // MARK: serving

  /// The comma's own margin (HOLD_STATUS): its hold mark less its whole-frame
  /// P99, warp start to reply, over its last 200 frames, and the held frames
  /// that switch it back to its own model.
  private func commaMargin(_ hold: HoldStatus) -> some View {
    let room = FrameBudgetView.Room(headroomMs: hold.marginMs, tightMs: HoldStatus.tightMs)
    return SummaryCard(title: "Comma Margin", systemImage: "gauge.with.needle.fill", tint: room.tone.color, trailing: hold.modeText) {
      VStack(spacing: compact ? 12 : 20) {
        HeadroomRing(p99: hold.holdMs - hold.marginMs, lineWidth: compact ? 16 : 22, holdMs: hold.holdMs, tightMs: HoldStatus.tightMs)
          .frame(maxWidth: compact ? 210 : 290)
          .frame(maxWidth: .infinity)
        HStack(spacing: 0) {
          Figure("Comma P99", ms: hold.p99Ms)
          Divider().frame(height: 32)
          Figure("Hold Mark", ms: hold.holdMs)
          Divider().frame(height: 32)
          Figure("Max", ms: hold.maxMs)
        }
        fallbackRow(hold)
        if let hint = hold.autoHint {
          Label(hint, systemImage: hold.perFrame ? "checkmark.circle" : hold.pipelined ? "arrow.right.circle" : "arrow.uturn.left.circle")
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .multilineTextAlignment(.center)
        }
        Text("From the comma: its whole frame, warp start to reply, against its \(Int(hold.holdMs)) ms hold mark (\(hold.perFrame ? "Auto per frame: each frame waits up to 40 ms for its own answer, else publishes the one before; this is the next frame's line" : hold.pipelined ? "pipelined: 50 ms slow frame + 30 ms pipeline hold" : "not pipelined")\(hold.auto && !hold.perFrame ? ", picked by Auto" : "")), over its last \(hold.frames) frames. It switches back to its own model when too many frames are held in \(Int(hold.windowS.rounded())) s, or too many in a row (\(hold.fast ? "60 km/h and over" : "under 60 km/h") limits).")
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  /// "Held 3/20 in 10 s · run 1/5": red near either limit.
  private func fallbackRow(_ hold: HoldStatus) -> some View {
    let near = hold.fallbackNear
    return HStack {
      Label("Fallback", systemImage: near ? "exclamationmark.triangle.fill" : "arrow.uturn.backward.circle")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(near ? Color.red : Color.secondary)
      Spacer(minLength: 8)
      Text(hold.fallbackText)
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(near ? Color.red : Color.primary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background((near ? Color.red : Color.secondary).opacity(0.12), in: .rect(cornerRadius: 12))
    .accessibilityElement(children: .combine)
  }

  /// Serving, but no margin from the comma yet: no phone-side guess, which
  /// read differently from the comma's and flicked with it.
  private func headroom(_: StatsEvent) -> some View {
    SummaryCard(title: "Comma Margin", systemImage: "gauge.with.needle", tint: .secondary, trailing: "Waiting") {
      VStack(spacing: compact ? 12 : 20) {
        Image(systemName: "hourglass")
          .font(.system(size: compact ? 40 : 56))
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
        Text("Serving frames. The margin shows when the comma sends its hold status.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  // MARK: connected, no frames

  /// An empty ring here reads as the big model still driving, so say who
  /// drives and what switches it, as the comma's own "Big Model Ready:
  /// Re-engage to switch" does.
  private var smallModel: some View {
    card {
      ContentUnavailableView {
        Label("Driving on Small Model", systemImage: "car")
      } description: {
        Text("Re-engage cruise to engage the big model.")
      }
    }
  }

  private var idle: some View {
    card {
      ContentUnavailableView {
        Label("Ready", systemImage: "checkmark.circle")
      } description: {
        Text("The big model takes over when you drive.")
      }
    }
  }

  // MARK: preparing

  private func progress(_ engine: EngineEvent) -> some View {
    let title = engine.state == .loading ? "Loading" : "Preparing"
    return SummaryCard(title: title, systemImage: "gearshape.2.fill", tint: .blue, trailing: ProgressRow.amount(frac: engine.frac, msg: engine.msg)) {
      VStack(alignment: .leading, spacing: 10) {
        Text(state.modelName ?? "Model")
          .font(.title2.weight(.bold))
        // a step with no estimate moves rather than sit at 0%
        Group {
          if engine.frac > 0 {
            ProgressView(value: min(engine.frac, 1))
          } else {
            ProgressView()
              .progressViewStyle(.linear)
          }
        }
        .tint(.blue)
        Text(ProgressRow.stageName(engine.stage))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .contentTransition(.opacity)
      }
    }
  }

  // MARK: waiting

  private var waiting: some View {
    card {
      ContentUnavailableView {
        Label("Waiting for Comma", systemImage: "cable.connector")
          .symbolEffect(.pulse, options: .repeating)
      } description: {
        Text(state.waitingNetworkDetail ?? (state.cableAddress == nil
             ? "Keep Jetpilot open. The comma connects over the LAN cable or the iPhone hotspot."
             : "Connecting over USB."))
      }
    }
  }

  private var blocked: some View {
    card {
      ContentUnavailableView {
        Label("Local Network Off", systemImage: "wifi.exclamationmark")
      } description: {
        Text("Allow Local Network access so the comma can connect.")
      } actions: {
        Button("Open Settings", action: actions.openSettings)
          .buttonStyle(.glassProminent)
      }
    }
  }

  // MARK: nothing prepared

  private var noModel: some View {
    card {
      ContentUnavailableView {
        Label("No Model", systemImage: "shippingbox")
      } description: {
        Text(state.catalogUnavailable ? "Couldn't load models. Check your connection." : "Get a model before you drive.")
      } actions: {
        if state.catalogUnavailable {
          Button("Try Again", action: actions.refreshCatalog)
            .buttonStyle(.glass)
        } else {
          if let row = state.defaultModel, ModelStore.canUse(row) {
            Button("Get \(row.displayName)", action: actions.useDefault)
              .buttonStyle(.glassProminent)
          }
          Button("Browse Models", action: actions.openModels)
        }
      }
    }
  }

  // MARK: failed

  /// What went wrong, in a line; the error itself is in Logs.
  private var failed: some View {
    let model = state.runState == .serving
    return card {
      ContentUnavailableView {
        Label(model ? "Model Failed" : "Jetpilot Stopped", systemImage: "exclamationmark.triangle")
      } description: {
        Text(model ? "Couldn't prepare this model. See Logs for details." : "See Logs for details.")
      } actions: {
        Button("Try Again", action: actions.retry)
          .buttonStyle(.glass)
      }
    }
  }

  private func card(@ViewBuilder _ content: () -> some View) -> some View {
    content()
      .frame(maxWidth: .infinity)
      .padding(.vertical, compact ? 0 : 12)
      .background(Color.cardBackground, in: .rect(cornerRadius: cardCornerRadius, style: .continuous))
  }
}
