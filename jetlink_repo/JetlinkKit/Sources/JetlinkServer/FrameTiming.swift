import Foundation

/// Where a frame's time goes on this end, beyond the INFER_RESP's totalUs,
/// summed up in the log every ten seconds. Measurement only: nothing here
/// changes what the server does.
///
/// A message's time here is when the session's loop read it (`recv()`
/// returned), not when it reached the phone: the loop reads one message at a
/// time, and the vision trunk of a frame sent ahead runs on that same thread
/// as its last piece lands (`Session.stageParts`), so a request that came in
/// meanwhile is read only once the trunk is done. `waiting` says how often
/// something was already waiting on the socket the moment the trunk finished.
struct FrameTiming {
  /// One served frame's numbers, in ms.
  struct Frame {
    /// The INFER_REQ read to `host.lock` held.
    var lockWait: Double
    /// The INFER_REQ read to its reply sent.
    var served: Double
    /// The server's totalUs, as the reply says.
    var total: Double
    /// Frame latency: the first byte read to the reply sent
    /// (`FrameStats.FrameLatency`), what the Status screen shows.
    var frame: Double = 0
    /// A frame that came ahead in FRAME_PARTs.
    var ahead: Ahead?
    /// The INFER_REQ's arrival to its read: unread in the socket.
    var queued: Double = 0
    /// The INFER_REQ's arrival to its reply sent: the Headroom's reply time.
    var reply: Double = 0
  }

  /// The ahead part of a preloaded frame, in ms, relative to the INFER_REQ.
  struct Ahead {
    /// The trunk's run as the last piece landed; nil when it did not run
    /// there (not supported, failed, or the request brought the last rows).
    var trunk: Double?
    /// The trunk's end to the INFER_REQ read: about 0 when the request sat
    /// on the socket behind the trunk, negative never.
    var trunkEndToRequest: Double?
    /// The last piece read to the INFER_REQ read.
    var lastPieceToRequest: Double
    /// Decoding the frame's compressed pieces, all of them.
    var decode: Double
    /// Something was on the socket already when the trunk finished.
    var waiting: Bool
    /// The request brought the frame's last rows, so the trunk ran in it.
    var completedByRequest: Bool
  }

  private var frames: [Frame] = []
  private(set) var since: UInt64

  /// Every ten seconds.
  static let every: UInt64 = 10_000_000_000

  init(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
    since = now
  }

  mutating func record(_ frame: Frame) {
    frames.append(frame)
  }

  /// The summary line once ten seconds have passed with frames, and the
  /// count starts over; nil before.
  mutating func line(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> String? {
    guard now &- since >= Self.every, !frames.isEmpty else { return nil }
    defer {
      frames.removeAll(keepingCapacity: true)
      since = now
    }
    return Self.summary(frames)
  }

  static func summary(_ frames: [Frame]) -> String {
    let aheads = frames.compactMap(\.ahead)
    var parts = [
      "frame timing \(frames.count) frames",
      "lock wait \(stat(frames.map(\.lockWait)))",
      "served \(stat(frames.map(\.served)))",
      "total \(stat(frames.map(\.total)))",
      "frame latency \(stat(frames.map(\.frame)))",
      "queued in socket \(stat(frames.map(\.queued)))",
      "reply \(stat(frames.map(\.reply)))",
    ]
    if !aheads.isEmpty {
      let ran = aheads.compactMap(\.trunk)
      parts.append("ahead \(aheads.count)")
      parts.append("trunk ahead \(ran.count) \(stat(ran))")
      parts.append("trunk end to req \(stat(aheads.compactMap(\.trunkEndToRequest)))")
      parts.append("last piece to req \(stat(aheads.map(\.lastPieceToRequest)))")
      parts.append("decode \(stat(aheads.map(\.decode)))")
      parts.append("req waiting at trunk end \(aheads.filter(\.waiting).count)/\(ran.count)")
      let byRequest = aheads.filter(\.completedByRequest).count
      if byRequest > 0 { parts.append("completed by req \(byRequest)") }
    }
    return parts.joined(separator: ", ")
  }

  /// "p50 3.6 p90 5.1 ms", or "-" for none.
  static func stat(_ values: [Double]) -> String {
    guard !values.isEmpty else { return "-" }
    let sorted = values.sorted()
    func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))] }
    return String(format: "p50 %.1f p90 %.1f ms", at(0.5), at(0.9))
  }

  static func ms(_ from: UInt64, _ to: UInt64) -> Double {
    (Double(to) - Double(from)) / 1_000_000
  }

  /// µs from one time to a later one; 0 for none or out of order.
  static func us(_ from: UInt64, _ to: UInt64) -> UInt32 {
    guard from > 0, to > from else { return 0 }
    return UInt32(min(UInt64(UInt32.max), (to - from) / 1000))
  }
}

/// The frame arriving ahead of its request, as the session times it.
struct AheadClock {
  var frameID: UInt32?
  /// Its first piece read: where its frame latency starts.
  var firstPieceAt: UInt64 = 0
  var decodeNs: UInt64 = 0
  var lastPieceAt: UInt64 = 0
  var trunkStarted: UInt64 = 0
  var trunkEnded: UInt64 = 0
  var trunkRan = false
  var waiting = false
  var completedByRequest = false
  /// When the next message, its request, was first seen on the socket while
  /// the trunk ran (`ArrivalWatch`), or the trunk's end if it was waiting
  /// then and the watch had not looked yet.
  var arrivedAt: UInt64?

  /// When the INFER_REQ read at `requestAt` reached the phone: seen waiting
  /// during the trunk's run, else as it was read.
  func arrival(requestAt: UInt64) -> UInt64 {
    guard trunkRan, !completedByRequest, let arrivedAt, arrivedAt <= requestAt else { return requestAt }
    return arrivedAt
  }

  /// Its stages up to the request's read at `requestAt`, in µs: the pieces,
  /// the trunk run ahead, and the wait for the request to be read. A trunk
  /// not run ahead leaves it all to the pieces.
  func stages(requestAt: UInt64) -> (pieces: UInt32, vision: UInt32, request: UInt32) {
    guard trunkRan, !completedByRequest else { return (FrameTiming.us(firstPieceAt, requestAt), 0, 0) }
    return (
      FrameTiming.us(firstPieceAt, trunkStarted), FrameTiming.us(trunkStarted, trunkEnded), FrameTiming.us(trunkEnded, requestAt)
    )
  }

  /// Its numbers against an INFER_REQ read at `requestAt`.
  func ahead(requestAt: UInt64) -> FrameTiming.Ahead {
    FrameTiming.Ahead(
      trunk: trunkRan && !completedByRequest ? FrameTiming.ms(trunkStarted, trunkEnded) : nil,
      trunkEndToRequest: trunkRan && !completedByRequest ? FrameTiming.ms(trunkEnded, requestAt) : nil,
      lastPieceToRequest: FrameTiming.ms(lastPieceAt, requestAt),
      decode: Double(decodeNs) / 1_000_000, waiting: waiting, completedByRequest: completedByRequest)
  }
}

/// When the INFER_REQ reached the phone. The vision trunk of a frame sent
/// ahead runs on the receive thread (`Session.stageParts`), so a request that
/// lands meanwhile waits unread in the socket, ~20 ms at times, while the
/// comma's hold clock runs. This watches the socket from another thread for
/// the trunk's run and notes the first moment anything is waiting on it: the
/// next message after a frame's last piece is its request.
public final class ArrivalWatch: @unchecked Sendable {
  /// Off, no thread polls the socket: for an A/B of its cost. Read at each
  /// frame sent ahead; the app sets it from its settings.
  nonisolated(unsafe) public static var enabled = true

  private let readable: @Sendable () -> Bool
  private let lock = NSLock()
  private var generation = 0
  private var running = false
  private var arrivedAt: UInt64?
  private let queue = DispatchQueue(label: "jetlink-arrival", qos: .userInteractive)
  /// How often the socket is looked at: half a millisecond, ~40 cheap polls
  /// over a trunk run.
  static let intervalUs: UInt32 = 500

  init(readable: @escaping @Sendable () -> Bool) {
    self.readable = readable
  }

  /// Starts watching, as the trunk starts.
  func start() {
    lock.lock()
    generation += 1
    let mine = generation
    running = true
    arrivedAt = nil
    lock.unlock()
    queue.async { [self] in
      while true {
        lock.lock()
        let watching = running && generation == mine
        lock.unlock()
        guard watching else { return }
        if readable() {
          let now = DispatchTime.now().uptimeNanoseconds
          lock.lock()
          if generation == mine, arrivedAt == nil { arrivedAt = now }
          lock.unlock()
          return
        }
        usleep(ArrivalWatch.intervalUs)
      }
    }
  }

  /// Stops, as the trunk ends: when something was first seen waiting, if it was.
  func stop() -> UInt64? {
    lock.lock()
    defer { lock.unlock() }
    running = false
    return arrivedAt
  }
}
