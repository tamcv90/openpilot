#if canImport(SwiftUI)
  import Charts
  import JetlinkKit
  import SwiftUI

  /// Where a frame's time goes, as Fitness draws heart rate zones: the average
  /// as one big number, then each stage on a row of its own, its time on the
  /// right and a capsule underneath measured against the 50 ms budget, so the
  /// room left shows in every row.
  ///
  /// The labels and values stay in text colours; the capsules carry the stage's
  /// colour, the same four the frame budget view uses.
  public struct LatencyBreakdown: View {
    let stats: StatsEvent
    /// Tighter, for a phone on its side.
    let compact: Bool

    public init(stats: StatsEvent, compact: Bool = false) {
      self.stats = stats
      self.compact = compact
    }

    public var body: some View {
      VStack(alignment: .leading, spacing: compact ? 12 : 18) {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text(stats.frameLatencyMs.mean.formatted(.number.precision(.fractionLength(1))))
            .font(.system(size: compact ? 32 : 40, weight: .bold, design: .rounded))
            .contentTransition(.numericText(value: stats.frameLatencyMs.mean))
          Text("ms avg")
            .font(.system(.title3, design: .rounded, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        VStack(spacing: compact ? 8 : 14) {
          if let frame = stats.frameStagesMs {
            // the frame's way from its first byte: the model row is the served time
            ForEach(FrameLatencyStage.allCases) { stage in
              row(stage.title, stage.value(frame), stage.color)
            }
          } else {
            ForEach(FrameStage.allCases) { stage in
              row(stage.title, stage.value(stats.stagesMs), stage.color)
            }
          }
        }
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(accessibilityText)
    }

    private func row(_ title: String, _ ms: Double, _ color: Color) -> some View {
      VStack(spacing: 6) {
        HStack(alignment: .firstTextBaseline) {
          Text(title)
            .font(.subheadline.weight(.semibold))
          Spacer()
          HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(ms.formatted(.number.precision(.fractionLength(1))))
              .font(.system(.subheadline, design: .rounded, weight: .semibold))
              .contentTransition(.numericText(value: ms))
            Text("ms")
              .font(.system(.caption, design: .rounded, weight: .semibold))
              .foregroundStyle(.secondary)
          }
          .monospacedDigit()
        }
        CapsuleBar(fraction: ms / FrameBudgetView.budgetMs, color: color)
      }
    }

    private var accessibilityText: String {
      let parts =
        stats.frameStagesMs.map { frame in FrameLatencyStage.allCases.map { "\($0.title) \(FrameBudgetView.ms($0.value(frame)))" } }
        ?? FrameStage.allCases.map { "\($0.title) \(FrameBudgetView.ms($0.value(stats.stagesMs)))" }
      return "Average frame latency \(FrameBudgetView.ms(stats.frameLatencyMs.mean)): " + parts.joined(separator: ", ")
    }
  }

  /// A frame's way from its first byte to its reply (`StatsEvent.FrameStages`),
  /// as the Latency card lists it.
  public enum FrameLatencyStage: CaseIterable, Identifiable, Sendable {
    case pieces, vision, request, lock, model, send

    public var id: Self { self }

    public var title: String {
      switch self {
      case .pieces: "Pieces"
      case .vision: "Vision Ahead"
      case .request: "Request Wait"
      case .lock: "Lock Wait"
      case .model: "Model"
      case .send: "Send"
      }
    }

    public func value(_ stages: StatsEvent.FrameStages) -> Double {
      switch self {
      case .pieces: stages.pieces
      case .vision: stages.vision
      case .request: stages.request
      case .lock: stages.lock
      case .model: stages.model
      case .send: stages.send
      }
    }

    public var color: Color {
      switch self {
      case .pieces: Color(light: 0xEB6834, dark: 0xD95926)
      case .vision: Color(light: 0x8E5CD9, dark: 0x9D6FE6)
      case .request: Color(light: 0xD6457A, dark: 0xE0578A)
      case .lock: Color(light: 0x1BAF7A, dark: 0x199E70)
      case .model: Color(light: 0x2A78D6, dark: 0x3987E5)
      case .send: Color(light: 0xEDA100, dark: 0xC98500)
      }
    }
  }

  /// A capsule on a neutral track, filled to `fraction` of the width.
  /// Never thinner than it is tall, so a stage of a tenth of a millisecond still
  /// shows as a dot rather than vanishing.
  struct CapsuleBar: View {
    let fraction: Double
    let color: Color
    var height: CGFloat = 10

    var body: some View {
      GeometryReader { proxy in
        ZStack(alignment: .leading) {
          Capsule()
            .fill(Color.primary.opacity(0.08))
          Capsule()
            .fill(color.gradient)
            .frame(width: max(height, proxy.size.width * min(max(fraction, 0), 1)))
            .animation(.smooth(duration: 0.6), value: fraction)
        }
      }
      .frame(height: height)
    }
  }

  /// The last two minutes as Fitness draws a trend: a rounded bar for every five
  /// seconds, as tall as the slowest 1% of its frames and coloured by the room it
  /// left, under a thin line at the 50 ms budget.
  public struct LatencyHistoryChart: View {
    let history: [StatsSample]
    let holdMs: Double

    /// Seconds per bar: 24 bars over two minutes, wide enough to read on a phone.
    static let bucketSeconds = 5.0

    public init(history: [StatsSample], holdMs: Double = FrameBudgetView.holdMs) {
      self.history = history
      self.holdMs = holdMs
    }

    struct Bucket: Identifiable {
      let id: Int
      /// Seconds before now at the bucket's end, 0 for the newest.
      let age: Double
      let p99: Double
    }

    /// Five-second buckets, newest last; each the worst p99 of its seconds.
    var buckets: [Bucket] {
      guard let latest = history.last?.at else { return [] }
      var worst: [Int: Double] = [:]
      for sample in history {
        let age = latest.timeIntervalSince(sample.at)
        let index = Int(age / LatencyHistoryChart.bucketSeconds)
        worst[index] = max(worst[index] ?? 0, sample.stats.replyTimeMs.p99)
      }
      return worst.keys.sorted(by: >).map { index in
        Bucket(id: index, age: Double(index) * LatencyHistoryChart.bucketSeconds, p99: worst[index]!)
      }
    }

    public var body: some View {
      let buckets = self.buckets
      let top = max(holdMs * 1.2, (buckets.map(\.p99).max() ?? 0) * 1.1)
      Chart {
        ForEach(buckets) { bucket in
          BarMark(
            x: .value("Seconds ago", -bucket.age),
            yStart: .value("Floor", 0),
            yEnd: .value("P99", min(bucket.p99, top)),
            width: .fixed(7)
          )
          .foregroundStyle(FrameBudgetView.Room(headroomMs: holdMs - bucket.p99).tone.color.gradient)
          .clipShape(Capsule())
        }
        // The hold mark, a shade stronger than the gridlines; the axis names it.
        RuleMark(y: .value("Hold", holdMs))
          .foregroundStyle(Color.secondary.opacity(0.7))
          .lineStyle(StrokeStyle(lineWidth: 1))
      }
      .chartXScale(domain: -Double(StatsSample.historyLength)...LatencyHistoryChart.bucketSeconds / 2)
      .chartYScale(domain: 0...top)
      .chartXAxis {
        AxisMarks(values: [-120.0, -60, 0]) { value in
          AxisValueLabel(anchor: value.as(Double.self) == 0 ? .topTrailing : value.as(Double.self) == -120 ? .topLeading : .top) {
            Text(LatencyHistoryChart.axisLabel(value.as(Double.self) ?? 0))
          }
        }
      }
      .chartYAxis {
        AxisMarks(position: .trailing, values: [0, holdMs / 2, holdMs]) { value in
          AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
            .foregroundStyle(Color.secondary.opacity(0.25))
          AxisValueLabel {
            if let ms = value.as(Double.self) {
              Text(ms == holdMs ? "\(Int(ms)) ms" : "\(Int(ms))")
            }
          }
        }
      }
      .frame(height: 150)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(accessibilityText(buckets))
    }

    static func axisLabel(_ seconds: Double) -> String {
      switch Int(-seconds.rounded()) {
      case 0: "Now"
      case 60: "1 min"
      default: "2 min"
      }
    }

    private func accessibilityText(_ buckets: [Bucket]) -> String {
      let worst = buckets.map(\.p99).max() ?? 0
      let over = buckets.filter { $0.p99 > holdMs }.count
      return "Last two minutes: worst P99 \(FrameBudgetView.ms(worst)), \(over) of \(buckets.count) five-second spans over the \(Int(holdMs)) ms hold mark."
    }
  }
#endif
