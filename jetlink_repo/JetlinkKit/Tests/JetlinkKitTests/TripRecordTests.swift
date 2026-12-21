import Foundation
import JetlinkKit
import Testing

/// A drive's record on the phone: a second at a time, and what the report reads from it.
struct TripRecordTests {
  let start = Date(timeIntervalSince1970: 1_800_000_000)

  func trip() -> TripRecord {
    var trip = TripRecord(start: start, link: "LAN", model: "Fairy Tale", holdMs: 38)
    // 20 frames at 10..29 ms, one at 45 ms past the hold mark
    trip.append(
      at: start.addingTimeInterval(1), replyUs: (10..<30).map { UInt32($0 * 1000) } + [45_000],
      stages: [5, 22, 0.5, 0.1, 3.4, 1], background: false, connected: true, battery: 0.8, thermal: 0, charging: false)
    trip.append(
      at: start.addingTimeInterval(2), replyUs: [], stages: nil, background: true, connected: false, battery: 0.79,
      thermal: 2, charging: false)
    return trip
  }

  @Test("A second keeps its reply spread, held frames and the histogram")
  func seconds() throws {
    let trip = trip()
    let first = trip.seconds[0]
    #expect(first.n == 21)
    #expect(first.p50 == 20)
    #expect(first.max == 45)
    #expect(first.held == 1)
    #expect(trip.frames == 21)
    #expect(trip.histogram[45] == 1)
    #expect(trip.held == 1)
    #expect(trip.duration == 2)
    #expect(trip.backgroundSeconds == 1)
    #expect(trip.disconnects == 1)
    #expect(trip.thermalMax == 2)
    #expect(abs(try #require(trip.batteryUsed) - 0.01) < 0.0001)
    #expect(trip.seconds[1].p99 == nil)
  }

  @Test("The summary's numbers come from the whole trip")
  func summary() throws {
    let summary = trip().summary
    #expect(summary.frames == 21)
    #expect(summary.replyP99 == 45.5)
    #expect(try #require(summary.headroomMin) == -7)
    #expect(summary.headroom == -7.5)
    #expect(try #require(trip().replyQuantile(0.5)) == 20.5)
    #expect(try #require(trip().stageMeans)[1] == 22)
  }

  @Test("It survives a round trip through JSON, and exports a row a second")
  func codable() throws {
    let trip = trip()
    let decoded = try JSONDecoder().decode(TripRecord.self, from: JSONEncoder().encode(trip))
    #expect(decoded == trip)
    let lines = trip.csv.split(separator: "\n")
    #expect(lines.count == 3)
    #expect(lines[0].hasPrefix("time,seconds,frames,reply_p50_ms"))
    #expect(lines[1].contains(",21,20.00,"))
  }

  @Test("A long trip is merged into at most the chart's points")
  func chartSeconds() {
    var trip = TripRecord(start: start, link: "Wi-Fi", model: nil, holdMs: 80)
    for t in 1...1_000 {
      trip.append(
        at: start.addingTimeInterval(Double(t)), replyUs: [UInt32(t * 10)], stages: nil, background: false,
        connected: true, battery: nil, thermal: 0, charging: false)
    }
    let points = trip.chartSeconds(limit: 100)
    #expect(points.count == 100)
    #expect(points[0].n == 10)
    #expect(points[0].p99 == 0.1)
    #expect(trip.chartSeconds(limit: 2_000).count == 1_000)
  }
}
