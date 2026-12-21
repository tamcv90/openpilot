import Foundation
import JetlinkKit
import JetlinkORT
import JetlinkRegistry
import JetlinkServer
import Observation
import os

/// The jetlink server inside the app, and everything the views read about it.
/// The iPhone's `ServerStore`: the same events and commands the Mac app has,
/// with the server in process instead of a Python child behind a socket.
@MainActor
@Observable
final class PhoneServer: ServerControlling {
  private(set) var runState: ServerRunState = .stopped
  /// The Stop switch on Status (PhoneSettings.stopped): the server runs for the
  /// model list, downloads and preparing, but neither listens for the comma
  /// nor dials it, loads no model by itself and keeps nothing awake, so the
  /// comma uses its own model until Start.
  var paused: Bool { settings.stopped }
  /// What the screens show of the server, kept from its events.
  let state = ServerViewState()
  var link: LinkEvent { state.link }
  var engine: EngineEvent { state.engine }
  private(set) var port: UInt16?
  /// The last ten seconds of frames, refreshed once a second while serving.
  private(set) var recent: StatsEvent?
  /// The comma's last HOLD_STATUS, under 3 s old: its own margin and held
  /// counts. Nil for a comma that does not send it.
  private(set) var hold: HoldStatus?
  /// The hand-back counts from the last HOLD_STATUS that had them, kept
  /// while the comma stays connected (it goes quiet after a hand-back).
  private(set) var handback: HandbackInfo?
  private var handbackStatus: (status: HoldStatus, at: Date)?
  /// The last speed button tap, for the Driving card.
  private(set) var speedTap: SpeedTap?
  private var lastCommandID: UInt32 = 0
  /// The last LAN retry button tap, for the Comma LAN card.
  private(set) var lanRetry: LanRetryTap?
  private var lastLanCommandID: UInt32 = 0
  /// "Switch to LAN" was tapped: listen on Ethernet alone until the comma is
  /// back over it, or `lanSwitchTimeout` passes.
  private(set) var switchingToLAN = false
  @ObservationIgnored private var lanSwitchTask: Task<Void, Never>?
  /// The comma redials a second after the phone closes, then allows 1 s a try.
  static let lanSwitchTimeout: Duration = .seconds(15)

  private(set) var lastFailure: String?
  let modelEvents: AsyncStream<ControlEvent>
  /// The profile the running server was started on.
  private(set) var profile = Processor.fallback
  /// Core ML operation placement from the loaded model's build sidecar.
  private(set) var placement: CoreMLPlacementSummary?
  /// A processor comparison runs each candidate in turn: while this is set
  /// the server runs it, whatever the setting says (`restart(on:)`).
  @ObservationIgnored private var profileOverride: OrtProfile?
  /// A model on its way to a server on its own profile (`followModel`).
  @ObservationIgnored private var following: String?

  /// How far back the dashboard's headline reaches.
  static let recentWindow: TimeInterval = 10

  let settings: PhoneSettings
  /// Where the cable is: the server dials the comma while the phone has an
  /// address on the comma's network.
  let network: NetworkInterfaces
  @ObservationIgnored private let modelEventsContinuation: AsyncStream<ControlEvent>.Continuation
  @ObservationIgnored private var embedded: EmbeddedServer?
  private var server: Server? { embedded?.server }
  @ObservationIgnored private var consumeTask: Task<Void, Never>?
  @ObservationIgnored private var recentTask: Task<Void, Never>?
  @ObservationIgnored private let log = Logger(subsystem: "io.zoompilot.jetlink", category: "app")

  /// What the in-process server logs, for a Logs view.
  let logs = LogBuffer()

  init(settings: PhoneSettings, network: NetworkInterfaces) {
    self.settings = settings
    self.network = network
    (modelEvents, modelEventsContinuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    let logs = self.logs
    let stream = LogStream(format: { PhoneServer.logLine($0, $1, $2) })
    Task {
      for await line in stream.lines {
        logs.append(line)
      }
    }
    watchNetworks()
  }

  nonisolated private static let clock = Date.ISO8601FormatStyle().time(includingFractionalSeconds: true)

  /// One line as the sink writes them: time, level, category, message.
  nonisolated static func logLine(_ level: Log.Level, _ category: String, _ message: String) -> String {
    "\(Date().formatted(clock)) \(level.rawValue.uppercased()) \(category): \(message)"
  }

  /// A line from the app itself, beside the server's, so a Logs view has
  /// the phone's story in one place.
  func note(_ level: Log.Level, _ message: String) {
    switch level {
    case .debug: log.debug("\(message, privacy: .public)")
    case .info: log.info("\(message, privacy: .public)")
    case .warning: log.warning("\(message, privacy: .public)")
    case .error: log.error("\(message, privacy: .public)")
    }
    logs.append(PhoneServer.logLine(level, "app", message))
  }

  // MARK: the cable

  /// Over the cable the comma listens and the phone dials.
  static let commaDial = DialTarget(host: NetworkInterfaces.commaAddress, port: Wire.defaultPort)

  /// What the connected comma's link is carried over: USB 3, USB 2 or TCP.
  var linkMedium: LinkMedium? { link.connectedMedium }

  /// The link as the phone names it: USB 3, Wi-Fi, Personal Hotspot or LAN,
  /// by the network the comma's connection came in on.
  var linkTitle: String? {
    linkMedium.map { $0.phoneTitle(local: link.local, interfaces: NetworkInterfaces.read().map { ($0.interface, $0.address) }) }
  }

  var canSwitchToLAN: Bool {
    !switchingToLAN && settings.listening && !paused && link.state == .connected
      && settings.phoneNetwork.offersLAN(linkTitle: linkTitle, ethernet: network.ethernet?.address)
  }

  /// Moves a Wi-Fi session to the cable: the listener narrows to Ethernet and
  /// the connection closes, so the comma dials its targets again, LAN first.
  /// The setting stays Auto; Wi-Fi opens again if the LAN dial does not come.
  func switchToLAN() {
    guard canSwitchToLAN, let server else { return }
    note(.info, "switching from Wi-Fi to LAN")
    switchingToLAN = true
    updateListener()
    server.reconnectComma()
    lanSwitchTask?.cancel()
    lanSwitchTask = Task { [weak self] in
      let clock = ContinuousClock()
      let deadline = clock.now + PhoneServer.lanSwitchTimeout
      var dropped = false
      while clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(500))
        guard let self, !Task.isCancelled else { return }
        // the Wi-Fi session counts as connected until it has gone
        if self.link.state != .connected { dropped = true }
        if dropped && self.linkTitle == "LAN" && self.link.state == .connected { break }
      }
      guard let self, !Task.isCancelled else { return }
      if self.linkTitle != "LAN" || self.link.state != .connected {
        self.note(.warning, "no connection over LAN; accepting Wi-Fi again")
      }
      self.switchingToLAN = false
      self.updateListener()
    }
  }

  /// Follow the selected address without replacing the engine or an active session.
  private func watchNetworks() {
    withObservationTracking {
      updateDial()
      updateListener()
    } onChange: { [weak self] in
      Task { @MainActor in self?.watchNetworks() }
    }
  }

  var selectedHost: String? {
    let ethernet = network.ethernet?.address
    let wifi = network.wifi?.address
    // Binding by IPv4 cannot distinguish two interfaces with the same address.
    if settings.phoneNetwork != .automatic, ethernet != nil, ethernet == wifi { return nil }
    if switchingToLAN, settings.phoneNetwork == .automatic, let ethernet { return ethernet }
    return settings.phoneNetwork.listenerHost(ethernet: ethernet, wifi: wifi)
  }

  var waitingNetworkDetail: String? {
    guard settings.listening, settings.phoneNetwork != .automatic, !paused, link.state != .connected else { return nil }
    if let lan = network.ethernet, lan.address == network.wifi?.address {
      return "Ethernet and Wi-Fi share an address. Change one network."
    }
    let lan = settings.phoneNetwork == .lan
    guard let host = selectedHost else {
      return lan ? "Waiting for Ethernet. Check the adapter, cable and IPv4 address." : "Waiting for Wi-Fi."
    }
    guard let port else { return "Opening the listener on \(host)…" }
    let name = lan ? "LAN" : "Wi-Fi"
    return "\(name) ready at \(host):\(port). Check that the comma dials this address."
  }

  private func updateListener() {
    let address = selectedHost
    guard settings.listening, !paused, let server else { return }
    do {
      try server.setListenerHost(address)
      port = server.port
    } catch {
      port = nil
      note(.warning, "Waiting for the selected network: \(error)")
    }
  }

  private func updateDial() {
    // stopped: the server keeps the model list and downloads, but never
    // reaches the comma
    let allowUSB = !settings.listening || settings.phoneNetwork == .automatic
    let target = !allowUSB || network.cable == nil || paused ? nil : PhoneServer.commaDial
    server?.setDial(target)
  }

  // MARK: lifecycle

  func start() {
    switch runState {
    case .stopped, .failed: break
    default: return
    }
    runState = .starting
    lastFailure = nil
    let profile = profileOverride ?? following.map(settings.profile(for:)) ?? wantedProfile
    self.profile = profile
    do {
      let root = try PhoneServer.prepareCacheDirectory()
      PhoneServer.sweepCacheOnce(root)
      let embedded = try EmbeddedServer(
        // The listener is for a comma on Wi-Fi and bench tools; over the cable the phone dials the comma.
        configuration: Server.Configuration(host: nil, port: settings.port, cacheRoot: root, preload: following == nil && !paused, listen: settings.listening && !paused, keepPlans: 2),
        backend: OrtBackend(
          profile: profile, preparer: ONNXPreparer(), keepAlive: settings.keepGPUAwake, keepCPUWarm: true),
        hooks: ServerHooks(
          // the app's own state (front/back, CarPlay, lock, keepalive, heat) for the comma's log
          telemetry: { AppTelemetry.shared.snapshot() },
          compressedFrames: settings.compressFrames, framesAheadOverWiFi: settings.framesAheadOverWiFi,
          // read at each hello, so a change applies at the comma's next connect
          pipeline: {
            PipelineMode.stored(
              mode: UserDefaults.standard.string(forKey: "pipelineMode"), toggle: UserDefaults.standard.object(forKey: "pipelined") as? Bool)
          },
          // likewise: over a LAN cable, compressed or plain frames
          compressOverLAN: { UserDefaults.standard.bool(forKey: "compressOverLAN") }))
      self.embedded = embedded
      consumeTask = Task { [weak self] in
        for await event in embedded.events {
          self?.apply(event)
        }
      }
      try embedded.start()
      let server = embedded.server
      port = server.port
      runState = .serving
      startRecentTicker()
      updateDial()
      updateListener()
      log.info("serving on \(profile.rawValue)\(server.port.map { ", port \($0)" } ?? ", not listening")")
    } catch {
      fail("Jetpilot could not start its server: \(error)")
    }
  }

  /// Stops serving. The engine stays loaded in the server until it is let
  /// go; `shutdown()` is for the app's end.
  func stop(reason: String = "stopped") {
    tearDown(release: false, reason: reason)
  }

  /// The app is terminating: stop, and release the engine with it.
  func shutdown(reason: String) {
    tearDown(release: true, reason: reason)
  }

  private func tearDown(release: Bool, reason: String) {
    if embedded != nil { note(.info, "the server stops: \(reason)") }
    recentTask?.cancel()
    recentTask = nil
    embedded?.stop(releasingEngine: release, reason: reason)
    consumeTask?.cancel()
    consumeTask = nil
    embedded = nil
    runState = .stopped
    resetLiveState()
  }

  /// A change of port, listening or compute device takes a new server; the engine is
  /// loaded again, or prepared again for a new device.
  /// Ends the comma's connection so it connects again and takes a changed
  /// setting (Pipelined) now. It drives on its own model for a few seconds.
  func reconnectComma() {
    server?.reconnectComma()
  }

  func restart() {
    stop(reason: "restarting")
    start()
  }

  /// The Stop switch: stop serving at once, even mid-drive. The comma sees the
  /// link go and hands back to its own model, as with a pulled cable.
  func pause() {
    guard !paused else { return }
    settings.stopped = true
    note(.info, "stopped by the user; the comma uses its own model until Start")
    restart()
  }

  func resume() {
    guard paused else { return }
    settings.stopped = false
    note(.info, "started by the user")
    restart()
  }

  /// The profile the setting asks for: Automatic's goes by the model the
  /// server loads at its start, the one it had loaded last.
  private var wantedProfile: OrtProfile {
    settings.profile(for: CacheLayout(root: PhoneSettings.cacheDirectory).lastLoaded()?.sha256)
  }

  /// A server on `profile` whatever the setting says, for a processor
  /// comparison; nil goes back to the setting, with no restart when the
  /// server is on its profile already.
  func restart(on profile: OrtProfile?) {
    profileOverride = profile
    if profile == nil, runState == .serving, self.profile == wantedProfile { return }
    restart()
  }

  /// iOS takes a suspended app's listening socket; listen again on the way back.
  /// Always, not only when the server has noticed: iOS can leave the socket
  /// defunct with no error for `poll` to report, so `isListening` still says yes
  /// while every connect is refused. A fresh socket costs nothing, and the
  /// session being served, if any, is on a socket of its own.
  func becameActive() {
    guard runState == .serving, let server, settings.listening, !paused else { return }
    do {
      try server.reopenListener()
      log.info("listening again after the app was suspended")
    } catch {
      note(.warning, "Waiting to reopen the listener: \(error)")
    }
  }

  /// The card on Status says it failed; the reason is in Logs.
  private func fail(_ detail: String) {
    note(.error, detail)
    lastFailure = detail
    runState = .failed(detail)
    embedded?.stop(releasingEngine: false, reason: "failed: \(detail)")
    embedded = nil
    resetLiveState()
  }

  /// Once a launch, before the first build or load: what a build or load
  /// killed midway left (an app update, a crash, the app swiped away while
  /// preparing a model), gigabytes that would otherwise stay
  /// (CacheLayout.sweepAtLaunch). A later start may follow a stop whose build
  /// is still finishing, so only the first.
  private static var sweptCache = false
  private static func sweepCacheOnce(_ root: URL) {
    guard !sweptCache else { return }
    sweptCache = true
    let freed = CacheLayout(root: root).sweepAtLaunch()
    if freed > 0 {
      Logger(subsystem: "io.zoompilot.jetlink", category: "cache").notice("freed \(freed / 1_000_000) MB a killed build left")
    }
  }

  private static func prepareCacheDirectory() throws -> URL {
    var root = PhoneSettings.cacheDirectory
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    // Gigabytes of models and engines have no place in an iCloud backup.
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? root.setResourceValues(values)
    return root
  }

  @ObservationIgnored private var replyCursor = 0

  /// The reply times, in µs, of the frames served since the last call: each
  /// frame once, for the trip being recorded.
  func takeReplies() -> [UInt32] {
    guard let server else { return [] }
    let taken = server.replies(after: replyCursor)
    replyCursor = taken.next
    return taken.us
  }

  /// The last second's mean frame stages, in the order `TripRecord.stageNames` names them.
  func lastSecondStages() -> [Float]? {
    guard let stages = server?.recentStats(window: 1)?.frameStagesMs else { return nil }
    return [stages.pieces, stages.vision, stages.request, stages.lock, stages.model, stages.send].map { Float($0) }
  }

  private func startRecentTicker() {
    recentTask?.cancel()
    recentTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, let server = self.server else { return }
        // A DHCP change on a local-only adapter may leave the old socket open.
        if self.settings.listening && !self.paused &&
          (!server.isListening || (self.settings.phoneNetwork != .automatic && self.link.state != .connected)) {
          self.network.refresh()
          self.updateListener()
        }
        if self.settings.phoneNetwork == .automatic && self.link.state == .connected && self.linkTitle != "LAN" {
          self.network.refresh()
        }
        self.recent = self.link.state == .connected ? server.recentStats(window: PhoneServer.recentWindow) : nil
        self.hold = self.link.state == .connected ? server.holdStatus() : nil
        if var tap = self.speedTap {
          tap.observe(self.hold?.command)
          if tap != self.speedTap { self.speedTap = tap }
        }
        if var retry = self.lanRetry {
          retry.observe(self.hold?.command)
          if self.hold?.lan?.ethernetMbps == 1000 {
            self.lanRetry = nil
          } else if retry != self.lanRetry {
            self.lanRetry = retry
          }
        }
        if self.link.state == .connected, let last = server.lastHoldStatus() {
          // a status without the counts (car state only) keeps the last that had them
          if HandbackInfo(last.status) != nil {
            self.handbackStatus = (last.status, Date.now.addingTimeInterval(-last.ageS))
          }
          self.handback = self.handbackStatus.flatMap { HandbackInfo($0.status, ageS: Date.now.timeIntervalSince($0.at)) }
        } else {
          self.handback = nil
          self.handbackStatus = nil
        }
      }
    }
  }

  /// Asks the comma once for a cruise set speed. Ids keep rising across
  /// launches (seconds since 2026 or one more than the last), so the comma,
  /// which takes only the newest, never drops a tap after a restart.
  func setSpeed(_ kph: Int) {
    let floor = UInt32(max(0, Date.now.timeIntervalSince1970 - 1_767_225_600))
    lastCommandID = max(lastCommandID &+ 1, floor)
    let command = CarCommand(id: lastCommandID, kph: kph)
    let sent = server?.send(command) ?? false
    speedTap = SpeedTap(command: command, at: .now, sent: sent)
  }

  /// Asks the comma to restart Ethernet autonegotiation while the car is
  /// parked. The link drops for a few seconds; the adapter's new rate arrives
  /// in the next HOLD_STATUS.
  func retryLAN() {
    let floor = UInt32(max(0, Date.now.timeIntervalSince1970 - 1_767_225_600)) | LanRetryCommand.idBase
    lastLanCommandID = max(lastLanCommandID &+ 1, floor)
    let command = LanRetryCommand(id: lastLanCommandID)
    let sent = server?.send(command) ?? false
    lanRetry = LanRetryTap(command: command, at: .now, sent: sent)
    note(.info, sent ? "asking the comma to retry its LAN link at 1000 Mbps" : "LAN retry not sent: no comma")
  }

  // MARK: ServerControlling

  func send(_ command: ControlCommand) async throws -> ReplyEvent {
    guard let embedded else { throw ServerUnavailable() }
    return await embedded.handle(command)
  }

  /// The loaded engine's outputs on the comparison's fixed frames.
  func probe() async throws -> ProbeCapture {
    guard let host = server?.host else { throw ServerUnavailable() }
    return try await Task.detached { try host.probe() }.value
  }

  func startIfNeeded() async throws {
    if runState != .serving {
      start()
    }
    if case .failed(let detail) = runState {
      throw ServerUnavailable(detail: detail)
    }
  }

  struct ServerUnavailable: LocalizedError {
    var detail = "The server is not running."
    var errorDescription: String? { detail }
  }

  // MARK: events

  func apply(_ event: ControlEvent) {
    if !state.apply(event) {
      modelEventsContinuation.yield(event)
    }
    if case .link(let value) = event, value.isDrive, let local = value.local {
      network.rememberLAN(local)
    }
    if case .link(let value) = event, value.state != .connected {
      recent = nil
      hold = nil
      speedTap = nil
      lanRetry = nil
    }
    if case .engine(let value) = event {
      if value.state == .ready, let sha256 = value.sha256 {
        refreshPlacement(sha256: sha256)
      } else {
        placement = nil
      }
      if let sha256 = value.sha256 {
        followModel(sha256)
      }
    }
  }

  private func refreshPlacement(sha256: String) {
    guard let entry = try? server?.cache.entry(sha256),
      let data = try? Data(contentsOf: entry.metaPath),
      let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let entries = meta["placement"] as? [[String: Any]], !entries.isEmpty
    else {
      placement = nil
      return
    }
    var operations = 0
    var neuralEngine = 0
    var gpu = 0
    var cpu = 0
    var refused: [String: Int] = [:]
    for item in entries {
      operations += (item["operations"] as? NSNumber)?.intValue ?? 0
      neuralEngine += (item["neural_engine"] as? NSNumber)?.intValue ?? 0
      gpu += (item["gpu"] as? NSNumber)?.intValue ?? 0
      cpu += (item["cpu"] as? NSNumber)?.intValue ?? 0
      if let map = item["refused"] as? [String: NSNumber] {
        for (op, count) in map {
          refused[op, default: 0] += count.intValue
        }
      }
    }
    placement =
      operations > 0
      ? CoreMLPlacementSummary(operations: operations, neuralEngine: neuralEngine, gpu: gpu, cpu: cpu, refused: refused)
      : nil
  }

  /// Automatic runs each model on what a comparison picked for it, and a
  /// server runs one profile: a model with another pick takes a server on
  /// that profile, which is asked for the model in place of the one it
  /// would load at its start.
  private func followModel(_ sha256: String) {
    if following == sha256 {
      following = nil
    }
    guard following == nil, profileOverride == nil, runState == .serving else { return }
    let wanted = settings.profile(for: sha256)
    guard wanted != profile else { return }
    note(.info, "this model runs on \(wanted.rawValue) here; restarting the server from \(profile.rawValue)")
    following = sha256
    restart()
    Task {
      let reply = try? await send(.prepare(sha256: sha256, frameSkip: ModelStore.defaultFrameSkip))
      if reply?.ok != true, following == sha256 {
        following = nil
      }
    }
  }

  private func resetLiveState() {
    state.serverStopped()
    recent = nil
    hold = nil
    speedTap = nil
    lanRetry = nil
    handback = nil
    handbackStatus = nil
    port = nil
    placement = nil
  }
}
