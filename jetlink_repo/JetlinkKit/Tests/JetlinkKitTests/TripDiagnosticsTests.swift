import Foundation
import JetlinkKit
import Testing

struct TripDiagnosticsTests {
  let start = Date(timeIntervalSince1970: 1_800_000_000)

  func record(_ readings: [(Int, Int)], connected: Bool = true) throws -> TripRecord {
    var trip = TripRecord(start: start, link: "LAN", model: "Impala", holdMs: 80)
    for (index, pair) in readings.enumerated() {
      let (used, missed) = pair
      let lan: [String: Any] = ["iface": "eth0", "ahead": true, "compressed": false, "used": used,
                                "missed": missed, "mbps": 1000, "usb_mbps": 5000, "duplex": "full"]
      let hold = try #require(HoldStatus(json: [
        "hold_ms": 90, "per_frame": true, "p99_ms": 25 + index, "fresh_pct": 97.5, "held_window": 2,
        "frame": used + missed, "lan": lan, "in_a_row_max": 1, "handbacks": 2
      ]))
      var sample = TripDiagnostics(status: hold)
      sample.mode = "Auto"
      sample.modelP90 = 5.2
      sample.appCPU = 38
      sample.leadActual = 9.7
      trip.append(at: start.addingTimeInterval(Double(index + 1)), replyUs: [4500], stages: nil,
                  background: false, connected: connected, battery: 0.75, thermal: index == 1 ? 2 : 0,
                  charging: true, diagnostics: sample)
    }
    return trip
  }

  @Test("CPU-only export contains no trip metadata, free text or link diagnostics")
  func cpuExport() throws {
    var trip = try record([(44, 20)])
    #expect(trip.cpuCSV == nil)
    trip.model = "private-model"
    trip.link = "private-link"
    var d = try #require(trip.seconds[0].diagnostics)
    d.cpuBudget = "ample"
    d.autoHint = 13
    d.chargingLow = true
    d.build = 1244
    d.profile = "ane-both"
    d.intervalPlan = "full"
    d.plan = "before_frame"
    d.leadSet = 15
    d.modelSamples = 200
    d.modelOver50 = 3
    d.modelP99 = 51.25
    d.placement = "private-placement"
    trip.seconds[0].diagnostics = d
    let restored = try JSONDecoder().decode(TripRecord.self, from: JSONEncoder().encode(trip))
    let csv = try #require(restored.cpuCSV)
    let lines = csv.split(separator: "\n")
    #expect(lines.count == 2)
    let columns = lines[0].split(separator: ",")
    let values = lines[1].split(separator: ",", omittingEmptySubsequences: false)
    #expect(columns.count == values.count)
    #expect(lines[1].hasSuffix(",13,1"))
    #expect(values[try #require(columns.firstIndex(of: "reply_budget"))] == "ample")
    #expect(lines[1].hasPrefix("1,1244,ane-both,Auto,full,,before_frame,15.00,"))
    #expect(csv.contains("51.25,3,"))
    for forbidden in ["private", "LAN", "ethernet", "comma", "2027", trip.id.uuidString, "held_window"] {
      #expect(!csv.contains(forbidden))
    }
    d.mode = "=private"
    d.profile = "private"
    trip.seconds[0].diagnostics = d
    #expect(trip.cpuCSV?.contains("private") == false)
  }

  @Test("Handbacks are timed once, including delayed updates and separate rejoin attempts")
  func handbackTimeline() throws {
    func sample(_ count: Int, retries: Int = 0, ago: Double, driving: Bool = true) throws -> HandbackInfo {
      let status = try #require(HoldStatus(json: [
        "handbacks": count, "letgos": retries,
        "last_handback": ["code": driving ? "stall" : "proof", "driving": driving,
                          "ago_s": ago, "text": "private detail, not for CSV"] as [String: Any]
      ]))
      return try #require(HandbackInfo(status, ageS: 2))
    }
    var tracker = TripRecord.TransitionTracker()
    let old = try sample(3, ago: 100)
    #expect(tracker.observe(old, elapsed: 1) == nil)
    let update = try sample(5, ago: 3)
    let eventValue = tracker.observe(update, elapsed: 14)
    let event = try #require(eventValue)
    #expect(event.elapsed == 9 && event.handbacks == 2 && event.missing == 1)
    #expect(event.reason == "No answer")
    #expect(tracker.observe(update, elapsed: 15) == nil)
    let retry = try sample(5, retries: 1, ago: 1, driving: false)
    let secondValue = tracker.observe(retry, elapsed: 20)
    let second = try #require(secondValue)
    #expect(second.rejoins == 1 && second.handbacks == 0 && second.driving == false)
    let reset = try sample(0, ago: 0)
    #expect(tracker.observe(reset, elapsed: 25) == nil)
    var trip = try record([(3, 0)])
    trip.seconds[0].diagnostics?.build = 1248
    trip.transitions = [event, second]
    let restored = try JSONDecoder().decode(TripRecord.self, from: JSONEncoder().encode(trip))
    #expect(restored.transitions == trip.transitions)
    let cpu = try #require(restored.cpuCSV)
    for csv in [cpu, restored.csv] {
      #expect(csv.contains(",2,1,9:handback:stall|17:rejoin:proof"))
      #expect(!csv.contains("private detail"))
    }
  }

  @Test("The initial counter can include previous trips and unknown reasons are sanitized")
  func firstObservation() throws {
    var tracker = TripRecord.TransitionTracker()
    let status = try #require(HoldStatus(json: [
      "handbacks": 20, "last_handback": ["code": "=private", "ago_s": 1] as [String: Any]
    ]))
    let info = try #require(HandbackInfo(status))
    let firstValue = tracker.observe(info, elapsed: 5)
    let first = try #require(firstValue)
    #expect(first.handbacks == 1 && first.code == "unknown")
    var missing = status
    missing.handbacks = 21
    missing.lastHandback = nil
    let next = try #require(HandbackInfo(missing))
    let eventValue = tracker.observe(next, elapsed: 9)
    let event = try #require(eventValue)
    #expect(event.elapsed == nil && event.missing == 1)
  }

  @Test("Initial misses stay separate, repeated snapshots add nothing and later misses count")
  func startup() throws {
    let trip = try record([(0, 12), (6, 20), (6, 20), (433, 20), (450, 23)])
    let report = TripPerformance(trip)
    #expect(report.initialUsed == 6 && report.initialMissed == 20)
    #expect(report.used == 444 && report.missed == 3)
    #expect(report.sessions == 1 && report.sessionsWithoutSuccess == 0)
    #expect(report.worstAt == 5 && report.hotSeconds == 1)
    #expect(report.budgets.last?.mode == "Auto per frame")
    #expect(report.budgets.last?.fresh == 97.5 && report.budgets.last?.held == 2)
  }

  @Test("Rejoins reset the baseline and a failed startup remains visible")
  func rejoin() throws {
    let report = TripPerformance(try record([(2, 18), (21, 19), (1, 19), (21, 19), (0, 8), (0, 14)]))
    #expect(report.sessions == 3 && report.sessionsWithoutSuccess == 1)
    #expect(report.initialMissed == 51 && report.initialUsed == 3)
    #expect(report.used == 39 && report.missed == 1)
  }

  @Test("New diagnostics round-trip, old trips stay readable, CSV contains raw counters")
  func archive() throws {
    var trip = try record([(433, 20)])
    trip.append(at: start.addingTimeInterval(2), replyUs: [], stages: nil, background: true,
                connected: false, battery: nil, thermal: 0, charging: false)
    let encoded = try JSONEncoder().encode(trip)
    #expect(try JSONDecoder().decode(TripRecord.self, from: encoded) == trip)
    let csv = trip.csv.split(separator: "\n").map { $0.split(separator: ",", omittingEmptySubsequences: false) }
    #expect(csv.allSatisfy { $0.count == csv[0].count })
    let missed = try #require(csv[0].firstIndex(of: "early_missed"))
    #expect(csv[1][missed] == "20" && csv[2][missed].isEmpty)
    var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var seconds = try #require(json["seconds"] as? [[String: Any]])
    seconds[0]["diagnostics"] = nil
    json["seconds"] = seconds
    let old = try JSONDecoder().decode(TripRecord.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(TripPerformance(old).samples.isEmpty && old.frames == 1)
  }
}
