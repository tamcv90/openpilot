import CarPlay
import Foundation
import JetlinkKit
import UIKit

/// Jetpilot on the car's screen, within what a Driving Task app may use.
///
/// A tab bar holds the live Drive dashboard (a grid of custom-drawn tiles), the
/// speed selector and a text Status page. The Drive tiles are updated in place;
/// a speed tap sends the same one-shot COMMAND as the phone and the comma
/// decides. The wheel's buttons and the brake always win.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
  private var interfaceController: CPInterfaceController?
  private var tabBar: CPTabBarTemplate?
  private var statusTemplate: CPInformationTemplate?
  private var driveButtons: [CPGridButton] = []
  private var speedButtons: [CPGridButton] = []
  private var timer: Timer?
  private var scale: CGFloat = 2
  private var limitAlert = LimitAlert()
  private var alertToken = 0

  private struct Item: Equatable {
    let title: String
    let detail: String
  }

  private enum Command: Equatable {
    case slower, limit, faster
  }

  private struct Action: Equatable {
    let title: String
    let command: Command

    var style: CPTextButtonStyle { command == .limit ? .confirm : .normal }
  }

  private var shownItems: [Item] = []
  private var shownActions: [Action] = []
  private var shownDriveTiles = [CarPlayDashboardTile]()
  private var shownSpeedTiles = [CarPlayTile]()
  private var shownCanSetSpeed: Bool?

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
  ) {
    self.interfaceController = interfaceController
    scale = max(interfaceController.carTraitCollection.displayScale, 1)

    let status = AppModel.shared.status
    _ = limitAlert.check(status.drive?.limitKph)

    driveButtons = makeDriveButtons(status)
    speedButtons = makeSpeedButtons(status)
    shownDriveTiles = CarPlayDashboardTile.tiles(status)
    shownSpeedTiles = CarPlayTile.speeds(status)
    shownCanSetSpeed = status.drive?.canSetSpeed

    let drive = CPGridTemplate(title: "Drive", gridButtons: driveButtons)
    drive.tabTitle = "Drive"
    drive.tabImage = UIImage(systemName: "car.fill")
    let speeds = CPGridTemplate(title: "Set Speed", gridButtons: speedButtons)
    speeds.tabTitle = "Speed"
    speeds.tabImage = UIImage(systemName: "speedometer")
    let statusPage = CPInformationTemplate(title: "Status", layout: .twoColumn, items: [], actions: [])
    statusPage.tabTitle = "Status"
    statusPage.tabImage = UIImage(systemName: "info.circle")
    apply(statusPage, status)

    statusTemplate = statusPage

    let tabs = CPTabBarTemplate(templates: [drive, speeds, statusPage])
    tabBar = tabs
    interfaceController.setRootTemplate(tabs, animated: false, completion: nil)

    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
  }

  func templateApplicationScene(
    _ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController
  ) {
    timer?.invalidate()
    timer = nil
    self.interfaceController = nil
    tabBar = nil
    statusTemplate = nil
    driveButtons = []
    speedButtons = []
    shownDriveTiles = []
    shownSpeedTiles = []
    shownCanSetSpeed = nil
    shownItems = []
    shownActions = []
  }

  private func refresh() {
    guard let statusTemplate else { return }
    let status = AppModel.shared.status
    apply(statusTemplate, status)
    applyDrive(status)
    applySpeed(status)
    if let limit = limitAlert.check(status.drive?.limitKph) {
      announce(limit: limit, source: status.drive?.limitSourceTitle)
    }
  }

  private func makeDriveButtons(_ status: StatusState) -> [CPGridButton] {
    let size = CarPlayTile.size
    return CarPlayDashboardTile.tiles(status).map { tile in
      let button = CPGridButton(titleVariants: [tile.title], image: tile.image(size: size, scale: scale)) { [weak self] _ in
        self?.tap(tile.kind)
      }
      button.isEnabled = tile.enabled
      return button
    }
  }

  private func makeSpeedButtons(_ status: StatusState) -> [CPGridButton] {
    let size = CarPlayTile.size
    return CarPlayTile.speeds(status).map { tile in
      let button = CPGridButton(titleVariants: tile.titles, image: tile.image(size: size, scale: scale)) { [weak self] _ in
        self?.choose(tile.kph)
      }
      button.isEnabled = status.drive?.canSetSpeed == true
      return button
    }
  }

  /// Update the live dashboard tiles without replacing the grid, so CarPlay
  /// keeps focus on the tile the driver was on. Images are redrawn only when
  /// a tile's value, tone or enabled state changes.
  private func applyDrive(_ status: StatusState) {
    let tiles = CarPlayDashboardTile.tiles(status)
    guard tiles.count == driveButtons.count else { return }
    let size = CarPlayTile.size
    for (index, tile) in tiles.enumerated() {
      if index >= shownDriveTiles.count || shownDriveTiles[index] != tile {
        driveButtons[index].updateImage(tile.image(size: size, scale: scale))
        driveButtons[index].isEnabled = tile.enabled
      }
    }
    shownDriveTiles = tiles
  }

  private func apply(_ template: CPInformationTemplate, _ status: StatusState) {
    let items = makeItems(status)
    if items != shownItems {
      shownItems = items
      template.items = items.map { CPInformationItem(title: $0.title, detail: $0.detail) }
    }
    let actions = makeActions(status)
    if actions != shownActions {
      shownActions = actions
      template.actions = actions.map { action in
        CPTextButton(title: action.title, textStyle: action.style) { [weak self] _ in
          self?.run(action.command)
        }
      }
    }
  }

  private func applySpeed(_ status: StatusState) {
    let tiles = CarPlayTile.speeds(status)
    let canSet = status.drive?.canSetSpeed == true
    if shownCanSetSpeed != canSet {
      shownCanSetSpeed = canSet
      for button in speedButtons {
        button.isEnabled = canSet
      }
    }
    let size = CarPlayTile.size
    for (index, tile) in tiles.enumerated() where index < speedButtons.count {
      if index >= shownSpeedTiles.count || shownSpeedTiles[index] != tile {
        speedButtons[index].updateImage(tile.image(size: size, scale: scale))
      }
    }
    shownSpeedTiles = tiles
  }

  private func makeActions(_ status: StatusState) -> [Action] {
    guard let drive = status.drive, drive.canSetSpeed else { return [] }
    var actions = [Action(title: "−10", command: .slower)]
    if let limit = drive.limitKph {
      actions.append(Action(title: "Limit \(limit)", command: .limit))
    }
    actions.append(Action(title: "+10", command: .faster))
    return actions
  }

  private func makeItems(_ status: StatusState) -> [Item] {
    guard let drive = status.drive else {
      var items = [Item(title: "Status", detail: status.summary.title)]
      if let link = status.linkTitle {
        items.append(Item(title: "Link", detail: link))
      }
      return items
    }

    var items = [
      Item(title: "Speed", detail: speedText(drive)),
      Item(title: "Limit", detail: limitText(drive)),
      Item(title: "Driving", detail: drivingText(drive)),
    ]
    items.append(Item(title: "Link", detail: linkText(status)))
    if let tires = drive.tireBar {
      items.append(Item(title: "Tires", detail: tireText(tires, warn: drive.tireWarn == true)))
    }
    if let text = drive.tapText, let kph = drive.tapKph {
      items.append(Item(title: "Speed command", detail: "\(kph) km/h: \(text)"))
    } else if !drive.canSetSpeed, let hint = drive.speedHint {
      items.append(Item(title: "Set speed", detail: hint))
    }
    return items
  }

  private func speedText(_ drive: DriveState) -> String {
    guard let kph = drive.vKph else { return "—" }
    if let limit = drive.limitKph, kph > limit + 5 {
      return "\(kph) km/h · over limit"
    }
    return "\(kph) km/h"
  }

  private func limitText(_ drive: DriveState) -> String {
    guard let limit = drive.limitKph else { return "None" }
    return "\(limit) km/h\(drive.limitSourceTitle.map { " · \($0)" } ?? "")"
  }

  private func drivingText(_ drive: DriveState) -> String {
    let model = drive.bigModel ? "Big model" : "Small model"
    switch drive.engaged {
    case true: return "\(model) · \(WheelBadge.title(drive.wheel))"
    case false: return "\(model) · not engaged"
    case nil: return model
    }
  }

  private func linkText(_ status: StatusState) -> String {
    var text = status.linkTitle ?? "Connected"
    if let hold = status.hold {
      text += " · \(Int(hold.marginMs.rounded())) ms"
    }
    return text
  }

  private func tireText(_ bar: [Double?], warn: Bool) -> String {
    let values = bar.map { value in value.map { String(format: "%.1f", $0) } ?? "–" }
    let low = warn || bar.contains { ($0 ?? 9) < 2.0 }
    return values.joined(separator: " / ") + " bar" + (low ? " · check" : "")
  }

  private func tap(_ kind: CarPlayDashboardTile.Kind) {
    switch kind {
    case .speed, .model, .headroom, .link:
      tabBar?.selectTemplate(at: 2)
    case .set:
      tabBar?.selectTemplate(at: 1)
    case .limit:
      run(.limit)
    case .slower:
      run(.slower)
    case .faster:
      run(.faster)
    }
  }

  private func run(_ command: Command) {
    let drive = AppModel.shared.status.drive
    let kph: Int?
    switch command {
    case .slower: kph = CarCommand.step(set: drive?.setKph, speed: drive?.vKph, by: -10)
    case .faster: kph = CarCommand.step(set: drive?.setKph, speed: drive?.vKph, by: 10)
    case .limit: kph = drive?.limitKph
    }
    guard let kph else { return }
    AppModel.shared.server.setSpeed(kph)
  }

  private func choose(_ kph: Int) {
    AppModel.shared.server.setSpeed(kph)
  }

  private func announce(limit: Int, source: String?) {
    guard let interfaceController, let drive = AppModel.shared.status.drive, drive.canSetSpeed else { return }
    let title = "New Speed Limit \(limit) km/h\(source.map { " · \($0)" } ?? "")"
    let alert = CPAlertTemplate(
      titleVariants: [title, "Speed Limit \(limit)", "\(limit) km/h"],
      actions: [
        CPAlertAction(title: "Set \(limit)", style: .default) { _ in
          AppModel.shared.server.setSpeed(limit)
          interfaceController.dismissTemplate(animated: true, completion: nil)
        },
        CPAlertAction(title: "OK", style: .cancel) { _ in
          interfaceController.dismissTemplate(animated: true, completion: nil)
        },
      ])
    let show = { interfaceController.presentTemplate(alert, animated: true, completion: nil) }
    if interfaceController.presentedTemplate != nil {
      interfaceController.dismissTemplate(animated: false) { _, _ in show() }
    } else {
      show()
    }
    alertToken += 1
    let token = alertToken
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self, self.alertToken == token, interfaceController.presentedTemplate is CPAlertTemplate else { return }
      interfaceController.dismissTemplate(animated: true, completion: nil)
    }
  }
}
