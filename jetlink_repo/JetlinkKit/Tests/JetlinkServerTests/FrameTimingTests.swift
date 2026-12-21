import Foundation
import Testing

@testable import JetlinkServer

/// Where a frame's time goes, summed up in the log every ten seconds.
struct FrameTimingTests {
  @Test("Percentiles pick from the sorted values, and none says so")
  func stats() {
    #expect(FrameTiming.stat([]) == "-")
    #expect(FrameTiming.stat([5, 1, 3, 2, 4, 6, 7, 8, 9, 10]) == "p50 6.0 p90 9.0 ms")
  }

  @Test("A preloaded frame is timed against its request's read")
  func ahead() {
    var clock = AheadClock(frameID: 7)
    clock.lastPieceAt = 1_000_000_000
    clock.trunkStarted = 1_000_100_000
    clock.trunkEnded = 1_022_100_000
    clock.trunkRan = true
    clock.decodeNs = 1_500_000
    clock.waiting = true
    let ahead = clock.ahead(requestAt: 1_022_200_000)
    #expect(abs((ahead.trunk ?? 0) - 22) < 0.001)
    #expect(abs((ahead.trunkEndToRequest ?? 0) - 0.1) < 0.001)
    #expect(abs(ahead.lastPieceToRequest - 22.2) < 0.001)
    #expect(ahead.decode == 1.5)
    #expect(ahead.waiting)
  }

  @Test("The line comes once ten seconds have passed with frames, then starts over")
  func line() {
    var timing = FrameTiming(now: 0)
    #expect(timing.line(now: FrameTiming.every) == nil)
    let ahead = FrameTiming.Ahead(
      trunk: 22, trunkEndToRequest: 0.1, lastPieceToRequest: 22.2, decode: 1.5, waiting: true, completedByRequest: false)
    timing.record(FrameTiming.Frame(lockWait: 0.01, served: 4, total: 3.6, frame: 30, ahead: ahead))
    #expect(timing.line(now: FrameTiming.every - 1) == nil)
    let line = timing.line(now: FrameTiming.every)
    #expect(line?.hasPrefix("frame timing 1 frames, lock wait p50 0.0 p90 0.0 ms") == true)
    #expect(line?.contains("frame latency p50 30.0 p90 30.0 ms") == true)
    #expect(line?.contains("trunk ahead 1 p50 22.0 p90 22.0 ms") == true)
    #expect(line?.contains("req waiting at trunk end 1/1") == true)
    #expect(timing.line(now: 3 * FrameTiming.every) == nil)
  }

  @Test("A preloaded frame's latency starts at its first piece and splits into stages")
  func aheadStages() {
    var clock = AheadClock(frameID: 7, firstPieceAt: 1_000_000_000)
    clock.trunkStarted = 1_005_000_000
    clock.trunkEnded = 1_027_000_000
    clock.trunkRan = true
    let ran = clock.stages(requestAt: 1_027_500_000)
    #expect(ran.pieces == 5_000 && ran.vision == 22_000 && ran.request == 500)
    clock.trunkRan = false
    let notRan = clock.stages(requestAt: 1_027_500_000)
    #expect(notRan.pieces == 27_500 && notRan.vision == 0 && notRan.request == 0)
    #expect(FrameTiming.us(0, 5) == 0)
    #expect(FrameTiming.us(10_000, 5_000) == 0)
  }

  @Test("The stats event carries frame latency, its stages adding up to it")
  func statsLatency() throws {
    let stats = FrameStats(now: { 100 })
    var latency = FrameStats.FrameLatency()
    latency.piecesUs = 5_000
    latency.visionUs = 22_000
    latency.requestUs = 500
    latency.lockUs = 100
    latency.modelUs = 3_400
    latency.sendUs = 1_000
    stats.record(totalUs: 3_400, gpuUs: 2_000, queueUs: 300, sendUs: 1_000, latency: latency)
    let summary = try #require(stats.summary(window: 10, framesTotal: 1))
    #expect(summary.frameMs?.mean == 32)
    // the Headroom's basis is the reply time: lock, model and send
    #expect(summary.replyMs?.mean == 4.5)
    #expect(summary.replyTimeMs.p99 == 4.5)
    #expect(summary.frameLatencyMs.p99 == 32)
    #expect(summary.servedMs.mean == 4.4)
    let stages = try #require(summary.frameStagesMs)
    #expect(stages.pieces + stages.vision + stages.request + stages.lock + stages.model + stages.send == 32)
  }

  @Test("The reply time counts the request's wait unread in the socket behind the trunk")
  func replyCountsQueued() throws {
    let stats = FrameStats(now: { 100 })
    var latency = FrameStats.FrameLatency()
    latency.piecesUs = 5_000
    latency.visionUs = 22_000
    latency.requestUs = 500
    latency.queuedUs = 18_000
    latency.lockUs = 100
    latency.modelUs = 3_400
    latency.sendUs = 1_000
    stats.record(totalUs: 3_400, gpuUs: 2_000, queueUs: 300, sendUs: 1_000, latency: latency)
    let summary = try #require(stats.summary(window: 10, framesTotal: 1))
    // queued overlaps vision and request: the frame latency stays their sum
    #expect(summary.frameMs?.mean == 32)
    #expect(summary.replyMs?.mean == 22.5)
  }

  @Test("The request's arrival is when it was seen during the trunk, else its read")
  func arrival() {
    var clock = AheadClock(frameID: 1, firstPieceAt: 1_000_000_000)
    clock.trunkRan = true
    clock.trunkStarted = 1_005_000_000
    clock.trunkEnded = 1_027_000_000
    clock.arrivedAt = 1_009_000_000
    #expect(clock.arrival(requestAt: 1_027_500_000) == 1_009_000_000)
    clock.arrivedAt = nil
    #expect(clock.arrival(requestAt: 1_027_500_000) == 1_027_500_000)
    clock.arrivedAt = 1_009_000_000
    clock.completedByRequest = true
    #expect(clock.arrival(requestAt: 1_027_500_000) == 1_027_500_000)
  }

  @Test("The arrival watch sees input that lands while it watches")
  func arrivalWatch() throws {
    let flag = Flag()
    let watch = ArrivalWatch { flag.value }
    watch.start()
    Thread.sleep(forTimeInterval: 0.005)
    flag.value = true
    Thread.sleep(forTimeInterval: 0.01)
    #expect(watch.stop() != nil)
    flag.value = false
    watch.start()
    Thread.sleep(forTimeInterval: 0.005)
    #expect(watch.stop() == nil)
  }

  final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
      get { lock.lock(); defer { lock.unlock() }; return stored }
      set { lock.lock(); stored = newValue; lock.unlock() }
    }
  }

  @Test("Each frame's reply time is handed out once, by cursor")
  func repliesByCursor() {
    let stats = FrameStats(now: { 100 })
    var latency = FrameStats.FrameLatency()
    latency.queuedUs = 2_000
    latency.lockUs = 100
    latency.modelUs = 3_000
    latency.sendUs = 900
    stats.record(totalUs: 3_000, gpuUs: 0, queueUs: 0, sendUs: 900, latency: latency)
    stats.record(totalUs: 4_000, gpuUs: 0, queueUs: 0, sendUs: 1_000)
    let first = stats.replies(after: 0)
    #expect(first.us == [6_000, 5_000])
    #expect(first.next == 2)
    #expect(stats.replies(after: first.next).us.isEmpty)
    stats.record(totalUs: 1_000, gpuUs: 0, queueUs: 0, sendUs: 0)
    #expect(stats.replies(after: first.next).us == [1_000])
  }

  @Test("Without frame latency the stats event's latency is the served time")
  func statsWithout() throws {
    let stats = FrameStats(now: { 100 })
    stats.record(totalUs: 3_400, gpuUs: 2_000, queueUs: 300, sendUs: 1_000)
    let summary = try #require(stats.summary(window: 10, framesTotal: 1))
    #expect(summary.frameMs == nil)
    #expect(summary.replyTimeMs == summary.servedMs)
    #expect(summary.frameLatencyMs == summary.servedMs)
  }
}
