import JetlinkUI
import SwiftUI

/// Where the battery goes, as far as an app can see: the battery's fall,
/// and how busy the CPU and the Neural Engine are. iOS reports no watts.
struct PowerCard: View {
  let info: PowerInfo

  private var tint: Color {
    if info.charging { return .green }
    switch info.thermal {
    case .serious, .critical: return .red
    case .fair: return .orange
    default: return .secondary
    }
  }

  private var batteryText: String {
    guard let level = info.level else { return "Battery --" }
    if info.charging { return "\(level)% · Charging" }
    var text = "\(level)% · Not charging"
    if let drop = info.dropPerHour {
      text += " · −\(String(format: "%.0f", drop))%/h"
    } else if let dropped = info.dropped, let minutes = info.minutes, minutes > 0 {
      text += " · −\(dropped)% in \(minutes) min"
    }
    return text
  }

  var body: some View {
    SummaryCard(title: "Power", systemImage: info.charging ? "battery.100.bolt" : "battery.50", tint: tint,
                trailing: info.thermalText + (info.lowPower ? " · Low Power" : "")) {
      VStack(alignment: .leading, spacing: 10) {
        Text(batteryText)
          .font(.headline.monospacedDigit())
        HStack(spacing: 0) {
          figure("App CPU", info.appCPU)
          Divider().frame(height: 32)
          figure("CPU warm", info.warmCPU)
          Divider().frame(height: 32)
          figure("Neural Engine", info.engineBusy)
          Divider().frame(height: 32)
          figure("Screen", info.brightness.map(Double.init))
        }
        if info.cpuWarmMode != nil {
          Divider()
          VStack(alignment: .leading, spacing: 6) {
            detail("CPU Keep-Warm", info.cpuWarmText)
            detail("Lead", info.cpuLeadText)
            detail("Model run", info.modelRunText)
          }
        }
        Text("Busy share of the time, not watts: iOS does not tell apps how much power each part draws. CPU is per core (100% = one core). Screen is brightness. CPU warm is the keep-warm thread; model run is its P50/P90 work time over ten seconds.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func figure(_ title: String, _ pct: Double?) -> some View {
    VStack(spacing: 2) {
      Text(pct.map { "\(Int($0.rounded()))%" } ?? "--")
        .font(.title3.monospacedDigit().weight(.semibold))
      Text(title)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
    .frame(maxWidth: .infinity)
  }

  private func detail(_ title: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      Spacer(minLength: 8)
      Text(value)
        .font(.caption.monospacedDigit())
        .multilineTextAlignment(.trailing)
        .lineLimit(2)
    }
  }
}
