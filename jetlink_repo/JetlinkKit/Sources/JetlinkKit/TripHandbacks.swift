import Foundation

extension TripRecord {
  /// A counter change can arrive after the last reply. Keep it outside the
  /// idle tail that TripRecorder trims. Only the newest reason is on the wire.
  public struct Transition: Codable, Sendable, Equatable {
    public let observed: Int
    public let elapsed: Int?
    public let handbacks: Int
    public let rejoins: Int
    public let driving: Bool?
    public let code: String?
    public let detail: String?

    public var reason: String {
      guard let code, code != "unknown" else { return "Reason unavailable" }
      return Handback(code: code).reason
    }

    public var kind: String {
      switch driving {
      case true: "Handback"
      case false: "Rejoin failed"
      case nil: "Counter update"
      }
    }

    public var missing: Int { handbacks + rejoins - (code == nil ? 0 : 1) }

    var summary: String {
      let offset = elapsed.map(String.init) ?? "?"
      let type = driving.map { $0 ? "handback" : "rejoin" } ?? "unknown"
      return "\(offset):\(type):\(code ?? "unknown")"
    }
  }

  public struct TransitionTracker {
    private var previous: (handbacks: Int, rejoins: Int)?

    public init() {}

    public mutating func observe(_ info: HandbackInfo, elapsed: Double) -> Transition? {
      let counts = (handbacks: info.handbacks, rejoins: info.letgos)
      let previous = self.previous
      self.previous = counts
      let reset = previous == nil || counts.handbacks < (previous?.handbacks ?? 0)
        || counts.rejoins < (previous?.rejoins ?? 0)
      var handbacks = counts.handbacks - (previous?.handbacks ?? 0)
      var rejoins = counts.rejoins - (previous?.rejoins ?? 0)
      let offset = info.last.map { elapsed - $0.agoS - info.ageS }
      let recent = offset.map { $0.isFinite && $0 >= 0 && $0 <= elapsed } ?? false
      if reset {
        // Initial counters may include earlier trips. Only a timestamped
        // last event can be assigned to this trip at the first observation.
        guard recent, let last = info.last else { return nil }
        handbacks = last.driving && counts.handbacks > 0 ? 1 : 0
        rejoins = !last.driving && counts.rejoins > 0 ? 1 : 0
      }
      guard handbacks > 0 || rejoins > 0 else { return nil }
      let last = info.last.flatMap { event in
        recent && (event.driving ? handbacks : rejoins) > 0 ? event : nil
      }
      let known = ["stall", "late", "proof", "comma_busy", "wheel", "link", "bad_output"]
      return Transition(
        observed: Int(elapsed.rounded()), elapsed: last == nil ? nil : offset.map { Int($0.rounded()) },
        handbacks: handbacks, rejoins: rejoins, driving: last?.driving,
        code: last.map { known.contains($0.code) ? $0.code : "unknown" },
        detail: last.map { String($0.text.prefix(80)) })
    }
  }

  /// Associate each update with the first subsequent reply, or the last
  /// available one if the stream ended. The event carries its own offset.
  var transitionRows: [Int: [Transition]] {
    guard let transitions, !transitions.isEmpty else { return [:] }
    let active = seconds.indices.filter { seconds[$0].n > 0 }
    guard !active.isEmpty else { return [:] }
    var i = 0
    var rows = [Int: [Transition]]()
    for event in transitions {
      while i + 1 < active.count && seconds[active[i]].t < event.observed { i += 1 }
      rows[active[i], default: []].append(event)
    }
    return rows
  }

  static let transitionColumns = ",handback_delta,rejoin_failed_delta,event_elapsed_s_type_code"

  static func transitionCells(_ events: [Transition]?) -> [String] {
    guard let events else { return ["", "", ""] }
    return [String(events.reduce(0) { $0 + $1.handbacks }), String(events.reduce(0) { $0 + $1.rejoins }),
            events.map(\.summary).joined(separator: "|")]
  }
}
