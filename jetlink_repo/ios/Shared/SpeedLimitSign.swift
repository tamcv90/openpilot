import SwiftUI

/// A round speed-limit sign: a red ring, the number in black on white.
/// The app and its widget extension both build this file.
struct SpeedLimitSign: View {
  let kph: Int
  var size: CGFloat = 48

  var body: some View {
    ZStack {
      Circle().fill(.white)
      Circle().strokeBorder(Color.red, lineWidth: size * 0.12)
      Text("\(kph)")
        .font(.system(size: size * (kph >= 100 ? 0.34 : 0.42), weight: .bold, design: .rounded).monospacedDigit())
        .foregroundStyle(.black)
        .minimumScaleFactor(0.5)
        .padding(size * 0.14)
    }
    .frame(width: size, height: size)
  }
}
