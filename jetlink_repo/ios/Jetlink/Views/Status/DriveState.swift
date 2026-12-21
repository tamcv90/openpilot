import Foundation
import JetlinkKit

/// The Driving card's values: which model drives, the wheel, the set speed
/// and the last speed tap, from HOLD_STATUS while a comma is connected.
struct DriveState: Equatable {
  /// "big" or "small". No HOLD_STATUS while connected means the comma drives
  /// on its own model.
  var driving: String
  /// Nil from a comma that does not say.
  var engaged: Bool?
  var wheel: String?
  var setKph: Int?
  /// Tire pressures in bar (FL, FR, RL, RR), when the comma sends them.
  var tireBar: [Double?]?
  var tireWarn: Bool?
  /// False when the comma says its car cannot take the phone's set speed:
  /// the set speed controls are then not shown at all.
  var supportsSetSpeed = true
  /// The car's speed, km/h.
  var vKph: Int?
  /// The speed limit the comma knows, and where from.
  var limitKph: Int?
  var limitSource: String?
  /// The last tap: its speed and what became of it.
  var tapKph: Int?
  var tapText: String?
  var tapRejected = false
  /// A tap is out and nothing came back yet.
  var tapWaiting = false

  init(hold: HoldStatus?, tap: SpeedTap?, now: Date = .now) {
    driving = hold?.driving ?? (hold == nil ? "small" : "big")
    engaged = hold?.engaged
    wheel = hold?.wheel
    setKph = hold?.setKph.flatMap { $0 > 0 ? $0 : nil }
    limitKph = hold?.limitKph.flatMap { $0 > 0 ? $0 : nil }
    limitSource = hold?.limitSource
    vKph = hold?.vKph
    tireBar = hold?.tireBar
    tireWarn = hold?.tireWarn
    supportsSetSpeed = hold?.setSpeedOK != false
    guard let tap, let feedback = tap.feedback(now: now) else { return }
    tapKph = tap.command.kph
    tapText = feedback.text
    tapRejected = feedback.rejected
    tapWaiting = feedback.waiting
  }

  var bigModel: Bool { driving == "big" }

  /// The comma's set-speed command needs the car's cruise on and openpilot
  /// engaged. It also needs openpilot longitudinal, which it does not send
  /// here: the command's own result says when that is the missing piece.
  var canSetSpeed: Bool {
    guard supportsSetSpeed else { return false }
    guard let engaged else { return setKph != nil }
    return engaged && setKph != nil
  }

  /// Why the speed buttons cannot work now, in a line for the driver.
  var speedHint: String? {
    if !supportsSetSpeed { return nil }
    if engaged == false {
      return setKph == nil ? "Engage openpilot, then turn cruise on." : "Engage openpilot to set speed."
    }
    if setKph == nil { return "Turn on the car's cruise first." }
    return nil
  }

  /// "Camera", "Map", "Waze", "Navigation".
  var limitSourceTitle: String? {
    switch limitSource {
    case "car": "Camera"
    case "map": "Map"
    case "waze": "Waze"
    case "nav": "Navigation"
    case let other: other
    }
  }
  /// The wheel is shown only while engaged.
  var showsWheel: Bool { engaged == true }
}
