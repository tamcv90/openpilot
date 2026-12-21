import Foundation
import JetlinkKit
import os

/// The trips kept on this phone, in Application Support/Trips: each as its
/// full record (`<id>.json`) and the line the list shows (`<id>.summary.json`),
/// so the list reads only the small files. Nothing leaves the phone.
@MainActor
@Observable
final class TripStore {
  /// Newest first.
  private(set) var trips: [TripSummary] = []

  static let keepDays = 10
  /// The trip being recorded, not offered for deletion while it runs.
  var recordingID: UUID?

  @ObservationIgnored private let directory: URL
  @ObservationIgnored private let io = DispatchQueue(label: "jetlink-trips", qos: .utility)
  @ObservationIgnored private let log = Logger(subsystem: "io.zoompilot.jetlink", category: "trips")

  init(directory: URL = TripStore.defaultDirectory) {
    self.directory = directory
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    load()
  }

  static var defaultDirectory: URL {
    URL.applicationSupportDirectory.appending(path: "Trips", directoryHint: .isDirectory)
  }

  @ObservationIgnored private var latest: TripRecord?

  private func fullURL(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString).json") }
  private func summaryURL(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString).summary.json") }

  /// Reads the list. A trip the app ended mid-drive stays as it was last
  /// saved, marked open.
  func load() {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    let decoder = JSONDecoder()
    var found: [TripSummary] = []
    for name in names where name.hasSuffix(".summary.json") {
      guard let data = try? Data(contentsOf: directory.appending(path: name)),
        let summary = try? decoder.decode(TripSummary.self, from: data)
      else { continue }
      found.append(summary)
    }
    trips = found.sorted { $0.start > $1.start }
  }

  /// The whole trip, for its report.
  func record(_ id: UUID) -> TripRecord? {
    if latest?.id == id { return latest }
    guard let data = try? Data(contentsOf: fullURL(id)) else { return nil }
    return try? JSONDecoder().decode(TripRecord.self, from: data)
  }

  /// Writes a trip, in progress or done, off the main thread.
  func save(_ trip: TripRecord) {
    latest = trip
    let summary = trip.summary
    if let index = trips.firstIndex(where: { $0.id == trip.id }) {
      trips[index] = summary
    } else {
      trips.insert(summary, at: 0)
      trips.sort { $0.start > $1.start }
    }
    let full = fullURL(trip.id)
    let small = summaryURL(trip.id)
    let log = log
    io.async {
      do {
        let encoder = JSONEncoder()
        try encoder.encode(trip).write(to: full, options: .atomic)
        try encoder.encode(summary).write(to: small, options: .atomic)
      } catch {
        log.error("could not save trip: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  func delete(_ ids: some Sequence<UUID>) {
    let gone = Set(ids).subtracting(recordingID.map { [$0] } ?? [])
    guard !gone.isEmpty else { return }
    if let id = latest?.id, gone.contains(id) { latest = nil }
    trips.removeAll { gone.contains($0.id) }
    let urls = gone.flatMap { [fullURL($0), summaryURL($0)] }
    io.async {
      for url in urls { try? FileManager.default.removeItem(at: url) }
    }
  }

  func deleteAll() {
    delete(trips.map(\.id))
  }

  /// Removes trips that ended more than `keepDays` days ago.
  func prune(now: Date = .now) {
    let cutoff = now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
    delete(trips.filter { $0.end < cutoff }.map(\.id))
  }

  /// What the trips take on disk, for the settings.
  var bytesOnDisk: Int64 {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.reduce(Int64(0)) { total, name in
      let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appending(path: name).path)
      return total + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
    }
  }
}

/// Records the trip as it happens, a second at a time, from the frames the
/// server served: it starts with the first frame and ends after two minutes
/// without one (the comma parked, or gone), or when the app ends.
@MainActor
final class TripRecorder {
  private let store: TripStore
  private(set) var current: TripRecord?
  private var lastTick: Date?
  private var lastFrameAt: Date?
  private var lastSaved: Date?

  /// No frames this long ends the trip.
  static let idleEnd: TimeInterval = 120
  /// Shorter than this serving, it was not a drive: not kept.
  static let minimumServing = 10
  /// An open trip is saved this often, so an app ended mid-drive keeps it.
  static let saveEvery: TimeInterval = 30

  init(store: TripStore) {
    self.store = store
  }

  private var tracker = TripRecord.TransitionTracker()

  struct Sample {
    var replyUs: [UInt32]
    var stages: [Float]?
    var background: Bool
    var connected: Bool
    var battery: Float?
    var thermal: UInt8
    var charging: Bool
    var link: String?
    var model: String?
    var holdMs: Double
    var diagnostics: TripDiagnostics
    var handback: HandbackInfo?
  }

  /// Once a second: at most one row a second, however often it is called.
  func tick(now: Date = .now, sample: () -> Sample) {
    if let lastTick, now.timeIntervalSince(lastTick) < 0.9 { return }
    lastTick = now
    let s = sample()
    if current == nil {
      guard !s.replyUs.isEmpty else { return }
      tracker = TripRecord.TransitionTracker()
      current = TripRecord(start: now.addingTimeInterval(-1), link: s.link, model: s.model, holdMs: s.holdMs)
      store.recordingID = current?.id
      lastSaved = now
    }
    if let info = s.handback, let start = current?.start,
       let event = tracker.observe(info, elapsed: now.timeIntervalSince(start)) {
      if current?.transitions == nil { current?.transitions = [] }
      current?.transitions?.append(event)
      if let trip = current, trip.servingSeconds >= Self.minimumServing {
        store.save(trip)
        lastSaved = now
      }
    }
    // Save as soon as service stops. Keep the session open for brief reconnects.
    if s.replyUs.isEmpty, let trip = current, let last = trip.seconds.last, last.n > 0,
       trip.servingSeconds >= Self.minimumServing {
      store.save(trip)
      lastSaved = now
    }
    if !s.replyUs.isEmpty {
      lastFrameAt = now
      // the link and model as they were while serving
      if s.link != nil { current?.link = s.link }
      if s.model != nil { current?.model = s.model }
      current?.holdMs = s.holdMs
    }
    current?.append(
      at: now, replyUs: s.replyUs, stages: s.stages, background: s.background, connected: s.connected,
      battery: s.battery, thermal: s.thermal, charging: s.charging, diagnostics: s.diagnostics)
    if let lastFrameAt, now.timeIntervalSince(lastFrameAt) >= Self.idleEnd {
      finish()
      return
    }
    if !s.replyUs.isEmpty, let lastSaved, now.timeIntervalSince(lastSaved) >= Self.saveEvery,
       let trip = current, trip.servingSeconds >= Self.minimumServing {
      self.lastSaved = now
      store.save(trip)
    }
  }

  /// Ends the trip: the idle tail after its last frame is cut, and one too
  /// short to be a drive is dropped.
  func finish() {
    guard var trip = current else { return }
    current = nil
    lastFrameAt = nil
    store.recordingID = nil
    if let last = trip.seconds.lastIndex(where: { $0.n > 0 }) {
      // A disconnect after the last reply ends the trip. Only reconnects
      // inside the retained section belong in the link-drop count.
      trip.seconds.removeSubrange((last + 1)...)
      trip.disconnects = zip(trip.seconds, trip.seconds.dropFirst()).filter { $0.up && !$1.up }.count
      trip.end = trip.start.addingTimeInterval(TimeInterval(trip.seconds[last].t))
    }
    trip.open = false
    if trip.servingSeconds >= Self.minimumServing {
      store.save(trip)
    } else {
      store.delete([trip.id])
    }
  }
}
