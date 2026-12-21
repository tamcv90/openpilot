import Foundation

/// The app's Pipelined setting, sent in HELLO_RESP as `pipeline`.
public enum PipelineMode: String, CaseIterable, Sendable {
  /// The comma starts pipelined and goes fresh while the phone keeps up
  /// (`"auto"`); a comma that does not know it keeps its own setting.
  case auto
  /// Always pipelined (`true`): the previous frame's answer, hold 80 ms.
  case always
  /// Never pipelined (`false`): the frame's own answer, hold 46 ms.
  case off

  /// The value HELLO_RESP carries.
  public var wire: Any {
    switch self {
    case .auto: "auto"
    case .always: true
    case .off: false
    }
  }

  public var title: String {
    switch self {
    case .auto: "Auto"
    case .always: "Always"
    case .off: "Off"
    }
  }

  /// Whether the comma is taken as pipelined when it says nothing (the phone
  /// estimate): Auto starts pipelined, and goes back to it once the phone is slow.
  public var assumedPipelined: Bool { self != .off }

  /// What is stored: the mode, or the Bool the earlier toggle stored (on was
  /// its default, so on reads as Auto; off stays off).
  public static func stored(mode: String?, toggle: Bool?) -> PipelineMode {
    if let mode, let parsed = PipelineMode(rawValue: mode) { return parsed }
    return toggle == false ? .off : .auto
  }
}
