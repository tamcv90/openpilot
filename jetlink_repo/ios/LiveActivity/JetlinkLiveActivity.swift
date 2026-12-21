import ActivityKit
import SwiftUI
import WidgetKit

@main
struct JetlinkWidgets: WidgetBundle {
  var body: some Widget {
    JetlinkLiveActivity()
  }
}

struct JetlinkLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: JetlinkActivityAttributes.self) { context in
      LockScreenView(state: context.state.shown(stale: context.isStale))
        .activityBackgroundTint(.black.opacity(0.85))
        .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      let state = context.state.shown(stale: context.isStale)
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Label("Jetpilot", systemImage: "car.fill")
            .font(.headline)
            .foregroundStyle(state.tone.color)
            .padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.trailing) {
          FrameTime(state: state, large: false)
            .padding(.trailing, 4)
        }
        DynamicIslandExpandedRegion(.bottom) {
          Details(state: state)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
        }
      } compactLeading: {
        // the name, so it reads as Jetpilot beside the hotspot's pill
        HStack(spacing: 3) {
          if state.engaged == true {
            Image(systemName: "steeringwheel").foregroundStyle(state.wheelColor)
          } else {
            Image(systemName: "car.fill")
          }
          Text(state.driving == "small" ? "Small" : "Jetpilot").fontWeight(.semibold)
        }
        .font(.caption)
        .foregroundStyle(state.tone.color)
      } compactTrailing: {
        Text(state.frameMs.map { "\($0) ms" } ?? state.shortTitle)
          .font(.caption.monospacedDigit().weight(.semibold))
          .foregroundStyle(state.frameMs == nil ? state.tone.color : state.frameColor)
      } minimal: {
        if let ms = state.frameMs {
          Text("\(ms)").font(.caption2.monospacedDigit().weight(.bold)).foregroundStyle(state.frameColor)
        } else {
          Image(systemName: "car.fill").foregroundStyle(state.tone.color)
        }
      }
      .keylineTint(state.tone.color)
    }
    // CarPlay (iOS 26) and the Watch show the small family
    .supplementalActivityFamilies([.small, .medium])
  }
}

private struct LockScreenView: View {
  let state: JetlinkActivityAttributes.ContentState
  @Environment(\.activityFamily) private var family

  var body: some View {
    if family == .small {
      CarPlayView(state: state)
    } else {
      full
    }
  }

  private var full: some View {
    HStack(alignment: .top) {
      VStack(alignment: .leading, spacing: 10) {
        Label("Jetpilot", systemImage: "car.fill")
          .font(.headline)
          .foregroundStyle(state.tone.color)
        Details(state: state)
      }
      Spacer(minLength: 8)
      if let limit = state.limitKph {
        SpeedLimitSign(kph: limit, size: 44)
      }
      FrameTime(state: state, large: true)
    }
    .padding(16)
  }
}

/// CarPlay's Dashboard tile: which model drives and the wheel on the first
/// line, then the car's speed, the cruise set speed and the frame time,
/// with the speed limit on the right. The wheel and the set speed always
/// show, greyed out when the car is not engaged or cruise is off.
private struct CarPlayView: View {
  let state: JetlinkActivityAttributes.ContentState

  var body: some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(state.title)
            .font(.headline)
            .foregroundStyle(state.driving == "small" ? .orange : state.tone.color)
            .lineLimit(1)
          HStack(spacing: 3) {
            Image(systemName: "steeringwheel")
              .font(.system(size: 18, weight: .semibold))
            Text(state.wheelTitle).font(.caption.weight(.semibold)).lineLimit(1)
          }
          .foregroundStyle(state.engaged == true ? state.wheelColor : .gray)
        }
        HStack(spacing: 8) {
          if let v = state.vKph {
            Text("\(v) km/h").font(.subheadline.monospacedDigit().weight(.bold))
              .foregroundStyle(state.overLimit ? .red : .white)
          }
          Text(state.setKph.map { "Set \($0)" } ?? "Set --")
            .font(.subheadline.monospacedDigit().weight(.semibold))
            .foregroundStyle(state.setKph == nil ? .gray : .cyan)
          if let ms = state.frameMs {
            Text("\(ms) ms").font(.subheadline.monospacedDigit()).foregroundStyle(state.frameColor)
          }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
      }
      Spacer(minLength: 0)
      if let limit = state.limitKph {
        SpeedLimitSign(kph: limit, size: 40)
      }
    }
    .padding(8)
  }
}

private struct Details: View {
  let state: JetlinkActivityAttributes.ContentState

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 6) {
        if state.engaged == true {
          Image(systemName: "steeringwheel").foregroundStyle(state.wheelColor)
        }
        Text(state.title)
          .font(.headline)
          .foregroundStyle(.white)
        if let kph = state.setKph {
          Text("· Set \(kph) km/h").font(.subheadline).foregroundStyle(.secondary)
        }
      }
      let line = [state.model, state.link].compactMap { $0 }.joined(separator: " · ")
      if !line.isEmpty {
        Text(line)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      if let note = state.note {
        Text(note)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.orange)
          .lineLimit(2)
      }
    }
  }
}

private struct FrameTime: View {
  let state: JetlinkActivityAttributes.ContentState
  let large: Bool

  var body: some View {
    if let ms = state.frameMs {
      VStack(alignment: .trailing, spacing: 2) {
        Text("\(ms) ms")
          .font((large ? Font.title : .title3).monospacedDigit().weight(.semibold))
          .foregroundStyle(state.frameColor)
          .contentTransition(.numericText(value: Double(ms)))
        Text("of \(state.budgetMs) ms")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }
}

extension JetlinkActivityAttributes.ContentState {
  /// Under three quarters of the budget is green, under the budget orange,
  /// over it red.
  var frameColor: Color {
    guard let ms = frameMs else { return .secondary }
    if ms * 4 <= budgetMs * 3 { return .green }
    return ms <= budgetMs ? .orange : .red
  }

  /// The wheel in openpilot's colours: green while it steers, grey while
  /// the driver overrides.
  var wheelColor: Color {
    switch wheel {
    case "active": .green
    case "override": .gray
    case "paused": .orange
    default: .secondary
    }
  }

  /// The wheel in a word: what openpilot's steering is doing.
  var wheelTitle: String {
    guard engaged == true else { return "Off" }
    switch wheel {
    case "active": return "Steering"
    case "override": return "Override"
    case "paused": return "Paused"
    default: return "On"
    }
  }

  /// More than 5 km/h over the speed limit.
  var overLimit: Bool {
    guard let v = vKph, let limit = limitKph else { return false }
    return v > limit + 5
  }

  /// One word for the compact island when there is no frame time.
  var shortTitle: String {
    switch title {
    case "Big Model", "Small Model", "Connected": "Running"
    case "Stopped": "Stopped"
    case "Waiting for Comma": "Waiting"
    case "Background · slower": "Slower"
    default: tone == .bad ? "Error" : "Running"
    }
  }

  /// Past its stale date no update has come for a while. That is almost
  /// always iOS holding updates back while the phone is locked: an app that
  /// is swiped away ends the activity, and one with no comma for 90 s ends
  /// it too. So the last state stays as it was, only without a frame time
  /// that is no longer current.
  func shown(stale: Bool) -> Self {
    guard stale else { return self }
    var copy = self
    copy.frameMs = nil
    return copy
  }
}

extension JetlinkActivityAttributes.ContentState.Tone {
  var color: Color {
    switch self {
    case .good: .green
    case .warning: .orange
    case .bad: .red
    case .info: .blue
    case .neutral: .gray
    }
  }
}
