import Foundation
import UserNotifications
import os

/// A pop-up notice when Jetpilot is behind another app or the phone is
/// locked while the comma drives on the big model, and the Headroom stays
/// under 5 ms (AppModel.lowHeadroomBehind): above 60 km/h the comma falls back
/// to its own model on late frames. No sound, once per dip, and taken away
/// when Jetpilot is back in front.
@MainActor
final class BackgroundNotice {
  private let log = Logger(subsystem: "io.zoompilot.jetlink", category: "notice")
  private static let id = "background-slower"
  private var asked = false
  private var shownThisTime = false

  /// Asks for permission once, in front, so the prompt is not a surprise later.
  func askIfNeeded() {
    guard !asked else { return }
    asked = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) { granted, error in
      if let error {
        LiveActivityController.trace("notice: permission error \(error.localizedDescription)")
      } else {
        LiveActivityController.trace("notice: permission \(granted ? "granted" : "denied")")
      }
      UNUserNotificationCenter.current().getNotificationSettings { s in
        LiveActivityController.trace(
          "notice: settings auth=\(s.authorizationStatus.rawValue) alert=\(s.alertSetting.rawValue) lock=\(s.lockScreenSetting.rawValue) center=\(s.notificationCenterSetting.rawValue) style=\(s.alertStyle.rawValue) timeSensitive=\(s.timeSensitiveSetting.rawValue) summary=\(s.scheduledDeliverySetting.rawValue)")
      }
    }
  }

  /// Each second: `slow` while the Headroom is low in the background
  /// (AppModel.lowHeadroomBehind). One notice each time it turns low; the
  /// next only after it recovered or Jetpilot was in front.
  func update(inFront: Bool, slow: Bool, detail: String?) {
    if inFront {
      if shownThisTime {
        shownThisTime = false
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.id])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.id])
      }
      return
    }
    guard slow else {
      shownThisTime = false  // recovered: the delivered notice stays, a new dip gets a new one
      return
    }
    guard !shownThisTime else { return }
    shownThisTime = true
    let content = UNMutableNotificationContent()
    content.title = "Jetpilot in the background: slower"
    content.body =
      (detail.map { "\($0) " } ?? "")
      + "Above 60 km/h the comma may fall back to its own model. Unlock and open Jetpilot (Driving Mode dims the screen)."
    content.sound = nil
    // time sensitive: lights the locked screen and passes a Focus, where an
    // active one arrived on a dark screen the driver had just locked
    content.interruptionLevel = .timeSensitive
    // judged after 3 s of low Headroom in the background (AppModel.lowHeadroomBehind)
    let request = UNNotificationRequest(identifier: Self.id, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request) { error in
      LiveActivityController.trace(error.map { "notice: not shown, \($0.localizedDescription)" } ?? "notice: shown")
    }
  }
}
