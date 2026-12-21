import Foundation

/// Keeps the CPU clocked up between the frames of a Neural Engine session.
///
/// Paced at 20 Hz on an M1 Pro, the Neural Engine build ran 39.3 ms mean and
/// 53.9 ms p99, against 30 ms back to back; one busy CPU core made it 32.1
/// and 36.3. The CPU side of the prediction (CoreML's dispatch and the ops
/// it leaves on the CPU) runs slowly once the clocks drop, and they drop
/// within milliseconds. Keeping the Neural Engine busy, or the CPU busy only
/// around each frame, did not help.
///
/// So while frames arrive, a thread at the frame path's priority is busy in
/// the gaps between them, and rests while the engine works on one. Busy
/// through the work as well, as it first was, it took from the frame it was
/// there for where the whole model is on the Neural Engine: an M1 Pro ran
/// 30.1 ms mean and 35.0 p99 that way against 23.9 and 27.2 resting, an
/// iPhone 13 mini 38.0 and 41.8 against 32.9 and 36.8, and the iPhone once
/// hot slid to 48 ms where resting it held 34. With the policy on the GPU it
/// made no difference.
///
/// It does no useful work, touches nothing of the model's, and stops a second
/// after the last frame. Busy through the whole gap it costs most of one
/// core's power while driving (about 80% of the time at 20 Hz), and heats
/// the phone; so by default it is busy only for a short tail after a
/// frame's ahead work, which covers the request that follows, and again from a lead before the next frame is due, timed from the frames'
/// own cadence. A frame later than that finds it still busy.
///
/// The app picks Off, Full, Before frame with a 5/10/15 ms lead, or Auto.
/// Auto lowers the lead while the comma's frames come in time (CPUKeepWarmAuto); Back off when hot lowers or turns
/// it off from the same measured user selection. Plans change live: no new
/// engine is built and the comma's link stays up.
public final class CPUKeepWarm: @unchecked Sendable {
  static let idleSeconds = 1.0
  /// Busy this long after each piece of work, whatever the lead.
  static let tailSeconds = 0.005
  /// A request that comes this long after its frame's ahead work was lost:
  /// the work is a new frame's.
  static let requestGapSeconds = 0.035

  /// The effective work of the warmer. `off` is 0; `full` is busy through
  /// the whole gap; `beforeFrame` is the tail and lead. The app sets the
  /// plan through `configure` and `observe`; no new engine is needed.
  public static var plan: CPUKeepWarmPlan { pauseLock.withLock { planValue } }
  nonisolated(unsafe) private static var planValue = CPUKeepWarmPlan.beforeFrame(ms: 15)
  nonisolated(unsafe) private static var controller = CPUKeepWarmController()
  nonisolated(unsafe) private static var lastThermal = CPUKeepWarmThermal.nominal

  /// The app's selection, and what the automatic/thermal policy made of it.
  public static var mode: CPUKeepWarmMode { pauseLock.withLock { controller.selection.mode } }
  public static var leadSetMs: Double { pauseLock.withLock { planValue.leadSetMs } }
  public static var isBackedOff: Bool { pauseLock.withLock { controller.backedOff } }

  /// Every warmer rests while this is set: an iPhone app in the background,
  /// where iOS runs it at a lower priority and the busy core only takes from
  /// the frame. On an iPhone 16 Pro Max with Warthog behind Maps: 68 ms a
  /// frame warming, 37 ms resting, against 27 ms in front either way. The
  /// plan being `off` rests the same way.
  public static var paused: Bool {
    get { pauseLock.withLock { pausedValue || planValue.isOff } }
    set {
      let changed = pauseLock.withLock {
        let changed = pausedValue != newValue
        pausedValue = newValue
        return changed
      }
      if changed { modelLock.withLock { window.reset() } }
    }
  }
  private static let pauseLock = NSLock()
  nonisolated(unsafe) private static var pausedValue = false

  /// Seconds spent busy, every warmer together, since launch: the telemetry
  /// turns it into a share of the time.
  public static var busySeconds: Double { pauseLock.withLock { busyTotal } }
  nonisolated(unsafe) private static var busyTotal = 0.0
  /// The lead each frame really got (its first work less when the busy
  /// spell before it began), summed and counted since launch: a timer that
  /// wakes late shortens it.
  public static var leadGot: (seconds: Double, frames: Int) { pauseLock.withLock { (leadTotal, leadFrames) } }
  nonisolated(unsafe) private static var leadTotal = 0.0
  nonisolated(unsafe) private static var leadFrames = 0
  /// When the busy spell before the next frame began, if one is on.
  private var leadBegan: Double?
  /// When the engine last began its work, for model-run timing.
  private var workBegan: Double?

  // One sample per completed prediction, even when its trunk ran ahead.
  enum WorkResult { case ahead, frame, splitFrame, discard }
  struct FrameTimer {
    private var aheadSeconds = 0.0

    mutating func finish(_ result: WorkResult, seconds: Double) -> Double? {
      let previous = aheadSeconds
      aheadSeconds = 0
      switch result {
      case .ahead: aheadSeconds = seconds; return nil
      case .frame: return seconds
      case .splitFrame: return previous + seconds
      case .discard: return nil
      }
    }
  }
  private var timer = FrameTimer()
  private let engineID = UUID()
  private static let modelLock = NSLock()
  nonisolated(unsafe) private static var window = ModelWindow()
  nonisolated(unsafe) private static var observedGeneration: UInt64?
  nonisolated(unsafe) private static var latestRun: ModelRun?

  public struct ModelRun: Equatable, Sendable {
    public let p50Ms: Double
    public let p90Ms: Double
    public let p99Ms: Double
    public let over50: Int
    public let samples: Int
    var missRate: Double { Double(over50) / Double(samples) }

    init?(milliseconds: [Double]) {
      guard !milliseconds.isEmpty else { return nil }
      let values = milliseconds.sorted()
      func percentile(_ fraction: Double) -> Double {
        let position = fraction * Double(values.count - 1)
        let low = Int(position.rounded(.down))
        let high = Int(position.rounded(.up))
        return values[low] + (values[high] - values[low]) * (position - Double(low))
      }
      p50Ms = percentile(0.5)
      p90Ms = percentile(0.9)
      p99Ms = percentile(0.99)
      over50 = values.filter { $0 > 50 }.count
      samples = values.count
    }
  }

  // At 20 Hz a ten-second window holds about 200 frames. Bound memory even
  // for unpaced benchmarks. No allocation or shifting on the frame path.
  struct ModelWindow {
    private var ring = Array(repeating: (at: -Double.infinity, ms: 0.0), count: 512)
    private var next = 0
    private var count = 0
    private var owner: UUID?
    private var last = -Double.infinity
    private(set) var generation: UInt64 = 0

    mutating func reset() {
      count = 0
      next = 0
      generation &+= 1
    }

    mutating func record(seconds: Double, at now: Double, engine: UUID) {
      if engine != owner || now - last >= CPUKeepWarm.idleSeconds {
        reset()
        owner = engine
      }
      ring[next] = (now, seconds * 1000)
      next = (next + 1) % ring.count
      count = min(count + 1, ring.count)
      last = now
    }

    func snapshot(at now: Double) -> (generation: UInt64, milliseconds: [Double], ready: Bool) {
      let cutoff = now - CPUKeepWarmAuto.windowSeconds
      var values = [Double]()
      values.reserveCapacity(count)
      var oldest = now
      for i in 0..<count where ring[i].at >= cutoff {
        oldest = min(oldest, ring[i].at)
        values.append(ring[i].ms)
      }
      // Wait for actual traffic, not time since the settings screen opened.
      let ready = now - last < CPUKeepWarm.idleSeconds && last - oldest >= CPUKeepWarmAuto.windowSeconds - 0.5
      return (generation, values, ready)
    }
  }

  /// Last observation, shared by Diagnostics and telemetry without sorting again.
  public static var modelRun: ModelRun? { pauseLock.withLock { latestRun } }

  public static var fullBaseline: ModelRun? { pauseLock.withLock { controller.baseline } }
  private let condition = NSCondition()
  /// The engine is running a frame, or a part of one.
  private var working = false
  /// When it last finished.
  private var lastWork = 0.0
  /// The last work was a frame's ahead part: its request is still to come.
  private var awaitingRequest = false
  /// When the last frame's first work started, and the gaps between frames.
  private var frameStart: Double?
  private var periods: [Double] = []
  private var closed = false
  /// Where the spin's arithmetic lands, so the compiler keeps it.
  private var sink: UInt64 = 0
  private var lookCount = 0

  init() {
    let thread = Thread { [weak self] in self?.loop() }
    thread.name = "jetlink-cpu-keepwarm"
    thread.qualityOfService = .userInteractive
    thread.start()
  }

  /// The engine starts on a frame: the thread rests until `workEnded()`.
  func workStarted() {
    let now = ProcessInfo.processInfo.systemUptime
    condition.lock()
    working = true
    workBegan = now
    if now - lastWork >= Self.idleSeconds {
      periods.removeAll(keepingCapacity: true)
      frameStart = nil
    }
    // By what ran, not by the gap: a frame over 35 ms leaves almost none.
    if !awaitingRequest || now - lastWork >= Self.requestGapSeconds {
      if let previous = frameStart, now - previous < 0.5 {
        periods.append(now - previous)
        if periods.count > 9 { periods.removeFirst(periods.count - 9) }
      }
      frameStart = now
      if let began = leadBegan, began <= now, now - began < Self.idleSeconds {
        CPUKeepWarm.pauseLock.withLock {
          CPUKeepWarm.leadTotal += now - began
          CPUKeepWarm.leadFrames += 1
        }
      }
    }
    leadBegan = nil
    condition.signal()
    condition.unlock()
  }

  /// The engine is done with it: busy again for the tail, and before the next.
  func workEnded(_ result: WorkResult = .frame) {
    let now = ProcessInfo.processInfo.systemUptime
    condition.lock()
    working = false
    lastWork = now
    awaitingRequest = result == .ahead
    let began = workBegan
    workBegan = nil
    condition.signal()
    condition.unlock()
    if let began, let duration = timer.finish(result, seconds: now - began), duration > 0 {
      Self.modelLock.withLock { Self.window.record(seconds: duration, at: now, engine: engineID) }
    }
  }

  /// The app changed the picker or the hot switch. Entering Auto starts it
  /// again at Full; another setting change while Auto is already selected
  /// keeps its learned state.
  public static func configure(mode: CPUKeepWarmMode, beforeFrameLeadMs: Double, backOffWhenHot: Bool) {
    let now = ProcessInfo.processInfo.systemUptime
    pauseLock.withLock {
      let selection = CPUKeepWarmSelection(mode: mode, beforeFrameLeadMs: beforeFrameLeadMs,
                                           backOffWhenHot: backOffWhenHot)
      planValue = controller.select(selection, now: now, run: nil, thermal: lastThermal)
    }
  }

  /// Called about once a second while the app is alive; the p90 is the work
  /// times measured above. Thermal backoff and Auto are applied here without
  /// rebuilding the engine.
  @discardableResult
  public static func observe(now: Double = ProcessInfo.processInfo.systemUptime, thermal: CPUKeepWarmThermal,
                             budget: CPUFrameBudget = .unknown, fresh: Double? = nil,
                             ahead: Bool = false, hint: Int? = nil,
                             profile: String? = nil) -> Int? {
    let snapshot = modelLock.withLock { window.snapshot(at: now) }
    // Sort once per observation, outside both locks used on the frame path.
    let run = ModelRun(milliseconds: snapshot.milliseconds)
    return pauseLock.withLock {
      latestRun = run
      lastThermal = thermal
      if observedGeneration != snapshot.generation {
        controller.newSession()
        observedGeneration = snapshot.generation
      }
      let ready = snapshot.ready && !pausedValue && snapshot.milliseconds.count >= 100
      planValue = controller.update(now: now, run: ready ? run : nil, thermal: thermal, budget: budget,
                                    fresh: fresh, ahead: ahead, hint: hint, profile: profile)
      return controller.saveLead
    }
  }

  func close() {
    condition.lock()
    closed = true
    condition.signal()
    condition.unlock()
  }

  /// How many times the thread has looked up from being busy, for the tests:
  /// it rises while the thread is busy and stands still while it rests.
  var looks: Int {
    condition.lock()
    defer { condition.unlock() }
    return lookCount
  }

  /// When the next frame is due: the last frame's start plus the median gap
  /// between frames, once three are known. Under the condition's lock.
  private func nextDue() -> Double? {
    guard let frameStart, periods.count >= 3 else { return nil }
    let period = min(max(periods.sorted()[periods.count / 2], 0.025), 0.2)
    return frameStart + period
  }

  /// One look at the state from the busy thread: whether to stop being busy.
  private func mustRest() -> Bool {
    condition.lock()
    defer { condition.unlock() }
    lookCount += 1
    return closed || working || CPUKeepWarm.paused
  }

  private func loop() {
    var completed: Double?
    while true {
      condition.lock()
      while !closed && (completed == lastWork || working || CPUKeepWarm.paused || ProcessInfo.processInfo.systemUptime - lastWork > CPUKeepWarm.idleSeconds) {
        condition.wait()
      }
      if closed {
        condition.unlock()
        return
      }
      let last = lastWork
      completed = last
      // The tail is for the request that follows ahead work. A finished
      // frame has nothing to wait for until the next one is due.
      let tail = awaitingRequest ? CPUKeepWarm.tailSeconds : 0
      let due = nextDue()
      condition.unlock()
      // Process each gap once. Permit 10 ms of late arrival, even during
      // cadence acquisition, then block until the next piece of work.
      let stop = (due ?? (last + 0.050)) + 0.010
      let plan = CPUKeepWarm.plan
      if plan.isOff { continue }
      let lead = plan.leadSetMs / 1000
      guard lead > 0, let due, due - lead > last + tail else {
        // through the whole gap, until the next work or frames stop
        spin(until: max(last + tail, stop))
        continue
      }
      // the tail, then rest until the lead before the next frame
      if spin(until: last + tail) { continue }
      condition.lock()
      let wake = Date(timeIntervalSinceNow: due - lead - ProcessInfo.processInfo.systemUptime)
      while !closed && !working && lastWork == last && !CPUKeepWarm.paused && ProcessInfo.processInfo.systemUptime < due - lead {
        if !condition.wait(until: wake) { break }
      }
      if closed || working || lastWork != last || CPUKeepWarm.paused {
        condition.unlock()
        continue
      }
      // Record the lead under the same lock as the check for new work.
      leadBegan = ProcessInfo.processInfo.systemUptime
      condition.unlock()
      spin(until: stop)
    }
  }

  /// Busy until `end`, the engine's next work, or a close. True when it
  /// stopped for one of those rather than at `end`.
  @discardableResult
  private func spin(until end: Double) -> Bool {
    let began = ProcessInfo.processInfo.systemUptime
    var x: UInt64 = 0x9E37_79B9_7F4A_7C15
    var n = 0
    var stopped = false
    while ProcessInfo.processInfo.systemUptime < end {
      // Some arithmetic the compiler cannot drop, and now and then a look at the state.
      for _ in 0..<256 { x = x &* 6_364_136_223_846_793_005 &+ 1 }
      n += 1
      if n % 16 == 0 && mustRest() {
        stopped = true
        break
      }
    }
    let busy = ProcessInfo.processInfo.systemUptime - began
    CPUKeepWarm.pauseLock.withLock { CPUKeepWarm.busyTotal += busy }
    condition.lock()
    leadBegan = nil
    sink ^= x
    condition.unlock()
    return stopped
  }
}
