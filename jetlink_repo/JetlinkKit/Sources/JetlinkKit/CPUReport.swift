import Foundation

extension TripRecord {
  /// Allowlist only. Model windows overlap. Reply counts belong to one interval.
  /// The plan sampled before Auto runs and its next decision are separate.
  public var cpuCSV: String? {
    func number(_ value: Double?) -> String {
      guard let value, value.isFinite else { return "" }
      return String(format: "%.2f", value)
    }
    func integer(_ value: Int?) -> String { value.map(String.init) ?? "" }
    func flag(_ value: Bool) -> String { value ? "1" : "0" }
    func allowed(_ value: String?, _ options: [String]) -> String {
      guard let value, options.contains(value) else { return "" }
      return value
    }
    let plans = ["full", "off", "before_frame"]
    let events = transitionRows
    var rows = [
      "elapsed_s,build,backend,mode,plan_before_update,lead_before_ms,plan_after_update,lead_after_ms,actual_lead_ms,thermal_backoff,paused,"
        + "app_cpu_pct,warm_spin_pct,model_n_10s,model_p50_ms_10s,model_p90_ms_10s,model_p99_ms_10s,model_over50_n_10s,"
        + "full_baseline_p90_ms,full_baseline_p99_ms,replies,reply_limit_ms,replies_over_limit,reply_p99_ms,"
        + "thermal_0_to_3,battery_pct,charging_or_full,low_power,brightness_pct,reply_budget" + Self.transitionColumns + ",auto_hint_ms,charging_below_80"
    ]
    for (index, s) in seconds.enumerated() where s.n > 0 {
      guard let d = s.diagnostics, d.build != nil else { continue }
      let cells = [
        String(s.t), integer(d.build), allowed(d.profile, ["ane", "ane-both", "coreml", "cpu"]),
        allowed(d.mode, ["Auto", "Full", "Before frame", "Off"]), allowed(d.intervalPlan, plans),
        number(d.intervalLead), allowed(d.plan, plans), number(d.leadSet), number(d.leadActual),
        flag(d.backoff), flag(d.paused), number(d.appCPU), number(d.warmCPU), integer(d.modelSamples),
        number(d.modelP50), number(d.modelP90), number(d.modelP99), integer(d.modelOver50),
        number(d.fullP90), number(d.fullP99), String(s.n), number(d.replyLimit), String(s.held),
        number(s.p99.map(Double.init)), String(s.thermal), number(s.battery.map { Double($0) * 100 }),
        flag(s.charging), d.lowPower.map(flag) ?? "", integer(d.brightness),
        allowed(d.cpuBudget, ["unknown", "ample", "tight", "urgent"])
      ]
      let learning = [integer(d.autoHint), d.chargingLow.map(flag) ?? ""]
      rows.append((cells + Self.transitionCells(events[index]) + learning).joined(separator: ","))
    }
    return rows.count > 1 ? rows.joined(separator: "\n") + "\n" : nil
  }
}
