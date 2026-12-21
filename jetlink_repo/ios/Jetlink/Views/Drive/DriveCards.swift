import Foundation
import JetlinkKit
import JetlinkUI
import SwiftUI

/// The colours of the driving view. The hero card is dark on purpose: it is
/// the one surface a driver glances at, in either appearance.
enum DrivePalette {
  static let green = Color(red: 0.22, green: 0.95, blue: 0.47)
  static let orange = Color(red: 1.0, green: 0.60, blue: 0.18)
  static let red = Color(red: 1.0, green: 0.32, blue: 0.36)
  static let cyan = Color(red: 0.25, green: 0.80, blue: 1.0)
  static let ink = Color(red: 0.045, green: 0.06, blue: 0.085)
  static let ink2 = Color(red: 0.095, green: 0.125, blue: 0.175)
}

/// The hero of the Drive tab: who is driving, how fast, the sign, and the
/// steering state. Tapping the sign asks the comma for that set speed.
struct DriveHeroCard: View {
  let state: StatusState
  let drive: DriveState
  var setSpeed: (Int) -> Void = { _ in }

  @State private var limitAlert = LimitAlert()
  @State private var primed = false
  @State private var newLimit: Int?

  private var modelTint: Color { drive.bigModel ? DrivePalette.green : DrivePalette.orange }
  private var stateTint: Color { drive.engaged == true ? modelTint : Color.white }
  private var dotTint: Color {
    switch drive.engaged {
    case true: modelTint
    case false: .white.opacity(0.32)
    case nil: modelTint.opacity(0.7)
    }
  }
  private var overLimit: Bool {
    guard let v = drive.vKph, let limit = drive.limitKph else { return false }
    return v > limit + 5
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      header
      if let limit = newLimit {
        newLimitBanner(limit)
      }
      HStack(alignment: .center, spacing: 14) {
        speed
        limitControl
      }
      footer
    }
    .padding(20)
    .background {
      ZStack {
        LinearGradient(
          colors: [DrivePalette.ink2, DrivePalette.ink],
          startPoint: .topLeading, endPoint: .bottomTrailing)
        RadialGradient(
          colors: [stateTint.opacity(drive.engaged == true ? 0.22 : 0.07), .clear],
          center: .topTrailing, startRadius: 0, endRadius: 360)
      }
    }
    .clipShape(.rect(cornerRadius: 30, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 30, style: .continuous)
        .strokeBorder(.white.opacity(0.08), lineWidth: 1)
    }
    .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
    .onChange(of: drive.limitKph, initial: true) { _, limit in
      if !primed {
        primed = true
        _ = limitAlert.check(limit)
        return
      }
      guard let limit = limitAlert.check(limit) else { return }
      withAnimation(.snappy(duration: 0.3)) { newLimit = limit }
      Task {
        try? await Task.sleep(for: .seconds(6))
        if newLimit == limit {
          withAnimation(.snappy(duration: 0.3)) { newLimit = nil }
        }
      }
    }
    .animation(.smooth(duration: 0.6), value: drive.vKph)
    .animation(.smooth(duration: 0.6), value: drive.setKph)
  }

  private var header: some View {
    HStack(alignment: .center, spacing: 10) {
      Circle()
        .fill(dotTint)
        .frame(width: 9, height: 9)
        .shadow(color: dotTint.opacity(0.8), radius: 6)
      VStack(alignment: .leading, spacing: 2) {
        Text(drive.bigModel ? "Big Model" : "Small Model")
          .font(.headline.weight(.bold))
          .foregroundStyle(.white)
        Text(engagementText)
          .font(.caption.weight(.semibold))
          .foregroundStyle(engagementColor)
      }
      Spacer(minLength: 8)
      connectionBadge
        .font(.caption.weight(.semibold))
        .monospacedDigit()
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.white.opacity(0.08), in: Capsule())
        .lineLimit(1)
    }
  }

  private var speed: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(drive.vKph.map(String.init) ?? "--")
          .font(.system(size: 82, weight: .heavy, design: .rounded))
          .monospacedDigit()
          .foregroundStyle(overLimit ? DrivePalette.red : .white)
          .lineLimit(1)
          .minimumScaleFactor(0.55)
          .contentTransition(.numericText())
        Text("km/h")
          .font(.title3.weight(.semibold))
          .foregroundStyle(.white.opacity(0.55))
      }
      Text("CURRENT SPEED")
        .font(.caption2.weight(.bold))
        .tracking(1.2)
        .foregroundStyle(.white.opacity(0.38))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .layoutPriority(1)
  }

  private func limitSign(_ limit: Int) -> some View {
    VStack(spacing: 5) {
      SpeedLimitSign(kph: limit, size: 76)
      Text(drive.limitSourceTitle ?? "Limit")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white.opacity(0.6))
    }
  }

  private var limitControl: some View {
    VStack(spacing: 5) {
      if let limit = drive.limitKph {
        if drive.supportsSetSpeed {
          Button {
            setSpeed(limit)
          } label: {
            limitSign(limit)
          }
          .buttonStyle(.plain)
          .disabled(!drive.canSetSpeed)
          .opacity(drive.canSetSpeed ? 1 : 0.55)
          .accessibilityLabel("Set speed to the speed limit, \(limit) km/h")
          .accessibilityHint(drive.canSetSpeed ? "Tapping sets the car's cruise speed." : (drive.speedHint ?? ""))
        } else {
          // The car cannot take a set speed from the phone: the limit is only shown
          limitSign(limit)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Speed limit \(limit) km/h")
        }
      } else {
        VStack(spacing: 5) {
          ZStack {
            Circle()
              .strokeBorder(.white.opacity(0.3), style: StrokeStyle(lineWidth: 7, dash: [5, 5]))
            Text("--")
              .font(.system(size: 28, weight: .heavy, design: .rounded))
              .foregroundStyle(.white.opacity(0.45))
          }
          .frame(width: 76, height: 76)
          Text("No limit")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.45))
        }
      }
    }
  }

  private var footer: some View {
    HStack(spacing: 8) {
      if let engaged = drive.engaged {
        if engaged {
          pill(icon: "steeringwheel", text: WheelBadge.title(drive.wheel), color: WheelBadge.color(drive.wheel))
        } else {
          pill(icon: "pause.fill", text: "Not engaged", color: .white.opacity(0.5))
        }
      }
      if let set = drive.setKph {
        pill(icon: "target", text: "Set \(set)", color: DrivePalette.cyan)
      }
      Spacer(minLength: 0)
    }
  }

  private func pill(icon: String, text: String, color: Color) -> some View {
    Label(text, systemImage: icon)
      .font(.caption.weight(.semibold))
      .foregroundStyle(color)
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(color.opacity(0.14), in: Capsule())
      .lineLimit(1)
      .minimumScaleFactor(0.75)
  }

  private var engagementText: String {
    switch drive.engaged {
    case true: drive.bigModel ? "Driving" : "Driving on the small model"
    case false: "Not engaged"
    case nil: "Ready"
    }
  }

  private var engagementColor: Color {
    switch drive.engaged {
    case true: modelTint
    case false: .white.opacity(0.45)
    case nil: .white.opacity(0.65)
    }
  }

  @ViewBuilder
  private var connectionBadge: some View {
    if let rate = state.ethernetMbps, rate > 0 {
      let slow = rate < 1000
      Label("LAN \(String(rate)) Mbps", systemImage: slow ? "exclamationmark.triangle.fill" : "network")
        .foregroundStyle(slow ? DrivePalette.orange : DrivePalette.green)
    } else {
      Label(state.linkTitle ?? "Connected", systemImage: state.linkTitle == "LAN" ? "network" : linkSymbol)
        .foregroundStyle(state.canSwitchToLAN ? DrivePalette.orange : .white.opacity(0.68))
    }
  }

  private var linkSymbol: String {
    guard let medium = state.linkMedium else { return "wifi" }
    switch medium {
    case .usb, .usb1, .usb2, .usb3: return "cable.connector"
    case .tcp: return "wifi"
    }
  }

  private func newLimitBanner(_ limit: Int) -> some View {
    HStack(spacing: 10) {
      SpeedLimitSign(kph: limit, size: 34)
      VStack(alignment: .leading, spacing: 1) {
        Text("NEW SPEED LIMIT")
          .font(.caption2.weight(.bold))
          .tracking(0.8)
          .foregroundStyle(.white.opacity(0.55))
        Text("\(limit) km/h\(drive.limitSourceTitle.map { " · \($0)" } ?? "")")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
      }
      Spacer(minLength: 6)
      if drive.canSetSpeed {
        Button("Set \(limit)") {
          setSpeed(limit)
        }
        .font(.caption.weight(.bold))
        .buttonStyle(.glassProminent)
        .tint(DrivePalette.green)
      }
    }
    .padding(12)
    .background(.white.opacity(0.08), in: .rect(cornerRadius: 16, style: .continuous))
    .transition(.move(edge: .top).combined(with: .opacity))
  }
}

/// The eight cruise speeds. The buttons say why they are unavailable instead
/// of failing silently, and the comma's answer to the last tap stays in view.
struct DriveSpeedCard: View {
  let drive: DriveState
  var setSpeed: (Int) -> Void = { _ in }

  private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .firstTextBaseline) {
        Label("Set speed", systemImage: "speedometer")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
        if let set = drive.setKph {
          Text("SET \(set) km/h")
            .font(.subheadline.weight(.semibold).monospacedDigit())
            .foregroundStyle(DrivePalette.cyan)
        }
      }
      LazyVGrid(columns: columns, spacing: 8) {
        ForEach(CarCommand.speeds, id: \.self) { kph in
          button(kph)
        }
      }
      footer
    }
    .padding(16)
    .background(Color.cardBackground, in: .rect(cornerRadius: cardCornerRadius, style: .continuous))
  }

  private func button(_ kph: Int) -> some View {
    let isSet = drive.setKph == kph
    let isTap = drive.tapKph == kph && !isSet
    let tint: Color = isSet ? DrivePalette.green : (isTap ? DrivePalette.cyan : .primary)
    return Button {
      setSpeed(kph)
    } label: {
      Text("\(kph)")
        .font(.system(.title2, design: .rounded, weight: .bold).monospacedDigit())
        .frame(maxWidth: .infinity, minHeight: 52)
        .foregroundStyle(tint)
        .background(
          (isSet ? DrivePalette.green.opacity(0.16) : isTap ? DrivePalette.cyan.opacity(0.12) : Color.primary.opacity(0.055)),
          in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(
              isSet ? DrivePalette.green.opacity(0.75) : isTap ? DrivePalette.cyan.opacity(0.6) : Color.primary.opacity(0.08),
              lineWidth: isSet || isTap ? 1.5 : 1)
        }
    }
    .buttonStyle(.plain)
    .disabled(!drive.canSetSpeed)
    .opacity(drive.canSetSpeed ? 1 : 0.42)
    .accessibilityLabel("Set \(kph) km/h")
  }

  @ViewBuilder
  private var footer: some View {
    if let hint = drive.speedHint {
      Label(hint, systemImage: "lock.fill")
        .font(.footnote.weight(.medium))
        .foregroundStyle(.orange)
    } else if let text = drive.tapText, let kph = drive.tapKph {
      Label("\(kph) km/h: \(text)", systemImage: drive.tapRejected ? "xmark.circle.fill" : (drive.tapWaiting ? "clock.fill" : "checkmark.circle.fill"))
        .font(.subheadline.weight(.medium))
        .foregroundStyle(drive.tapRejected ? .orange : .secondary)
    } else {
      Text("Tap a speed. The wheel's own buttons and the brake always win.")
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }
}

/// Four tire pressures around a small top-down car. This is the one part of
/// the car a phone can show without another data source.
struct TirePressureCard: View {
  let bar: [Double?]
  let warn: Bool

  private var low: Bool {
    warn || bar.contains { ($0 ?? 9) < 2.0 }
  }

  var body: some View {
    SummaryCard(title: "Tires", systemImage: "car", tint: low ? .red : .secondary, trailing: low ? "Check" : "bar") {
      HStack(spacing: 18) {
        car
          .frame(width: 58, height: 104)
        VStack(spacing: 10) {
          HStack(spacing: 16) {
            pressure("FL", bar[0])
            pressure("FR", bar[1])
          }
          HStack(spacing: 16) {
            pressure("RL", bar[2])
            pressure("RR", bar[3])
          }
        }
        .frame(maxWidth: .infinity)
      }
      .accessibilityElement(children: .combine)
    }
  }

  private var car: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(Color.primary.opacity(0.10))
        .frame(width: 46, height: 92)
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(Color.primary.opacity(0.16))
        .frame(width: 28, height: 28)
        .offset(y: -11)
      ForEach([CGFloat(-1), CGFloat(1)], id: \.self) { side in
        ForEach([CGFloat(-1), CGFloat(1)], id: \.self) { end in
          Capsule()
            .fill((warn ? Color.red : Color.primary.opacity(0.34)))
            .frame(width: 5, height: 19)
            .offset(x: side * 25, y: end * 25)
        }
      }
    }
    .accessibilityHidden(true)
  }

  private func pressure(_ label: String, _ value: Double?) -> some View {
    let bad = warn || (value ?? 9) < 2.0
    return VStack(alignment: .leading, spacing: 1) {
      Text(label)
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
      HStack(alignment: .firstTextBaseline, spacing: 2) {
        Text(value.map { String(format: "%.1f", $0) } ?? "--")
          .font(.title3.weight(.semibold).monospacedDigit())
          .foregroundStyle(bad ? Color.red : Color.primary)
        Text("bar")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// Link, headroom, phone health and this drive's hand-backs in one compact
/// card. The detailed charts stay in Diagnostics.
struct DriveConnectionCard: View {
  let state: StatusState

  private var margin: Double? { state.hold?.marginMs }
  private var marginTone: Color {
    guard let margin else { return .secondary }
    return margin < 0 ? .red : margin < HoldStatus.tightMs ? .orange : .green
  }

  var body: some View {
    SummaryCard(title: "Link", systemImage: "cable.connector", tint: state.link.state == .connected ? .green : .orange,
                trailing: state.linkTitle) {
      VStack(spacing: 10) {
        row("Headroom", icon: "gauge.with.needle", value: margin.map { "\(Int($0.rounded())) ms" } ?? "--", color: marginTone)
        row("Phone", icon: state.health.batterySymbol,
            value: "\(state.health.batteryValue)% · \(state.health.thermal.title)",
            color: state.health.thermal.tone)
        if let handback = state.handback, handback.handbacks > 0 || handback.letgos > 0 {
          row("Hand-backs", icon: "arrow.uturn.backward.circle", value: handback.countText,
              color: handback.handbacks > 0 ? .orange : .secondary)
        }
      }
    }
  }

  private func row(_ title: String, icon: String, value: String, color: Color) -> some View {
    HStack(spacing: 8) {
      Label(title, systemImage: icon)
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Spacer(minLength: 8)
      Text(value)
        .font(.subheadline.weight(.semibold).monospacedDigit())
        .foregroundStyle(color)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
    .accessibilityElement(children: .combine)
  }
}
