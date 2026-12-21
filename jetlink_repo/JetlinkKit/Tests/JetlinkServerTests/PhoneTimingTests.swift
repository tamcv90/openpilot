import Foundation
import Testing

@testable import JetlinkServer

@Suite("PhoneTiming")
struct PhoneTimingTests {
  final class Clock: @unchecked Sendable { var t: TimeInterval = 100 }

  @Test("The last second's p50 and max, and nothing once it is empty")
  func window() {
    let clock = Clock()
    let timing = PhoneTiming(now: { clock.t })
    #expect(timing.summary().isEmpty)
    timing.record(.init(recvUs: 1_000, decodeUs: 3_000, queueUs: 0, replyUs: 500, gapUs: nil))
    clock.t += 0.05
    timing.record(.init(recvUs: 2_000, decodeUs: 4_000, queueUs: 1_200, replyUs: 900, gapUs: 50_000))
    clock.t += 0.05
    timing.record(
      .init(
        recvUs: 9_000, decodeUs: 5_000, queueUs: 0, replyUs: 700, gapUs: 48_000,
        socket: SocketReceive(waitingBytes: 100_000, windowBytes: 64 * 1024, bufferBytes: 4 << 20, srttMs: 12)))
    let s = timing.summary()
    #expect(s["frames"] as? Int == 3)
    #expect(s["recv_p50_ms"] as? Double == 2)
    #expect(s["recv_max_ms"] as? Double == 9)
    #expect(s["decode_p50_ms"] as? Double == 4)
    #expect(s["queue_max_ms"] as? Double == 1.2)
    #expect(s["reply_max_ms"] as? Double == 0.9)
    #expect(s["gap_max_ms"] as? Double == 50)
    #expect(s["rcv_wnd_min_kb"] as? Int == 64 && s["backlog_max_kb"] as? Int == 98)
    #expect(s["rcvbuf_kb"] as? Int == 4096 && s["srtt_ms"] as? Int == 12)
    clock.t += 1.5
    #expect(timing.summary().isEmpty)
  }
}
