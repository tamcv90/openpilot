import ActivityKit
import Foundation

/// The Live Activity on the Lock Screen and in the Dynamic Island while
/// Jetlink serves: what the comma runs, over what, and how long a frame takes.
/// The app and its widget extension both build this file.
struct JetlinkActivityAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    /// "Big Model", "Small Model", "Waiting for Comma", "Preparing Model"...
    var title: String
    /// The model by name, when one is loaded.
    var model: String?
    /// "Wi-Fi", "USB 3" or "USB 2", while a comma is connected.
    var link: String?
    /// The last ten seconds' mean frame time, while the comma sends frames.
    var frameMs: Int?
    /// The comma's budget for a frame: 50 ms at 20 Hz.
    var budgetMs: Int
    /// good, warning, bad or neutral: the title's colour.
    var tone: Tone
    /// A line of advice under the details, such as the slower background.
    var note: String? = nil
    /// From the comma, when it says: engaged, which model drives ("big" or
    /// "small"), the wheel ("active", "override", "off") and the set speed.
    var engaged: Bool? = nil
    var driving: String? = nil
    var wheel: String? = nil
    var setKph: Int? = nil
    var limitKph: Int? = nil
    var vKph: Int? = nil

    enum Tone: String, Codable, Hashable {
      case good, warning, bad, neutral, info
    }
  }
}
