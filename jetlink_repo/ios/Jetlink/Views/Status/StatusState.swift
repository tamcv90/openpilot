import Foundation
import JetlinkKit
import JetlinkUI
import SwiftUI

/// Everything the Status tab draws, as plain values, so the views are a
/// function of it and previews need no server.
struct StatusState: Equatable {
  var runState: ServerRunState = .serving
  /// The Stop switch is off: nothing runs until Start.
  var paused = false
  var link: LinkEvent = .waiting
  var engine: EngineEvent = .none
  /// The engine's model by name, when the catalog knows it.
  var modelName: String?
  /// The last ten seconds of frames: steadier than one second for a number
  /// read at a glance, and still quick to show a change.
  var recent: StatsEvent?
  /// The comma's own margin and held counts (HOLD_STATUS), while fresh: what
  /// the main card and the background notice go by. Nil, the phone's estimate.
  var hold: HoldStatus?
  /// Current Ethernet rate, independent of the cached headroom sample.
  var ethernetMbps: Int?
  /// How often the big model handed back this drive and why, kept after the
  /// comma goes quiet.
  var handback: HandbackInfo?
  /// The battery and how busy the CPU and the Neural Engine are.
  var power: PowerInfo?
  /// What the car is doing and the last speed tap, while a comma is connected.
  var drive: DriveState?
  /// The last LAN retry tap, for the Comma LAN card.
  var lanRetry: LanRetryTap?
  /// One summary a second, for the history chart.
  var history: [StatsSample] = []
  /// The phone's address on the comma's cable network, while the cable is in.
  var cableAddress: String?
  var waitingNetworkDetail: String?
  /// What the connected comma's link is carried over: USB 3, USB 2 or TCP.
  var linkMedium: LinkMedium?
  /// The link as the phone names it: "USB 3", "Wi-Fi", "LAN" (PhoneServer.linkTitle).
  var linkTitle: String?
  /// On Wi-Fi with an Ethernet address too: offer to move to the cable.
  var canSwitchToLAN = false
  var switchingToLAN = false
  /// Whether the comma is taken as pipelined by the Pipelined setting (Auto
  /// and Always: it starts so), for the phone estimate.
  var pipelined = true
  /// The phone estimate's hold mark: 80 ms pipelined, 46 not.
  var holdMs: Double { FrameBudgetView.holdMs(pipelined: pipelined) }
  var health = DeviceHealth()
  /// "iPhone" or "iPad", over the device's own tiles.
  var deviceName = "iPhone"
  /// The model a comma nobody changed asks for, for the empty state.
  var defaultModel: ModelRow?
  var hasPreparedModel = false
  /// The model list could not be fetched, and there is none cached.
  var catalogUnavailable = false
  /// iOS refuses Jetlink the local network, so the comma cannot connect.
  var localNetworkDenied = false
  /// The scene is not in front while serving: iOS will suspend the app.
  var needsForeground = false
  /// Too little free space to keep the model in use on the Neural Engine.
  var storageWarning: String?
  /// Frames far over the budget: the Neural Engine is not running the model.
  var slowWarning: String?
  /// Operation placement counts from the loaded model's Core ML sidecar.
  var placement: CoreMLPlacementSummary?

  /// The comma's frames, while the main card shows them.
  var servedStats: StatsEvent? {
    if case .budget(let stats) = hero { stats } else { nil }
  }

  /// What the main card shows.
  enum Hero: Equatable {
    /// The comma is connected to a loaded model and sending it frames.
    case budget(StatsEvent)
    /// The comma's drive holds the link, with no frames in the last ten
    /// seconds: it keeps its own model while engaged and switches only once
    /// nothing is, which is also where a lost link reconnects to mid-drive.
    case smallModel
    /// Connected to a loaded model with no drive on the link: the call the
    /// comma holds while parked, or its model fetch.
    case idle
    case progress(EngineEvent)
    case waiting
    case noModel
    case failed(String)
    /// Stopped by the switch: the comma uses its own model until Start.
    case paused
  }

  var hero: Hero {
    if paused { return .paused }
    if case .failed(let reason) = runState {
      return .failed(reason)
    }
    switch engine.state {
    case .building:
      return .progress(engine)
    case .loading:
      // a prepared model loading with no comma yet (each start preloads the
      // last one, often in a fraction of a second): the card stays on
      // Waiting rather than flash a progress bar; the subtitle still says it
      return link.state == .connected ? .progress(engine) : .waiting
    case .failed:
      return .failed(engine.detail.isEmpty ? "The model could not be prepared." : engine.detail)
    case .ready:
      guard link.state == .connected else { return .waiting }
      return recent.map { .budget($0) } ?? (link.isDrive ? .smallModel : .idle)
    case .none:
      return hasPreparedModel ? .waiting : .noModel
    }
  }

  /// One word or two for where things stand, and what it means.
  struct Summary: Equatable {
    let title: String
    let symbol: String
    let tone: StatusBadge.Tone
  }

  var summary: Summary {
    switch runState {
    case .failed: return Summary(title: "Stopped", symbol: "exclamationmark.octagon.fill", tone: .bad)
    case .starting: return Summary(title: "Starting", symbol: "hourglass", tone: .info)
    case .stopping, .stopped: return Summary(title: "Stopped", symbol: "stop.circle.fill", tone: .neutral)
    case .serving: break
    }
    switch engine.state {
    case .building: return Summary(title: "Preparing Model", symbol: "gearshape.2.fill", tone: .info)
    case .loading: return Summary(title: "Loading Model", symbol: "arrow.down.circle.fill", tone: .info)
    case .failed: return Summary(title: "Model Failed", symbol: "exclamationmark.triangle.fill", tone: .bad)
    case .ready, .none: break
    }
    if localNetworkDenied && link.state != .connected {
      return Summary(title: "Local Network Off", symbol: "wifi.exclamationmark", tone: .bad)
    }
    switch link.state {
    case .connected:
      // orange over USB 2: the title is the one line both orientations show
      return engine.state == .ready
        ? Summary(title: "Connected", symbol: "car.fill", tone: linkMedium?.isSlow == true ? .warning : .good)
        : Summary(title: "No Model", symbol: "shippingbox.fill", tone: .warning)
    case .waiting:
      return Summary(title: "Waiting for Comma", symbol: "cable.connector", tone: .neutral)
    case .disconnected:
      return Summary(title: "Disconnected", symbol: "cable.connector.slash", tone: .warning)
    }
  }

  /// The summary with the link it is over: "Connected over USB 3".
  var headline: String {
    if summary.title == "Connected", let linkTitle = linkTitle ?? linkMedium?.title {
      return "Connected over \(linkTitle)"
    }
    return summary.title
  }

  /// The Comma LAN card may offer the 1000 Mbps retry only while the link is
  /// below it, the car is stopped and openpilot is not engaged. The comma
  /// checks its own car state again before it touches the adapter.
  var canRetryLAN: Bool {
    guard let lan = hold?.lan, (lan.ethernetMbps ?? 1000) < 1000,
          let drive, drive.engaged == false, let vKph = drive.vKph, vKph == 0 else { return false }
    return true
  }

  /// The line under the title: the summary and the model.
  var subtitle: String {
    [headline, modelName].compactMap { $0 }.joined(separator: " · ")
  }
}

/// Core ML `MLComputePlan` operation counts for the loaded engine.
struct CoreMLPlacementSummary: Equatable, Sendable {
  let operations: Int
  let neuralEngine: Int
  let gpu: Int
  let cpu: Int
  let refused: [String: Int]

  var neuralEnginePercent: Int {
    guard operations > 0 else { return 0 }
    return Int((Double(neuralEngine) * 100 / Double(operations)).rounded())
  }

  var cpuPercent: Int {
    guard operations > 0 else { return 0 }
    return Int((Double(cpu) * 100 / Double(operations)).rounded())
  }

  var hasSignificantCPUFallback: Bool {
    operations > 0 && cpu > 0 && cpuPercent >= 10
  }

  var summaryText: String {
    var parts = ["\(neuralEnginePercent)% ANE (\(neuralEngine)/\(operations) ops)"]
    if cpu > 0 {
      parts.append("\(cpu) CPU")
    }
    return parts.joined(separator: " · ")
  }

  var refusedSummary: String? {
    guard !refused.isEmpty else { return nil }
    let ops = refused.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
      .prefix(3)
      .map { "\($0.value) \($0.key)" }
    return ops.joined(separator: ", ")
  }
}
