import AVFoundation
import Foundation
import os

/// Keeps Jetlink running while another app is in front or the phone is
/// locked, so the comma keeps the big model while Maps is on screen.
///
/// iOS suspends an app soon after it leaves the screen, unless it is playing
/// audio. Jetlink plays silence on a loop through a session that mixes with
/// others, so Maps' voice and music play as before. On an iPhone 16 Pro Max
/// with Warthog this held 36 ms a frame locked for five minutes and 39 ms
/// behind Maps (26 ms in front). Location updates kept the app alive too, but
/// locked they let the clocks drop and frames took 68 ms; iOS 26's continued
/// processing task ran as fast behind Maps and shows a system progress pop-up.
@MainActor
final class BackgroundRunner {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
  private var attached = false
  private(set) var running = false
  private var wanted = false
  private var failed = false
  private var observers: [any NSObjectProtocol] = []
  private var watchdog: Task<Void, Never>?
  /// How often the watchdog checks that the silence still plays.
  static let checkEvery = Duration.seconds(5)
  private let log = Logger(subsystem: "Jetlink", category: "background")
  /// Says what happened, into the app's log.
  var note: (String) -> Void = { _ in }

  init() {
    let center = NotificationCenter.default
    // A call or Siri takes the audio session; play again once it is back.
    observers.append(
      center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
        let ended = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) == .ended
        MainActor.assumeIsolated { self?.interrupted(ended: ended) }
      })
    // The engine stops when the output changes, CarPlay or Bluetooth coming and going.
    observers.append(
      center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.restart("the audio output changed", event: "route_change") }
      })
  }

  /// Whether Jetlink should stay awake. Turn it on in front: iOS does not
  /// let audio start from the background.
  func want(_ on: Bool) {
    wanted = on
    if on {
      start()
      watch()
    } else {
      watchdog?.cancel()
      watchdog = nil
      stop()
    }
  }

  /// Every five seconds while wanted: silence that stopped for any reason
  /// the notifications missed (a media services reset, another app taking
  /// the session) is played again. iOS lets an app that is still running
  /// start mixable audio from the background.
  private func watch() {
    guard watchdog == nil else { return }
    watchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: BackgroundRunner.checkEvery)
        guard let self, self.wanted else { return }
        if !self.engine.isRunning || !self.player.isPlaying {
          self.restart("the silence had stopped", event: "stopped")
        }
      }
    }
  }

  private func start() {
    guard !running else { return }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, options: [.mixWithOthers])
      try session.setActive(true)
      if !attached {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        attached = true
      }
      try engine.start()
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
      buffer.frameLength = buffer.frameCapacity  // zeroed: silence
      player.scheduleBuffer(buffer, at: nil, options: .loops)
      player.play()
      running = true
      failed = false
      AppTelemetry.shared.keepalive(running: true)
      log.info("running in the background on silent audio")
    } catch {
      guard !failed else { return }
      failed = true
      note("Jetpilot could not start its silent audio, so it cannot run in the background: \(error.localizedDescription)")
    }
  }

  private func stop() {
    guard running else { return }
    player.stop()
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    running = false
    AppTelemetry.shared.keepalive(running: false)
    log.info("no longer running in the background")
    note("Jetpilot stopped its silent audio; in the background iOS can now suspend it and close its listening socket.")
  }

  private func interrupted(ended: Bool) {
    if ended {
      restart("an interruption ended", event: "ended")
    } else {
      running = false
      AppTelemetry.shared.keepalive(running: false, event: "interrupted")
      log.info("audio interrupted")
      if wanted { note("Another app or a call interrupted Jetpilot's silent audio; in the background iOS can suspend it until the interruption ends.") }
    }
  }

  private func restart(_ why: String, event: String) {
    guard wanted else { return }
    player.stop()
    engine.stop()
    running = false
    AppTelemetry.shared.keepalive(running: false, event: event)
    log.info("playing silence again: \(why, privacy: .public)")
    start()
    if running { note("Jetpilot played its silence again (\(why)) to keep running in the background.") }
  }
}
