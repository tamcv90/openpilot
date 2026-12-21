import Foundation
import Testing

@testable import JetlinkKit

@Suite("HoldStatus")
struct HoldStatusTests {
  @Test("LAN adapter speeds are optional and the early warp counts come from the comma")
  func lanDiagnostics() throws {
    let wire = #"{"driving":"big","lan":{"iface":"eth0","mbps":1000,"usb_mbps":480,"duplex":"full","compressed":false,"ahead":true,"used":97,"missed":3}}"#
    let data = try #require(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [String: Any])
    let lan = try #require(HoldStatus(json: data)?.lan)
    #expect(lan.ethernetMbps == 1000 && lan.usbMbps == 480 && lan.duplex == "full")
    #expect(lan.ahead && !lan.compressed && lan.used == 97 && lan.missed == 3)
    let unknown = try #require(HoldStatus(json: ["driving": "big", "lan": [
      "iface": "eth0", "mbps": -1, "ahead": false, "compressed": false]])?.lan)
    #expect(unknown.ethernetMbps == nil && unknown.usbMbps == nil && !unknown.ahead)
    #expect(HoldStatus(json: ["driving": "big"])?.lan == nil)
  }

  @Test("Reads the comma's JSON; the margin defaults to hold less P99")
  func parses() throws {
    let s = try #require(HoldStatus(json: ["hold_ms": 80, "pipelined": true, "p99_ms": 70.5, "held_window": 15, "held_allowed": 100, "in_a_row": 2, "in_a_row_limit": 12]))
    #expect(s.pipelined && s.marginMs == 9.5 && s.run == 2)
    #expect(s.fallbackText == "Held 15/100 in 10 s · run 2/12")
    #expect(HoldStatus(json: ["p99_ms": 30]) == nil)
  }

  @Test("Auto and the mode it is in; the old toggle's stored value")
  func auto() throws {
    let s = try #require(HoldStatus(json: ["hold_ms": 46, "p99_ms": 30, "pipelined": false, "auto": true]))
    #expect(s.auto && s.modeText == "Auto · fresh")
    #expect(HoldStatus(holdMs: 80, pipelined: true, p50Ms: 40, p99Ms: 60, maxMs: 70).modeText == "Pipelined")
    #expect(PipelineMode.stored(mode: nil, toggle: nil) == .auto)
    #expect(PipelineMode.stored(mode: nil, toggle: true) == .auto)
    #expect(PipelineMode.stored(mode: nil, toggle: false) == .off)
    #expect(PipelineMode.stored(mode: "always", toggle: false) == .always)
    #expect(PipelineMode.auto.wire as? String == "auto" && PipelineMode.off.wire as? Bool == false)
  }

  @Test("Under Auto, the hint says how far the comma is from switching")
  func autoHint() throws {
    let slow = try #require(HoldStatus(json: ["hold_ms": 80, "p99_ms": 50.4, "pipelined": true, "auto": true]))
    #expect(slow.autoHint == "Fresh needs a round trip under 36 ms, no held frame in 20 s")
    let fresh = try #require(HoldStatus(json: ["hold_ms": 46, "p99_ms": 30, "pipelined": false, "auto": true]))
    #expect(fresh.autoHint == "Back to pipelined if p90 > 42 ms or 2 frames held in 5 s")
    #expect(HoldStatus(holdMs: 80, pipelined: true, p50Ms: 40, p99Ms: 30, maxMs: 70).autoHint == nil)
  }

  @Test("A comma whose car cannot take the phone's set speed says so; an older one says nothing")
  func setSpeedSupport() throws {
    let no = try #require(HoldStatus(json: ["engaged": true, "set_kph": 60, "set_speed_ok": false]))
    #expect(no.setSpeedOK == false)
    let yes = try #require(HoldStatus(json: ["engaged": true, "set_kph": 60, "set_speed_ok": true]))
    #expect(yes.setSpeedOK == true)
    let old = try #require(HoldStatus(json: ["engaged": true, "set_kph": 60]))
    #expect(old.setSpeedOK == nil)
  }

  @Test("The car's state and the last command's outcome, when the comma sends them")
  func carState() throws {
    let s = try #require(HoldStatus(json: [
      "hold_ms": 80, "p99_ms": 50, "engaged": true, "lat_active": true, "wheel": "override",
      "driving": "big", "set_kph": 60, "limit_kph": 50, "limit_src": "car", "v_kph": 62, "tire_bar": [2.4, 2.5, NSNull(), 2.3], "tire_warn": false, "cmd": ["id": 7, "result": "rejected:no_cruise"],
    ]))
    #expect(s.engaged == true && s.latActive == true && s.wheel == "override" && s.driving == "big" && s.setKph == 60)
    #expect(s.limitKph == 50 && s.limitSource == "car" && s.vKph == 62)
    #expect(s.tireBar?.count == 4 && s.tireBar?[0] == 2.4 && s.tireBar?[2] == nil && s.tireWarn == false)
    #expect(s.command == CommandResult(id: 7, result: "rejected:no_cruise") && s.command?.rejected == true)
    let old = try #require(HoldStatus(json: ["hold_ms": 80, "p99_ms": 50]))
    #expect(old.engaged == nil && old.command == nil)
    #expect(CarCommand(id: 1, kph: 150).kph == 130 && CarCommand(id: 1, kph: 5).kph == 30)
    #expect(CarCommand(id: 3, kph: 40).json["cmd"] as? String == "set_speed")
    #expect(CarCommand.step(set: 63, speed: nil, by: -10) == 60 && CarCommand.step(set: 63, speed: nil, by: 10) == 70)
    #expect(CarCommand.step(set: 60, speed: 80, by: -10) == 50 && CarCommand.step(set: 60, speed: nil, by: 10) == 70)
    #expect(CarCommand.step(set: nil, speed: 47, by: 10) == 50 && CarCommand.step(set: 30, speed: nil, by: -10) == 30)
    #expect(CarCommand.step(set: 130, speed: nil, by: 10) == 130 && CarCommand.step(set: 100, speed: nil, by: 10) == 110 && CarCommand.step(set: nil, speed: nil, by: 10) == nil)
    #expect(CommandResult(id: 1, result: "rejected:unsupported").rejected && CommandResult(id: 1, result: "shadow").text == "Logged only (test mode)")
  }

  @Test("Hand-back counts and the last reason, kept with their age")
  func handbacks() throws {
    let old = try #require(HoldStatus(json: ["hold_ms": 80, "p99_ms": 40]))
    #expect(HandbackInfo(old) == nil)
    let hold = try #require(HoldStatus(json: [
      "hold_ms": 80, "p99_ms": 40, "handbacks": 7, "letgos": 1, "rejoin": "waiting",
      "last_handback": ["code": "stall", "text": "held 12 frames in a row", "ago_s": 4, "driving": true],
    ]))
    #expect(hold.handbacks == 7)
    #expect(hold.lastHandback?.reason == "No answer")
    let fresh = try #require(HandbackInfo(hold, ageS: 1))
    #expect(fresh.rejoinText == "Rejoining: waiting for a straight wheel")
    #expect(fresh.countText == "Handed back 7× · 1 rejoin gave up")
    #expect(fresh.lastText == "Last: No answer · 5 s ago")
    let stale = try #require(HandbackInfo(hold, ageS: 20))
    #expect(stale.stale)
    #expect(stale.rejoin == nil)
    #expect(stale.lastText == "Last: No answer · 24 s ago")
  }

  @Test("Without the margin it is the car's state only; with nothing at all, nil")
  func carOnly() throws {
    #expect(HoldStatus(json: ["frame": 3]) == nil)
    let car = try #require(HoldStatus(json: ["driving": "small", "engaged": true, "set_kph": 60, "cmd": ["id": 7, "result": "done"]]))
    #expect(!car.hasMargin)
    #expect(car.driving == "small" && car.setKph == 60 && car.command?.result == "done")
    let full = try #require(HoldStatus(json: ["hold_ms": 46, "p99_ms": 30]))
    #expect(full.hasMargin)
  }

  @Test("Auto per frame: its own label and the fresh share, no switching hint")
  func perFrame() throws {
    let hold = try #require(HoldStatus(json: [
      "hold_ms": 90, "p99_ms": 60, "pipelined": false, "auto": true, "per_frame": true, "fresh_pct": 40.4, "frames": 200,
    ]))
    #expect(hold.modeText == "Auto · per frame")
    #expect(hold.autoHint == "Fresh 40% of the last 200 frames")
    let old = try #require(HoldStatus(json: ["hold_ms": 46, "p99_ms": 30, "auto": true]))
    #expect(old.modeText == "Auto · fresh" && !old.perFrame)
  }

  @Test("Near the fallback at 75% of the held frames, or a run one short")
  func near() {
    var s = HoldStatus(holdMs: 46, p50Ms: 25, p99Ms: 30, maxMs: 40, heldWindow: 14, heldAllowed: 20, inARowMax: 3, inARowLimit: 5)
    #expect(!s.fallbackNear && !s.atRisk)
    s.heldWindow = 15
    #expect(s.fallbackNear && s.atRisk)
    s.heldWindow = 0
    s.inARowMax = 4
    #expect(s.fallbackNear)
    s.inARowMax = 0
    s.marginMs = -0.1
    #expect(!s.fallbackNear && s.atRisk)
  }

  @Test("A LAN retry is its own command, with its own answers")
  func lanRetry() {
    let command = LanRetryCommand(id: LanRetryCommand.idBase + 7)
    #expect(command.json["cmd"] as? String == "lan_retry")
    #expect(command.json["id"] as? Int == Int(command.id))
    #expect(CommandResult(id: command.id, result: "retrying").text == "Retrying 1000 Mbps…")
    #expect(CommandResult(id: command.id, result: "rejected:not_parked").text == "Stop and disengage first")
    #expect(CommandResult(id: command.id, result: "rejected:not_lan").text == "Not on a LAN cable")
  }
}

@Suite("Speed tap feedback")
struct SpeedTapTests {
  let start = Date(timeIntervalSince1970: 100)
  let command = CarCommand(id: 17, kph: 40)

  @Test("Expired status cannot turn a completed or refused tap into a timeout",
        arguments: ["done", "rejected:driver", "rejected:unsupported", "shadow"])
  func terminal(_ value: String) {
    var tap = SpeedTap(command: command, at: start, sent: true)
    let result = CommandResult(id: 17, result: value)
    tap.observe(result, now: start.addingTimeInterval(1))
    tap.observe(result, now: start.addingTimeInterval(4))
    tap.observe(nil, now: start.addingTimeInterval(5))
    let feedback = tap.feedback(now: start.addingTimeInterval(5))
    #expect(feedback?.text == result.text)
    #expect(feedback?.rejected == result.rejected)
    #expect(tap.feedback(now: start.addingTimeInterval(6)) == nil)
    #expect(tap.feedback(now: start.addingTimeInterval(60)) == nil)
  }

  @Test("Long adjustments can finish after a gap without retrying the tap")
  func pressing() {
    var tap = SpeedTap(command: command, at: start, sent: true)
    for second in 1...7 {
      let now = start.addingTimeInterval(Double(second))
      tap.observe(CommandResult(id: 17, result: "pressing"), now: now)
      #expect(tap.feedback(now: now)?.waiting == true)
    }
    #expect(tap.feedback(now: start.addingTimeInterval(11))?.text == "No confirmation received")
    let late = start.addingTimeInterval(12)
    tap.observe(CommandResult(id: 17, result: "done"), now: late)
    #expect(tap.feedback(now: late)?.text == "Set")
  }

  @Test("An unrelated command cannot confirm a new tap")
  func missing() {
    var tap = SpeedTap(command: command, at: start, sent: true)
    tap.observe(CommandResult(id: 16, result: "done"), now: start)
    #expect(tap.feedback(now: start)?.waiting == true)
    #expect(tap.feedback(now: start.addingTimeInterval(4))?.text == "No confirmation received")
    #expect(tap.feedback(now: start.addingTimeInterval(9)) == nil)
    let offline = SpeedTap(command: command, at: start, sent: false)
    #expect(offline.feedback(now: start)?.text == "Not sent: no comma")
    #expect(offline.feedback(now: start.addingTimeInterval(6)) == nil)
  }
}

@Suite("LAN retry tap feedback")
struct LanRetryTapTests {
  let start = Date(timeIntervalSince1970: 100)
  let command = LanRetryCommand(id: LanRetryCommand.idBase + 9)

  @Test("Retrying holds while the link renegotiates")
  func retrying() {
    var tap = LanRetryTap(command: command, at: start, sent: true)
    #expect(tap.feedback(now: start)?.text == "Sending…")
    tap.observe(CommandResult(id: command.id, result: "retrying"), now: start.addingTimeInterval(1))
    let feedback = tap.feedback(now: start.addingTimeInterval(2))
    #expect(feedback?.text == "Retrying 1000 Mbps…" && feedback?.waiting == true)
    #expect(tap.feedback(now: start.addingTimeInterval(20)) == nil)
  }

  @Test("A parked-only refusal and an old comma are told apart")
  func refusals() {
    var tap = LanRetryTap(command: command, at: start, sent: true)
    tap.observe(CommandResult(id: command.id, result: "rejected:not_parked"), now: start.addingTimeInterval(1))
    #expect(tap.feedback(now: start.addingTimeInterval(2))?.text == "Stop and disengage first")
    var old = LanRetryTap(command: command, at: start, sent: true)
    old.observe(CommandResult(id: command.id, result: "rejected:unsupported"), now: start)
    #expect(old.feedback(now: start)?.text == "This comma does not support it")
  }

  @Test("An unrelated command cannot confirm a retry")
  func missing() {
    var tap = LanRetryTap(command: command, at: start, sent: true)
    tap.observe(CommandResult(id: command.id - 1, result: "retrying"), now: start)
    #expect(tap.feedback(now: start)?.waiting == true)
    #expect(tap.feedback(now: start.addingTimeInterval(4))?.text == "No confirmation received")
    let offline = LanRetryTap(command: command, at: start, sent: false)
    #expect(offline.feedback(now: start)?.text == "Not sent: no comma")
    #expect(offline.feedback(now: start.addingTimeInterval(11)) == nil)
  }
}
