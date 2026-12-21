import Foundation
import JetlinkKit

/// A rolling window of served frames, for the stats event once a second.
final class FrameStats: @unchecked Sendable {
  struct Sample {
    let at: TimeInterval
    let totalUs: UInt32
    let gpuUs: UInt32
    let queueUs: UInt32
    let sendUs: UInt32
    /// Frame latency and its stages (`FrameLatency`); nil for a frame not timed so.
    let latency: FrameLatency?
  }

  /// A frame's way from its first byte read to its reply sent, in µs: the
  /// stages add up to `frameUs`.
  struct FrameLatency {
    var piecesUs: UInt32 = 0
    var visionUs: UInt32 = 0
    var requestUs: UInt32 = 0
    var lockUs: UInt32 = 0
    var modelUs: UInt32 = 0
    var sendUs: UInt32 = 0
    /// The INFER_REQ's arrival to its read: unread in the socket behind the
    /// vision trunk (`ArrivalWatch`). Part of the vision and request stages
    /// above, not one of its own in `frameUs`.
    var queuedUs: UInt32 = 0
    var frameUs: UInt32 { piecesUs &+ visionUs &+ requestUs &+ lockUs &+ modelUs &+ sendUs }
    /// The INFER_REQ's arrival to the reply sent: what the comma's hold clock
    /// sees here, the wait unread in the socket included.
    var replyUs: UInt32 { queuedUs &+ lockUs &+ modelUs &+ sendUs }
  }

  /// A frame over this on the server counts as slow.
  static let slowUs: UInt32 = 60_000

  private let lock = NSLock()
  private var samples: [Sample] = []
  /// Frames recorded since the start: the cursor `replies(after:)` counts on.
  private var recorded = 0
  private let capacity = 2000
  /// The clock samples are stamped and windowed by; a test replays the
  /// Python's sample times on one of its own.
  private let now: @Sendable () -> TimeInterval

  init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.now = now
  }

  func record(totalUs: UInt32, gpuUs: UInt32, queueUs: UInt32, sendUs: UInt32, latency: FrameLatency? = nil) {
    let sample = Sample(at: now(), totalUs: totalUs, gpuUs: gpuUs, queueUs: queueUs, sendUs: sendUs, latency: latency)
    lock.lock()
    samples.append(sample)
    recorded += 1
    // Trimmed in chunks: one removeFirst a frame would shift the window every frame.
    if samples.count > capacity + capacity / 4 {
      samples.removeFirst(samples.count - capacity)
    }
    lock.unlock()
  }

  /// The reply times (µs, `FrameLatency.replyUs`, else the served time) of
  /// the frames recorded after `cursor`, oldest first, and the cursor to
  /// pass next. Frames trimmed out of the window meanwhile are skipped.
  func replies(after cursor: Int) -> (us: [UInt32], next: Int) {
    lock.lock()
    defer { lock.unlock() }
    let first = recorded - samples.count
    let from = max(cursor, first) - first
    guard from < samples.count else { return ([], recorded) }
    let us = samples[from...].map { $0.latency?.replyUs ?? ($0.totalUs &+ $0.sendUs) }
    return (us, recorded)
  }

  /// The `stats` event, or nil when no frame landed in the window.
  func summary(window seconds: TimeInterval, framesTotal: Int) -> StatsEvent? {
    let cutoff = now() - seconds
    lock.lock()
    let rows = samples.filter { $0.at >= cutoff }
    lock.unlock()
    guard !rows.isEmpty else { return nil }
    let n = Double(rows.count)
    func mean(_ value: (Sample) -> UInt32) -> Double {
      rows.reduce(0.0) { $0 + Double(value($1)) } / n / 1000
    }
    func spread(_ values: [UInt32]) -> StatsEvent.Total {
      let sorted = values.sorted()
      let meanValue = sorted.reduce(0.0) { $0 + Double($1) } / Double(sorted.count) / 1000
      let p99 = Double(sorted[Int(0.99 * Double(sorted.count - 1))]) / 1000
      return StatsEvent.Total(mean: round2(meanValue), p99: round2(p99), max: round2(Double(sorted.last!) / 1000))
    }
    let total = mean(\.totalUs)
    let gpu = mean(\.gpuUs)
    let queue = mean(\.queueUs)
    let timed = rows.compactMap(\.latency)
    var frameMs: StatsEvent.Total?
    var frameStagesMs: StatsEvent.FrameStages?
    var replyMs: StatsEvent.Total?
    if !timed.isEmpty {
      let count = Double(timed.count)
      func stage(_ value: (FrameLatency) -> UInt32) -> Double {
        round2(timed.reduce(0.0) { $0 + Double(value($1)) } / count / 1000)
      }
      frameMs = spread(timed.map(\.frameUs))
      replyMs = spread(timed.map(\.replyUs))
      frameStagesMs = StatsEvent.FrameStages(
        pieces: stage(\.piecesUs), vision: stage(\.visionUs), request: stage(\.requestUs), lock: stage(\.lockUs),
        model: stage(\.modelUs), send: stage(\.sendUs))
    }
    return StatsEvent(
      frames: framesTotal,
      fps: round2(n / seconds),
      servedMs: spread(rows.map { $0.totalUs + $0.sendUs }),
      stagesMs: StatsEvent.Stages(queue: round2(queue), gpu: round2(gpu), other: round2(max(0, total - gpu - queue)), send: round2(mean(\.sendUs))),
      slow: rows.filter { $0.totalUs > FrameStats.slowUs }.count,
      windowS: pythonRound(seconds, 1),
      totalMs: spread(rows.map(\.totalUs)),
      gpuMs: StatsEvent.Mean(mean: round2(gpu)), frameMs: frameMs, frameStagesMs: frameStagesMs, replyMs: replyMs)
  }
}

/// `round(value, 2)`, as the Python server rounds what it publishes.
func round2(_ value: Double) -> Double {
  pythonRound(value, 2)
}
