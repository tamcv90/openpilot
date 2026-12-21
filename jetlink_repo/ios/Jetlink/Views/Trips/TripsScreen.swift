import JetlinkKit
import JetlinkUI
import SwiftUI

/// Every drive Jetpilot served, newest first, by day: open one for its
/// report, or select some, or all, to delete. Kept on the phone only.
struct TripsScreen: View {
  @Environment(AppModel.self) private var app
  @State private var selection = Set<UUID>()
  @State private var editMode: EditMode = .inactive
  @State private var confirmDeleteSelected = false
  @State private var confirmDeleteAll = false
  @State private var path: [UUID] = []

  private var store: TripStore { app.trips }

  var body: some View {
    NavigationStack(path: $path) {
      Group {
        if store.trips.isEmpty {
          ContentUnavailableView {
            Label("No Trips Yet", systemImage: "car.side")
          } description: {
            Text("Each drive on the big model is recorded here once the comma sends frames: reply times, Headroom, the link, battery and heat. It stays on this \(ThisDevice.name).")
          }
        } else {
          list
        }
      }
      .navigationTitle("Trips")
      .navigationDestination(for: UUID.self) { id in
        TripReportScreen(id: id)
      }
      .toolbar { toolbar }
      .environment(\.editMode, $editMode)
      .confirmationDialog(
        "Delete \(selection.count) \(selection.count == 1 ? "Trip" : "Trips")?", isPresented: $confirmDeleteSelected,
        titleVisibility: .visible
      ) {
        Button("Delete", role: .destructive) {
          store.delete(selection)
          selection.removeAll()
          editMode = .inactive
        }
      } message: {
        Text("This can't be undone.")
      }
      .onAppear {
        // `-trip first` with `-tab trips` opens the newest report, for screenshots
        if UserDefaults.standard.string(forKey: "trip") == "first", path.isEmpty, let first = store.trips.first {
          path = [first.id]
        }
      }
      // A List with a selection takes a tap on a row as selecting it, not as
      // following its link, while not editing too: the tap opens the report.
      .onChange(of: selection) { _, picked in
        guard !editMode.isEditing, let id = picked.first else { return }
        selection.removeAll()
        if path.last != id { path.append(id) }
      }
      .confirmationDialog("Delete All Trips?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
        Button("Delete All \(store.trips.count)", role: .destructive) {
          store.deleteAll()
          selection.removeAll()
          editMode = .inactive
        }
      } message: {
        Text("Every trip on this \(ThisDevice.name) is removed. This can't be undone.")
      }
    }
  }

  private var list: some View {
    List(selection: $selection) {
      Section {
        overview
      }
      ForEach(days, id: \.day) { group in
        Section(group.day.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
          ForEach(group.trips) { trip in
            NavigationLink(value: trip.id) {
              TripRow(trip: trip, recording: trip.id == store.recordingID)
            }
            .selectionDisabled(trip.id == store.recordingID)
            .swipeActions {
              if trip.id != store.recordingID {
                Button("Delete", systemImage: "trash", role: .destructive) { store.delete([trip.id]) }
              }
            }
          }
        }
      }
      Section {
      } footer: {
        Text(
          app.settings.keepTripsTenDays
            ? "Trips older than \(TripStore.keepDays) days are removed by themselves. Turn this off in Settings to keep them."
            : "Trips are kept until you delete them. Settings can remove those older than \(TripStore.keepDays) days."
        )
      }
    }
  }

  /// The last ten days at a glance.
  private var overview: some View {
    let recent = store.trips.filter { $0.start > .now.addingTimeInterval(-Double(TripStore.keepDays) * 86_400) }
    let hours = recent.reduce(0) { $0 + $1.duration } / 3600
    let frames = recent.reduce(0) { $0 + $1.frames }
    let held = recent.reduce(0) { $0 + $1.held }
    return HStack(spacing: 0) {
      stat("\(recent.count)", "Trips")
      Divider().frame(height: 30)
      stat(hours.formatted(.number.precision(.fractionLength(1))), "Hours")
      Divider().frame(height: 30)
      stat(frames > 0 ? (Double(held) / Double(frames)).formatted(.percent.precision(.fractionLength(2))) : "--", "Over mark")
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }

  private func stat(_ value: String, _ label: String) -> some View {
    VStack(spacing: 2) {
      Text(value).font(.title3.weight(.semibold)).monospacedDigit()
      Text("\(label), \(TripStore.keepDays) days").font(.caption).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity)
  }

  private var days: [(day: Date, trips: [TripSummary])] {
    let calendar = Calendar.current
    let grouped = Dictionary(grouping: store.trips) { calendar.startOfDay(for: $0.start) }
    return grouped.keys.sorted(by: >).map { ($0, grouped[$0]!.sorted { $0.start > $1.start }) }
  }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    if !store.trips.isEmpty {
      ToolbarItem(placement: .topBarTrailing) {
        EditButton()
      }
      if editMode.isEditing {
        ToolbarItem(placement: .topBarLeading) {
          Menu {
            Button(selection.count == selectable.count ? "Deselect All" : "Select All", systemImage: "checklist") {
              selection = selection.count == selectable.count ? [] : Set(selectable)
            }
            Button("Delete All Trips…", systemImage: "trash", role: .destructive) { confirmDeleteAll = true }
          } label: {
            Label("More", systemImage: "ellipsis.circle")
          }
        }
        ToolbarItem(placement: .bottomBar) {
          Button("Delete \(selection.isEmpty ? "" : "\(selection.count)")", systemImage: "trash", role: .destructive) {
            confirmDeleteSelected = true
          }
          .disabled(selection.isEmpty)
        }
      }
    }
  }

  private var selectable: [UUID] {
    store.trips.map(\.id).filter { $0 != store.recordingID }
  }
}

/// A trip in the list: when, how long, over what, and how it went.
struct TripRow: View {
  let trip: TripSummary
  var recording = false

  var body: some View {
    let room = trip.headroom.map { FrameBudgetView.Room(headroomMs: $0) }
    HStack(spacing: 12) {
      Image(systemName: room?.symbol ?? "questionmark.circle")
        .font(.title2)
        .foregroundStyle(room?.tone.color ?? .secondary)
        .frame(width: 30)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(trip.start.formatted(date: .omitted, time: .shortened))
            .font(.headline)
            .fixedSize()
          Text(TripFormat.duration(trip.duration))
            .foregroundStyle(.secondary)
            .fixedSize()
          if recording {
            Text("Recording")
              .font(.caption.weight(.semibold))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(.red.opacity(0.15), in: .capsule)
              .foregroundStyle(.red)
          } else if trip.open {
            Text("Cut Off")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.orange)
              .lineLimit(1)
              .layoutPriority(-1)
          }
        }
        Text([trip.link, trip.model].compactMap { $0 }.joined(separator: " · "))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Spacer()
      VStack(alignment: .trailing, spacing: 3) {
        Text(trip.headroom.map { $0 >= 0 ? FrameBudgetView.ms($0) : "\(FrameBudgetView.ms(-$0)) over" } ?? "--")
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)
          .foregroundStyle(room?.tone.color ?? .secondary)
        Text("\(trip.frames.formatted()) frames\(trip.disconnects > 0 ? " · \(trip.disconnects) \(trip.disconnects == 1 ? "drop" : "drops")" : "")")
          .lineLimit(1)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .monospacedDigit()
    }
    .padding(.vertical, 2)
  }
}

enum TripFormat {
  /// "1 h 12 min", "8 min", "45 s".
  static func duration(_ seconds: TimeInterval) -> String {
    let s = Int(seconds.rounded())
    if s >= 3600 { return "\(s / 3600) h \((s % 3600) / 60) min" }
    if s >= 60 { return "\(s / 60) min" }
    return "\(s) s"
  }
}
