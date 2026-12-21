import Foundation
import JetlinkKit

/// One framed, ordered message channel to one comma: a TCP connection, or bulk
/// transfers to the comma's USB gadget. The session speaks to either the same
/// way; only how the bytes are framed on the way differs.
public protocol MessageLink: AnyObject, Sendable {
  /// Who is on the other end, for the link event and the log.
  var peer: String { get }
  /// How the link is carried, as this end sees it; the comma's hello may say
  /// better (a phone's cable is TCP over USB).
  var medium: LinkMedium? { get }
  /// Is the link up as soon as it is open? A TCP connection is someone
  /// dialing; the USB gadget is on the bus whether or not anything on the
  /// comma serves it, so over USB the link is up on the comma's first message.
  var connectsOnOpen: Bool { get }
  /// The next message. Its payload is a view into the link's receive buffer,
  /// valid only until the next `recv()`.
  func recv() throws -> Message
  /// One message, `parts` concatenated as its payload, from the caller's storage.
  func sendParts(_ type: Wire.Msg, seq: UInt32, parts: UnsafeBufferPointer<UnsafeRawBufferPointer>, flags: Wire.Flag) throws
  /// Wakes a `recv()` blocked on another thread, which then throws.
  func shutdown()
  func close()
  /// A port and a new token for frames as datagrams, or nil where the link
  /// has none: a phone's cable, or its Wi-Fi when `wifi`
  /// (`TCPTransport.offerDatagrams`).
  func offerDatagrams(wifi: Bool) -> (port: UInt16, token: UInt32)?
  /// This end's own IPv4 address on a TCP link, for the link event
  /// (`LinkEvent.local`); nil over USB.
  var localAddress: String? { get }
  /// Is input already waiting to be read, this moment? For FrameTiming only.
  var inputWaiting: Bool { get }
  /// The socket's receive side now, for PhoneTiming; nil where there is none.
  var socketReceive: SocketReceive? { get }
}

/// A TCP socket's receive side at one moment (PhoneTiming).
public struct SocketReceive: Sendable {
  /// Bytes read into the socket but not yet by the app.
  public var waitingBytes: Int
  /// The window this end advertises, in bytes.
  public var windowBytes: Int
  /// SO_RCVBUF as the kernel has it.
  public var bufferBytes: Int
  /// The kernel's smoothed RTT for this connection, ms.
  public var srttMs: Int
}

extension MessageLink {
  public func offerDatagrams(wifi: Bool) -> (port: UInt16, token: UInt32)? { nil }
  public var localAddress: String? { nil }
  public var inputWaiting: Bool { false }
  public var socketReceive: SocketReceive? { nil }

  public func send(_ type: Wire.Msg, seq: UInt32, parts: [UnsafeRawBufferPointer] = [], flags: Wire.Flag = []) throws {
    try parts.withUnsafeBufferPointer { try sendParts(type, seq: seq, parts: $0, flags: flags) }
  }

  public func send(_ type: Wire.Msg, seq: UInt32, data: [Data], flags: Wire.Flag = []) throws {
    try withBuffers(data) { try send(type, seq: seq, parts: $0, flags: flags) }
  }

  public func sendJSON(_ type: Wire.Msg, seq: UInt32, _ object: [String: Any], flags: Wire.Flag = []) throws {
    try send(type, seq: seq, data: [JSONLine.encode(object)], flags: flags)
  }
}

/// `data`'s bytes as raw buffers, valid inside `body`.
func withBuffers<R>(_ data: [Data], _ body: ([UnsafeRawBufferPointer]) throws -> R) throws -> R {
  var buffers: [UnsafeRawBufferPointer] = []
  func recurse(_ index: Int) throws -> R {
    if index == data.count {
      return try body(buffers)
    }
    return try data[index].withUnsafeBytes { bytes in
      buffers.append(bytes)
      return try recurse(index + 1)
    }
  }
  return try recurse(0)
}

extension TCPTransport: MessageLink {
  public var medium: LinkMedium? { LinkMedium(tcpPeer: peer) }
  public var localAddress: String? { localIPv4 }
  public var inputWaiting: Bool { readable }
  public var connectsOnOpen: Bool { true }
}
