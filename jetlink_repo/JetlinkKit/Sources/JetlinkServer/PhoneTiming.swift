import Foundation

/// The phone's own share of each frame's round trip, over the last second,
/// for the telemetry the comma logs (jetlinkTelemetry): where the time goes
/// between the comma's send and its read, past what INFER_RESP's totalUs says.
///
/// Recorded once a frame on the session's thread; read when the telemetry is
/// sampled. Keys, all in ms over the frames of the last second:
/// - recv_p50_ms / recv_max_ms: the INFER_REQ's first byte read off the link
///   to its last.
/// - decode_p50_ms / decode_max_ms: decompressing and staging the inputs, up
///   to the model's run.
/// - queue_max_ms: the request read to the engine free (`host.lock`).
/// - reply_max_ms: the model done to the reply written to the link.
/// - gap_max_ms: the longest time between two INFER_REQs' first bytes.
/// - frames: frames in the window.
/// Over TCP, the socket's receive side as each reply is written:
/// - rcv_wnd_min_kb: the smallest window this end advertised.
/// - backlog_max_kb: the most bytes already waiting unread (the next frame
///   arriving while this one ran).
/// - rcvbuf_kb, srtt_ms: the buffer and the kernel's RTT, the latest.
/// Nothing at all when no frame came in the last second: telemetry never sends zeros.
final class PhoneTiming: @unchecked Sendable {
  struct Frame {
    var recvUs: UInt32
    var decodeUs: UInt32
    var queueUs: UInt32
    var replyUs: UInt32
    /// Since the last INFER_REQ; nil for the first, or after a pause over `window`.
    var gapUs: UInt32?
    /// The socket as the reply went; nil over USB.
    var socket: SocketReceive? = nil
  }

  static let window: TimeInterval = 1.0

  private let lock = NSLock()
  private var frames: [(at: TimeInterval, frame: Frame)] = []
  private let now: @Sendable () -> TimeInterval

  init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.now = now
  }

  func record(_ frame: Frame) {
    let at = now()
    lock.lock()
    frames.append((at, frame))
    // a frame every 50 ms: trimmed now and then, not every frame
    if frames.count > 200 { trim(before: at - Self.window) }
    lock.unlock()
  }

  private func trim(before cutoff: TimeInterval) {
    if let keep = frames.firstIndex(where: { $0.at >= cutoff }) {
      frames.removeFirst(keep)
    } else {
      frames.removeAll(keepingCapacity: true)
    }
  }

  /// The last second's numbers, or `[:]` with no frame in it.
  func summary() -> [String: Any] {
    lock.lock()
    trim(before: now() - Self.window)
    let window = frames.map(\.frame)
    lock.unlock()
    guard !window.isEmpty else { return [:] }
    func ms(_ us: UInt32) -> Double { (Double(us) / 10).rounded() / 100 }
    func p50(_ values: [UInt32]) -> Double { ms(values.sorted()[values.count / 2]) }
    let recv = window.map(\.recvUs)
    let decode = window.map(\.decodeUs)
    var out: [String: Any] = [
      "recv_p50_ms": p50(recv), "recv_max_ms": ms(recv.max() ?? 0),
      "decode_p50_ms": p50(decode), "decode_max_ms": ms(decode.max() ?? 0),
      "queue_max_ms": ms(window.map(\.queueUs).max() ?? 0),
      "reply_max_ms": ms(window.map(\.replyUs).max() ?? 0),
      "frames": window.count,
    ]
    if let gap = window.compactMap(\.gapUs).max() { out["gap_max_ms"] = ms(gap) }
    let sockets = window.compactMap(\.socket)
    if let last = sockets.last {
      func kb(_ bytes: Int) -> Int { (bytes + 512) / 1024 }
      if let low = sockets.map(\.windowBytes).filter({ $0 >= 0 }).min() { out["rcv_wnd_min_kb"] = kb(low) }
      out["backlog_max_kb"] = kb(sockets.map(\.waitingBytes).max() ?? 0)
      out["rcvbuf_kb"] = kb(last.bufferBytes)
      if last.srttMs >= 0 { out["srtt_ms"] = last.srttMs }
    }
    return out
  }
}
