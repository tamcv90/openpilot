import CarPlay
import JetlinkKit
import UIKit

/// The eight live tiles of the CarPlay Drive dashboard. They are drawn as
/// images so the grid feels like the phone's instrument cluster, while the
/// templates stay within what a Driving Task app may use.
struct CarPlayDashboardTile: Equatable {
  enum Kind: Int, CaseIterable {
    case speed, set, limit, model, headroom, link, slower, faster
  }

  let kind: Kind
  let primary: String
  let secondary: String?
  let tone: CarPlayTone
  let enabled: Bool
  /// 0...1 for the speed arc and the headroom bar.
  let fraction: Double
  let symbol: String?

  var title: String {
    switch kind {
    case .speed: "Speed"
    case .set: "Set"
    case .limit: "Limit"
    case .model: "Model"
    case .headroom: "Headroom"
    case .link: "Link"
    case .slower: "Slower"
    case .faster: "Faster"
    }
  }

  static func tiles(_ status: StatusState) -> [CarPlayDashboardTile] {
    let drive = status.drive
    let canSet = drive?.canSetSpeed == true
    let speed = drive?.vKph
    let limit = drive?.limitKph
    let overLimit = speed != nil && limit != nil && speed! > limit! + 5

    let speedTone: CarPlayTone = speed == nil ? .white : (overLimit ? .red : .green)
    let setTone: CarPlayTone = drive?.setKph == nil ? .white : .cyan
    let modelTone: CarPlayTone = {
      guard let drive else { return .white }
      guard drive.engaged != false else { return .white }
      return drive.bigModel ? .green : .orange
    }()
    let model: String = {
      guard let drive else { return "—" }
      if drive.engaged == false { return "OFF" }
      return drive.bigModel ? "BIG" : "SMALL"
    }()

    let margin = status.hold?.hasMargin == true ? status.hold?.marginMs : nil
    let headroomTone: CarPlayTone = {
      guard let margin else { return .white }
      if margin <= 0 { return .red }
      if margin < 5 { return .orange }
      return .green
    }()

    let linkTitle = status.linkTitle ?? status.linkMedium?.title ?? "—"
    let linkTone: CarPlayTone = status.link.state == .connected ? .cyan : .white
    let linkSymbol = status.linkMedium == .tcp ? "wifi" : "cable.connector"

    return [
      CarPlayDashboardTile(kind: .speed, primary: speed.map(String.init) ?? "—", secondary: "km/h",
                           tone: speedTone, enabled: true,
                           fraction: min(max(Double(speed ?? 0) / 130.0, 0.0), 1.0), symbol: nil),
      CarPlayDashboardTile(kind: .set, primary: drive?.setKph.map(String.init) ?? "—", secondary: "SET",
                           tone: setTone, enabled: canSet, fraction: 0, symbol: nil),
      CarPlayDashboardTile(kind: .limit, primary: limit.map(String.init) ?? "—", secondary: nil,
                           tone: .white, enabled: canSet && limit != nil, fraction: 0, symbol: nil),
      CarPlayDashboardTile(kind: .model, primary: model, secondary: nil,
                           tone: modelTone, enabled: drive != nil, fraction: 0, symbol: "car.fill"),
      CarPlayDashboardTile(kind: .headroom, primary: margin.map { String(Int($0.rounded())) } ?? "—",
                           secondary: "ms", tone: headroomTone, enabled: true,
                           fraction: min(max((margin ?? 0.0) / 50.0, 0.0), 1.0), symbol: nil),
      CarPlayDashboardTile(kind: .link, primary: linkTitle, secondary: nil,
                           tone: linkTone, enabled: true, fraction: 0, symbol: linkSymbol),
      CarPlayDashboardTile(kind: .slower, primary: "−10", secondary: nil,
                           tone: .cyan, enabled: canSet, fraction: 0, symbol: "chevron.down"),
      CarPlayDashboardTile(kind: .faster, primary: "+10", secondary: nil,
                           tone: .cyan, enabled: canSet, fraction: 0, symbol: "chevron.up"),
    ]
  }

  func image(size: CGSize, scale: CGFloat) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = false
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      let cg = context.cgContext
      let rect = CGRect(origin: .zero, size: size)
      let accent = enabled ? tone.color : nil
      CarPlayPaint.card(rect, accent: accent, in: cg)
      let color = enabled ? tone.color : UIColor.white.withAlphaComponent(0.32)
      switch kind {
      case .speed:
        drawSpeed(rect, color: color, in: cg)
      case .set:
        CarPlayPaint.text(secondary ?? "SET", in: CGRect(x: 0, y: rect.height * 0.15, width: rect.width, height: rect.height * 0.14),
                          size: rect.width * 0.10, weight: .bold, color: color)
        CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.30, width: rect.width, height: rect.height * 0.48),
                          size: rect.width * 0.40, weight: .heavy, color: color)
      case .limit:
        drawLimit(rect, color: color, in: cg)
      case .model:
        if let symbol {
          CarPlayPaint.symbol(symbol, in: CGRect(x: 0, y: rect.height * 0.13, width: rect.width, height: rect.height * 0.27),
                              size: rect.height * 0.20, color: color, in: cg)
        }
        CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.40, width: rect.width, height: rect.height * 0.36),
                          size: rect.width * (primary.count > 3 ? 0.25 : 0.32), weight: .heavy, color: color)
      case .headroom:
        CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.29, width: rect.width, height: rect.height * 0.38),
                          size: rect.width * 0.38, weight: .heavy, color: color)
        CarPlayPaint.text(secondary ?? "ms", in: CGRect(x: 0, y: rect.height * 0.62, width: rect.width, height: rect.height * 0.12),
                          size: rect.width * 0.10, weight: .semibold, color: color)
        CarPlayPaint.bar(fraction: fraction, in: CGRect(x: rect.width * 0.20, y: rect.height * 0.79, width: rect.width * 0.60, height: 4),
                         color: color, in: cg)
      case .link:
        if let symbol {
          CarPlayPaint.symbol(symbol, in: CGRect(x: 0, y: rect.height * 0.15, width: rect.width, height: rect.height * 0.30),
                              size: rect.height * 0.23, color: color, in: cg)
        }
        CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.44, width: rect.width, height: rect.height * 0.35),
                          size: rect.width * (primary.count > 3 ? 0.25 : 0.32), weight: .heavy, color: color)
      case .slower, .faster:
        if let symbol {
          CarPlayPaint.symbol(symbol, in: CGRect(x: 0, y: rect.height * 0.13, width: rect.width, height: rect.height * 0.24),
                              size: rect.height * 0.18, color: color, in: cg)
        }
        CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.39, width: rect.width, height: rect.height * 0.40),
                          size: rect.width * 0.34, weight: .heavy, color: color)
      }
    }
    .withRenderingMode(.alwaysOriginal)
  }

  private func drawSpeed(_ rect: CGRect, color: UIColor, in cg: CGContext) {
    let center = CGPoint(x: rect.midX, y: rect.height * 0.40)
    let radius = rect.width * 0.28
    CarPlayPaint.arc(fraction: fraction, center: center, radius: radius, lineWidth: max(3, rect.width * 0.035),
                     color: color, in: cg)
    CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.22, width: rect.width, height: rect.height * 0.39),
                      size: rect.width * (primary.count > 2 ? 0.34 : 0.40), weight: .heavy, color: color)
    CarPlayPaint.text(secondary ?? "km/h", in: CGRect(x: 0, y: rect.height * 0.64, width: rect.width, height: rect.height * 0.12),
                      size: rect.width * 0.095, weight: .semibold, color: color)
  }

  private func drawLimit(_ rect: CGRect, color: UIColor, in cg: CGContext) {
    let center = CGPoint(x: rect.midX, y: rect.height * 0.46)
    let radius = rect.width * 0.32
    let circle = UIBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))

    if primary == "—" {
      cg.saveGState()
      color.withAlphaComponent(0.45).setStroke()
      circle.lineWidth = max(4, rect.width * 0.055)
      circle.setLineDash([rect.width * 0.07, rect.width * 0.06], count: 2, phase: 0)
      circle.stroke()
      cg.restoreGState()
      CarPlayPaint.text("--", in: CGRect(x: 0, y: rect.height * 0.29, width: rect.width, height: rect.height * 0.38),
                        size: rect.width * 0.30, weight: .heavy, color: color.withAlphaComponent(0.5))
      return
    }

    cg.saveGState()
    UIColor.white.setFill()
    circle.fill()
    UIColor.systemRed.setStroke()
    circle.lineWidth = max(5, rect.width * 0.07)
    circle.stroke()
    cg.restoreGState()
    let number = primary.count > 2 ? 0.27 : 0.33
    CarPlayPaint.text(primary, in: CGRect(x: 0, y: rect.height * 0.25, width: rect.width, height: rect.height * 0.44),
                      size: rect.width * number, weight: .heavy, color: .black)
  }
}

enum CarPlayTone: Equatable {
  case green, orange, red, cyan, white

  var color: UIColor {
    switch self {
    case .green: UIColor(red: 0.22, green: 0.95, blue: 0.47, alpha: 1)
    case .orange: UIColor(red: 1.0, green: 0.60, blue: 0.18, alpha: 1)
    case .red: UIColor(red: 1.0, green: 0.32, blue: 0.36, alpha: 1)
    case .cyan: UIColor(red: 0.25, green: 0.80, blue: 1.0, alpha: 1)
    case .white: .white
    }
  }
}

extension CarPlayPaint {
  /// A centred SF Symbol, fitted into `rect`.
  static func symbol(_ name: String, in rect: CGRect, size: CGFloat, color: UIColor, in cg: CGContext) {
    let config = UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)
    guard let symbol = UIImage(systemName: name, withConfiguration: config)?.withTintColor(color, renderingMode: .alwaysOriginal) else {
      return
    }
    let factor = min(rect.width / max(symbol.size.width, 1), rect.height / max(symbol.size.height, 1))
    let fitted = CGSize(width: symbol.size.width * factor, height: symbol.size.height * factor)
    symbol.draw(in: CGRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2,
                           width: fitted.width, height: fitted.height))
  }

  static func arc(fraction: Double, center: CGPoint, radius: CGFloat, lineWidth: CGFloat, color: UIColor, in cg: CGContext) {
    let start = CGFloat(135.0 * .pi / 180.0)
    let sweep = CGFloat(1.5 * .pi)
    cg.saveGState()
    cg.setLineCap(.round)
    cg.setLineWidth(lineWidth)
    let track = UIBezierPath(arcCenter: center, radius: radius, startAngle: start, endAngle: start + sweep, clockwise: true)
    UIColor.white.withAlphaComponent(0.12).setStroke()
    track.stroke()
    if fraction > 0.001 {
      let progress = UIBezierPath(arcCenter: center, radius: radius, startAngle: start,
                                  endAngle: start + sweep * CGFloat(min(max(fraction, 0), 1)), clockwise: true)
      color.setStroke()
      progress.stroke()
    }
    cg.restoreGState()
  }

  static func bar(fraction: Double, in rect: CGRect, color: UIColor, in cg: CGContext) {
    cg.saveGState()
    let track = UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2)
    UIColor.white.withAlphaComponent(0.12).setFill()
    track.fill()
    if fraction > 0.001 {
      let filled = CGRect(x: rect.minX, y: rect.minY, width: rect.width * CGFloat(min(max(fraction, 0), 1)), height: rect.height)
      color.setFill()
      UIBezierPath(roundedRect: filled, cornerRadius: rect.height / 2).fill()
    }
    cg.restoreGState()
  }
}
