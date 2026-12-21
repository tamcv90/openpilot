import Foundation
import JetlinkKit

/// What the USB loop and the sessions tell a host that suspends while the
/// comma is gone: the Python serve loop's `touch` and `idle` calls.
public enum GadgetIdleEvent: Sendable, Equatable {
  /// On the bus, whether or not it opens: the box must not sleep under it.
  case present
  /// No gadget and no comma served over any link: the only time to sleep.
  case absent
  /// A comma connected over any link, and that connection ended.
  case connected, disconnected
}

/// What the host running the server supplies besides the backend and the
/// gadget. The defaults are what the apps want; the Linux daemon fills them in.
public struct ServerHooks: Sendable {
  /// The host's sensors for WANT_STATE, the hello and STATE_RESP, `{}` with
  /// none, never zeros. Read on a thread of the server's own, so it may block.
  public var telemetry: @Sendable () -> [String: Any]
  /// "nominal", "fair", "serious" or "critical", for the benchmark's reports.
  public var thermal: @Sendable () -> String
  /// HELLO_RESP's `sleep_after`, the seconds without a gadget before this host
  /// suspends; 0, it never does, and the comma holds the gadget all park.
  public var sleepAfter: Double
  /// Hears every USB poll's presence and every connection's start and end.
  /// After `.absent` it may suspend, returning true once awake, and the loop
  /// then looks for the gadget at once: whatever woke the box is likely the comma.
  public var gadgetIdle: (@Sendable (GadgetIdleEvent) -> Bool)?
  /// A SHUTDOWN_REQ and its reason. nil, or a hook returning nil, refuses:
  /// ok:false, and the apps hear `.shutdownRequested`. A hook accepts by
  /// returning the power-off, which runs once the ok:true reply is written.
  public var shutdown: (@Sendable (_ reason: String) -> (@Sendable () -> Void)?)?
  /// After a frame answered INFER_FAILED for an error the backend marks fatal
  /// (`FatalEngineError`): the daemon exits 3 and systemd restarts it.
  public var fatal: (@Sendable (any Error) -> Void)?
  /// Offer FrameDecoder.codec in HELLO_RESP's `frame_codecs`, so a comma that
  /// can compresses each frame's image. Plain frames are taken either way.
  public var compressedFrames: Bool
  /// Offer frame datagrams over Wi-Fi too, not only the cable, so a comma
  /// sends each frame ahead of its request (FRAME_PART), compressed, and the
  /// vision trunk runs before the request comes. Needs `compressedFrames`:
  /// a frame ahead goes over Wi-Fi compressed or not at all.
  public var framesAheadOverWiFi: Bool
  /// HELLO_RESP's `pipeline`, read at each hello: whether the comma answers
  /// each frame with the one before (hold 80 ms), waits for it (46 ms), or
  /// picks by itself ("auto"). nil leaves out the key: the comma's own setting stands.
  public var pipeline: (@Sendable () -> PipelineMode?)?
  /// HELLO_RESP's `compress_lan`, read at each hello: whether a comma that
  /// dialed over Ethernet compresses its frames (and frames ahead). Off, it
  /// sends them plain, ahead on the stream all the same. Only with
  /// `compressedFrames`, which stays the master switch; nil leaves it out.
  public var compressOverLAN: (@Sendable () -> Bool)?

  public init(
    telemetry: @escaping @Sendable () -> [String: Any] = { [:] },
    thermal: @escaping @Sendable () -> String = { platformThermal() },
    sleepAfter: Double = 0,
    gadgetIdle: (@Sendable (GadgetIdleEvent) -> Bool)? = nil,
    shutdown: (@Sendable (_ reason: String) -> (@Sendable () -> Void)?)? = nil,
    fatal: (@Sendable (any Error) -> Void)? = nil,
    compressedFrames: Bool = true,
    framesAheadOverWiFi: Bool = false,
    pipeline: (@Sendable () -> PipelineMode?)? = nil,
    compressOverLAN: (@Sendable () -> Bool)? = nil
  ) {
    self.telemetry = telemetry
    self.thermal = thermal
    self.sleepAfter = sleepAfter
    self.gadgetIdle = gadgetIdle
    self.shutdown = shutdown
    self.fatal = fatal
    self.compressedFrames = compressedFrames
    self.framesAheadOverWiFi = framesAheadOverWiFi
    self.pipeline = pipeline
    self.compressOverLAN = compressOverLAN
  }
}
