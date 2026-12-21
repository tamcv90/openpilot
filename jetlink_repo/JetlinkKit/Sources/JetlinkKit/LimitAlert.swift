import Foundation

/// Decides when a speed limit is new enough to announce. Waze drops its
/// limit for a few seconds and sends it again, so 50, none, 50 must not
/// alert twice: a limit is announced only when it differs from the last one
/// announced, or when that one has not been seen for `forgetAfter`.
public struct LimitAlert: Sendable {
  /// How long a limit stays remembered while none is known.
  public static let forgetAfter: TimeInterval = 300

  private var announced: Int?
  private var seen: Date?

  public init() {}

  /// The limit to announce now, or nil. Call it with every update.
  public mutating func check(_ kph: Int?, at now: Date = .now) -> Int? {
    guard let kph, kph > 0 else { return nil }
    defer { seen = now }
    if kph == announced, let seen, now.timeIntervalSince(seen) < Self.forgetAfter { return nil }
    announced = kph
    return kph
  }
}
