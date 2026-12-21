import Foundation

/// One drive's record, kept on the phone: from the first frame served to the
/// last, a second at a time. Small on purpose: a row a second, the reply
/// times as a 1 ms histogram, nothing per frame. Never uploaded.
public struct TripRecord: Codable, Sendable, Identifiable, Equatable {
  public var id: UUID
  public var start: Date
  public var end: Date
  /// The link as the phone named it: "LAN", "Wi-Fi", "Personal Hotspot", "USB 3".
  public var link: String?
  public var model: String?
  /// The hold mark the Headroom was measured against (`FrameBudgetView.holdMs(pipelined:)`, or the comma's HOLD_STATUS).
  public var holdMs: Double
  public var seconds: [Second]
  public var transitions: [Transition]?
  /// Reply times in 1 ms bins from 0; the last bin holds everything past it.
  public var histogram: [Int]
  /// Times the comma's link went away and came back within the trip.
  public var disconnects: Int
  /// Still being written: an app that ended mid-trip left it so.
  public var open: Bool

  public static let histogramBins = 151

  public init(id: UUID = UUID(), start: Date, link: String?, model: String?, holdMs: Double) {
    self.id = id
    self.start = start
    self.end = start
    self.link = link
    self.model = model
    self.holdMs = holdMs
    self.seconds = []
    self.histogram = Array(repeating: 0, count: Self.histogramBins)
    self.disconnects = 0
    self.open = true
  }

  /// One second of the trip.
  public struct Second: Codable, Sendable, Equatable {
    /// Seconds from the trip's start.
    public var t: Int
    /// Frames served in it.
    public var n: Int
    /// Reply time over its frames, ms; nil with no frames.
    public var p50: Float?
    public var p90: Float?
    public var p99: Float?
    public var max: Float?
    /// Frames whose reply came after the hold mark.
    public var held: Int
    /// Mean ms of each frame stage over the last second (`StatsEvent.FrameStages`):
    /// pieces, vision, request, lock, model, send; nil when not timed.
    public var stages: [Float]?
    /// Jetpilot was in the background.
    public var bg: Bool
    /// The comma was connected.
    public var up: Bool
    /// Battery 0 to 1.
    public var battery: Float?
    /// 0 nominal, 1 fair, 2 serious, 3 critical.
    public var thermal: UInt8
    public var charging: Bool
    public var diagnostics: TripDiagnostics?

    public init(
      t: Int, n: Int = 0, p50: Float? = nil, p90: Float? = nil, p99: Float? = nil, max: Float? = nil,
      held: Int = 0, stages: [Float]? = nil, bg: Bool = false, up: Bool = true, battery: Float? = nil,
      thermal: UInt8 = 0, charging: Bool = false
    ) {
      self.t = t
      self.n = n
      self.p50 = p50
      self.p90 = p90
      self.p99 = p99
      self.max = max
      self.held = held
      self.stages = stages
      self.bg = bg
      self.up = up
      self.battery = battery
      self.thermal = thermal
      self.charging = charging
    }

    /// The hold mark less this second's p99.
    public func headroom(holdMs: Double) -> Double? { p99.map { holdMs - Double($0) } }
  }

  public static let stageNames = ["Pieces", "Vision Ahead", "Request Wait", "Lock Wait", "Model", "Send"]

  /// Adds a second: `replyUs` its frames' reply times.
  public mutating func append(
    at date: Date, replyUs: [UInt32], stages: [Float]?, background: Bool, connected: Bool,
    battery: Float?, thermal: UInt8, charging: Bool, diagnostics: TripDiagnostics? = nil
  ) {
    let t = Int(date.timeIntervalSince(start).rounded())
    var second = Second(
      t: t, n: replyUs.count, stages: replyUs.isEmpty ? nil : stages, bg: background, up: connected,
      battery: battery, thermal: thermal, charging: charging)
    if !replyUs.isEmpty {
      second.diagnostics = diagnostics
      let ms = replyUs.map { Float($0) / 1000 }.sorted()
      second.p50 = Self.quantile(ms, 0.5)
      second.p90 = Self.quantile(ms, 0.9)
      second.p99 = Self.quantile(ms, 0.99)
      second.max = ms.last
      second.held = ms.filter { Double($0) > holdMs }.count
      for value in ms {
        histogram[Swift.min(Int(value), Self.histogramBins - 1)] += 1
      }
    }
    if let last = seconds.last, last.up, !connected { disconnects += 1 }
    seconds.append(second)
    end = date
  }

  static func quantile(_ sorted: [Float], _ q: Double) -> Float {
    sorted[Swift.min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))]
  }

  // MARK: summary

  public var duration: TimeInterval { end.timeIntervalSince(start) }
  public var frames: Int { histogram.reduce(0, +) }
  public var held: Int { seconds.reduce(0) { $0 + $1.held } }
  public var backgroundSeconds: Int { seconds.filter(\.bg).count }
  /// Seconds with frames served.
  public var servingSeconds: Int { seconds.filter { $0.n > 0 }.count }

  /// The trip's reply time at `q`, ms, from the histogram (to the bin's middle).
  public func replyQuantile(_ q: Double) -> Double? {
    let total = frames
    guard total > 0 else { return nil }
    let rank = Int((Double(total - 1) * q).rounded())
    var seen = 0
    for (bin, count) in histogram.enumerated() {
      seen += count
      if seen > rank { return Double(bin) + 0.5 }
    }
    return Double(Self.histogramBins)
  }

  public var replyMax: Double? { seconds.compactMap(\.max).max().map(Double.init) }

  /// The worst second's Headroom.
  public var headroomMin: Double? { seconds.compactMap { $0.headroom(holdMs: holdMs) }.min() }

  /// Means of each frame stage over the seconds that timed them.
  public var stageMeans: [Double]? {
    let timed = seconds.compactMap { s in s.stages.map { ($0, s.n) } }.filter { $0.0.count == Self.stageNames.count }
    let weight = timed.reduce(0) { $0 + $1.1 }
    guard weight > 0 else { return nil }
    return (0..<Self.stageNames.count).map { i in
      timed.reduce(0.0) { $0 + Double($1.0[i]) * Double($1.1) } / Double(weight)
    }
  }

  public var batteryUsed: Double? {
    guard let first = seconds.first(where: { $0.battery != nil })?.battery,
      let last = seconds.last(where: { $0.battery != nil })?.battery
    else { return nil }
    return Double(first - last)
  }

  public var thermalMax: UInt8 { seconds.map(\.thermal).max() ?? 0 }

  /// The listing's part, without the seconds.
  public var summary: TripSummary {
    TripSummary(
      id: id, start: start, end: end, link: link, model: model, holdMs: holdMs, frames: frames, held: held,
      replyP99: replyQuantile(0.99), headroomMin: headroomMin, disconnects: disconnects,
      backgroundSeconds: backgroundSeconds, open: open)
  }

  // MARK: export

  /// A row a second, for a spreadsheet.
  public var csv: String {
    let events = transitionRows
    var lines = [
      "time,seconds,frames,reply_p50_ms,reply_p90_ms,reply_p99_ms,reply_max_ms,held,headroom_ms,"
        + Self.stageNames.map { $0.lowercased().replacingOccurrences(of: " ", with: "_") + "_ms" }.joined(separator: ",")
        + ",background,connected,battery,thermal,charging," + TripDiagnostics.columns.joined(separator: ",") + Self.transitionColumns
    ]
    let stamp = ISO8601DateFormatter()
    func f(_ value: Float?) -> String { value.map { String(format: "%.2f", $0) } ?? "" }
    for (index, s) in seconds.enumerated() {
      let stageCells = (0..<Self.stageNames.count).map { i in f(s.stages.flatMap { i < $0.count ? $0[i] : nil }) }
      let cells: [String] = [
        stamp.string(from: start.addingTimeInterval(TimeInterval(s.t))), "\(s.t)", "\(s.n)", f(s.p50), f(s.p90), f(s.p99),
        f(s.max), "\(s.held)", s.headroom(holdMs: holdMs).map { String(format: "%.2f", $0) } ?? "",
      ] + stageCells + [
        s.bg ? "1" : "0", s.up ? "1" : "0", s.battery.map { String(format: "%.2f", $0) } ?? "", "\(s.thermal)",
        s.charging ? "1" : "0",
      ]
      let extra = s.diagnostics?.cells ?? Array(repeating: "", count: TripDiagnostics.columns.count)
      let changes = Self.transitionCells(events[index])
      lines.append((cells + extra + changes).joined(separator: ","))
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// At most `limit` points for a chart: seconds merged into buckets, each
  /// the worst of its p99 and max, the middle of its p50, and held summed.
  public func chartSeconds(limit: Int = 600) -> [Second] {
    guard seconds.count > limit, limit > 0 else { return seconds }
    let size = Int((Double(seconds.count) / Double(limit)).rounded(.up))
    return stride(from: 0, to: seconds.count, by: size).map { from in
      let group = seconds[from..<Swift.min(from + size, seconds.count)]
      var merged = group.first!
      merged.n = group.reduce(0) { $0 + $1.n }
      merged.held = group.reduce(0) { $0 + $1.held }
      let p50s = group.compactMap(\.p50).sorted()
      merged.p50 = p50s.isEmpty ? nil : p50s[p50s.count / 2]
      merged.p90 = group.compactMap(\.p90).max()
      merged.p99 = group.compactMap(\.p99).max()
      merged.max = group.compactMap(\.max).max()
      merged.bg = group.contains(where: \.bg)
      merged.up = group.allSatisfy(\.up)
      merged.thermal = group.map(\.thermal).max() ?? 0
      return merged
    }
  }
}

/// What the trip list shows, kept beside each trip so the list need not
/// read every second of every trip.
public struct TripSummary: Codable, Sendable, Identifiable, Equatable, Hashable {
  public var id: UUID
  public var start: Date
  public var end: Date
  public var link: String?
  public var model: String?
  public var holdMs: Double
  public var frames: Int
  public var held: Int
  public var replyP99: Double?
  public var headroomMin: Double?
  public var disconnects: Int
  public var backgroundSeconds: Int
  /// Still being recorded, or cut off when the app ended mid-drive.
  public var open: Bool

  public var duration: TimeInterval { end.timeIntervalSince(start) }
  /// The trip's Headroom at its p99.
  public var headroom: Double? { replyP99.map { holdMs - $0 } }
}
