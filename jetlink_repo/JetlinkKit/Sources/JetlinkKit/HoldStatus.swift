import Foundation

/// The comma's HOLD_STATUS: how close it is to handing the model back, in its
/// own numbers. Sent about once a second while the large model runs.
///
/// `marginMs` is the headroom that matters: the comma's hold mark (46 ms from
/// its warp start, 80 ms when pipelined) less its whole-frame P99 over the last
/// 200 frames. The held counts are what makes it switch back: too many held
/// frames in the window, or too long a run of them.
public struct HoldStatus: Equatable, Sendable {
  public var holdMs: Double
  public var pipelined: Bool
  /// The comma picks pipelined or fresh by itself (HELLO_RESP `pipeline: "auto"`);
  /// `pipelined` and `holdMs` follow the mode it is in.
  public var auto: Bool
  public var frames: Int
  public var p50Ms: Double
  public var p99Ms: Double
  public var maxMs: Double
  public var marginMs: Double
  public var heldWindow: Int
  public var heldAllowed: Int
  public var windowS: Double
  public var inARow: Int
  public var inARowMax: Int
  public var inARowLimit: Int
  /// The ≥60 km/h limits apply.
  public var fast: Bool
  public var frame: Int
  /// The comma sent its margin and held counts; false, the car's state only.
  public var hasMargin = true
  /// Auto per frame (comma 886bf74+): each frame waits up to 40 ms for its
  /// own answer and else publishes the previous one; `holdMs` is then the
  /// next frame's line (90 ms).
  public var perFrame = false
  /// Under per frame, the share of the last frames that published their
  /// own answer, %.
  public var freshPct: Double?

  /// Current link rates on the comma side, read afresh with each status.
  /// Counts refer to the current early-warp session, not to completed model
  /// predictions.
  public struct LAN: Codable, Equatable, Sendable {
    public let iface: String
    public let ethernetMbps: Int?
    public let usbMbps: Int?
    public let duplex: String?
    public let compressed: Bool
    public let ahead: Bool
    public let used: Int
    public let missed: Int

    init?(_ values: [String: Any]) {
      guard let name = values["iface"] as? String, !name.isEmpty,
            let compressed = values["compressed"] as? Bool, let ahead = values["ahead"] as? Bool else { return nil }
      iface = name
      self.compressed = compressed
      self.ahead = ahead
      func speed(_ key: String) -> Int? {
        guard let value = values[key] as? Int, (1...999999).contains(value) else { return nil }
        return value
      }
      ethernetMbps = speed("mbps")
      usbMbps = speed("usb_mbps")
      duplex = (values["duplex"] as? String).flatMap { ["full", "half"].contains($0) ? $0 : nil }
      used = max(0, values["used"] as? Int ?? 0)
      missed = max(0, values["missed"] as? Int ?? 0)
    }
  }
  public var lan: LAN?

  // What the car is doing, from a comma that sends it (all optional).
  /// openpilot is engaged (carControl.enabled).
  public var engaged: Bool?
  /// Steering is on (carControl.latActive).
  public var latActive: Bool?
  /// The wheel's state: "active", "override" (the driver steers or presses
  /// the gas), "paused" (MADS engaged, steering paused for a blinker or the
  /// brake) or "off".
  public var wheel: String?
  /// "big": the phone's model drives; "small": the comma handed it back.
  public var driving: String?
  /// The car's cruise set speed; nil or 0 when cruise is off.
  public var setKph: Int?
  /// Tire pressures in bar, front left, front right, rear left, rear
  /// right; nil for a wheel with no reading, and nil when the comma sends none.
  public var tireBar: [Double?]?
  /// The car itself flags a low tire.
  public var tireWarn: Bool?
  /// Whether the comma's car can take the phone's set speed (`set_speed_ok`).
  /// Nil from a comma that does not say: the buttons stay, and the command's
  /// own answer says no.
  public var setSpeedOK: Bool?
  /// The car's speed as the comma's screen shows it, km/h.
  public var vKph: Int?
  /// The speed limit the comma knows; nil or 0 when none.
  public var limitKph: Int?
  /// Where the limit comes from: "car", "map", "waze", "nav".
  public var limitSource: String?
  /// The last COMMAND's outcome, repeated for 5 s after it.
  public var command: CommandResult?
  /// Times this drive the big model stopped driving.
  public var handbacks: Int?
  /// Times this drive a rejoin attempt (big behind small) gave up.
  public var letgos: Int?
  /// The last hand-back or failed rejoin, and why.
  public var lastHandback: Handback?
  /// "proving" or "waiting": the big model runs behind the small one, proving
  /// its first frames or proved and waiting for a straight wheel.
  public var rejoin: String?

  /// A status older than this is stale: an older comma, or the link is down.
  public static let freshFor: TimeInterval = 3
  /// Amber under this margin, red under zero.
  public static let tightMs = 5.0

  public init(
    holdMs: Double, pipelined: Bool = false, auto: Bool = false, frames: Int = 200, p50Ms: Double, p99Ms: Double, maxMs: Double,
    marginMs: Double? = nil, heldWindow: Int = 0, heldAllowed: Int = 20, windowS: Double = 10,
    inARow: Int = 0, inARowMax: Int = 0, inARowLimit: Int = 5, fast: Bool = true, frame: Int = 0
  ) {
    self.holdMs = holdMs
    self.pipelined = pipelined
    self.auto = auto
    self.frames = frames
    self.p50Ms = p50Ms
    self.p99Ms = p99Ms
    self.maxMs = maxMs
    self.marginMs = marginMs ?? holdMs - p99Ms
    self.heldWindow = heldWindow
    self.heldAllowed = heldAllowed
    self.windowS = windowS
    self.inARow = inARow
    self.inARowMax = inARowMax
    self.inARowLimit = inARowLimit
    self.fast = fast
    self.frame = frame
  }

  /// The message's JSON. Without the hold mark and the P99 it is the car's
  /// state only (`hasMargin` false): what a comma sends while its own model
  /// drives, so the speed buttons and the car's numbers still work. Nil
  /// with neither margin nor any car field.
  public init?(json d: [String: Any]) {
    func number(_ key: String) -> Double? { (d[key] as? NSNumber)?.doubleValue }
    func count(_ key: String) -> Int { number(key).map { Int($0) } ?? 0 }
    let margin = number("hold_ms").flatMap { hold in number("p99_ms").map { (hold, $0) } }
    let carKeys = ["driving", "engaged", "wheel", "set_kph", "v_kph", "limit_kph", "tire_bar", "cmd", "handbacks"]
    guard margin != nil || carKeys.contains(where: { d[$0] != nil }) else { return nil }
    let (hold, p99) = margin ?? (0, 0)
    self.init(
      holdMs: hold, pipelined: (d["pipelined"] as? NSNumber)?.boolValue ?? false,
      auto: (d["auto"] as? NSNumber)?.boolValue ?? false, frames: count("frames"),
      p50Ms: number("p50_ms") ?? p99, p99Ms: p99, maxMs: number("max_ms") ?? p99,
      marginMs: number("margin_ms"), heldWindow: count("held_window"), heldAllowed: count("held_allowed"),
      windowS: number("window_s") ?? 10, inARow: count("in_a_row"), inARowMax: count("in_a_row_max"),
      inARowLimit: count("in_a_row_limit"), fast: (d["fast"] as? NSNumber)?.boolValue ?? false,
      frame: count("frame"))
    hasMargin = margin != nil
    perFrame = (d["per_frame"] as? NSNumber)?.boolValue ?? false
    freshPct = number("fresh_pct")
    lan = (d["lan"] as? [String: Any]).flatMap(LAN.init)
    engaged = (d["engaged"] as? NSNumber)?.boolValue
    latActive = (d["lat_active"] as? NSNumber)?.boolValue
    wheel = d["wheel"] as? String
    driving = d["driving"] as? String
    setKph = number("set_kph").map { Int($0) }
    limitKph = number("limit_kph").map { Int($0) }
    vKph = number("v_kph").map { Int($0.rounded()) }
    if let tires = d["tire_bar"] as? [Any], tires.count == 4 {
      tireBar = tires.map { ($0 as? NSNumber)?.doubleValue }
    }
    tireWarn = d["tire_warn"] as? Bool
    setSpeedOK = d["set_speed_ok"] as? Bool
    limitSource = d["limit_src"] as? String
    if let c = d["cmd"] as? [String: Any], let id = (c["id"] as? NSNumber)?.uint32Value, let result = c["result"] as? String {
      command = CommandResult(id: id, result: result)
    }
    handbacks = number("handbacks").map { Int($0) }
    letgos = number("letgos").map { Int($0) }
    if let h = d["last_handback"] as? [String: Any], let code = h["code"] as? String {
      lastHandback = Handback(
        code: code, text: h["text"] as? String ?? "", agoS: (h["ago_s"] as? NSNumber)?.doubleValue ?? 0,
        driving: (h["driving"] as? NSNumber)?.boolValue ?? true)
    }
    rejoin = d["rejoin"] as? String
  }

  /// The longest run of held frames this status knows of.
  public var run: Int { max(inARow, inARowMax) }

  /// Close to switching back: three quarters of the held frames the window
  /// allows, or a run one short of the limit.
  public var fallbackNear: Bool {
    (heldAllowed > 0 && Double(heldWindow) >= 0.75 * Double(heldAllowed))
      || (inARowLimit > 0 && run >= inARowLimit - 1)
  }

  /// Under its hold mark, or near a held limit: what the background notice goes by.
  public var atRisk: Bool { marginMs < 0 || fallbackNear }

  /// "Auto · pipelined", "Auto · fresh", "Pipelined" or "Not pipelined".
  public var modeText: String {
    if auto && perFrame { return "Auto · per frame" }
    return auto ? "Auto · \(pipelined ? "pipelined" : "fresh")" : (pipelined ? "Pipelined" : "Not pipelined")
  }

  /// The comma's AutoPipeline rule (model_state.py), not sent on the wire:
  /// Auto goes fresh only when its whole-frame p99 is under 36 ms, with no
  /// held frame in 20 s and 30 s since its last switch; it goes back to
  /// pipelined when p90 is over 42 ms or 2 frames are held in 5 s.
  public static let autoFreshBelowMs = 36.0

  /// Under Auto, how far the comma is from switching mode: nil when not Auto.
  public var autoHint: String? {
    guard auto else { return nil }
    if perFrame {
      // no switching any more: how many frames got their own answer in time
      return freshPct.map { "Fresh \(Int($0.rounded()))% of the last \(frames) frames" }
    }
    if pipelined {
      // While pipelined the comma's p99 is the answer's round trip against
      // 80 ms, not what Auto decides on (its own round-trip estimate), so
      // no "now" number here.
      return "Fresh needs a round trip under \(Int(Self.autoFreshBelowMs)) ms, no held frame in 20 s"
    }
    return "Back to pipelined if p90 > 42 ms or 2 frames held in 5 s"
  }


  /// "Held 3/20 in 10 s · run 1/5".
  public var fallbackText: String {
    "Held \(heldWindow)/\(heldAllowed) in \(Int(windowS.rounded())) s · run \(run)/\(inARowLimit)"
  }
}

/// Why the big model stopped: the comma's `last_handback`.
public struct Handback: Equatable, Sendable {
  /// stall, late, proof, comma_busy, wheel, link or bad_output.
  public var code: String
  /// The comma's log detail.
  public var text: String
  /// Seconds before the status that carried it.
  public var agoS: Double
  /// True for a real hand-back, false for a rejoin that gave up.
  public var driving: Bool

  public init(code: String, text: String = "", agoS: Double = 0, driving: Bool = true) {
    self.code = code
    self.text = text
    self.agoS = agoS
    self.driving = driving
  }

  /// "No answer", "Too many late", ...
  public var reason: String {
    switch code {
    case "stall": "No answer"
    case "late": "Too many late"
    case "proof": "Late on rejoin"
    case "comma_busy": "Comma busy"
    case "wheel": "Wheel not straight"
    case "link": "Link lost"
    case "bad_output": "Bad output"
    default: code
    }
  }
}

/// The hand-back counts from the comma's last HOLD_STATUS that carried them,
/// kept after the comma goes quiet (it sends none after a hand-back until
/// the next try), with how old they are.
public struct HandbackInfo: Equatable, Sendable {
  public var handbacks: Int
  public var letgos: Int
  public var last: Handback?
  public var rejoin: String?
  /// Seconds since that status came.
  public var ageS: Double

  /// Nil from a comma that does not send the counts.
  public init?(_ hold: HoldStatus, ageS: Double = 0) {
    guard hold.handbacks != nil || hold.letgos != nil || hold.lastHandback != nil else { return nil }
    handbacks = hold.handbacks ?? 0
    letgos = hold.letgos ?? 0
    last = hold.lastHandback
    rejoin = ageS <= HoldStatus.freshFor ? hold.rejoin : nil
    self.ageS = ageS
  }

  /// The counts are from a status that is no longer fresh.
  public var stale: Bool { ageS > HoldStatus.freshFor }

  /// "Proving its first frames" / "Waiting for a straight wheel".
  public var rejoinText: String? {
    switch rejoin {
    case "proving": "Rejoining: proving first frames"
    case "waiting": "Rejoining: waiting for a straight wheel"
    case nil: nil
    case let other?: "Rejoining: \(other)"
    }
  }

  /// "Handed back 7× · 2 rejoins gave up".
  public var countText: String {
    var text = "Handed back \(handbacks)×"
    if letgos > 0 { text += " · \(letgos) rejoin\(letgos == 1 ? "" : "s") gave up" }
    return text
  }

  /// "Last: No answer · 12 s ago" (a rejoin that gave up says so).
  public var lastText: String? {
    guard let last else { return nil }
    let ago = Int((last.agoS + ageS).rounded())
    let when = ago < 90 ? "\(ago) s ago" : "\(ago / 60) min ago"
    return "Last: \(last.reason)\(last.driving ? "" : " (rejoin)") · \(when)"
  }
}
