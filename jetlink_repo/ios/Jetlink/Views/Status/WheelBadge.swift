import SwiftUI

/// The steering wheel in openpilot's colours: green while it steers, grey
/// while the driver overrides, orange while MADS pauses it, dim when off.
struct WheelBadge: View {
  let wheel: String?

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "steeringwheel")
        .font(.system(size: 40, weight: .semibold))
        .foregroundStyle(WheelBadge.color(wheel))
      Text(WheelBadge.title(wheel))
        .font(.headline)
        .foregroundStyle(WheelBadge.color(wheel))
    }
    .accessibilityElement(children: .combine)
  }

  static func color(_ wheel: String?) -> Color {
    switch wheel {
    case "active": .green
    case "override": .gray
    case "paused": .orange
    default: .secondary
    }
  }

  static func title(_ wheel: String?) -> String {
    switch wheel {
    case "active": "Steering"
    case "override": "Driver Override"
    case "paused": "Steering Paused"
    case "off": "Steering Off"
    default: "Engaged"
    }
  }
}
