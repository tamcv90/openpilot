import Foundation
import JetlinkKit
import JetlinkORT
import UIKit

/// What the app can see of where the battery goes. iOS gives no app the
/// power of the Neural Engine, the CPU, the screen or the USB port, so these
/// are the shares of time each is busy, and the battery's own fall.
struct PowerInfo: Equatable {
  /// Battery percent, and whether it is charging (or full on power).
  var level: Int?
  var charging = false
  /// Percent an hour, from the battery's own steps since it last left power.
  var dropPerHour: Double?
  /// Percent fallen, and minutes, since unplugged (or launch).
  var dropped: Int?
  var minutes: Int?
  /// The whole app, the keep-warm thread inside it, as a share of one core.
  var appCPU: Double?
  var warmCPU: Double?
  /// The model's run time a second, as a share of the time: the Neural Engine's busy share.
  var engineBusy: Double?
  /// CPU Keep-Warm: the selected mode, the effective plan, the requested and
  /// actual lead, and the engine work times that Auto uses.
  var cpuWarmMode: CPUKeepWarmMode?
  var cpuWarmPlan: CPUKeepWarmPlan?
  var cpuLeadSetMs: Double?
  var cpuLeadActualMs: Double?
  var cpuBackedOff = false
  var modelP50Ms: Double?
  var modelP90Ms: Double?
  var thermal: ProcessInfo.ThermalState = .nominal
  var lowPower = false
  /// Screen brightness, 0-100.
  var brightness: Int?

  var thermalText: String {
    switch thermal {
    case .nominal: return "Cool"
    case .fair: return "Warm"
    case .serious: return "Hot"
    case .critical: return "Too Hot"
    @unknown default: return "?"
    }
  }

  var cpuWarmText: String {
    guard let mode = cpuWarmMode else { return "--" }
    switch mode {
    case .off:
      return "Off"
    case .auto:
      if cpuWarmPlan == .full { return "Auto · Full" }
      if let plan = cpuWarmPlan, plan.usesLead {
        return "Auto · \(Int(plan.leadSetMs.rounded())) ms" + (cpuBackedOff ? " · hot" : "")
      }
      return cpuBackedOff ? "Auto · hot off" : "Auto · off"
    case .full:
      if cpuBackedOff, let plan = cpuWarmPlan {
        return plan.usesLead ? "Full · hot \(Int(plan.leadSetMs.rounded())) ms" : "Full · hot off"
      }
      return "Full"
    case .beforeFrame:
      if let plan = cpuWarmPlan, plan.usesLead {
        return "Before frame · \(Int(plan.leadSetMs.rounded())) ms" + (cpuBackedOff ? " · hot" : "")
      }
      return cpuBackedOff ? "Before frame · hot off" : "Off"
    }
  }

  var cpuLeadText: String {
    guard let plan = cpuWarmPlan, plan.usesLead else { return "--" }
    let actual = cpuLeadActualMs.map { String(format: "%.1f", $0) } ?? "--"
    return "actual \(actual) ms · set \(Int((cpuLeadSetMs ?? plan.leadSetMs).rounded())) ms"
  }

  var modelRunText: String {
    guard let p50 = modelP50Ms, let p90 = modelP90Ms else { return "--" }
    return "P50 \(String(format: "%.1f", p50)) · P90 \(String(format: "%.1f", p90)) ms"
  }

  /// The telemetry's keys for it.
  var telemetry: [String: Any] {
    var out: [String: Any] = ["battery_charging": charging]
    if let level { out["battery_pct"] = level }
    if let dropPerHour { out["battery_drop_pct_h"] = (dropPerHour * 10).rounded() / 10 }
    if let appCPU { out["app_cpu_pct"] = appCPU.rounded() }
    if let engineBusy { out["engine_busy_pct"] = engineBusy.rounded() }
    if let brightness { out["brightness_pct"] = brightness }
    return out
  }
}

@MainActor
final class PowerMonitor {
  private(set) var info = PowerInfo()
  /// When the battery last left power, at which level.
  private var since: (at: Date, level: Int)?
  /// The first and latest step down since then: the rate goes from step to step.
  private var firstStep: (at: Date, level: Int)?
  private var lastStep: (at: Date, level: Int)?
  private var lastLevel: Int?
  private var cpuMark: (at: TimeInterval, cpu: Double, warm: Double)?
  private var leadMark: (at: TimeInterval, seconds: Double, frames: Int)?

  init() {
    UIDevice.current.isBatteryMonitoringEnabled = true
  }

  func sample(stats: StatsEvent?, now: Date = .now) {
    let device = UIDevice.current
    var next = info
    let charging = device.batteryState == .charging || device.batteryState == .full
    let level = device.batteryLevel < 0 ? nil : Int((device.batteryLevel * 100).rounded())
    next.level = level
    next.charging = charging
    if let level {
      if charging {
        since = nil; firstStep = nil; lastStep = nil
      } else {
        if since == nil { since = (now, level) }
        if let last = lastLevel, level < last {
          if firstStep == nil { firstStep = (now, level) } else { lastStep = (now, level) }
        }
      }
      lastLevel = level
    }
    if let first = firstStep, let last = lastStep, last.at.timeIntervalSince(first.at) > 60 {
      next.dropPerHour = Double(first.level - last.level) / last.at.timeIntervalSince(first.at) * 3600
    } else {
      next.dropPerHour = nil
    }
    if let since, let level {
      next.dropped = since.level - level
      next.minutes = Int(now.timeIntervalSince(since.at) / 60)
    } else {
      next.dropped = nil
      next.minutes = nil
    }

    // the process's CPU time, and the keep-warm thread's
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
      + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    let warm = CPUKeepWarm.busySeconds
    let up = ProcessInfo.processInfo.systemUptime
    if let mark = cpuMark, up - mark.at >= 0.5 {
      next.appCPU = (cpu - mark.cpu) / (up - mark.at) * 100
      next.warmCPU = (warm - mark.warm) / (up - mark.at) * 100
    }
    cpuMark = (up, cpu, warm)
    let plan = CPUKeepWarm.plan
    next.cpuWarmMode = CPUKeepWarm.mode
    next.cpuWarmPlan = plan
    next.cpuLeadSetMs = plan.leadSetMs
    next.cpuBackedOff = CPUKeepWarm.isBackedOff
    let model = CPUKeepWarm.modelRun
    next.modelP50Ms = model?.p50Ms
    next.modelP90Ms = model?.p90Ms
    let lead = CPUKeepWarm.leadGot
    if !plan.usesLead || CPUKeepWarm.paused || plan != info.cpuWarmPlan || leadMark == nil {
      next.cpuLeadActualMs = nil
      leadMark = (up, lead.seconds, lead.frames)
    } else if let mark = leadMark, up - mark.at >= 0.5 {
      next.cpuLeadActualMs = lead.frames > mark.frames
        ? (lead.seconds - mark.seconds) / Double(lead.frames - mark.frames) * 1000 : nil
      leadMark = (up, lead.seconds, lead.frames)
    }

    if let stats, stats.fps > 0 {
      next.engineBusy = min(stats.stagesMs.gpu * stats.fps / 10, 100)
    } else {
      next.engineBusy = nil
    }
    next.thermal = ProcessInfo.processInfo.thermalState
    next.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    next.brightness = Int((UIScreen.main.brightness * 100).rounded())
    info = next
  }
}
