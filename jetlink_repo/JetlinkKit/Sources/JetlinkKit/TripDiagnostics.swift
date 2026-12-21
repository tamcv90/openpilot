import Foundation

/// One snapshot per serving second. No polling or extra work in inference.
public struct TripDiagnostics: Codable, Equatable, Sendable {
  public struct Budget: Codable, Equatable, Sendable {
    public let mode: String
    public let frame: Int
    public let hold, p50, p99, maxMs, margin, window: Double
    public let fresh: Double?
    public let held, run: Int
    public let lan: HoldStatus.LAN?

    init(_ h: HoldStatus) {
      mode = h.perFrame ? "Auto per frame" : (h.pipelined ? "Pipelined" : "Off")
      frame = h.frame
      hold = h.holdMs
      p50 = h.p50Ms
      p99 = h.p99Ms
      maxMs = h.maxMs
      margin = h.marginMs
      window = h.windowS
      fresh = h.freshPct
      held = h.heldWindow
      run = Swift.max(h.inARowMax, h.inARow)
      lan = h.lan
    }
  }

  public let budget: Budget?
  public let handbacks: Int?
  public var mode, plan, placement: String?
  public var leadSet, leadActual, appCPU, warmCPU, engineBusy, modelP50, modelP90: Double?
  // Optional so trips from earlier builds still decode.
  public var modelP99, fullP90, fullP99, replyLimit: Double?
  public var modelSamples, modelOver50, brightness, build: Int?
  public var profile, intervalPlan, cpuBudget: String?
  public var intervalLead: Double?
  public var lowPower, chargingLow: Bool?
  public var autoHint: Int?
  public var backoff = false
  public var paused = false

  public init(status: HoldStatus?) {
    budget = status.flatMap { $0.hasMargin ? Budget($0) : nil }
    handbacks = status?.handbacks
  }

  static let columns = [
    "pipeline", "comma_frame", "comma_hold_ms", "comma_p50_ms", "comma_p99_ms", "comma_max_ms",
    "comma_headroom_ms", "fresh_pct", "held_window", "window_s", "held_run_max", "handbacks",
    "ethernet_mbps", "duplex", "usb_mbps", "compressed", "ahead", "early_used", "early_missed",
    "cpu_mode", "cpu_plan", "lead_set_ms", "lead_actual_ms", "backoff", "paused",
    "app_cpu_pct", "warm_cpu_pct", "engine_busy_pct", "model_p50_ms", "model_p90_ms", "placement"
  ]

  var cells: [String] {
    func n(_ v: Int?) -> String { v.map(String.init) ?? "" }
    func d(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "" }
    func b(_ v: Bool?) -> String { v.map { $0 ? "1" : "0" } ?? "" }
    let h = budget, lan = h?.lan
    return [
      h?.mode ?? "", n(h?.frame), d(h?.hold), d(h?.p50), d(h?.p99), d(h?.maxMs),
      d(h?.margin), d(h?.fresh), n(h?.held), d(h?.window), n(h?.run), n(handbacks),
      n(lan?.ethernetMbps), lan?.duplex ?? "", n(lan?.usbMbps), b(lan?.compressed), b(lan?.ahead), n(lan?.used), n(lan?.missed),
      mode ?? "", plan ?? "", d(leadSet), d(leadActual), b(backoff), b(paused),
      d(appCPU), d(warmCPU), d(engineBusy), d(modelP50), d(modelP90), placement ?? ""
    ]
  }
}

/// Calculated when opening the report. Overlapping windows must never be
/// summed as though each contained a new set of frames.
public struct TripPerformance {
  public let samples: [TripDiagnostics]
  public let budgets: [TripDiagnostics.Budget]
  public let worstAt: Int?
  public let hotSeconds: Int
  public private(set) var used = 0
  public private(set) var missed = 0
  public private(set) var initialUsed = 0
  public private(set) var initialMissed = 0
  public private(set) var sessions = 0
  public private(set) var sessionsWithoutSuccess = 0

  public init(_ trip: TripRecord) {
    let active = trip.seconds.filter { $0.n > 0 }
    samples = active.compactMap(\.diagnostics)
    budgets = samples.compactMap(\.budget)
    hotSeconds = active.filter { $0.thermal >= 2 }.count
    worstAt = active.compactMap { s in s.diagnostics?.budget.map { (s.t, $0.margin) } }.min { $0.1 < $1.1 }?.0
    var previous: TripDiagnostics.Budget?
    // The first status with a successful warp may include misses from
    // calibration. Keep the whole initial interval separate on each join.
    // A later missed status cannot tell us which exact frame was first.
    for second in trip.seconds {
      if !second.up { previous = nil }
      guard let h = second.diagnostics?.budget else { continue }
      guard let lan = h.lan, lan.ahead else { previous = nil; continue }
      var old = previous?.lan
      if h.frame < (previous?.frame ?? 0) || lan.used < (old?.used ?? 0) || lan.missed < (old?.missed ?? 0) {
        old = nil
      }
      if old == nil {
        sessions += 1
        sessionsWithoutSuccess += 1
      }
      let newUsed = lan.used - (old?.used ?? 0)
      let newMissed = lan.missed - (old?.missed ?? 0)
      if (old?.used ?? 0) == 0 {
        if lan.used > 0 { sessionsWithoutSuccess -= 1 }
        initialUsed += newUsed
        initialMissed += newMissed
      } else {
        used += newUsed
        missed += newMissed
      }
      previous = h
    }
  }

  public static func mean(_ values: [Double]) -> Double? {
    values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
  }
}
