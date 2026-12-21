import Charts
import JetlinkKit
import JetlinkUI
import SwiftUI

/// One trip's report: how long, over what, how close the replies came to the
/// comma's hold mark, where the time went, and what the phone went through.
struct TripReportScreen: View {
  let id: UUID
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  @State private var trip: TripRecord?
  @State private var cpuURL: URL?
  @State private var csvURL: URL?
  @State private var image: Image?
  @State private var confirmDelete = false

  var body: some View {
    Group {
      if let trip {
        ScrollView {
          TripReport(trip: trip)
            .padding(.horizontal)
            .padding(.bottom, 24)
            .readableWidth()
        }
        .background(Color(.systemGroupedBackground))
      } else {
        ProgressView()
      }
    }
    .navigationTitle(trip.map { $0.start.formatted(.dateTime.day().month(.abbreviated).hour().minute()) } ?? "Trip")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          if let cpuURL {
            ShareLink(item: cpuURL) { Label("Export CPU Only", systemImage: "cpu") }
            Divider()
          }
          if let csvURL {
            ShareLink(item: csvURL) { Label("Export CSV", systemImage: "tablecells") }
          }
          if let image, let trip {
            ShareLink(item: image, preview: SharePreview("Trip report", image: image)) {
              Label("Share Report Image", systemImage: "photo")
            }
            .disabled(trip.seconds.isEmpty)
          }
          if id != app.trips.recordingID {
            Divider()
            Button("Delete Trip", systemImage: "trash", role: .destructive) { confirmDelete = true }
          }
        } label: {
          Label("Share", systemImage: "square.and.arrow.up")
        }
        .disabled(trip == nil)
      }
    }
    .confirmationDialog("Delete This Trip?", isPresented: $confirmDelete, titleVisibility: .visible) {
      Button("Delete", role: .destructive) {
        app.trips.delete([id])
        dismiss()
      }
    } message: {
      Text("This can't be undone.")
    }
    .task(id: id) { load() }
    .onChange(of: app.trips.recordingID) { old, new in
      if old == id && new != id { load() }
    }
  }

  private func load() {
    guard let record = app.trips.record(id) else { return }
    trip = record
    cpuURL = nil
    if let csv = record.cpuCSV {
      let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
      let file = folder.appending(path: "CPU-Keep-Warm.csv")
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try csv.write(to: file, atomically: true, encoding: .utf8)
        cpuURL = file
      } catch {
        cpuURL = nil
      }
    }
    let stamp = record.start.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
    let url = URL.temporaryDirectory.appending(path: "Jetpilot-trip-\(stamp).csv")
    if (try? record.csv.write(to: url, atomically: true, encoding: .utf8)) != nil { csvURL = url }
    let renderer = ImageRenderer(
      content: TripReport(trip: record, forImage: true)
        .padding(16)
        .frame(width: 430)
        .background(Color(.systemGroupedBackground)))
    renderer.scale = 2
    if let ui = renderer.uiImage {
      image = Image(uiImage: ui)
      // `-tripImage yes` with `-trip first` keeps the shared image in Documents, for screenshots
      if UserDefaults.standard.string(forKey: "tripImage") != nil {
        if let png = ui.pngData() {
          try? png.write(to: URL.documentsDirectory.appending(path: "trip-report.png"))
        } else {
          try? ui.jpegData(compressionQuality: 0.95)?.write(to: URL.documentsDirectory.appending(path: "trip-report.jpg"))
        }
      }
    }
  }
}

/// The report's cards, for the screen and the shared image alike.
struct TripReport: View {
  let trip: TripRecord
  var forImage = false

  private var points: [TripRecord.Second] { trip.chartSeconds(limit: 300) }
  private var hold: Double { trip.holdMs }

  var body: some View {
    VStack(spacing: 14) {
      header
      figures
      handbackReport
      diagnostics
      replyChart
      headroomChart
      distribution
      stages
      phone
    }
  }

  // MARK: header

  private var header: some View {
    let room = trip.replyQuantile(0.99).map { FrameBudgetView.Room(headroomMs: hold - $0) }
    return SummaryCard(
      title: forImage ? "Jetpilot Trip" : "Trip", systemImage: "car.side.fill", tint: room?.tone.color ?? .accentColor,
      trailing: TripFormat.duration(trip.duration)
    ) {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          "\(trip.start.formatted(date: .abbreviated, time: .shortened)) – \(trip.end.formatted(date: .omitted, time: .shortened))"
        )
        .font(.headline)
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
          row("Link", trip.link ?? "Unknown")
          row("Model", trip.model ?? "Unknown")
          row("Phone reference", "\(Int(hold)) ms")
          row("Frames", "\(trip.frames.formatted()) in \(TripFormat.duration(Double(trip.servingSeconds)))")
          row("Link Drops", "\(trip.disconnects)")
          row("In Background", TripFormat.duration(Double(trip.backgroundSeconds)))
        }
        .font(.subheadline)
        if trip.open {
          Label("Saved before the trip was finalized.", systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
        }
      }
    }
  }

  private func row(_ label: String, _ value: String) -> some View {
    GridRow {
      Text(label).foregroundStyle(.secondary)
      Text(value).monospacedDigit()
    }
  }

  @ViewBuilder private var handbackReport: some View {
    if let events = trip.transitions, !events.isEmpty {
      let count = events.reduce(0) { $0 + $1.handbacks }
      let retries = events.reduce(0) { $0 + $1.rejoins }
      SummaryCard(title: "Handbacks", systemImage: "arrow.uturn.backward", tint: .orange,
                  trailing: "\(count) · \(retries) failed rejoins") {
        ForEach(events.indices, id: \.self) { index in
          let event = events[index]
          VStack(alignment: .leading, spacing: 3) {
            Text("\(timeLabel(event.elapsed ?? event.observed)) · \(event.kind) · \(event.reason)")
              .font(.subheadline.bold())
            if !forImage, let detail = event.detail, !detail.isEmpty {
              Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            if event.missing > 0 {
              Text("Reasons missing for \(event.missing) events in this update.")
                .font(.caption).foregroundStyle(.secondary)
            }
          }
        }
        Text("Approximate event times. Counter updates show when the phone received them.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  // MARK: sampled diagnostics

  private func number(_ value: Double?, _ unit: String = " ms") -> String {
    guard let value else { return "—" }
    return value.formatted(.number.precision(.fractionLength(1))) + unit
  }

  private func modes(_ values: [String]) -> String {
    let names = Set(values)
    return names.count == 1 ? values[0] : (names.isEmpty ? "—" : "Mixed")
  }

  @ViewBuilder private var diagnostics: some View {
    let report = TripPerformance(trip)
    let budgets = report.budgets
    if let worst = budgets.min(by: { $0.margin < $1.margin }) {
      SummaryCard(title: "Comma Frame Budget", systemImage: "gauge.with.needle.fill", tint: .teal,
                  trailing: modes(budgets.map(\.mode))) {
        let fresh = budgets.compactMap(\.fresh)
        let peak = budgets.max { $0.held < $1.held } ?? worst
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
          row("Avg P50 / P99", number(TripPerformance.mean(budgets.map(\.p50))) + " / " + number(TripPerformance.mean(budgets.map(\.p99))))
          row("Max frame", number(budgets.map(\.maxMs).max()))
          row("Min headroom", number(worst.margin) + " at " + timeLabel(report.worstAt))
            .foregroundStyle(worst.margin < 0 ? Color.red : Color.primary)
          row("Worst P99 / limit", number(worst.p99) + " / " + number(worst.hold))
          if !fresh.isEmpty {
            row("Fresh frames", number(TripPerformance.mean(fresh), "% avg") + " · " + number(fresh.min(), "% min"))
          }
          row("Peak held", "\(peak.held) in \(Int(peak.window)) s")
          row("Longest hold", "\(budgets.map(\.run).max() ?? 0) consecutive")
          if let total = report.samples.compactMap(\.handbacks).last { row("Handbacks", "\(total) at last update") }
        }
        .font(.subheadline)
        Text("Sampled every second. Fresh frames use their own result. Headroom is the limit minus P99.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
    let links = budgets.compactMap(\.lan)
    if let link = links.last {
      SummaryCard(title: "Comma LAN", systemImage: "network", tint: .teal, trailing: link.iface) {
        let total = report.used + report.missed
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
          row("Ethernet", (link.ethernetMbps.map { "\($0) Mbps" } ?? "Unknown") + (link.duplex.map { " · \($0) duplex" } ?? ""))
          row("USB adapter", link.usbMbps.map { "\($0) Mbps" } ?? "Unknown")
          row("Frames", modes(links.map { $0.compressed ? "Compressed" : "Plain" }))
          row("Early warp", modes(links.map { $0.ahead ? "On" : "Off" }))
          if total > 0 {
            row("Used", "\(report.used.formatted()) · " + number(100 * Double(report.used) / Double(total), "%"))
            row("Missed", "\(report.missed.formatted()) · " + number(100 * Double(report.missed) / Double(total), "%"))
          }
          if report.sessions > 0 {
            row("Startup (est.)", "\(report.initialUsed) used · \(report.initialMissed) missed")
            if report.sessionsWithoutSuccess > 0 {
              row("Never ready", "\(report.sessionsWithoutSuccess) of \(report.sessions) sessions")
                .foregroundStyle(.orange)
            }
          }
        }
        .font(.subheadline)
        Text("Rates at last connection. Counts exclude startup through the first sample with a successful warp. A miss can still yield an on-time reply.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
    if !report.samples.isEmpty {
      powerReport(report)
    }
  }

  private func timeLabel(_ offset: Int?) -> String {
    guard let offset else { return "—" }
    return trip.start.addingTimeInterval(Double(offset)).formatted(date: .omitted, time: .standard)
  }

  private func powerReport(_ report: TripPerformance) -> some View {
    let rows = report.samples
    func mean(_ key: KeyPath<TripDiagnostics, Double?>) -> Double? { TripPerformance.mean(rows.compactMap { $0[keyPath: key] }) }
    let backoff = rows.filter(\.backoff).count
    let lead = rows.filter { $0.leadActual != nil && $0.leadSet != nil }
    let p90 = rows.compactMap(\.modelP90)
    return SummaryCard(title: "CPU & Model", systemImage: "cpu", tint: .indigo, trailing: "While serving") {
      Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
        row("Keep CPU Awake", modes(rows.compactMap(\.mode)))
        if !lead.isEmpty {
          row("Lead, actual / set", number(TripPerformance.mean(lead.compactMap(\.leadActual))) + " / " + number(TripPerformance.mean(lead.compactMap(\.leadSet))))
        }
        row("App CPU", number(mean(\.appCPU), "% avg") + " · " + number(rows.compactMap(\.appCPU).max(), "% peak"))
        row("CPU warm", number(mean(\.warmCPU), "%"))
        row("Engine busy", number(mean(\.engineBusy), "%"))
        if !p90.isEmpty {
          row("Model P50 / P90", number(mean(\.modelP50)) + " / " + number(mean(\.modelP90)))
          row("Worst model P90", number(p90.max()))
        }
        row("Thermal backoff", TripFormat.duration(Double(backoff)))
        row("Hot or critical", TripFormat.duration(Double(report.hotSeconds)))
        if let placement = rows.compactMap(\.placement).last { row("Last placement", placement) }
      }
      .font(.subheadline)
      Text("CPU is per core. Engine use is estimated. Model P50 and P90 average 10-second windows.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: figures

  private var figures: some View {
    let held = trip.held
    let frames = trip.frames
    return SummaryCard(title: "Phone Reply Time", systemImage: "stopwatch.fill", trailing: "request to reply") {
      Grid(horizontalSpacing: 0, verticalSpacing: 14) {
        GridRow {
          figure("P50", trip.replyQuantile(0.5))
          figure("P90", trip.replyQuantile(0.9))
          figure("P99", trip.replyQuantile(0.99))
        }
        GridRow {
          figure("Max", trip.replyMax)
          VStack(spacing: 2) {
            let worst = trip.headroomMin
            Text(number(worst))
              .font(.headline)
              .foregroundStyle(worst.map { FrameBudgetView.Room(headroomMs: $0).tone.color } ?? .secondary)
            Text("Min headroom").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity)
          VStack(spacing: 2) {
            Text(frames > 0 ? (Double(held) / Double(frames)).formatted(.percent.precision(.fractionLength(2))) : "--")
              .font(.headline)
              .foregroundStyle(held > 0 ? .orange : .primary)
            Text("Over mark, \(held.formatted())").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          .frame(maxWidth: .infinity)
        }
      }
      .monospacedDigit()
    }
  }

  private func figure(_ label: String, _ ms: Double?) -> some View {
    VStack(spacing: 2) {
      Text(ms.map { FrameBudgetView.ms($0) } ?? "--")
        .font(.headline)
        .foregroundStyle(ms.map { FrameBudgetView.Room(headroomMs: hold - $0).tone.color } ?? .secondary)
      Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity)
  }

  // MARK: reply over time

  private func time(_ second: TripRecord.Second) -> Date { trip.start.addingTimeInterval(TimeInterval(second.t)) }

  private var replyChart: some View {
    let top = max(hold * 1.25, Double(points.compactMap(\.p99).max() ?? 0) * 1.1)
    return SummaryCard(title: "Reply Time Over the Trip", systemImage: "chart.xyaxis.line", trailing: "P50–P99") {
      Chart {
        ForEach(backgroundSpans, id: \.from) { span in
          RectangleMark(xStart: .value("From", span.from), xEnd: .value("To", span.to))
            .foregroundStyle(Color.secondary.opacity(0.12))
        }
        ForEach(points, id: \.t) { s in
          if let p50 = s.p50, let p99 = s.p99 {
            AreaMark(
              x: .value("Time", time(s)), yStart: .value("P50", Double(p50)), yEnd: .value("P99", min(Double(p99), top))
            )
            .foregroundStyle(Color.accentColor.opacity(0.22))
            .interpolationMethod(.monotone)
          }
        }
        ForEach(points, id: \.t) { s in
          if let p99 = s.p99 {
            LineMark(x: .value("Time", time(s)), y: .value("P99", min(Double(p99), top)), series: .value("Line", "P99"))
              .foregroundStyle(Color.accentColor)
              .lineStyle(StrokeStyle(lineWidth: 1.5))
              .interpolationMethod(.monotone)
          }
          if let p50 = s.p50 {
            LineMark(x: .value("Time", time(s)), y: .value("P50", Double(p50)), series: .value("Line", "P50"))
              .foregroundStyle(Color.accentColor.opacity(0.6))
              .lineStyle(StrokeStyle(lineWidth: 1))
              .interpolationMethod(.monotone)
          }
        }
        RuleMark(y: .value("Hold", hold))
          .foregroundStyle(.red)
          .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
          .annotation(position: .top, alignment: .trailing) {
            Text("Hold \(Int(hold)) ms")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.red)
              .padding(.horizontal, 4)
              .background(Color.cardBackground.opacity(0.9), in: .capsule)
          }
      }
      .chartYScale(domain: 0...top)
      .chartYAxisLabel("ms")
      .chartXAxis { timeAxis }
      .frame(height: 200)
      legendLine([("P99", Color.accentColor), ("P50", Color.accentColor.opacity(0.6)), ("Background", Color.secondary.opacity(0.3))])
    }
  }

  /// Runs of seconds Jetpilot spent in the background.
  private var backgroundSpans: [(from: Date, to: Date)] {
    var spans: [(from: Date, to: Date)] = []
    var start: Date?
    for s in points {
      if s.bg, start == nil { start = time(s) }
      if !s.bg, let from = start {
        spans.append((from, time(s)))
        start = nil
      }
    }
    if let from = start, let last = points.last { spans.append((from, time(last))) }
    return spans
  }

  @AxisContentBuilder
  private var timeAxis: some AxisContent {
    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
      AxisGridLine()
      AxisValueLabel(format: .dateTime.hour().minute())
    }
  }

  private func legendLine(_ items: [(String, Color)]) -> some View {
    HStack(spacing: 12) {
      ForEach(items, id: \.0) { item in
        HStack(spacing: 4) {
          Circle().fill(item.1).frame(width: 8, height: 8)
          Text(item.0)
        }
      }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
  }

  // MARK: headroom

  private var headroomChart: some View {
    let values = points.compactMap { s in s.headroom(holdMs: hold).map { (time(s), $0) } }
    let low = min(values.map(\.1).min() ?? 0, -5)
    let high = max(values.map(\.1).max() ?? hold, FrameBudgetView.tightMs * 2)
    return SummaryCard(title: "Phone Headroom", systemImage: "gauge.with.needle.fill", trailing: "hold mark less P99") {
      Chart {
        ForEach(values, id: \.0) { value in
          AreaMark(x: .value("Time", value.0), y: .value("Headroom", value.1))
            .foregroundStyle(
              .linearGradient(
                stops: [
                  .init(color: .green.opacity(0.35), location: 0),
                  .init(color: .orange.opacity(0.3), location: max(0, min(1, (high - FrameBudgetView.tightMs) / (high - low)))),
                  .init(color: .red.opacity(0.35), location: max(0, min(1, high / (high - low)))),
                ], startPoint: .top, endPoint: .bottom)
            )
            .interpolationMethod(.monotone)
          LineMark(x: .value("Time", value.0), y: .value("Headroom", value.1))
            .foregroundStyle(Color.primary.opacity(0.7))
            .lineStyle(StrokeStyle(lineWidth: 1.2))
            .interpolationMethod(.monotone)
        }
        RuleMark(y: .value("Tight", FrameBudgetView.tightMs))
          .foregroundStyle(.orange.opacity(0.7))
          .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
        RuleMark(y: .value("Zero", 0))
          .foregroundStyle(.red)
          .lineStyle(StrokeStyle(lineWidth: 1))
      }
      .chartYScale(domain: low...high)
      .chartYAxisLabel("ms")
      .chartXAxis { timeAxis }
      .frame(height: 160)
      Text("Phone reply time only. The comma also accounts for transport and its own work when deciding whether to hold a frame.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  // MARK: distribution

  private var distribution: some View {
    let last = (trip.histogram.lastIndex(where: { $0 > 0 }) ?? 0)
    let upper = max(last + 2, Int(hold) + 5)
    let bins = (0..<min(upper, trip.histogram.count)).map { ($0, trip.histogram[$0]) }
    return SummaryCard(title: "Reply Time Distribution", systemImage: "chart.bar.fill", trailing: "\(trip.frames.formatted()) frames") {
      Chart {
        ForEach(bins, id: \.0) { bin in
          RectangleMark(
            xStart: .value("From", Double(bin.0) + 0.08), xEnd: .value("To", Double(bin.0) + 0.92),
            yStart: .value("Floor", 0), yEnd: .value("Frames", bin.1)
          )
            .foregroundStyle(Double(bin.0) >= hold ? Color.red : FrameBudgetView.Room(headroomMs: hold - Double(bin.0) - 1).tone.color)
        }
        RuleMark(x: .value("Hold", hold))
          .foregroundStyle(.red)
          .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
        if let p99 = trip.replyQuantile(0.99) {
          RuleMark(x: .value("P99", p99))
            .foregroundStyle(Color.primary.opacity(0.6))
            .lineStyle(StrokeStyle(lineWidth: 1))
            .annotation(position: .top) { Text("P99").font(.caption2) }
        }
      }
      .chartXAxisLabel("ms")
      .chartXScale(domain: 0...Double(min(upper, trip.histogram.count)))
      .frame(height: 170)
    }
  }

  // MARK: stages

  @ViewBuilder
  private var stages: some View {
    if let means = trip.stageMeans {
      let total = means.reduce(0, +)
      let stages = FrameLatencyStage.allCases
      SummaryCard(title: "Where the Time Goes", systemImage: "square.stack.3d.up.fill", trailing: "mean per frame") {
        Chart {
          ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
            BarMark(x: .value("ms", means[index]), y: .value("Frame", "Frame"))
              .foregroundStyle(stage.color)
          }
        }
        .chartYAxis(.hidden)
        .chartXAxisLabel("ms from the first piece")
        .frame(height: 60)
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
          ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
            GridRow {
              Circle().fill(stage.color).frame(width: 9, height: 9)
              Text(TripRecord.stageNames[index])
              Spacer()
              Text(FrameBudgetView.ms(means[index])).monospacedDigit()
              Text(total > 0 ? (means[index] / total).formatted(.percent.precision(.fractionLength(0))) : "")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
            }
            .font(.subheadline)
          }
        }
      }
    }
  }

  // MARK: phone

  private var phone: some View {
    let battery = points.compactMap { s in s.battery.map { (time(s), Double($0) * 100) } }
    let heat = points.map { (time($0), Int($0.thermal)) }
    return SummaryCard(
      title: "Phone", systemImage: "iphone.gen3",
      trailing: trip.batteryUsed.map { "Battery \($0 >= 0 ? "−" : "+")\(abs($0).formatted(.percent.precision(.fractionLength(0))))" }
    ) {
      if !battery.isEmpty {
        Chart {
          ForEach(battery, id: \.0) { value in
            LineMark(x: .value("Time", value.0), y: .value("Battery", value.1))
              .foregroundStyle(.green)
              .interpolationMethod(.stepEnd)
          }
        }
        .chartYScale(domain: 0...100)
        .chartYAxisLabel("Battery %")
        .chartXAxis { timeAxis }
        .frame(height: 110)
      }
      Chart {
        ForEach(heat, id: \.0) { value in
          BarMark(x: .value("Time", value.0), y: .value("Heat", 1))
            .foregroundStyle(TripReport.heatColor(value.1))
        }
      }
      .chartYAxis(.hidden)
      .chartXAxis { timeAxis }
      .frame(height: 44)
      legendLine([
        ("Nominal", TripReport.heatColor(0)), ("Fair", TripReport.heatColor(1)), ("Serious", TripReport.heatColor(2)),
        ("Critical", TripReport.heatColor(3)),
      ])
      Text("Hottest: \(TripReport.heatName(Int(trip.thermalMax))). In the background for \(TripFormat.duration(Double(trip.backgroundSeconds))) of \(TripFormat.duration(trip.duration)).")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  static func heatColor(_ level: Int) -> Color {
    switch level {
    case 0: .green.opacity(0.55)
    case 1: .yellow
    case 2: .orange
    default: .red
    }
  }

  static func heatName(_ level: Int) -> String {
    ["Nominal", "Fair", "Serious", "Critical"][min(max(level, 0), 3)]
  }
}
