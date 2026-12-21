import CarPlay
import JetlinkKit
import UIKit

/// One button of the CarPlay Speed grid: a common speed, highlighted when it
/// is the car's current set speed.
struct CarPlayTile: Equatable {
  let kph: Int
  let current: Bool

  /// The eight speeds, in grid order.
  static func speeds(_ state: StatusState) -> [CarPlayTile] {
    let set = state.drive?.setKph
    return CarCommand.speeds.map { CarPlayTile(kph: $0, current: $0 == set) }
  }

  /// The tile's size: as large as CarPlay draws a grid image.
  static var size: CGSize {
    let max = CPGridTemplate.maximumGridButtonImageSize
    return max.width > 0 ? max : CGSize(width: 120, height: 120)
  }

  var titles: [String] { ["\(kph) km/h"] }

  func image(size: CGSize, scale: CGFloat) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = scale
    format.opaque = false
    return UIGraphicsImageRenderer(size: size, format: format).image { context in
      let rect = CGRect(origin: .zero, size: size)
      CarPlayPaint.card(rect, accent: current ? .systemGreen : nil, in: context.cgContext)
      let number = rect.insetBy(dx: size.width * 0.10, dy: size.height * 0.14)
      CarPlayPaint.text("\(kph)", in: number, size: size.width * (kph >= 100 ? 0.42 : 0.50),
                        weight: .heavy, color: current ? .systemGreen : .white)
      if current {
        CarPlayPaint.text("SET", in: CGRect(x: rect.minX, y: rect.minY + size.height * 0.10, width: rect.width, height: size.height * 0.14),
                          size: size.width * 0.12, weight: .bold, color: .systemGreen)
      }
    }
    .withRenderingMode(.alwaysOriginal)
  }
}

/// Drawing helpers for the CarPlay tiles.
enum CarPlayPaint {
  static func card(_ rect: CGRect, accent: UIColor?, in cg: CGContext) {
    let radius = rect.width * 0.16
    let path = UIBezierPath(roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), cornerRadius: radius)
    cg.saveGState()
    path.addClip()
    let colors = [UIColor(white: 0.20, alpha: 1).cgColor, UIColor(white: 0.09, alpha: 1).cgColor] as CFArray
    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
      cg.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
    }
    if let accent {
      let glow = [accent.withAlphaComponent(0.30).cgColor, accent.withAlphaComponent(0).cgColor] as CFArray
      if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glow, locations: [0, 1]) {
        cg.drawRadialGradient(g, startCenter: CGPoint(x: rect.midX, y: rect.maxY), startRadius: 0,
          endCenter: CGPoint(x: rect.midX, y: rect.maxY), endRadius: rect.height * 0.9, options: [])
      }
    }
    cg.restoreGState()
    (accent ?? UIColor(white: 1, alpha: 0.12)).setStroke()
    path.lineWidth = accent == nil ? 1.5 : 3
    path.stroke()
  }

  static func font(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
    let base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    return base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? base
  }

  static func text(_ s: String, in rect: CGRect, size: CGFloat, weight: UIFont.Weight, color: UIColor) {
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [.font: font(size, weight), .foregroundColor: color, .paragraphStyle: style]
    let height = (s as NSString).size(withAttributes: attrs).height
    (s as NSString).draw(
      in: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height), withAttributes: attrs)
  }
}
