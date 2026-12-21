import Foundation

/// What the app's CPU Keep-Warm picker selects. The automatic and thermal
/// policies turn this into a `CPUKeepWarmPlan` for the warmer.
public enum CPUKeepWarmMode: String, CaseIterable, Sendable {
  case off
  case full
  case beforeFrame = "before_frame"
  case auto
}

/// What the keep-warm thread really does. Keeping `off`, `full` and a lead
/// separate means a zero lead can never be mistaken for "busy through the
/// whole gap": 0 is off, and only `full` spins through the gap.
public enum CPUKeepWarmPlan: Equatable, Sendable {
  case off
  case full
  case beforeFrame(ms: Double)

  /// The lead still asked for. Zero for off and full; the mode says which.
  public var leadSetMs: Double {
    if case .beforeFrame(let ms) = self { return ms }
    return 0
  }

  public var usesLead: Bool {
    if case .beforeFrame = self { return true }
    return false
  }

  public var isOff: Bool {
    if case .off = self { return true }
    return false
  }

  /// The effective mode for diagnostics and telemetry.
  public var effectiveMode: String {
    switch self {
    case .off: "off"
    case .full: "full"
    case .beforeFrame: "before_frame"
    }
  }
}

/// The temperature states that matter to the policy. The app maps
/// `ProcessInfo.ThermalState` into these.
public enum CPUKeepWarmThermal: String, Sendable {
  case nominal, fair, serious, critical, unknown

  public var isHot: Bool {
    self == .serious || self == .critical
  }
}

struct CPUKeepWarmSelection: Equatable, Sendable {
  var mode: CPUKeepWarmMode = .beforeFrame
  var beforeFrameLeadMs: Double = 15
  var backOffWhenHot = false
}

/// Only the current end-to-end budget, never a cached dashboard reading.
public enum CPUFrameBudget: String, Sendable {
  case unknown, ample, tight, urgent

  public init(marginMs: Double?, fallbackNear: Bool = false) {
    guard let marginMs, marginMs.isFinite else { self = .unknown; return }
    if fallbackNear || marginMs < 0 { self = .urgent }
    else if marginMs < 10 { self = .tight }
    else { self = .ample }
  }
}

/// Auto V4: the least warming that keeps the comma fed. What counts is the
/// comma's own result (frames answered in time, margin), not how close the
/// model runs to Full: a few ms slower costs nothing with 50 ms of margin,
/// and each ms of lead is CPU and heat.
struct CPUKeepWarmAuto {
  /// Most warming first. Off is never chosen: only critical heat turns it off.
  static let plans: [CPUKeepWarmPlan] = [.full] + [15.0, 12, 10, 8, 6, 5].map { CPUKeepWarmPlan.beforeFrame(ms: $0) }
  static let fifteen = 1
  /// Where a session starts with frames sent ahead.
  static let start = 3
  /// Under serious heat warm no more than 12 ms, unless the model is slow.
  static let hotCeiling = 2
  /// The model window: each level holds this long before it is judged.
  static let windowSeconds = 10.0
  static let cooldownSeconds = 60.0
  /// The model alone too slow for the frame, whatever the link does.
  static let slowP90Ms = 40.0
  static let slowP99Ms = 48.0
  static let emergencyP90Ms = 45.0
  /// Frames answered in time (the comma's fresh share): descend at or over
  /// the first, warm more under the second, hold in between.
  static let freshGood = 99.0
  static let freshBad = 97.0

  private(set) var index = Self.fifteen
  private(set) var baseline: CPUKeepWarm.ModelRun?
  // Emit only validated leads. Zero invalidates a failed hint.
  fileprivate var saveLead: Int?
  /// Set until the first decision with the comma's status in hand.
  private var starting = true
  private var settleUntil = 0.0
  private var goodSince: Double?
  private var failures = [Int: Int]()
  private var retryAfter = [Int: Double]()

  var plan: CPUKeepWarmPlan { Self.plans[index] }

  mutating func reset(at now: Double) {
    newSession()
    settleUntil = now + Self.windowSeconds
  }

  // A new model or stream starts over. Preserve any pending settle time.
  mutating func newSession() {
    index = Self.fifteen
    starting = true
    saveLead = nil
    baseline = nil
    goodSince = nil
    failures.removeAll()
    retryAfter.removeAll()
  }

  /// Heat turned the warmer off; nothing measured meanwhile counts.
  mutating func suspend(at now: Double) {
    goodSince = nil
  }

  mutating func resume(at now: Double) {
    goodSince = nil
    settleUntil = max(settleUntil, now + Self.windowSeconds)
  }

  mutating func update(now: Double, run: CPUKeepWarm.ModelRun?, thermal: CPUKeepWarmThermal,
                       budget: CPUFrameBudget, fresh: Double?, ahead: Bool, hint: Int?) {
    saveLead = nil
    // Without frames sent ahead the request's wait is on the CPU: never
    // below 15 ms.
    let floor = ahead ? Self.plans.count - 1 : Self.fifteen
    if index > floor { move(to: floor, now: now) }
    guard let run else { goodSince = nil; return }
    if starting {
      // Nothing from the comma yet: stay at 15 ms.
      guard budget != .unknown else { return }
      starting = false
      var first = Self.start
      if let hint, (5...15).contains(hint),
         let found = Self.plans.lastIndex(where: { $0.usesLead && $0.leadSetMs >= Double(hint) }) {
        first = found
      }
      move(to: min(first, floor), now: now)
      return
    }
    if index == 0 { baseline = run }
    let emergency = run.missRate >= 0.05 || run.p90Ms > Self.emergencyP90Ms
    if emergency && index > 0 {
      fail(now: now)
      move(to: index > Self.fifteen ? Self.fifteen : 0, now: now)
      return
    }
    // The window still holds frames from the level before.
    guard now >= settleUntil else { return }
    let slow = run.p90Ms > Self.slowP90Ms || run.p99Ms > Self.slowP99Ms || run.missRate >= 0.01
    let starved = budget == .urgent || budget == .tight || (fresh.map { $0 < Self.freshBad } ?? false)
    if slow || starved {
      goodSince = nil
      let ceiling = thermal == .serious && !slow ? min(Self.hotCeiling, floor) : 0
      // A starved comma with a model on time may be the link: never Full for that.
      let top = max(ceiling, slow ? 0 : Self.fifteen)
      guard index > top else { return }
      fail(now: now)
      move(to: index - 1, now: now)
      return
    }
    // Serious heat: come down to the ceiling even before the frames are perfect.
    if thermal == .serious && index < min(Self.hotCeiling, floor) {
      move(to: min(Self.hotCeiling, floor), now: now)
      return
    }
    let good = budget == .ample && (fresh.map { $0 >= Self.freshGood } ?? true)
    guard good else { goodSince = nil; return }
    if goodSince == nil { goodSince = now }
    guard let since = goodSince, now - since >= Self.windowSeconds else { return }
    if plan.usesLead { saveLead = Int(plan.leadSetMs) }
    let next = index + 1
    guard next <= floor, now >= retryAfter[next, default: 0] else { return }
    move(to: next, now: now)
  }

  /// This level did not hold: stay off it for a while, then for the session.
  private mutating func fail(now: Double) {
    saveLead = 0
    let count = failures[index, default: 0] + 1
    failures[index] = count
    let delay = count == 1 ? Self.cooldownSeconds : (count == 2 ? 300.0 : .infinity)
    retryAfter[index] = now + delay
  }

  private mutating func move(to target: Int, now: Double) {
    index = target
    goodSince = nil
    settleUntil = now + Self.windowSeconds
  }
}

enum CPUKeepWarmBackoff {
  /// Full is the top of the ladder, then 15, 10, 5 and off. Serious thermal
  /// backs off one level; critical turns the loop off. A disabled switch or a
  /// cool state leaves the requested plan alone.
  static func apply(_ base: CPUKeepWarmPlan, thermal: CPUKeepWarmThermal, enabled: Bool) -> CPUKeepWarmPlan {
    guard enabled else { return base }
    switch thermal {
    case .serious: return stepDown(base)
    case .critical: return .off
    default: return base
    }
  }

  static func stepDown(_ plan: CPUKeepWarmPlan) -> CPUKeepWarmPlan {
    switch plan {
    case .full:
      return .beforeFrame(ms: 15)
    case .off:
      return .off
    case .beforeFrame(let ms):
      if ms > 10 { return .beforeFrame(ms: 10) }
      if ms > 5 { return .beforeFrame(ms: 5) }
      return .off
    }
  }
}

/// The pure decision layer: the app's selected mode, the Auto state and the
/// thermal backoff, with no clocks or thermal reads of its own. The tests
/// drive it with fake p90 and time.
struct CPUKeepWarmController {
  private(set) var selection = CPUKeepWarmSelection()
  private(set) var backedOff = false
  private var auto = CPUKeepWarmAuto()
  private var thermalBlocked = false
  private var activeProfile: String?
  private(set) var saveLead: Int?

  /// The app changed the picker or the hot switch. Entering Auto starts it
  /// again at Full; changing another setting while Auto is already selected
  /// does not reset its learning.
  mutating func select(_ new: CPUKeepWarmSelection, now: Double, run: CPUKeepWarm.ModelRun?,
                       thermal: CPUKeepWarmThermal) -> CPUKeepWarmPlan {
    let wasAuto = selection.mode == .auto
    selection = new
    if new.mode == .auto && !wasAuto { auto.reset(at: now) }
    return update(now: now, run: run, thermal: thermal)
  }

  mutating func update(now: Double, run: CPUKeepWarm.ModelRun?, thermal: CPUKeepWarmThermal,
                       budget: CPUFrameBudget = .unknown, fresh: Double? = nil,
                       ahead: Bool = false, hint: Int? = nil, profile: String? = nil) -> CPUKeepWarmPlan {
    saveLead = nil
    let isAuto = selection.mode == .auto
    let protect = isAuto || selection.backOffWhenHot
    // Auto handles serious heat itself; only critical stops it.
    let blocked = protect && (isAuto ? thermal == .critical : thermal.isHot)
    if selection.mode == .auto {
      if let profile {
        if let activeProfile, activeProfile != profile {
          auto.reset(at: now)
        }
        activeProfile = profile
      }
      if blocked {
        if !thermalBlocked { auto.suspend(at: now) }
      } else {
        if thermalBlocked { auto.resume(at: now) }
        auto.update(now: now, run: run, thermal: thermal, budget: budget, fresh: fresh, ahead: ahead, hint: hint)
        saveLead = auto.saveLead
      }
    }
    let base = basePlan()
    let effective = isAuto
      ? (blocked ? .off : base)
      : CPUKeepWarmBackoff.apply(base, thermal: thermal, enabled: protect)
    thermalBlocked = blocked
    backedOff = effective != base
    return effective
  }

  mutating func newSession() {
    auto.newSession()
    activeProfile = nil
    saveLead = nil
  }

  var baseline: CPUKeepWarm.ModelRun? { selection.mode == .auto ? auto.baseline : nil }

  private func basePlan() -> CPUKeepWarmPlan {
    switch selection.mode {
    case .off:
      return .off
    case .full:
      return .full
    case .beforeFrame:
      return selection.beforeFrameLeadMs > 0 ? .beforeFrame(ms: selection.beforeFrameLeadMs) : .off
    case .auto:
      return auto.plan
    }
  }
}
