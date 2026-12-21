import Foundation
import Testing

@testable import JetlinkORT

/// The Auto and thermal policy with fake p90 and time: no keep-warm thread,
/// no real clock, no machine load.
@Suite("CPU keep-warm policy", .serialized)
struct CPUKeepWarmPolicyTests {
  private func run(_ ms: Double) -> CPUKeepWarm.ModelRun? {
    CPUKeepWarm.ModelRun(milliseconds: Array(repeating: ms, count: 200))
  }

  private func auto(_ backOff: Bool = false) -> CPUKeepWarmSelection {
    CPUKeepWarmSelection(mode: .auto, beforeFrameLeadMs: 15, backOffWhenHot: backOff)
  }

  /// A decision each second from `from` through `to`, with the comma ahead.
  @discardableResult
  private func feed(_ c: inout CPUKeepWarmController, _ from: Double, _ to: Double, model: Double = 28,
                    thermal: CPUKeepWarmThermal = .nominal, budget: CPUFrameBudget = .ample,
                    fresh: Double? = 99.5, ahead: Bool = true, hint: Int? = nil,
                    profile: String? = nil) -> CPUKeepWarmPlan {
    var plan = CPUKeepWarmPlan.off
    for t in stride(from: from, through: to, by: 1) {
      plan = c.update(now: t, run: run(model), thermal: thermal, budget: budget, fresh: fresh,
                      ahead: ahead, hint: hint, profile: profile)
    }
    return plan
  }

  private func started(hint: Int? = nil) -> CPUKeepWarmController {
    var c = CPUKeepWarmController()
    _ = c.select(auto(), now: 0, run: nil, thermal: .nominal)
    feed(&c, 1, 1, hint: hint)
    return c
  }

  @Test("Auto starts at 10 ms ahead and descends to 5 while the comma is fed")
  func descends() {
    var c = started()
    #expect(feed(&c, 2, 10) == .beforeFrame(ms: 10))
    #expect(feed(&c, 11, 25) == .beforeFrame(ms: 8))
    #expect(feed(&c, 26, 120, model: 33) == .beforeFrame(ms: 5))
    #expect(c.saveLead == 5)
  }

  @Test("Without frames ahead or without the comma's status it stays at 15 ms")
  func notAhead() {
    var c = CPUKeepWarmController()
    #expect(c.select(auto(), now: 0, run: nil, thermal: .nominal) == .beforeFrame(ms: 15))
    #expect(feed(&c, 1, 100, ahead: false) == .beforeFrame(ms: 15))
    var quiet = CPUKeepWarmController()
    _ = quiet.select(auto(), now: 0, run: nil, thermal: .nominal)
    #expect(feed(&quiet, 1, 100, budget: .unknown, fresh: nil) == .beforeFrame(ms: 15))
    var lost = started()
    feed(&lost, 2, 120)
    #expect(feed(&lost, 121, 121, ahead: false) == .beforeFrame(ms: 15))
  }

  @Test("Late frames warm one level after the window, and the failed level waits")
  func starved() {
    var c = started()
    #expect(feed(&c, 2, 22) == .beforeFrame(ms: 8))
    // The window still holds the old level's frames.
    #expect(feed(&c, 23, 30, fresh: 90) == .beforeFrame(ms: 8))
    #expect(feed(&c, 31, 33, fresh: 90) == .beforeFrame(ms: 10))
    #expect(c.saveLead == nil)
    #expect(feed(&c, 34, 80) == .beforeFrame(ms: 10))
    #expect(feed(&c, 81, 100) == .beforeFrame(ms: 8))
  }

  @Test("A starved comma with a model on time never reaches Full; a slow model does")
  func linkIsNotCPU() {
    var link = started()
    #expect(feed(&link, 2, 200, budget: .urgent, fresh: 20) == .beforeFrame(ms: 15))
    var slow = started()
    #expect(feed(&slow, 2, 200, model: 43) == .full)
    var emergency = started()
    #expect(feed(&emergency, 2, 2, model: 47) == .beforeFrame(ms: 15))
  }

  @Test("Serious heat caps the lead at 12 ms and critical turns warming off")
  func heat() {
    var c = started()
    #expect(feed(&c, 2, 200, thermal: .serious, budget: .tight, fresh: 90) == .beforeFrame(ms: 12))
    #expect(feed(&c, 201, 201, thermal: .critical) == .off)
    #expect(feed(&c, 202, 202) == .beforeFrame(ms: 12))
    var fromFull = started()
    feed(&fromFull, 2, 100, model: 43)
    #expect(feed(&fromFull, 101, 120, thermal: .serious) != .full)
  }

  @Test("A saved lead is where the next session starts")
  func hint() {
    #expect(feed_(started(hint: 5)) == .beforeFrame(ms: 5))
    #expect(feed_(started(hint: 9)) == .beforeFrame(ms: 10))
    #expect(feed_(started(hint: 2)) == .beforeFrame(ms: 10))
  }

  private func feed_(_ controller: CPUKeepWarmController) -> CPUKeepWarmPlan {
    var c = controller
    return feed(&c, 2, 3)
  }

  @Test("A new profile starts over")
  func profileChange() {
    var c = CPUKeepWarmController()
    _ = c.select(auto(), now: 0, run: nil, thermal: .nominal)
    #expect(feed(&c, 1, 61, profile: "a") == .beforeFrame(ms: 5))
    #expect(feed(&c, 62, 62, profile: "b") == .beforeFrame(ms: 10))
  }

  @Test("Back off when hot lowers a level, critical turns off, cool restores")
  func backoff() {
    var c = CPUKeepWarmController()
    let base = CPUKeepWarmSelection(mode: .beforeFrame, beforeFrameLeadMs: 10, backOffWhenHot: true)
    #expect(c.select(base, now: 0, run: nil, thermal: .nominal) == .beforeFrame(ms: 10))
    #expect(c.update(now: 1, run: nil, thermal: .serious) == .beforeFrame(ms: 5))
    #expect(c.update(now: 2, run: nil, thermal: .critical) == .off)
    #expect(c.update(now: 3, run: nil, thermal: .serious) == .beforeFrame(ms: 5))
    #expect(c.update(now: 4, run: nil, thermal: .fair) == .beforeFrame(ms: 10))

    var off = CPUKeepWarmController()
    let disabled = CPUKeepWarmSelection(mode: .beforeFrame, beforeFrameLeadMs: 10, backOffWhenHot: false)
    #expect(off.select(disabled, now: 0, run: nil, thermal: .nominal) == .beforeFrame(ms: 10))
    #expect(off.update(now: 1, run: nil, thermal: .critical) == .beforeFrame(ms: 10))

    var full = CPUKeepWarmController()
    let all = CPUKeepWarmSelection(mode: .full, beforeFrameLeadMs: 15, backOffWhenHot: true)
    #expect(full.select(all, now: 0, run: nil, thermal: .nominal) == .full)
    #expect(full.update(now: 1, run: nil, thermal: .serious) == .beforeFrame(ms: 15))
    #expect(full.update(now: 2, run: nil, thermal: .critical) == .off)
    #expect(full.update(now: 3, run: nil, thermal: .nominal) == .full)
  }

  @Test("Off is off even with Auto's zero lead out of the picture")
  func off() {
    var c = CPUKeepWarmController()
    #expect(c.select(.init(mode: .off, beforeFrameLeadMs: 15, backOffWhenHot: true),
                     now: 0, run: nil, thermal: .critical) == .off)
    #expect(c.update(now: 1, run: nil, thermal: .nominal) == .off)
  }

  @Test("A split prediction contributes one duration, excluding the network gap and discarded trunks")
  func splitPrediction() {
    var timer = CPUKeepWarm.FrameTimer()
    #expect(timer.finish(.ahead, seconds: 0.015) == nil)
    #expect(timer.finish(.splitFrame, seconds: 0.005) == 0.020)
    #expect(timer.finish(.ahead, seconds: 0.014) == nil)
    #expect(timer.finish(.frame, seconds: 0.022) == 0.022)
    #expect(timer.finish(.ahead, seconds: 0.014) == nil)
    #expect(timer.finish(.discard, seconds: 0.015) == nil)
    #expect(timer.finish(.frame, seconds: 0.021) == 0.021)
  }

  @Test("Idle, engine replacement and foreground transitions require fresh samples")
  func freshStream() {
    var w = CPUKeepWarm.ModelWindow()
    let engine = UUID()
    for i in 0..<800 { w.record(seconds: 0.005, at: Double(i) / 20, engine: engine) }
    let first = w.snapshot(at: 40)
    #expect(first.ready && first.milliseconds.count == 200)
    #expect(!w.snapshot(at: 42).ready)
    w.record(seconds: 0.050, at: 43, engine: engine)
    let resumed = w.snapshot(at: 43)
    #expect(!resumed.ready && resumed.generation != first.generation)
    #expect(resumed.milliseconds == [50])
    w.record(seconds: 0.010, at: 43.05, engine: UUID())
    #expect(w.snapshot(at: 43.05).milliseconds == [10])
    w.reset()
    #expect(w.snapshot(at: 43.06).milliseconds.isEmpty)
  }

}
