import ActivityKit
import Foundation
import JetlinkKit
import JetlinkORT
import JetlinkUI
import Observation
import UIKit

/// The composition root. One of these exists for the life of the app.
@MainActor
@Observable
final class AppModel {
  /// The one model, shared by the iPhone's window and the CarPlay screen.
  static let shared = AppModel()

  let settings: PhoneSettings
  let server: PhoneServer
  let models: ModelStore
  let comparison: ProcessorComparison
  let device: DeviceMonitor
  let network: NetworkInterfaces
  let localNetwork: LocalNetworkAccess
  /// The trips kept on the phone, and the one being recorded.
  let trips: TripStore
  @ObservationIgnored private let recorder: TripRecorder
  @ObservationIgnored private var lastPrune = Date.distantPast
  /// Whether the scene is in front. A suspended app serves nothing, so the
  /// Status tab says so as soon as the scene is not active.
  var sceneActive = true
  /// Whether the scene has moved into the background. Transient `.inactive` states
  /// (notification banners, Control Center, modals) keep the idle timer disabled.
  var sceneInBackground = false {
    didSet { if sceneInBackground != oldValue { noteWhere() } }
  }
  /// Pure-black OLED overlay while driving to minimize display power and heat.
  var drivingMode = false {
    didSet {
      // Closed by hand: not out for the rest of the drive, as before, which
      // read as Auto Dim failing; it dims again after the delay with no touch.
      if !drivingMode {
        autoDimmed = false
        lastTouch = .now
      }
      syncDimmingState(forceIdleRefresh: drivingMode)
      if drivingMode != oldValue { noteWhere() }
    }
  }

  /// Where the app runs, in the log as it changes, while serving: in front,
  /// in Driving Mode or behind (locked or another app). The comma's held
  /// frames line up with these by time.
  private func noteWhere() {
    guard server.runState == .serving else { return }
    let place = sceneInBackground ? "in the background (locked or behind another app)"
      : drivingMode ? "in front, Driving Mode" : "in front"
    server.note(.info, "Jetpilot now runs \(place)")
  }
  /// Pure-black OLED overlay while a benchmark is running.
  var benchmarkDimmed = false {
    didSet { syncDimmingState(forceIdleRefresh: benchmarkDimmed) }
  }
  var isScreenDimmed: Bool { drivingMode || benchmarkDimmed }
  var shouldKeepScreenAwake: Bool {
    let benchmarkRunning = server.state.benchmark.map { !$0.isFinished } ?? false
    return drivingMode
      || benchmarkDimmed
      || benchmarkRunning
      || comparison.running
      || (settings.keepScreenOn && server.runState == .serving && !server.paused)
  }
  @ObservationIgnored private var launched = false
  /// Auto Driving Mode: when frames started and stopped flowing, whether it is
  /// on by itself, and whether the driver closed it during this drive.
  @ObservationIgnored private var framesSince: Date?
  @ObservationIgnored private var noFramesSince: Date?
  @ObservationIgnored private var autoDimmed = false
  /// The last touch anywhere in the app (TouchObserver): Auto Dim waits its
  /// delay from the later of this and the first frame, as a screen timeout.
  @ObservationIgnored private var lastTouch = Date.distantPast
  static let autoUndimAfter: TimeInterval = 15
  static let frameGapGrace: TimeInterval = 3

  /// A touch anywhere: Auto Dim counts its delay again from here.
  func noteTouch() {
    lastTouch = .now
  }
  @ObservationIgnored let background = BackgroundRunner()
  @ObservationIgnored private let activity = LiveActivityController()
  @ObservationIgnored private let notice = BackgroundNotice()
  @ObservationIgnored private var tickTask: Task<Void, Never>?
  /// Running in the background now, so leaving the screen keeps the model.
  private(set) var backgroundReady = false

  init() {
    let settings = PhoneSettings()
    let network = NetworkInterfaces()
    let server = PhoneServer(settings: settings, network: network)
    self.settings = settings
    self.server = server
    self.models = ModelStore(server: server)
    self.comparison = ProcessorComparison(server: server, settings: settings)
    self.device = DeviceMonitor()
    self.network = network
    self.localNetwork = LocalNetworkAccess()
    let trips = TripStore()
    self.trips = trips
    self.recorder = TripRecorder(store: trips)
    device.warn = { [weak server] in server?.note(.warning, $0) }
    background.note = { [weak server] in server?.note(.warning, $0) }
  }

  /// The server starts with the app: it has nothing else to do,
  /// and a comma may already be asking.
  func launch() {
    guard !launched else { return }
    launched = true
    // every launch begins started, ready for the comma: Stop is for this run only
    settings.stopped = false
    server.start()
    updateIdleTimer(forceRefresh: true)
    localNetwork.check()
    // a launch for screenshots (`-tab`, RootView.initialTab) asks nothing over them
    if UserDefaults.standard.string(forKey: "tab") == nil { notice.askIfNeeded() }
    models.refreshCatalog()
    LiveActivityController.trace("launch: \(Activity<JetlinkActivityAttributes>.activities.count) activities left")
    LiveActivityController.endStale()
    sync()
    tickTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        self?.sync()
      }
    }
  }

  // Hardware class only, never a device identifier. Keep the profile local.
  private static let hardware: String = {
    var system = utsname()
    uname(&system)
    return withUnsafeBytes(of: system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }()

  private func warmProfile(_ hold: HoldStatus?) -> String? {
    guard CPUKeepWarm.mode == .auto, let model = server.engine.sha256, !model.isEmpty,
          let ahead = hold?.lan?.ahead else { return nil }
    return "cpuWarm.v4.\(Self.hardware).\(model).\(server.profile.rawValue).\(ahead)"
  }

  /// The background runner and the Live Activity follow the server and the
  /// settings; called each second and when the scene changes.
  func sync() {
    // stopped, the server runs for the model list only: nothing to keep alive
    let serving = server.runState == .serving && !server.paused
    // Behind another app the busy core slows the frame instead (CPUKeepWarm.paused).
    CPUKeepWarm.paused = !sceneActive
    // Auto and Back off when hot read the same work times the warmer records;
    // thermal is cheap to read here and changes without a reconfiguration.
    let intervalPlan = CPUKeepWarm.plan
    let hold = server.hold.flatMap { $0.hasMargin ? $0 : nil }
    let budget = CPUFrameBudget(marginMs: hold?.marginMs, fallbackNear: hold?.fallbackNear ?? false)
    let key = warmProfile(hold)
    let defaults = UserDefaults.standard
    let hint = key.flatMap { defaults.object(forKey: $0) as? Int }
    let chargingLow = device.health.power == .charging && (device.health.batteryLevel ?? 1) < 0.8
    let learned = CPUKeepWarm.observe(thermal: CPUKeepWarmThermal(ProcessInfo.processInfo.thermalState),
                                      budget: budget, fresh: hold?.freshPct, ahead: hold?.lan?.ahead ?? false,
                                      hint: hint, profile: key)
    if let key, let learned, learned != hint {
      if learned > 0 { defaults.set(learned, forKey: key) }
      else if hint != nil { defaults.removeObject(forKey: key) }
    }
    // starts only in front; once running it keeps going in the background
    if settings.runInBackground && serving {
      if sceneActive { background.want(true) }
    } else {
      background.want(false)
    }
    backgroundReady = background.running
    power.sample(stats: server.recent)
    AppTelemetry.shared.refresh(linkTitle: server.linkTitle, cpuWarm: !CPUKeepWarm.paused, power: power.info.telemetry)
    let state = status
    let driving: Bool
    if case .budget = state.hero, state.link.state == .connected { driving = serving } else { driving = false }
    let slow = lowHeadroomBehind(state, driving: driving)
    activity.update(enabled: settings.liveActivity, serving: serving, inFront: sceneActive, slowBehind: slow && driving, state: state)
    notice.update(inFront: !sceneInBackground, slow: slow, detail: Self.noticeDetail(state))
    recordTrip(state, intervalPlan: intervalPlan, budget: budget, hint: hint, chargingLow: chargingLow)
    autoDrivingMode(state)
  }

  /// In the background iOS runs the model and the radio slower, by how much
  /// depends on the phone and the link. The warning is for when that leaves
  /// the Status screen's Headroom (the comma's 50 ms less the last ten
  /// seconds' P99 serving time) under 5 ms for a few seconds: above 60 km/h
  /// the comma falls back to its own model on late frames. It holds until
  /// the Headroom is back over 5 ms for as long, or Jetpilot comes to the
  /// front, so one dip is one notice; a phone with room is left alone.
  private func lowHeadroomBehind(_ state: StatusState, driving: Bool, now: Date = .now) -> Bool {
    guard sceneInBackground else {
      lowSince = nil
      roomySince = nil
      lowHeadroom = false
      return false
    }
    // frames stopped: nothing to judge, and no recovery either
    guard driving, let recent = state.recent else {
      lowSince = nil
      roomySince = nil
      return lowHeadroom
    }
    // the comma's own numbers when it sends them; the phone's estimate otherwise
    // the comma's own numbers only; with none, nothing to judge
    guard let hold = state.hold else { return lowHeadroom }
    _ = recent
    let low = hold.atRisk
    if low {
      roomySince = nil
      if lowSince == nil { lowSince = now }
      if let since = lowSince, now.timeIntervalSince(since) >= Self.lowHeadroomFor { lowHeadroom = true }
    } else {
      lowSince = nil
      if roomySince == nil { roomySince = now }
      if let since = roomySince, now.timeIntervalSince(since) >= Self.lowHeadroomFor { lowHeadroom = false }
    }
    return lowHeadroom
  }

  static let lowHeadroomMs = 5.0

  /// The notice's numbers: the comma's margin and held counts.
  static func noticeDetail(_ state: StatusState) -> String? {
    if let hold = state.hold {
      let margin = hold.marginMs >= 0 ? "Comma margin \(FrameBudgetView.ms(hold.marginMs))" : "Comma \(FrameBudgetView.ms(-hold.marginMs)) over its hold mark"
      return "\(margin); \(hold.fallbackText)."
    }
    return nil
  }
  static let lowHeadroomFor: TimeInterval = 3
  @ObservationIgnored private var lowHeadroom = false
  @ObservationIgnored private let power = PowerMonitor()
  /// The last status with a margin, and when: kept across a car-only one.
  @ObservationIgnored private var lastMargin: (hold: HoldStatus, at: TimeInterval)?
  static let marginHoldS: TimeInterval = 5
  @ObservationIgnored private var lowSince: Date?
  @ObservationIgnored private var roomySince: Date?

  /// The comma sends frames only while it drives on the big model, which it
  /// switches to when cruise is engaged: the Auto Dim delay (10 to 60 s) of steady frames turns
  /// Driving Mode on, fifteen without turn it off again (only if it turned
  /// itself on). Short bursts while parked stay under the delay. No comma on the link, no frames: never on by itself.
  private func autoDrivingMode(_ state: StatusState, now: Date = Date()) {
    let driving: Bool
    // frames from a comma on the link now: not before it connects
    if case .budget = state.hero, state.link.state == .connected { driving = true } else { driving = false }
    if driving {
      noFramesSince = nil
      if framesSince == nil { framesSince = now }
    } else {
      if noFramesSince == nil { noFramesSince = now }
      // a second or two without stats (a reconnect, the stats ticker) does not
      // start the count again; a real stop does
      if let since = noFramesSince, now.timeIntervalSince(since) >= Self.frameGapGrace { framesSince = nil }
    }
    guard settings.autoDrivingMode else { return }
    if driving, sceneActive, !drivingMode, !isScreenDimmed,
      let since = framesSince,
      now.timeIntervalSince(max(since, lastTouch)) >= TimeInterval(settings.autoDimSeconds)
    {
      drivingMode = true
      autoDimmed = true
    }
    if !driving, let since = noFramesSince, now.timeIntervalSince(since) >= Self.autoUndimAfter {
      if autoDimmed {
        autoDimmed = false
        drivingMode = false
      }
    }
  }

  func shutdown(reason: String) {
    recorder.finish()
    tickTask?.cancel()
    activity.endBeforeExit()
    background.want(false)
    server.shutdown(reason: reason)
  }

  /// A row a second of the trip being recorded, and the ten-day clean-up.
  private func recordTrip(_ state: StatusState, intervalPlan: CPUKeepWarmPlan, budget: CPUFrameBudget,
                          hint: Int?, chargingLow: Bool) {
    recorder.tick {
      let health = state.health
      let thermal: UInt8 =
        switch health.thermal {
        case .nominal: 0
        case .fair: 1
        case .serious: 2
        case .critical: 3
        }
      let replies = server.takeReplies()
      var diagnostics = TripDiagnostics(status: server.hold)
      if !replies.isEmpty {
        let info = power.info
        diagnostics.mode = info.cpuWarmMode?.title
        diagnostics.plan = info.cpuWarmPlan?.effectiveMode
        diagnostics.paused = !sceneActive
        diagnostics.backoff = info.cpuBackedOff
        if info.cpuWarmPlan?.usesLead == true && sceneActive {
          diagnostics.leadSet = info.cpuLeadSetMs
          diagnostics.leadActual = info.cpuLeadActualMs
        }
        diagnostics.appCPU = info.appCPU
        diagnostics.warmCPU = info.warmCPU
        diagnostics.engineBusy = info.engineBusy
        diagnostics.modelP50 = info.modelP50Ms
        diagnostics.modelP90 = info.modelP90Ms
        let run = CPUKeepWarm.modelRun
        let baseline = CPUKeepWarm.fullBaseline
        diagnostics.modelP99 = run?.p99Ms
        diagnostics.modelSamples = run?.samples
        diagnostics.modelOver50 = run?.over50
        diagnostics.fullP90 = baseline?.p90Ms
        diagnostics.fullP99 = baseline?.p99Ms
        diagnostics.cpuBudget = budget.rawValue
        diagnostics.autoHint = hint
        diagnostics.chargingLow = chargingLow
        diagnostics.replyLimit = state.holdMs
        diagnostics.intervalPlan = intervalPlan.effectiveMode
        diagnostics.intervalLead = intervalPlan.usesLead ? intervalPlan.leadSetMs : nil
        diagnostics.brightness = info.brightness
        diagnostics.lowPower = info.lowPower
        diagnostics.profile = server.profile.rawValue
        diagnostics.build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init)
        diagnostics.placement = state.placement?.summaryText
      }
      return TripRecorder.Sample(
        replyUs: replies, stages: server.lastSecondStages(), background: sceneInBackground,
        connected: state.link.state == .connected, battery: health.batteryLevel.map(Float.init), thermal: thermal,
        charging: health.power == .charging || health.power == .full, link: state.linkTitle, model: state.modelName,
        holdMs: state.holdMs, diagnostics: diagnostics, handback: server.handback)
    }
    if settings.keepTripsTenDays, Date.now.timeIntervalSince(lastPrune) > 3_600 {
      lastPrune = .now
      trips.prune()
    }
  }

  private func syncDimmingState(forceIdleRefresh: Bool) {
    device.pauseMemoryPolling = isScreenDimmed
    updateIdleTimer(forceRefresh: forceIdleRefresh)
  }

  /// Keeps the screen awake while Driving Mode, Benchmark dimming, an active
  /// benchmark/comparison, or serving with Keep Screen On is active in the foreground.
  func updateIdleTimer(forceRefresh: Bool = false) {
    let shouldDisable = shouldKeepScreenAwake && !sceneInBackground
    if shouldDisable {
      if forceRefresh && UIApplication.shared.isIdleTimerDisabled {
        UIApplication.shared.isIdleTimerDisabled = false
      }
      UIApplication.shared.isIdleTimerDisabled = true
    } else {
      UIApplication.shared.isIdleTimerDisabled = false
    }
  }

  /// Everything the Status tab draws, from the stores.
  var status: StatusState {
    var state = StatusState()
    state.runState = server.runState
    state.paused = server.paused
    state.link = server.link
    state.engine = server.engine
    state.modelName = modelName(server.engine.sha256)
    state.recent = server.recent
    // a status with no margin (the comma's own model driving) is the car's
    // state only: the last margin stands for a few seconds across one, so the
    // card does not flick between the margin and nothing
    let now = ProcessInfo.processInfo.systemUptime
    if let hold = server.hold, hold.hasMargin {
      lastMargin = (hold, now)
      state.hold = hold
    } else if server.hold != nil, let last = lastMargin, now - last.at <= Self.marginHoldS {
      state.hold = last.hold
    } else {
      state.hold = nil
    }
    state.handback = server.handback
    state.power = power.info
    if server.link.state == .connected {
      state.drive = DriveState(hold: server.hold, tap: server.speedTap)
    }
    state.lanRetry = server.lanRetry
    state.pipelined = settings.pipelineMode.assumedPipelined
    state.history = server.state.statsHistory
    state.cableAddress = network.cable?.address
    state.waitingNetworkDetail = server.waitingNetworkDetail
    state.linkMedium = server.linkMedium
    state.linkTitle = server.linkTitle
    state.canSwitchToLAN = server.canSwitchToLAN
    state.switchingToLAN = server.switchingToLAN
    // The comma reports its adapter speed. Only label the phone's own LAN session with it.
    if state.linkTitle == "LAN" && state.link.state == .connected {
      state.ethernetMbps = server.hold?.lan?.ethernetMbps
    }
    state.health = device.health
    state.deviceName = ThisDevice.name
    state.needsForeground = !sceneActive && server.runState == .serving && !server.paused && !backgroundReady
    let shortfall = models.runningShortfall
    state.slowWarning = server.recent.flatMap { SlowFrames.warning(meanMs: $0.servedMs.mean, frames: $0.frames, storage: shortfall) }
    // the slow frames' banner says it already
    state.storageWarning = state.slowWarning == nil ? shortfall?.message : nil
    state.defaultModel = models.rows.first { $0.isDefault }
    state.hasPreparedModel = !(models.inventory?.artifacts.filter(\.current).isEmpty ?? true)
    state.catalogUnavailable = models.catalog?.error != nil && (models.catalog?.models.isEmpty ?? true)
    state.localNetworkDenied = localNetwork.state == .denied
    state.placement = server.placement
    return state
  }

  /// The list failed to load and nothing is cached: try again when the
  /// network changes or the app comes back, rather than leave it empty.
  func retryCatalogIfEmpty() {
    guard let catalog = models.catalog, catalog.error != nil, catalog.models.isEmpty else { return }
    models.refreshCatalog()
  }

  func modelName(_ sha256: String?) -> String? {
    guard let row = models.row(for: sha256) else { return nil }
    // A model the comma sent that no catalog names has only its hash.
    return row.isOrphan ? "Uploaded Model" : row.displayName
  }
}
