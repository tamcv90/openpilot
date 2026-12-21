import ActivityKit
import Foundation
import JetlinkKit
import JetlinkUI
import os

/// One Live Activity while the server runs: started in the foreground, which
/// iOS requires, updated from the status each second when it changes, ended
/// when the server stops.
@MainActor
final class LiveActivityController {
  private var activity: Activity<JetlinkActivityAttributes>?
  private var last: JetlinkActivityAttributes.ContentState?
  private var lastSent = Date.distantPast
  private let log = Logger(subsystem: "Jetlink", category: "activity")
  /// Last time a comma was connected, or the activity started.
  private var lastConnected = Date.now
  /// Behind another app with no comma for this long, the activity ends: it
  /// comes back the next time Jetpilot is opened (iOS starts one only in front).
  static let idleEnd: TimeInterval = 90
  private var lastAttempt = Date.distantPast
  /// Unchanged for this long, the activity says so: well past the 30 s
  /// refresh, so iOS holding back an update or two does not trip it.
  static var staleDate: Date { Date.now.addingTimeInterval(150) }

  /// Call with the state each second, and whenever the scene changes.
  func update(enabled: Bool, serving: Bool, inFront: Bool, slowBehind: Bool, state: StatusState) {
    guard enabled, serving else {
      end()
      return
    }
    if state.link.state == .connected || inFront {
      lastConnected = .now
    } else if activity != nil, Date.now.timeIntervalSince(lastConnected) > Self.idleEnd {
      log.info("no comma for \(Int(Self.idleEnd)) s in the background: ending the Live Activity")
      end()
      return
    }
    var content = JetlinkActivityAttributes.ContentState(state)
    // Behind another app or locked, iOS runs the model slower; on a phone
    // where that comes near the comma's 50 ms (AppModel.lowHeadroomBehind), above
    // 60 km/h the comma falls back to its own model on late frames.
    if slowBehind {
      content.title = "Background · slower"
      content.tone = .warning
      content.note = "Unlock and open Jetpilot (Driving Mode) for 60+ km/h"
    }
    if activity == nil || activity?.activityState == .ended || activity?.activityState == .dismissed {
      activity = nil
      // a new one only in front: iOS refuses a request from the background
      // In front, or a comma came back while behind another app: iOS may
      // refuse a start from the background, so that is tried every 30 s.
      let comma = state.link.state == .connected
      guard inFront || (comma && Date.now.timeIntervalSince(lastAttempt) > 30) else { return }
      guard ActivityAuthorizationInfo().areActivitiesEnabled else {
        if Date.now.timeIntervalSince(lastAttempt) > 60 {
          lastAttempt = .now
          Self.trace("request: Live Activities are off for Jetpilot in iOS Settings")
        }
        return
      }
      lastAttempt = .now
      do {
        lastConnected = .now
        activity = try Activity.request(
          attributes: JetlinkActivityAttributes(),
          content: ActivityContent(state: content, staleDate: Self.staleDate))
        last = content
        lastSent = .now
        Self.trace("request: started (\(content.title))")
      } catch {
        log.error("Live Activity refused: \(error.localizedDescription, privacy: .public)")
        Self.trace("request: refused: \(error.localizedDescription)")
      }
      return
    }
    // Every change, but the frame time at most every two seconds: iOS
    // throttles an activity updated more often than it needs.
    guard content != last else {
      if Date.now.timeIntervalSince(lastSent) < 30 { return }
      send(content)
      return
    }
    // A new frame time only every 5 s, and only a change of 2 ms or more:
    // locked, iOS held back updates sent every 2 s until the activity went
    // stale while the comma still ran the big model.
    if let last, last.withoutFrameTime == content.withoutFrameTime {
      let moved = abs((content.frameMs ?? 0) - (last.frameMs ?? 0)) >= 2 || (content.frameMs == nil) != (last.frameMs == nil)
      if Date.now.timeIntervalSince(lastSent) < 5 || (!moved && Date.now.timeIntervalSince(lastSent) < 30) { return }
    }
    send(content)
  }

  private func send(_ content: JetlinkActivityAttributes.ContentState) {
    guard let activity else { return }
    if content.title != last?.title { Self.trace("update: \(content.title)") }
    last = content
    lastSent = .now
    // a new speed limit lights the Lock Screen, the island and CarPlay
    var alert: AlertConfiguration?
    if let limit = limitAlert.check(content.limitKph) {
      alert = AlertConfiguration(
        title: "Speed Limit \(limit) km/h", body: "The comma has a new speed limit.", sound: .default)
      Self.trace("alert: speed limit \(limit)")
    }
    let box = Handle(activity)
    Task {
      await box.activity.update(ActivityContent(state: content, staleDate: Self.staleDate), alertConfiguration: alert)
    }
  }

  /// Announces each new speed limit once, not every time Waze resends it.
  private var limitAlert = LimitAlert()

  func end() {
    last = nil
    guard let activity else { return }
    self.activity = nil
    let box = Handle(activity)
    Task { await box.activity.end(nil, dismissalPolicy: .immediate) }
  }

  /// The app is terminating (swiped away from the app switcher): end every
  /// activity before the process goes, or it stays in the Dynamic Island for
  /// hours. A Task alone never runs, and blocking the main thread on a
  /// semaphore stalls ActivityKit's own work there until the wait times out,
  /// so the main run loop turns while it waits, for at most two seconds.
  func endBeforeExit() {
    Self.trace("exit: \(Activity<JetlinkActivityAttributes>.activities.count) activities")
    last = nil
    activity = nil
    let boxes = Activity<JetlinkActivityAttributes>.activities.map(Handle.init)
    guard !boxes.isEmpty else { return }
    let done = Flag()
    Task.detached {
      for box in boxes { await box.activity.end(nil, dismissalPolicy: .immediate) }
      done.set()
    }
    let deadline = Date.now.addingTimeInterval(2)
    while !done.value && Date.now < deadline {
      RunLoop.main.run(mode: .default, before: Date.now.addingTimeInterval(0.02))
    }
    log.info("Live Activity \(done.value ? "ended" : "still ending") as the app exits")
    Self.trace("exit: \(done.value ? "ended" : "still ending")")
  }

  /// A line in Documents/activity.log, which survives the app's exit, to see
  /// what happened on the way out.
  static func trace(_ line: String) {
    let url = URL.documentsDirectory.appending(path: "activity.log")
    // a few lines a day; start over past 64 KB
    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 65_536 {
      try? FileManager.default.removeItem(at: url)
    }
    let text = "\(Date.now.formatted(.iso8601)) \(line)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
      handle.seekToEndOfFile()
      handle.write(Data(text.utf8))
      try? handle.close()
    } else {
      try? Data(text.utf8).write(to: url)
    }
  }

  /// One left from an earlier run of the app, which ended without its end().
  static func endStale() {
    for activity in Activity<JetlinkActivityAttributes>.activities {
      let box = Handle(activity)
      Task { await box.activity.end(nil, dismissalPolicy: .immediate) }
    }
  }
}

/// A done flag the detached end sets and the main thread reads.
private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var on = false
  var value: Bool { lock.withLock { on } }
  func set() { lock.withLock { on = true } }
}

/// Activity is not Sendable; each one is updated from one place, in order,
/// and ended once.
private struct Handle: @unchecked Sendable {
  let activity: Activity<JetlinkActivityAttributes>
  init(_ activity: Activity<JetlinkActivityAttributes>) { self.activity = activity }
}

extension JetlinkActivityAttributes.ContentState {
  init(_ state: StatusState) {
    let title: String
    var frameMs: Int?
    switch state.hero {
    case .budget(let stats):
      title = "Big Model"
      frameMs = Int(stats.replyTimeMs.mean.rounded())
    case .smallModel: title = "Small Model"
    default: title = state.summary.title
    }
    self.init(
      title: title, model: state.modelName, link: state.link.state == .connected ? state.linkTitle : nil,
      frameMs: frameMs, budgetMs: Int(state.holdMs), tone: Tone(state.summary.tone))
    if let drive = state.drive {
      engaged = drive.engaged
      driving = drive.driving
      wheel = drive.wheel
      setKph = drive.setKph
      limitKph = drive.limitKph
      vKph = drive.vKph
      if drive.driving == "small" { self.title = "Small Model" }
    }
  }

  var withoutFrameTime: Self {
    var copy = self
    copy.frameMs = nil
    return copy
  }
}

extension JetlinkActivityAttributes.ContentState.Tone {
  init(_ tone: StatusBadge.Tone) {
    switch tone {
    case .good: self = .good
    case .warning: self = .warning
    case .bad: self = .bad
    case .info: self = .info
    case .neutral: self = .neutral
    }
  }
}
