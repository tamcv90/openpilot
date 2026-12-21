import Foundation
import JetlinkORT
import JetlinkServer
import UIKit

/// The app's own state for the comma: piggybacked on each frame's WANT_STATE
/// reply and logged there (jetlinkTelemetry, 1 Hz), so a hand-back can be
/// matched to the app being behind CarPlay's Maps, the phone locked, the
/// silent-audio keepalive stopped, or heat.
///
/// The main actor writes the values when they change (`refresh` once a
/// second, the keepalive as it happens); the server's telemetry thread reads
/// a copy, so nothing is worked out per frame.
final class AppTelemetry: @unchecked Sendable {
  static let shared = AppTelemetry()

  private let lock = NSLock()
  private var values: [String: Any] = ["keepalive": false, "keepalive_restarts": 0]
  private var keepaliveRestarts = 0
  /// The keep-warm thread's busy share, worked out at most once a second.
  private var busyMark: (at: TimeInterval, busy: Double, lead: Double, frames: Int)?
  private var busyCached: [String: Any] = [:]

  /// What the server sends: the cached values plus heat and Low Power Mode,
  /// which ProcessInfo reads cheaply from any thread.
  func snapshot() -> [String: Any] {
    lock.lock()
    var out = values
    lock.unlock()
    let info = ProcessInfo.processInfo
    out["thermal"] = Self.thermalName(info.thermalState)
    out["low_power"] = info.isLowPowerModeEnabled
    out.merge(cpuBusy()) { $1 }
    return out
  }

  /// cpu_busy_pct: the share of the last second the keep-warm thread spun;
  /// cpu_mode: the app's selected Off/Full/Before frame/Auto; cpu_lead_set_ms:
  /// the effective lead (0 when off, full or Auto's last step); cpu_lead_ms:
  /// the mean lead before a frame it really got. Back off when hot and Auto's
  /// current step are visible through cpu_backoff and cpu_lead_set_ms.
  private func cpuBusy() -> [String: Any] {
    let now = ProcessInfo.processInfo.systemUptime
    let busy = CPUKeepWarm.busySeconds
    let lead = CPUKeepWarm.leadGot
    let plan = CPUKeepWarm.plan
    lock.lock()
    defer { lock.unlock() }
    guard let mark = busyMark else {
      busyMark = (now, busy, lead.seconds, lead.frames)
      return [:]
    }
    if now - mark.at >= 1 {
      var out: [String: Any] = [
        "cpu_busy_pct": ((busy - mark.busy) / (now - mark.at) * 1000).rounded() / 10,
        "cpu_mode": CPUKeepWarm.mode.rawValue,
        "cpu_lead_set_ms": plan.leadSetMs,
        "cpu_backoff": CPUKeepWarm.isBackedOff,
      ]
      if plan.usesLead && !CPUKeepWarm.paused && lead.frames > mark.frames {
        out["cpu_lead_ms"] = ((lead.seconds - mark.lead) / Double(lead.frames - mark.frames) * 10_000).rounded() / 10
      } else {
        out["cpu_lead_ms"] = 0
      }
      if let model = CPUKeepWarm.modelRun {
        out["model_p50_ms"] = (model.p50Ms * 10).rounded() / 10
        out["model_p90_ms"] = (model.p90Ms * 10).rounded() / 10
      }
      busyCached = out
      busyMark = (now, busy, lead.seconds, lead.frames)
    }
    return busyCached
  }

  private func set(_ changes: [String: Any]) {
    lock.lock()
    values.merge(changes) { $1 }
    lock.unlock()
  }

  /// The app, its scenes, the lock and the link, read on the main actor.
  @MainActor
  func refresh(linkTitle: String?, cpuWarm: Bool, power: [String: Any] = [:]) {
    let app = UIApplication.shared
    var carplay = "none"
    var phone = "none"
    for scene in app.connectedScenes {
      let state = Self.sceneName(scene.activationState)
      switch scene.session.role {
      case .carTemplateApplication: carplay = Self.better(carplay, state)
      case .windowApplication: phone = Self.better(phone, state)
      default: break
      }
    }
    var changes: [String: Any] = [
      "app": Self.appName(app.applicationState),
      "carplay": carplay,
      "phone_scene": phone,
      "locked": !app.isProtectedDataAvailable,
      "arrival_watch": ArrivalWatch.enabled,
      "cpu_warm": cpuWarm,
    ]
    changes["link_iface"] = Self.iface(linkTitle) ?? "none"
    changes.merge(power) { $1 }
    set(changes)
  }

  /// The silent-audio keepalive: whether it plays, and the last restart or
  /// interruption ("route_change", "interrupted", "ended", "stopped").
  func keepalive(running: Bool, event: String? = nil) {
    lock.lock()
    values["keepalive"] = running
    if let event {
      values["keepalive_last"] = event
      if event != "interrupted" { keepaliveRestarts += 1 }
      values["keepalive_restarts"] = keepaliveRestarts
    }
    lock.unlock()
  }

  static func appName(_ state: UIApplication.State) -> String {
    switch state {
    case .active: "front"
    case .background: "back"
    case .inactive: "inactive"
    @unknown default: "inactive"
    }
  }

  /// "front" (foreground active), "back" (background or foreground
  /// inactive: on screen but not taking input), "none" (unattached).
  static func sceneName(_ state: UIScene.ActivationState) -> String {
    switch state {
    case .foregroundActive: "front"
    case .foregroundInactive, .background: "back"
    case .unattached: "none"
    @unknown default: "none"
    }
  }

  /// Two scenes of one role: the one most in front.
  static func better(_ a: String, _ b: String) -> String {
    let rank = ["none": 0, "back": 1, "front": 2]
    return (rank[b] ?? 0) > (rank[a] ?? 0) ? b : a
  }

  static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: "nominal"
    case .fair: "fair"
    case .serious: "serious"
    case .critical: "critical"
    @unknown default: "unknown"
    }
  }

  /// PhoneServer.linkTitle as the comma's short name.
  static func iface(_ title: String?) -> String? {
    guard let title else { return nil }
    if title.hasPrefix("USB") { return "usb" }
    if title == "Wi-Fi" { return "wifi" }
    if title == "LAN" { return "ethernet" }
    return title.lowercased()
  }
}
