import Foundation

/// A request from the phone to the comma (COMMAND, 24): the comma acts on the
/// newest id only and answers in HOLD_STATUS `cmd`. Sent once per tap, never
/// repeated; the driver's own buttons always win.
public struct CarCommand: Equatable, Sendable {
  public static let speeds = [30, 40, 50, 60, 70, 80, 90, 100]
  /// The ACC's range on the VF8: the comma clamps a target to it.
  public static let range = 30...130
  /// How long to wait for an update before reporting a missing confirmation.
  public static let answerWithin: TimeInterval = 3

  public var id: UInt32
  public var kph: Int

  public init(id: UInt32, kph: Int) {
    self.id = id
    self.kph = min(max(kph, Self.range.lowerBound), Self.range.upperBound)
  }

  public var json: [String: Any] { ["id": Int(id), "cmd": "set_speed", "kph": kph] }

  /// The speed a -10 / +10 button asks for: from the set speed (or the
  /// car's speed when cruise is off) to the next ten down or up, so 63 goes
  /// to 60 or 70 and 60 to 50 or 70. Nil with neither known.
  public static func step(set: Int?, speed: Int?, by delta: Int) -> Int? {
    guard let from = set ?? speed else { return nil }
    let next = delta < 0 ? ((from - 1) / 10) * 10 : (from / 10 + 1) * 10
    return min(max(next, range.lowerBound), range.upperBound)
  }
}

/// A request to the comma to restart Ethernet autonegotiation on its LAN
/// adapter, offroad only (COMMAND, `lan_retry`). The id sits in its own
/// range so a set-speed acknowledgement can never confirm it.
public struct LanRetryCommand: Equatable, Sendable {
  /// Above the speed ids, which are seconds since 2026.
  public static let idBase: UInt32 = 0x8000_0000
  public var id: UInt32

  public init(id: UInt32) {
    self.id = id
  }

  public var json: [String: Any] { ["id": Int(id), "cmd": "lan_retry"] }
}

/// HOLD_STATUS `cmd`: what the comma did with a command.
public struct CommandResult: Equatable, Sendable {
  public var id: UInt32
  /// "shadow", "pressing", "done" or "rejected:<why>".
  public var result: String

  public init(id: UInt32, result: String) {
    self.id = id
    self.result = result
  }

  public var rejected: Bool { result.hasPrefix("rejected") }

  /// A short line for the driver.
  public var text: String {
    switch result {
    case "shadow": return "Logged only (test mode)"
    case "pressing": return "Setting…"
    case "done": return "Set"
    case "rejected:not_engaged": return "Not engaged"
    case "rejected:no_cruise": return "Cruise is off"
    case "rejected:not_long": return "openpilot long is off"
    case "rejected:busy": return "Busy, try again"
    case "rejected:bad": return "Not accepted"
    case "rejected:unsupported": return "This car does not support it"
    case "rejected:error": return "The comma hit an error"
    case "rejected:driver": return "Stopped by the driver"
    case "rejected:no_response": return "The car did not respond"
    case "rejected:replaced": return "The wheel's limit button took over"
    case "rejected:stale": return "Too late, try again"
    case "rejected:ended": return "openpilot turned off"
    case "retrying": return "Retrying 1000 Mbps…"
    case "rejected:not_parked": return "Stop and disengage first"
    case "rejected:not_lan": return "Not on a LAN cable"
    default: return result
    }
  }
}

/// Feedback for one tap. The comma removes finished commands from HOLD_STATUS
/// after five seconds. Their disappearance must never restart the timeout.
public struct SpeedTap: Equatable, Sendable {
  public let command: CarCommand
  private let sent: Bool
  private var updated: Date
  private var reply: CommandResult?
  private static let displayFor: TimeInterval = 5

  public init(command: CarCommand, at: Date, sent: Bool) {
    self.command = command
    self.sent = sent
    updated = at
  }

  public mutating func observe(_ result: CommandResult?, now: Date = .now) {
    guard sent, let result, result.id == command.id,
          reply == nil || reply?.result == "pressing" else { return }
    reply = result
    updated = now
  }

  public func feedback(now: Date = .now) -> (text: String, rejected: Bool, waiting: Bool)? {
    let age = now.timeIntervalSince(updated)
    if !sent {
      return age < Self.displayFor ? ("Not sent: no comma", true, false) : nil
    }
    if let reply, reply.result != "pressing" {
      return age < Self.displayFor ? (reply.text, reply.rejected, false) : nil
    }
    if age <= CarCommand.answerWithin {
      return (reply?.text ?? "Sending…", false, true)
    }
    return age < CarCommand.answerWithin + Self.displayFor ? ("No confirmation received", true, false) : nil
  }
}

/// Feedback for one LAN retry. The comma answers `retrying` at once and the
/// adapter's new rate arrives in the next HOLD_STATUS; a rejection says why.
public struct LanRetryTap: Equatable, Sendable {
  public let command: LanRetryCommand
  private let sent: Bool
  private var updated: Date
  private var reply: CommandResult?
  private static let displayFor: TimeInterval = 10
  private static let answerWithin: TimeInterval = CarCommand.answerWithin

  public init(command: LanRetryCommand, at: Date, sent: Bool) {
    self.command = command
    self.sent = sent
    updated = at
  }

  public mutating func observe(_ result: CommandResult?, now: Date = .now) {
    guard sent, let result, result.id == command.id,
          reply == nil || reply?.result == "retrying" else { return }
    reply = result
    updated = now
  }

  public func feedback(now: Date = .now) -> (text: String, rejected: Bool, waiting: Bool)? {
    let age = now.timeIntervalSince(updated)
    if !sent {
      return age < Self.displayFor ? ("Not sent: no comma", true, false) : nil
    }
    if let reply {
      if reply.result == "retrying" {
        return age <= Self.displayFor ? ("Retrying 1000 Mbps…", false, true) : nil
      }
      if reply.result == "rejected:unsupported" {
        return age < Self.displayFor ? ("This comma does not support it", true, false) : nil
      }
      return age < Self.displayFor ? (reply.text, reply.rejected, false) : nil
    }
    if age <= Self.answerWithin {
      return ("Sending…", false, true)
    }
    return age < Self.answerWithin + Self.displayFor ? ("No confirmation received", true, false) : nil
  }
}
