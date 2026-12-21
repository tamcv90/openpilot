import Foundation
import Testing

@testable import JetlinkKit

@Suite("LimitAlert")
struct LimitAlertTests {
  @Test("A limit that drops out and comes back is announced once")
  func flapping() {
    var a = LimitAlert()
    let t = Date(timeIntervalSince1970: 0)
    #expect(a.check(50, at: t) == 50)
    #expect(a.check(nil, at: t + 3) == nil)
    #expect(a.check(50, at: t + 6) == nil)
    #expect(a.check(50, at: t + 7) == nil)
    #expect(a.check(nil, at: t + 60) == nil)
    #expect(a.check(50, at: t + 200) == nil)
    #expect(a.check(60, at: t + 201) == 60)
    #expect(a.check(50, at: t + 202) == 50)
    #expect(a.check(nil, at: t + 203) == nil)
    #expect(a.check(50, at: t + 203 + LimitAlert.forgetAfter) == 50)
    #expect(a.check(0, at: t + 900) == nil)
  }
}
