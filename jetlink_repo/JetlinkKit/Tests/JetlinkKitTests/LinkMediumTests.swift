import Foundation
import JetlinkKit
import Testing

/// How the comma's link is carried, as the apps show it.
struct LinkMediumTests {
  @Test("LAN Only accepts local Ethernet without a path monitor match, never the Pixel Wi-Fi or USB gadget")
  func localOnlyEthernet() {
    let lan = ("en9", "192.168.61.2")
    let others = [("en0", "192.168.43.5"), ("bridge100", "172.20.10.1"), ("utun1", "10.0.0.1"),
                  ("en4", "192.168.60.2"), ("en3", "0.0.0.0")]
    #expect(PhoneNetwork.ethernetHost(candidates: others, wiredNames: [], lastConnected: nil) == nil)
    #expect(PhoneNetwork.ethernetHost(candidates: others + [lan], wiredNames: [], lastConnected: nil) == lan.1)
    #expect(PhoneNetwork.ethernetHost(candidates: others, wiredNames: ["en9"], lastConnected: lan.1) == nil)
  }

  @Test("A new DHCP address replaces the link-local alias and a stale remembered IP")
  func ethernetChanges() {
    let alias = ("en9", "169.254.1.10"), lan = ("en9", "192.168.61.2"), other = ("en3", "10.0.0.2")
    #expect(PhoneNetwork.ethernetHost(candidates: [alias], wiredNames: [], lastConnected: nil) == alias.1)
    #expect(PhoneNetwork.ethernetHost(candidates: [alias, lan], wiredNames: [], lastConnected: alias.1) == lan.1)
    #expect(PhoneNetwork.ethernetHost(candidates: [other, lan], wiredNames: ["en9"], lastConnected: nil) == lan.1)
    #expect(PhoneNetwork.ethernetHost(candidates: [other, lan], wiredNames: [], lastConnected: lan.1) == lan.1)
    #expect(PhoneNetwork.ethernetHost(candidates: [other], wiredNames: ["en9"], lastConnected: lan.1) == other.1)
  }

  @Test("LAN stays selected when the phone joins Wi-Fi and waits when unplugged")
  func incomingNetwork() {
    let lan = "192.168.61.2", wifi = "192.168.43.5"
    #expect(PhoneNetwork.automatic.listenerHost(ethernet: nil, wifi: nil) == "0.0.0.0")
    #expect(PhoneNetwork.lan.listenerHost(ethernet: lan, wifi: nil) == lan)
    #expect(PhoneNetwork.lan.listenerHost(ethernet: lan, wifi: wifi) == lan)
    #expect(PhoneNetwork.lan.listenerHost(ethernet: nil, wifi: wifi) == nil)
    #expect(PhoneNetwork.wifi.listenerHost(ethernet: lan, wifi: wifi) == wifi)
    #expect(PhoneNetwork.wifi.listenerHost(ethernet: lan, wifi: nil) == nil)
  }

  @Test(
    "A USB speed as Linux names it gives its generation",
    arguments: [
      ("super-speed-plus", LinkMedium.usb3), ("super-speed", .usb3), ("high-speed", .usb2), ("full-speed", .usb1), ("UNKNOWN", .usb),
    ])
  func usbSpeeds(speed: String, medium: LinkMedium) {
    #expect(LinkMedium(usbSpeed: speed) == medium)
  }

  @Test("A hello's link names the medium, or nothing")
  func helloLinks() {
    #expect(LinkMedium(link: ["kind": "cable", "usb_speed": "high-speed"]) == .usb2)
    #expect(LinkMedium(link: ["kind": "usb", "usb_speed": "super-speed"]) == .usb3)
    #expect(LinkMedium(link: ["kind": "usb"]) == .usb)
    // before a hello: the comma's cable address at the far end is the cable
    #expect(LinkMedium(tcpPeer: "192.168.60.1:5599") == .usb)
    #expect(LinkMedium(tcpPeer: "10.0.0.5:40000") == .tcp)
    #expect(LinkMedium(tcpPeer: "192.168.60.4:50000") == .tcp)
    #expect(LinkMedium(link: ["kind": "tcp"]) == .tcp)
    #expect(LinkMedium(link: ["kind": "pigeon"]) == nil)
    #expect(LinkMedium(link: nil) == nil)
  }

  @Test("Only USB 2 and 1 are slow enough to warn about")
  func slowLinks() {
    #expect(LinkMedium.allCases.filter(\.isSlow) == [.usb2, .usb1])
    #expect(LinkMedium.usb2.advice?.hasPrefix("USB 2 costs") == true)
    #expect(LinkMedium.usb3.advice == nil)
  }

  @Test("A link event from a server that predates the field has no medium")
  func olderServers() throws {
    let old = try JSONDecoder().decode(LinkEvent.self, from: Data(#"{"state":"connected","detail":"","peer":"usb"}"#.utf8))
    #expect(old.linkMedium == nil)
    let new = try JSONDecoder().decode(LinkEvent.self, from: Data(#"{"state":"connected","detail":"","peer":"usb","medium":"usb2"}"#.utf8))
    #expect(new.linkMedium == .usb2)
  }

  /// The phone's interfaces with the comma's LAN adapter in: iOS calls it
  /// "USB 10/100/1000 LAN", an en* other than en0.
  static let interfaces: [(name: String, address: String)] = [
    ("en0", "192.168.68.53"), ("bridge100", "172.20.10.1"), ("en9", "192.168.61.2"), ("en2", "192.168.60.2"),
  ]

  @Test(
    "A TCP link is named by the network its local address is on",
    arguments: [
      ("192.168.68.53", "Wi-Fi"), ("172.20.10.1", "Personal Hotspot"), ("192.168.61.2", "LAN"), ("192.168.60.2", "USB"),
      ("10.0.0.9", "Wi-Fi"),
    ])
  func phoneTitles(local: String, title: String) {
    #expect(LinkMedium.tcp.phoneTitle(local: local, interfaces: Self.interfaces) == title)
  }

  @Test("Without a local address TCP stays Wi-Fi, and USB keeps its generation")
  func phoneTitlesWithout() {
    #expect(LinkMedium.tcp.phoneTitle(local: nil, interfaces: Self.interfaces) == "Wi-Fi")
    #expect(LinkMedium.usb3.phoneTitle(local: "192.168.61.2", interfaces: Self.interfaces) == "USB 3")
  }

  @Test("A link event's local address round-trips, and an older event has none")
  func localAddress() throws {
    let event = LinkEvent(state: .connected, detail: "", peer: "192.168.61.1:40000", medium: "tcp", local: "192.168.61.2")
    let back = try JSONDecoder().decode(LinkEvent.self, from: JSONEncoder().encode(event))
    #expect(back.local == "192.168.61.2")
    let old = try JSONDecoder().decode(LinkEvent.self, from: Data(#"{"state":"connected","detail":"","peer":"x:1","medium":"tcp"}"#.utf8))
    #expect(old.local == nil)
  }
}

@Test func lanIsOfferedOnlyToAWirelessSessionInAuto() {
  #expect(PhoneNetwork.automatic.offersLAN(linkTitle: "Wi-Fi", ethernet: "192.168.61.2"))
  #expect(PhoneNetwork.automatic.offersLAN(linkTitle: "Personal Hotspot", ethernet: "192.168.61.2"))
  #expect(!PhoneNetwork.automatic.offersLAN(linkTitle: "LAN", ethernet: "192.168.61.2"))
  #expect(!PhoneNetwork.automatic.offersLAN(linkTitle: "Wi-Fi", ethernet: nil))
  #expect(!PhoneNetwork.wifi.offersLAN(linkTitle: "Wi-Fi", ethernet: "192.168.61.2"))
}
