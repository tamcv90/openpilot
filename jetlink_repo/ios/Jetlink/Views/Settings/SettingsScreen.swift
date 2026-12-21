import JetlinkKit
import JetlinkORT
import JetlinkUI
import SwiftUI

/// Connection, performance, display, storage, help and versions, as a native form.
struct SettingsScreen: View {
  @Environment(AppModel.self) private var app
  @State private var portText = ""
  @State private var versionTaps = 0
  /// The Pipelined setting as the connected comma took it, once changed since.
  @State private var pipelineAtConnect: PipelineMode?
  @State private var confirmReconnect = false
  @State private var path: [Destination] = SettingsScreen.initialPath

  enum Destination: Hashable {
    case logs, connect
  }

  /// `-tab logs` or `-tab connect` opens Settings with that screen pushed,
  /// for screenshots.
  static var initialPath: [Destination] {
    switch UserDefaults.standard.string(forKey: "tab") {
    case "logs": [.logs]
    case "connect": [.connect]
    default: []
    }
  }

  var body: some View {
    @Bindable var settings = app.settings
    NavigationStack(path: $path) {
      Form {
        connection
        Section {
          Picker("Processor", selection: $settings.device) {
            Text(Processor.automatic.title).tag(Processor.automatic)
            Text(Processor.aneBoth.title).tag(Processor.aneBoth)
            Text(Processor.ane.title).tag(Processor.ane)
            Text(Processor.coreml.title).tag(Processor.coreml)
            #if targetEnvironment(simulator)
              // The simulator has no Neural Engine and runs CoreML on the CPU anyway.
              Text(Processor.cpu.title).tag(Processor.cpu)
            #endif
          }
          .disabled(app.comparison.running)
          if settings.device == .automatic {
            LabeledContent("Running On", value: app.server.profile.title)
          }
          Picker("CPU Keep-Warm", selection: $settings.cpuKeepWarmMode) {
            ForEach(CPUKeepWarmMode.allCases, id: \.self) { Text($0.title).tag($0) }
          }
          if settings.cpuKeepWarmMode == .beforeFrame {
            Picker("Lead", selection: $settings.cpuKeepWarmLeadMs) {
              ForEach(PhoneSettings.cpuKeepWarmLeads, id: \.self) { Text("\(Int($0)) ms").tag($0) }
            }
          }
          if settings.cpuKeepWarmMode != .auto {
            Toggle("Back off when hot", isOn: $settings.cpuKeepWarmBackOffWhenHot)
          }
          Toggle("Keep GPU Awake", isOn: $settings.keepGPUAwake)
        } header: {
          Text("Performance")
        } footer: {
          Text(
            "Automatic uses Neural Engine Only, the coolest, unless Compare Processors on the Benchmark tab finds another best for a model. It runs in lower precision, and Compare Processors checks a model's outputs on it. Changing the processor prepares models again. "
              + "Auto V4 uses the least warming that keeps the comma fed: with frames sent ahead it starts 10 ms before the next frame and goes down to 5 ms while frames arrive in time, and back up when they do not; without, it stays at 15 ms or more. Critical temperature stops it. Full warms between frames. Before frame wakes shortly before the predicted frame. Off disables warming."
          )
        }
        Section {
          Toggle("Run in Background", isOn: $settings.runInBackground)
          Toggle("Live Activity", isOn: $settings.liveActivity)
          Toggle("Keep Screen On", isOn: $settings.keepScreenOn)
          Toggle("Auto Dim", isOn: $settings.autoDrivingMode)
          if settings.autoDrivingMode {
            Picker("Dim After", selection: $settings.autoDimSeconds) {
              ForEach(PhoneSettings.autoDimChoices, id: \.self) { Text("\($0) s").tag($0) }
            }
          }
        } header: {
          Text("While Driving")
        } footer: {
          Text(
            settings.runInBackground
              ? "Jetpilot keeps the big model running while Maps or another app is in front, or the phone is locked. It stays awake by playing silence, mixed with Maps' voice and your music. The Live Activity shows the model and its frame time on the Lock Screen and in the Dynamic Island."
              : "Jetpilot has to stay open while you drive.")
            + Text(
              settings.autoDrivingMode
                ? "\n\nAuto Dim turns the screen dark only once a comma is connected and has sent frames for \(settings.autoDimSeconds) s; never before the comma connects. A tap anywhere lights it again, and it lights by itself 15 s after the frames stop."
                : "")
        }
        storage
        tripHistory
        help
        wiFi
        about
      }
      .readableWidth()
      .navigationTitle("Settings")
      .navigationDestination(for: Destination.self) { destination in
        switch destination {
        case .logs: LogsScreen()
        case .connect: ConnectHelpScreen()
        }
      }
      .onAppear { portText = String(settings.port) }
      .onChange(of: settings.device) { app.server.restart() }
      .onChange(of: settings.keepGPUAwake) { app.server.restart() }
      .onChange(of: settings.listening) { app.server.restart() }
      .onChange(of: settings.compressFrames) { app.server.restart() }
      .onChange(of: settings.framesAheadOverWiFi) { app.server.restart() }
      .sensoryFeedback(.success, trigger: settings.developer)
    }
  }

  // MARK: connection

  private var connection: some View {
    @Bindable var settings = app.settings
    let pending = pipelineAtConnect.map { $0 != settings.pipelineMode } ?? false
    return Section {
      LabeledContent("Link", value: app.server.linkTitle ?? (app.network.cable == nil ? "Not Connected" : "Connecting"))
      Picker("Pipelined", selection: $settings.pipelineMode) {
        ForEach(PipelineMode.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      if pending && app.server.link.state == .connected {
        LabeledContent("Applies at next connect") {
          Button("Reconnect Now") { confirmReconnect = true }
        }
      }
    } header: {
      Text("Connection")
    } footer: {
      Text(
        "Pipelined: the comma uses the previous frame's answer, 50 ms older; the hold is 80 ms instead of 46, so a slow or backgrounded phone keeps the big model. Auto starts pipelined and uses each frame's own answer while the phone keeps up. The comma takes it when it connects."
      )
    }
    .onChange(of: settings.pipelineMode) { old, _ in
      if pipelineAtConnect == nil { pipelineAtConnect = old }
    }
    .onChange(of: app.server.link.state) { _, state in
      // a new connection said hello with the setting as it is now
      if state == .connected { pipelineAtConnect = nil }
    }
    .confirmationDialog("Reconnect the comma now?", isPresented: $confirmReconnect, titleVisibility: .visible) {
      Button("Reconnect Now") {
        pipelineAtConnect = nil
        app.server.reconnectComma()
      }
    } message: {
      Text("The comma drives on its own model for a few seconds while it connects again.")
    }
  }

  // MARK: Network

  /// Connect over Network, and the port a comma on Wi-Fi, the hotspot or a
  /// LAN cable, or bench tools on a Mac, reach the phone on. Driving over the
  /// USB cable never uses it: the phone dials the comma. Always shown: commas
  /// on the phone's hotspot or a LAN adapter need it. The settings keep their
  /// Wi-Fi names (overWiFi, framesAheadOverWiFi) so nothing set is lost.
  private var wiFi: some View {
    @Bindable var settings = app.settings
    return Section {
      Toggle("Connect over Network", isOn: $settings.overWiFi)
      if settings.overWiFi {
        Picker("Incoming Network", selection: $settings.phoneNetwork) {
          Text("Auto").tag(PhoneNetwork.automatic)
          Text("LAN Only").tag(PhoneNetwork.lan)
          Text("Wi-Fi Only").tag(PhoneNetwork.wifi)
        }
        .disabled(app.server.link.state == .connected)
        if app.server.link.state == .connected {
          Text("Stop Jetpilot while parked to change networks.").font(.footnote)
        }
        if settings.phoneNetwork != .automatic {
          if let lan = app.network.ethernet, lan.address == app.network.wifi?.address {
            Label("Ethernet and Wi-Fi have the same address. Change one network.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange)
          } else if let host = app.server.selectedHost {
            LabeledContent("Selected Address", value: host)
          } else {
            Label(settings.phoneNetwork == .lan ? "Waiting for Ethernet" : "Waiting for Wi-Fi", systemImage: "clock")
              .foregroundStyle(.orange)
          }
          Text("No automatic fallback. The comma must dial the selected address.").font(.footnote)
        }
        wiFiDetails
      }
      Toggle("Compress Frames", isOn: $settings.compressFrames)
      Toggle("Compress Frames over LAN", isOn: $settings.compressOverLAN)
        .disabled(!settings.compressFrames)
      Toggle("Send Frames Ahead over Wi-Fi", isOn: $settings.framesAheadOverWiFi)
        .disabled(!settings.compressFrames)
      Toggle("Time Frame Arrival", isOn: $settings.watchArrival)
    } header: {
      Text("Network")
    } footer: {
      Text(
        "Auto accepts connections on all networks. LAN Only keeps Jetpilot on Ethernet while other apps use Wi-Fi. Wi-Fi Only accepts connections on the Wi-Fi network this phone joined. With Personal Hotspot turn Maximize Compatibility off; the comma dials port 5599. Driving over the USB cable does not need it. Compress Frames has a comma that can send each frame in about 40% of the bytes, for a few milliseconds of its CPU; off, nothing is compressed anywhere. "
          + "LAN uses plain frames unless Compress Frames over LAN is on. Updated commas negotiate early frames over TCP independently of Wi-Fi settings when connecting. "
          + "Send Frames Ahead over Wi-Fi (test) has the comma send each frame as soon as it is warped, so the phone starts on it "
          + "before the request comes; a frame lost on the way is held. Needs Compress Frames. "
          + "Time Frame Arrival (test) polls the link every 0.5 ms while a frame sent ahead is worked on, to time the request's wait; off for a comparison."
      )
    }
  }

  @ViewBuilder
  private var wiFiDetails: some View {
    LabeledContent("Port") {
      TextField("5599", text: $portText)
        .keyboardType(.numberPad)
        .multilineTextAlignment(.trailing)
        .monospacedDigit()
        .onSubmit(applyPort)
    }
    if portChanged {
      Button("Use Port \(portText)", action: applyPort)
    }
    // The cable's address is the comma's to hand out and the phone's to
    // dial; nobody types it.
    ForEach(app.network.addresses.filter { $0.kind != .cable && app.settings.phoneNetwork == .automatic }) { address in
      LabeledContent {
        Text("\(address.address):\(app.server.port.map(String.init) ?? portText)")
          .monospacedDigit()
          .textSelection(.enabled)
      } label: {
        Label(address.kind.title, systemImage: address.kind.symbol)
      }
    }
  }

  private var portChanged: Bool {
    UInt16(portText).map { $0 != app.settings.port } ?? false
  }

  private func applyPort() {
    guard let port = UInt16(portText), port > 0 else {
      portText = String(app.settings.port)
      return
    }
    guard port != app.settings.port else { return }
    app.settings.port = port
    app.server.restart()
  }

  // MARK: trips

  private var tripHistory: some View {
    @Bindable var settings = app.settings
    return Section {
      Toggle("Keep Trips 10 Days", isOn: $settings.keepTripsTenDays)
      LabeledContent("Trips Kept", value: "\(app.trips.trips.count)")
    } header: {
      Text("Trip History")
    } footer: {
      Text(
        "Each drive is recorded on this \(ThisDevice.name) only, a row a second. With Keep Trips 10 Days on, older trips are removed by themselves; off, they stay until you delete them in Trips."
      )
    }
    .onChange(of: settings.keepTripsTenDays) { _, on in
      if on { app.trips.prune() }
    }
  }

  // MARK: storage

  @ViewBuilder
  private var storage: some View {
    if let disk = app.models.inventory?.disk {
      Section {
        LabeledContent("Downloaded", value: ByteCount.string(disk.modelsBytes))
        LabeledContent("Prepared", value: ByteCount.string(disk.enginesBytes))
        // CoreML's compiled copies in the app's caches, which iOS counts as Jetlink's data
        if let copies = disk.neuralEngineBytes {
          LabeledContent("Neural Engine Copies", value: ByteCount.string(copies))
        }
        LabeledContent("Available", value: ByteCount.string(disk.freeBytes))
      } header: {
        Text("Storage")
      } footer: {
        if let short = app.models.runningShortfall {
          Text(short.message)
        }
      }
    }
  }

  // MARK: help

  private var help: some View {
    Section("Help") {
      NavigationLink("Connecting the Comma", value: Destination.connect)
      NavigationLink("Logs", value: Destination.logs)
    }
  }

  // MARK: about

  private var about: some View {
    Section("About") {
      LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        .contentShape(Rectangle())
        .onTapGesture(perform: tapVersion)
      LabeledContent("Runtime", value: "onnxruntime \(app.server.state.server?.runtimeVersion ?? OrtRuntime.version)")
      if let device = app.server.state.server?.device {
        LabeledContent("Chip", value: SettingsScreen.chip(device))
      }
      LabeledContent("Server", value: serverText)
    }
  }

  /// Seven taps on the version turn the developer settings on or off, as a
  /// build number does on Android.
  private func tapVersion() {
    versionTaps += 1
    guard versionTaps >= SettingsScreen.developerTaps else { return }
    versionTaps = 0
    app.settings.developer.toggle()
  }

  static let developerTaps = 7

  /// "Apple A17 Pro" from "ane-Apple_A17_Pro".
  static func chip(_ device: String) -> String {
    let name = device.split(separator: "-", maxSplits: 1).last.map(String.init) ?? device
    return name.replacingOccurrences(of: "_", with: " ")
  }

  private var serverText: String {
    switch app.server.runState {
    case .stopped: "Stopped"
    case .starting: "Starting"
    case .serving: "Running"
    case .stopping: "Stopping"
    case .failed: "Failed"
    }
  }
}
