import JetlinkKit
import JetlinkUI
import SwiftUI

/// How often the big model handed back to the comma's own model this drive,
/// and why the last time: the comma's counts, kept after it goes quiet.
struct HandbackCard: View {
  let info: HandbackInfo

  private var tint: Color {
    if info.rejoin != nil { return .orange }
    return info.handbacks == 0 ? .green : .red
  }

  var body: some View {
    SummaryCard(
      title: "Hand-backs", systemImage: "arrow.uturn.backward.circle.fill", tint: tint,
      trailing: info.stale ? "As of \(Int(info.ageS.rounded())) s ago" : "This drive"
    ) {
      VStack(alignment: .leading, spacing: 8) {
        Text(info.countText)
          .font(.headline.monospacedDigit())
        if let last = info.lastText {
          Text(last)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(info.handbacks > 0 ? Color.red : Color.secondary)
        }
        if let detail = info.last?.text, !detail.isEmpty {
          Text(detail)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        if let rejoin = info.rejoinText {
          Label(rejoin, systemImage: "arrow.triangle.2.circlepath")
            .font(.subheadline)
            .foregroundStyle(.orange)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
    }
  }
}
