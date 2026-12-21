"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

A ModelState whose policy runs on the Jetson.

Everything that touches the car stays on the comma: cameras, calibration, the
warp, the parser, controlsd, panda, CAN. The Jetson is a pure function, warped
frames and context in, 18452 floats out, and holds no control state.

The split is at `run_policy`. The warp stays on the comma's GPU: its input is a
2 MB camera buffer already there and its output the 393 KB the link carries
anyway. The history queues live on the Jetson, shipping them would cost ~10 MB
a frame instead of ~0.5 MB. modeld runs its warp as a JIT of its own, and
the link runs the same one; see warp.

A model that keeps its own history (openpilot #38916, Cinque Terre V3 on)
takes the same warped frame and the same scalars; its hidden state never
leaves the Jetson, so there is no prev_feat to send back. The spec says which.

What openpilot's modeld reads off a ModelState comes from the fork's adapter
(ModelFace): comma's constants, parser, smoothing and action function.
tinygrad is warp.Warp's to import: only modeld has it.
"""
from __future__ import annotations

import os
import time
from collections import deque
from collections.abc import Callable
from dataclasses import dataclass

import numpy as np

from jetlink.openpilot import blackbox_file
from jetlink.protocol import NotFinite

SEND_RAW_PRED = os.getenv('SEND_RAW_PRED')
SLOW_FRAME = 0.05  # the full 20 Hz budget, not just the largest outliers
# How far into a frame end() waits for the reply before publishing the
# previous frame's output again (a held frame). Past this the camera frame
# would be dropped: modeld's own work around run() takes the rest of the 50 ms.
# A held frame is a plan one frame old, which the 10 s plan and the actuator
# delay both dwarf, where a dropped frame is the same stale plan plus a count
# toward selfdrived's modeldLagging. None waits the client's full deadline
HOLD_FRAME = 0.046
# Held frames the large model may make before it is behind rather than
# tailing: this many in a row, or more than HOLDS_ALLOWED within HOLD_WINDOW.
# A host at 40 ms a frame with a tail past 46 (an iPhone) holds a few frames
# in a hundred, each a plan one frame old; one at 60 ms holds every frame.
# More in a row than the client's deadline (link.INFERENCE_TIMEOUT, 0.2 s)
# lets a quiet host run to, so a run of holds is always a host that answers,
# late; one that has stopped answering fails the link first
# (JetlinkClient.infer_begin), as a lost link
HOLDS_IN_A_ROW = 5
HOLDS_ALLOWED = 20
HOLD_WINDOW = 10.0
# The first frames after a swap, which the fork holds engagement off for (a
# second at 20 Hz): a single held frame among them is behind. A host cold from
# a reconnect proves itself here, before anyone can engage, rather than at the
# wheel, where a slow host's return is a soft disable within a second
PROVING_FRAMES = 20
# the first of them never hand back, held or not: the first after a join
# carries the history reset, and a Mac's is ~100 ms of CoreML warm-up. A
# single slow frame later is the comma's own stall, a warp or a send, which
# handing back would not fix; only held frames say the host is behind
SETTLING_FRAMES = 3
# Pipelined (over Wi-Fi only, unless settings.PIPELINE_OFF_FILE): every frame publishes
# the previous frame's answer rather than racing its own against HOLD_FRAME,
# so a reply has a frame and a hold (about 87 ms from its send) instead of
# about 37. Each frame asks the model for its action this much later
# (action_t), and the plan is read this much further along
# (get_action_from_model), so a plan one frame old drives the car where its
# own frame's would have. A plan two frames old is a held frame as ever
PIPELINE_SHIFT = 0.05
# How far into a pipelined frame it waits for the previous frame's answer,
# from its warp's start, where HOLD_FRAME is the frame's own. That answer
# went out a frame earlier, so this still gives it about 73 ms from its send,
# and modeld keeps 20 ms of its 50: at HOLD_FRAME every big frame took 47-48
# ms and a little jitter dropped a camera frame (an invalid cameraOdometry,
# then commIssue and locationdTemporaryError while engaged, drive f8)
PIPELINE_HOLD = 0.030
# Per frame (pipeline mode 'auto', 2026-12-15): each frame waits for its own
# answer up to ADAPTIVE_HOLD from its warp's start and publishes it, fresh;
# past that it publishes the newest answer it has, one frame late as a rule,
# read PIPELINE_SHIFT further along per frame of age, as a pipelined frame
# reads it. A fast phone gets a fresh plan every frame, a slow one costs a
# late plan on the frames it is slow for, never a dropped camera frame:
# HOLD_FRAME left modeld 4 ms, and a slow phone over the cable dropped camera
# frames into comma_busy hand-backs; pipelined made every frame a late one
ADAPTIVE_HOLD = 0.040
# the most frames a held plan is read further along (get_action_from_model,
# pipelined): 0.6 s, the slow-speed hold limit; older than that it hands back
MAX_PLAN_AGE = 12


class AutoPipeline:
  """Pipelined only while the phone is slow. A fresh frame (its own answer)
  is 50 ms newer, so it is what a fast phone should give; a slow one should
  rather publish a frame late than miss HOLD_FRAME, which held frames and
  then a hand back to the small model (a hard brake, often) punish.

  Every reply's round trip, with the frame's time before its send, is what
  a fresh frame would have taken (`estimate`), pipelined or not. Fresh, it
  goes pipelined at UP_HELD held frames in UP_WINDOW, or when UP_P90 of the
  last UP_FRAMES estimates passes UP_LINE; pipelined, it goes back once
  DOWN_FRAMES estimates in a row had their DOWN_P99 under DOWN_LINE, no frame
  was held in DOWN_QUIET, and DWELL has passed since it last switched. A
  switch moves the plan 50 ms, as one held frame does, and the plan is read
  that much further along while pipelined (PIPELINE_SHIFT)."""
  UP_HELD = 2
  UP_WINDOW = 5.0
  UP_FRAMES = 40
  UP_P90 = 0.90
  UP_LINE = 0.042
  DOWN_FRAMES = 400
  DOWN_P99 = 0.99
  DOWN_LINE = 0.036
  DOWN_QUIET = 20.0
  DWELL = 30.0

  def __init__(self, now: float):
    self.switched = now
    self.held: deque[float] = deque()
    self.estimates: deque[float] = deque(maxlen=self.DOWN_FRAMES)
    self.switches = 0

  def note(self, estimate: float | None, held: bool, now: float) -> None:
    if estimate is not None:
      self.estimates.append(estimate)
    if held:
      self.held.append(now)
    while self.held and now - self.held[0] > max(self.UP_WINDOW, self.DOWN_QUIET):
      self.held.popleft()

  @staticmethod
  def _pct(values, q: float) -> float:
    s = sorted(values)
    return s[int(q * (len(s) - 1))]

  def decide(self, pipelined: bool, now: float) -> str | None:
    """Why to switch now, or None to stay."""
    if not pipelined:
      recent = sum(1 for t in self.held if now - t <= self.UP_WINDOW)
      if recent >= self.UP_HELD:
        return f'{recent} held frames in {self.UP_WINDOW:.0f} s'
      last = list(self.estimates)[-self.UP_FRAMES:]
      if len(last) >= self.UP_FRAMES and self._pct(last, self.UP_P90) > self.UP_LINE:
        return f'p90 of the last {self.UP_FRAMES} frames {self._pct(last, self.UP_P90) * 1e3:.1f} ms'
      return None
    if now - self.switched < self.DWELL or len(self.estimates) < self.DOWN_FRAMES:
      return None
    if any(now - t <= self.DOWN_QUIET for t in self.held):
      return None
    p99 = self._pct(self.estimates, self.DOWN_P99)
    if p99 < self.DOWN_LINE:
      return f'p99 of the last {self.DOWN_FRAMES} frames {p99 * 1e3:.1f} ms'
    return None

  def switch(self, now: float) -> None:
    self.switched = now
    self.switches += 1
    self.estimates.clear()


@dataclass(frozen=True)
class HoldRules:
  """When held frames say the large model is behind, for a link whose round
  trip sits at HOLD_FRAME rather than well under it: a phone over its Wi-Fi
  hotspot, where about one frame in five came back past it while the model
  itself ran in 24 ms. The joining model passes WIFI to a large model it
  dials over the network; None is the module's constants above, unchanged.

  - `settling`, `proving`: as SETTLING_FRAMES and PROVING_FRAMES. A phone
    over a hotspot answers the first frame after an idle wait in 52-97 ms and
    the next ones just past HOLD_FRAME while it catches up after the reset;
    with 3 and 20, every join handed back by frame 26. Joins happen only
    while nothing is in control, so a longer warm-up is a plan nobody drives
    on, and the 15 strict frames after it still prove the host.
  - `proving_allowed`, `proving_in_a_row`: held frames the proof past
    `settling` may make, all told and running. With a fifth of frames held,
    a proof that allowed none passed about 3 % of the time.
  - below `slow_speed` (m/s, as modeld writes v_ego) `in_a_row_slow` and
    `allowed_slow` stand in for HOLDS_IN_A_ROW and HOLDS_ALLOWED: a plan 0.6 s
    old moves the car 10 m at 60 km/h, and the 10 s plan dwarfs it. An
    unknown speed is the strict limit.
  - `one_late_is_on_time`: a held frame whose plan is one frame old (the
    previous frame's reply, read late) is not a hold. Over a hotspot more
    than half the frames come back that way, the round trip at 38-41 ms
    against the 36-38 ms left of HOLD_FRAME after the warp and the send.
    Such a plan was 0.006 m/s^2 of lateral acceleration from the frame's own
    answer at the median and 0.22 at the 99th percentile below 60 km/h, 0.06
    above; a plan two or more frames old, or one whose age is unknown,
    counts as before.
  """
  settling: int
  proving: int
  proving_allowed: int
  proving_in_a_row: int
  in_a_row: int
  allowed: int
  slow_speed: float
  in_a_row_slow: int
  allowed_slow: int
  one_late_is_on_time: bool


WIFI = HoldRules(settling=40, proving=55, proving_allowed=3, proving_in_a_row=3, in_a_row=HOLDS_IN_A_ROW,
                 allowed=HOLDS_ALLOWED, slow_speed=60 / 3.6, in_a_row_slow=12, allowed_slow=100,
                 one_late_is_on_time=True)


def strict() -> HoldRules:
  """The module's constants as HoldRules, read now (tests patch them)."""
  return HoldRules(settling=SETTLING_FRAMES, proving=PROVING_FRAMES, proving_allowed=0, proving_in_a_row=1,
                   in_a_row=HOLDS_IN_A_ROW, allowed=HOLDS_ALLOWED, slow_speed=0.0, in_a_row_slow=HOLDS_IN_A_ROW,
                   allowed_slow=HOLDS_ALLOWED, one_late_is_on_time=False)


# frames between asks for the server's telemetry, which rides on the response:
# every second one, as modeld sent a chestnut's state (20 Hz over 10 Hz)
TELEMETRY_EVERY = 2
# telemetry goes to the log at most this often
TELEMETRY_PERIOD = 1.0
# and the round trips of the frames answered in between (client.rtt_stats),
# with what compression saved, this often
RTT_LOG_PERIOD = 10.0
# frames Trips keeps the timings of: a minute at 20 Hz
TRIPS_KEPT = 1200
# HOLD_STATUS to the server: how often, and over how many of the last frames its percentiles are
HOLD_STATUS_PERIOD = 1.0
HOLD_STATUS_FRAMES = 200
# frames whose warp start and send are kept for the pipelined status (_frame_times)
FRAME_TIMES_KEPT = 16
# frames the black box keeps (BlackBox): 2 s, longer than a hand-back's run
BLACKBOX_FRAMES = 40
# the phone's own state (its telemetry) the black box's header carries
BLACKBOX_PHONE_KEYS = ('app', 'carplay', 'phone_scene', 'locked', 'keepalive', 'keepalive_restarts',
                       'keepalive_last', 'thermal', 'low_power', 'link_iface',
                       # its own timings over its last second (jetlink-vf c14337c), ms
                       'recv_p50_ms', 'recv_max_ms', 'decode_p50_ms', 'decode_max_ms', 'queue_max_ms',
                       'reply_max_ms', 'gap_max_ms', 'frames',
                       # its TCP receive side (jetlink-vf 9d5f9bf): window, unread backlog, buffer, its rtt
                       'rcv_wnd_min_kb', 'backlog_max_kb', 'rcvbuf_kb', 'srtt_ms')


class BlackBox:
  """The last BLACKBOX_FRAMES frames as the comma saw them, to the log when
  the large model hands back or lets go: enough to say which end a run of
  held frames came from. Per frame: was it sent, held and how old the plan
  was, how long the frame waited, the server's own time on the newest reply,
  and the socket then (Transport.link_sample): bytes not yet acked by the
  phone (still on their way to it) and received but unread, segments
  unacked and lost, retransmits since the frame before, ms since the
  phone's last ACK and last data, and the kernel's rtt. One getsockopt and
  two ioctls a frame."""

  def __init__(self):
    self.rows: deque[str] = deque(maxlen=BLACKBOX_FRAMES)
    self._retrans: int | None = None
    self._t0: float | None = None

  def note(self, frame_id: int, sent: bool, held: bool, age: int | None, t0: float, t4: float,
           server_us: int, sample) -> None:
    gap = 0.0 if self._t0 is None else (t0 - self._t0) * 1e3
    self._t0 = t0
    row = (f"{frame_id}{'H' if held else '.'}{'-' if age is None else age}{'' if sent else 'S'}"
           f" g{gap:.0f} w{(t4 - t0) * 1e3:.0f} s{server_us / 1e3:.0f}")
    if sample is not None:
      outq, inq, unacked, lost, retrans, ack_ago, data_ago, rtt_us = sample
      new = 0 if self._retrans is None else retrans - self._retrans
      self._retrans = retrans
      row += (f" o{outq // 1024} i{inq // 1024} u{unacked} l{lost} r{new} a{ack_ago} d{data_ago}"
              f" t{rtt_us / 1e3:.0f}")
    self.rows.append(row)

  def line(self, why: str, phone: dict | None) -> str:
    state = ' '.join(f'{k}={phone[k]}' for k in BLACKBOX_PHONE_KEYS if phone and k in phone)
    return (f"jetlink: blackbox ({why}) phone [{state}] frame held/age S=unsent g=gap w=wait s=server"
            f" o=outq_kb i=inq_kb u=unacked l=lost r=retrans a=ack_ago_ms d=data_ago_ms t=rtt_ms: "
            + ' | '.join(self.rows))
# seconds HOLD_STATUS repeats a command's outcome, so a lost status still says it
CMD_SHOWN = 5.0


class Trips:
  """What the comma measures of its frames over the link: the whole run, warp
  to parsed output, which is the frame as modeld waits on it, against the
  server's own total, which is all the server can see. Summarised for the
  leave (JetlinkClient.leave), so a phone's log carries the half of the frame
  budget it cannot measure. Bounded to the last TRIPS_KEPT frames."""

  def __init__(self):
    self.frames = 0          # frames waited for and published
    self.over = 0            # frames past SLOW_FRAME, the whole 20 Hz budget
    self.held = 0            # frames whose reply was late and published the previous one
    self.started = time.monotonic()
    self._whole_ms: deque[float] = deque(maxlen=TRIPS_KEPT)
    self._server_ms: deque[float] = deque(maxlen=TRIPS_KEPT)

  def record(self, whole_s: float, server_us: int) -> None:
    self.frames += 1
    if whole_s > SLOW_FRAME:
      self.over += 1
    self._whole_ms.append(whole_s * 1e3)
    self._server_ms.append(server_us / 1e3)

  def recent_ms(self, n: int) -> list[float]:
    """The whole frame (warp start to reply) of the last `n` frames, ms."""
    k = min(n, len(self._whole_ms))
    return list(self._whole_ms)[-k:] if k else []

  def summary(self) -> dict:
    """frames, over, held, span_s, and over the frames kept: p50_ms, p99_ms,
    max_ms of the whole frame and server_ms, the server's mean total."""
    out = {'frames': self.frames, 'over': self.over, 'held': self.held,
           'span_s': round(time.monotonic() - self.started, 1)}
    if self._whole_ms:
      whole = sorted(self._whole_ms)
      out.update(p50_ms=round(whole[len(whole) // 2], 1), p99_ms=round(whole[int(0.99 * (len(whole) - 1))], 1),
                 max_ms=round(whole[-1], 1), server_ms=round(sum(self._server_ms) / len(self._server_ms), 1))
    return out


@dataclass
class Frame:
  """One frame on its way to the host: when its warp started, was launched
  and finished, then its seq and send time once sent. The bytes are the
  warp's output (Warp.output)."""
  t0: float
  t1: float
  t2: float
  seq: int | None = None
  sent: float = 0.0
  telemetry: bool = False
  # the host already has this frame's image (ahead.AheadWarp)
  preloaded: bool = False


class JetlinkModelState:
  """Duck-types openpilot's modeld ModelState, and modeld_v2's where it differs.

  The small model is whatever bundle the user picked, on whichever modeld that
  bundle needs. sunnypilot's modeld_v2 reads constants, smoothing and the
  action function off the ModelState; stock modeld has them as module
  constants. This is comma's large model, so they are comma's.

  A frame is prepare(), send() and end(); run() is all three, as modeld calls
  it. The joining model (joining.JoiningModelState) reads `behind` after each
  frame.
  """

  prev_desire: np.ndarray  # for tracking the rising edge of the pulse

  def __init__(self, client, spec, warp, *, face, log, event, ahead=None, rules: HoldRules | None = None,
               pipeline: bool = False, auto_pipeline: bool = False, adaptive: bool = False,
               car_status: Callable[[], dict] | None = None,
               command: Callable[[dict], str] | None = None):
    self._log = log
    # the car's side of HOLD_STATUS (engaged, wheel, set speed), and what
    # answers the phone's COMMANDs; both the openpilot side's, None is none
    self._car_status = car_status
    # what HOLD_STATUS's percentiles are of, ms: a fresh frame's whole run
    # (as Trips), a pipelined one's answer from its own warp's start, against
    # the same hold_ms. Trips of a pipelined frame are only its own wait,
    # capped at PIPELINE_HOLD, which put the margin at ~49 ms whatever the
    # link did (drive 2026-12-15: ~20 hand-backs under a margin of ~49 ms)
    self._status_ms: deque[float] = deque(maxlen=HOLD_STATUS_FRAMES)
    # the warp start and the send of the last frames, by frame id
    self._frame_times: dict[int, tuple[float, float]] = {}
    # the last frames for the log at a hand-back (BlackBox)
    self.blackbox = BlackBox()
    self._blackbox_dumped = False
    # the joining model's hand-backs, for the phone (JoiningModelState._handback_status)
    self.handback_status: Callable[[], dict] | None = None
    self._command = command
    # {id, result} of the phone's last command, said in HOLD_STATUS for CMD_SHOWN
    self._cmd_result: dict | None = None
    self._cmd_at = 0.0
    # the last end() was the shadow's, behind the small model (driving 'small')
    self._unused = False
    # pipelined only while the phone is slow; starts pipelined (AutoPipeline)
    self.auto = AutoPipeline(time.monotonic()) if auto_pipeline else None
    self._rtt_seen = 0
    # publish the previous frame's answer, shifted PIPELINE_SHIFT (see there)
    self.pipeline = pipeline
    # (frame_id, seq) of the frame sent before this one, while pipelined
    self._prev: tuple[int, int] | None = None
    # frames between the plan published and this frame, while pipelined: 1
    # on time, more for a held one (unknown counts as 1), at most MAX_PLAN_AGE
    self.plan_age = 1
    # each frame its own answer when on time, else the newest, shifted (ADAPTIVE_HOLD)
    self.adaptive = adaptive and not pipeline
    # per frame: whether each of the last frames published its own answer
    self._fresh: deque[bool] = deque(maxlen=HOLD_STATUS_FRAMES)
    if self.adaptive:
      self.plan_age = 0
    # when held frames hand back (HoldRules); None is the strict constants
    self.rules = rules
    # warps each frame before camerad publishes it and sends it ahead, when
    # the host and the cameras allow (ahead.AheadWarp); None is every frame
    # warped and sent whole when modeld brings it
    self.ahead = ahead
    self._transforms: dict | None = None
    # (name, **fields): a structured log line, cloudlog.event on a comma
    self._event = event
    self.face = face
    # the joining model sets it from the small model before the first frame,
    # and modeld writes it every frame after
    self.lat_delay = 0.0
    self.constants = face.constants
    self.LAT_SMOOTH_SECONDS = face.lat_smooth_seconds
    self.LONG_SMOOTH_SECONDS = face.long_smooth_seconds
    self.PLANPLUS_CONTROL = 1.0
    self.get_action_from_model = face.get_action_from_model
    if pipeline or self.adaptive:
      inner = face.get_action_from_model

      def shifted(model_output, prev_action, lat_action_t, long_action_t, *rest):
        # the plan published is one frame old, or more when held: read it as
        # many frames further along. Fresh (AutoPipeline), as it is
        if not self.pipeline and not self.adaptive:
          return inner(model_output, prev_action, lat_action_t, long_action_t, *rest)
        shift = PIPELINE_SHIFT * self.plan_age
        return inner(model_output, prev_action, lat_action_t + shift, long_action_t + shift, *rest)
      self.get_action_from_model = shifted
      log.warning("jetlink: pipelined%s: each frame publishes the previous frame's answer, %.0f ms further along",
                  ' while the phone is slow' if auto_pipeline else '', PIPELINE_SHIFT * 1e3)
    if self.adaptive:
      log.warning("jetlink: per frame: each frame publishes its own answer when it is back within %.0f ms, "
                  "else the previous frame's, %.0f ms further along", ADAPTIVE_HOLD * 1e3, PIPELINE_SHIFT * 1e3)

    self.client = client
    self.spec = spec
    # not chestnut hardware, but the same role: modelV2.big, the UI and the
    # model manager key off this flag
    self.chestnut = True

    # a warp.Warp or the adapter's model_warp, loaded and warmed ahead: its
    # first call links the JIT, and this runs on modeld's frame thread. Frames
    # go out of its output as they are, over either transport
    self.warp = warp

    self.input_shapes = spec.input_shapes
    self.output_slices = spec.output_slices
    # from the spec, not ModelConstants: the server derives its history stride
    # from the same field
    self.frame_skip = spec.frame_skip

    # compile_modeld.make_input_queues' packed_npy_inputs, minus the warp's
    # inputs and the GPU queues the server owns; for a stateful graph, minus
    # prev_feat too
    self.packed = np.zeros(spec.packed_nelem, dtype=np.float32)
    self.npy = {k: self.packed[at].reshape(shape) for k, (at, shape) in spec.packed_layout.items()}

    self.prev_desire = np.zeros(face.desire_len, dtype=np.float32)
    self.parser = face.parser()
    # the camera buffers modeld hands over, whatever the graph calls its inputs
    self.vision_input_names = ['img', 'big_img']
    self._need_reset = True
    self._frame_id = 0
    self._last_logged = 0.0
    self._last_hold_logged = 0.0
    self._last_rtt_logged = time.monotonic()
    self.trips = Trips()
    # the frame prepared and not yet ended, if any
    self._frame: Frame | None = None
    # the newest output parsed, with what it parsed to: a held frame
    # publishes the dict again rather than parsing the array a second time,
    # which it must not, the parser's softmax working in place
    self._parsed: tuple[np.ndarray, dict] | None = None
    # when the large model held a frame, within HOLD_WINDOW, and how many in
    # a row; `behind` says why it should hand back after the last frame
    self._holds: deque[float] = deque()
    self._holds_in_a_row = 0
    # HOLD_STATUS: when last sent, and the longest run of held frames since
    self._last_status_sent = 0.0
    self._status_in_a_row_max = 0
    # held frames of the proof past its settling frames, all and running
    self._proving_holds = 0
    self._proving_run = 0
    # the car's speed (m/s), written by modeld before every frame through the
    # joining model; None until then, which keeps the strict limits
    self.v_ego: float | None = None
    self.behind: str | None = None
    # whether the last frame published the one before it: the runtime record's
    self.held = False

  def slice_outputs(self, model_outputs: np.ndarray, output_slices: dict[str, slice]) -> dict[str, np.ndarray]:
    return {k: model_outputs[np.newaxis, v] for k, v in output_slices.items()}

  def log_telemetry(self) -> None:
    """The server's health, piggybacked on the previous response, to the log
    at 1 Hz. chestnutState is comma's board on the wire and a Jetson's
    telemetry has no message of its own yet."""
    telemetry = self.client.last_state
    if not telemetry:
      return
    now = time.monotonic()
    if now - self._last_logged < TELEMETRY_PERIOD:
      return
    self._last_logged = now
    self._event("jetlinkTelemetry", dead=bool(self.client.dead), **telemetry)
    send = getattr(self.client.t, 'last_send', None)
    if send:
      self._event("jetlinkSend", nonce=self.client.nonce, frame=self._frame_id, totals=self.client.t.send_totals.copy(),
                  **send, **getattr(self.client, 'codec_stats', dict)())

  def _lan_status(self) -> dict:
    # Once per status or log interval. Re-read the adapter's rates: a link
    # that renegotiated after the dial must show its current speed, not the
    # one it had when the phone first answered. Report actual accepted early
    # warps, not just the server's capability (camera preparation may fail).
    info = getattr(self.client, 'lan_info', None)
    if not isinstance(info, dict) or not info:
      return {}
    refresh = getattr(self.client, 'lan_refresh', None)
    if callable(refresh):
      try:
        info = refresh() or info
      except Exception:
        # the cached snapshot still names the interface
        pass
    ahead = self.ahead
    return {**info, 'compressed': bool(self.client.compress), 'ahead': ahead is not None,
            'used': getattr(ahead, 'used', 0), 'missed': getattr(ahead, 'missed', 0)}

  def _log_rtt(self) -> None:
    """Every RTT_LOG_PERIOD, one line of the round trips of the frames
    answered in it, the server's time and the link's apart, with frames
    skipped and lost and the codec's numbers: on a phone over Wi-Fi, the
    link's share is what decides how many frames are held."""
    now = time.monotonic()
    if now - self._last_rtt_logged < RTT_LOG_PERIOD:
      return
    self._last_rtt_logged = now
    stats = getattr(self.client, 'rtt_stats', dict)()
    if stats:
      stats.update(getattr(self.client, 'codec_stats', dict)())
      stats.update(getattr(self.client.t, 'radio_stats', dict)())
      # pipelined, a reply is read a frame after its send whenever it came, so
      # rtt (and link) are ~50 ms by construction there, not the link's time
      stats['pipelined'] = int(bool(self.pipeline))
      stats.update({f'lan_{k}': v for k, v in self._lan_status().items()})
      self._log.warning("jetlink: rtt %s", ' '.join(f'{k}={v}' for k, v in stats.items()))
      phone = self.client.last_state or {}
      blackbox_file.FILE.write(f"rtt frame={self._frame_id} " + ' '.join(f'{k}={v}' for k, v in stats.items())
                               + ' phone ' + ' '.join(f'{k}={phone[k]}' for k in BLACKBOX_PHONE_KEYS if k in phone))

  def hold_status(self) -> dict:
    """How near the large model is to handing back, as this comma decides it
    (_note_hold): the hold line a frame's reply must beat, from its warp's
    start, the last frames against it, and held frames against the limits at
    this speed. For the phone to show (JetlinkClient.hold_status)."""
    rules = self.rules or strict()
    in_a_row, allowed = self._hold_limits(rules)
    now = time.monotonic()
    while self._holds and now - self._holds[0] > HOLD_WINDOW:
      self._holds.popleft()
    # per frame, an answer is in time until the next frame's line: one frame
    # late is a plan read further along, not a hold (as pipelined)
    hold_ms = (SLOW_FRAME + PIPELINE_HOLD if self.pipeline else SLOW_FRAME + ADAPTIVE_HOLD if self.adaptive
               else HOLD_FRAME) * 1e3
    out = {'hold_ms': round(hold_ms, 1), 'pipelined': bool(self.pipeline), 'auto': self.auto is not None or self.adaptive,
           'per_frame': self.adaptive, 'fresh_pct': self._fresh_pct(),
           'held_window': len(self._holds), 'held_allowed': allowed, 'window_s': HOLD_WINDOW,
           'in_a_row': self._holds_in_a_row, 'in_a_row_max': self._status_in_a_row_max, 'in_a_row_limit': in_a_row,
           'fast': self.v_ego is None or self.v_ego >= rules.slow_speed, 'frame': self._frame_id,
           'driving': 'small' if self._unused else 'big'}
    if lan := self._lan_status():
      out['lan'] = lan
    if self._car_status is not None:
      try:
        out.update(self._car_status())
      except Exception as e:
        self._log.warning("jetlink: car status failed: %s: %s", type(e).__name__, e)
    if self.handback_status is not None:
      try:
        out.update(self.handback_status())
      except Exception as e:
        self._log.warning("jetlink: hand-back status failed: %s: %s", type(e).__name__, e)
    if self._cmd_result is not None and now - self._cmd_at <= CMD_SHOWN:
      # the car's own word on the same or a later command (pressing, done) wins
      car = out.get('cmd')
      if not isinstance(car, dict) or not isinstance(car.get('id'), int) or car['id'] < (self._cmd_result.get('id') or 0):
        out['cmd'] = self._cmd_result
    whole = sorted(self._status_ms)
    if whole:
      p99 = whole[int(0.99 * (len(whole) - 1))]
      out.update(frames=len(whole), p50_ms=round(whole[len(whole) // 2], 1), p99_ms=round(p99, 1),
                 max_ms=round(whole[-1], 1), margin_ms=round(hold_ms - p99, 1))
    return out

  def _take_command(self) -> None:
    """Answer the phone's newest command, if one came: the openpilot side
    decides (and, for now, only logs); its outcome goes out at once."""
    take = getattr(self.client, 'take_command', None)
    cmd = take() if take is not None else None
    if cmd is None:
      return
    if self._command is None:
      result = 'rejected:unsupported'
    else:
      try:
        result = str(self._command(cmd))
      except Exception as e:
        self._log.warning("jetlink: command %s failed: %s: %s", cmd, type(e).__name__, e)
        result = 'rejected:error'
    self._cmd_result, self._cmd_at = {'id': cmd.get('id'), 'result': result}, time.monotonic()
    self._event('jetlinkCommand', cmd=str(cmd.get('cmd')), id=cmd.get('id'), result=result)
    self._last_status_sent = 0.0   # say it now, not up to a second later

  def _send_hold_status(self) -> None:
    self._status_in_a_row_max = max(self._status_in_a_row_max, self._holds_in_a_row)
    now = time.monotonic()
    if now - self._last_status_sent < HOLD_STATUS_PERIOD or not hasattr(self.client, 'hold_status'):
      return
    self._last_status_sent = now
    self.client.hold_status(self.hold_status())
    self._status_in_a_row_max = 0

  def prepare(self, bufs: dict, transforms: dict[str, np.ndarray], inputs: dict[str, np.ndarray]) -> None:
    """Take this frame up: start the warp, and while the GPU runs it, read
    what the host has answered so far (a held frame's late reply) and pack
    the rest of the inputs. send() puts it on the link and end() waits for
    its answer."""
    t0 = time.perf_counter()
    early = None
    if self.ahead is not None:
      early = self.ahead.take(bufs, transforms, self._frame_id + 1)
      if self.ahead.off() is not None:
        # A frame read too early may be in the host's history: start it over.
        # Not when none ever went ahead (a camera whose timing would not
        # measure, seconds into a drive): the history is then modeld's own
        # frames, and a reset would cost the driver the model for nothing.
        if self.ahead.used:
          self._need_reset = True
        self._log.warning("jetlink: frames warp when camerad publishes them from here: %s", self.ahead.summary())
        # its thread is gone with the reason: nothing left to ask each frame, or to stop
        self.ahead = None
    if early is None:
      self.warp.start(_address(bufs['img']), _address(bufs['big_img']), transforms['img'], transforms['big_img'])
    elif getattr(early, 'output', None) is not None:
      # a verifying run (ahead.verifying): the warp again, the way it always was, against what went ahead
      self.warp.start(_address(bufs['img']), _address(bufs['big_img']), transforms['img'], transforms['big_img'])
      self.warp.wait()
      self.ahead.compare(early, self.warp.output)
    t1 = time.perf_counter()
    # the GPU is warping; nothing below is an input to it
    self.client.drain()
    self._take_command()
    self.log_telemetry()
    self._log_rtt()
    self._send_hold_status()

    # Model decides when action is completed, so desire input is just a pulse triggered on rising edge.
    # Under whichever name the loop keyed it: stock modeld's desire_pulse, or a modeld_v2 bundle's own
    desire = inputs[next(k for k in inputs if k.startswith('desire'))]
    desire[0] = 0
    self.npy['desire'][:] = np.where(desire - self.prev_desire > .99, desire, 0)
    self.prev_desire[:] = desire
    self.npy['traffic_convention'][:] = inputs['traffic_convention']
    # pipelined, the answer is published a frame later: ask for the action then
    self.npy['action_t'][:] = inputs['action_t'] + (PIPELINE_SHIFT if self.pipeline else 0.0)

    # free again once infer_begin returns: the gadget's io_submit and the
    # cable's sendmsg have copied it by then, before the next warp writes it
    if early is None:
      self.warp.wait()
    self._transforms = transforms
    self._frame = Frame(t0, t1, time.perf_counter(), preloaded=early is not None)

  def send(self, want_telemetry: bool = False) -> None:
    """The prepared frame to the host. It asks for the server's telemetry
    when the log is due for it, or when told to: modeld asks on the frames it
    would have sent a chestnut's state on.

    With an output to hold, a frame the link cannot take without waiting for
    the host to drain earlier ones is not sent, and end() holds it: the same
    plan one frame old a late reply publishes, where waiting stalls the frame
    loop on a host that is behind."""
    frame = self._frame
    self._frame_id += 1
    frame.telemetry = want_telemetry or time.monotonic() - self._last_logged >= TELEMETRY_PERIOD
    try:
      # the image went ahead (ahead.AheadWarp), or goes in the request as it always has
      frame.seq = self.client.infer_begin(None if frame.preloaded else self.warp.output, self.packed, self._frame_id,
                                          reset=self._need_reset, want_state=frame.telemetry, skip_if_busy=self._can_hold,
                                          preloaded=frame.preloaded)
    except Exception:
      self._log.warning("jetlink: frame %d send failed: %s", self._frame_id, getattr(self.client.t, 'last_send', {}))
      raise
    frame.sent = time.perf_counter()
    self._frame_times[self._frame_id] = (frame.t0, frame.sent)
    self._frame_times.pop(self._frame_id - FRAME_TIMES_KEPT, None)
    if frame.seq is not None:
      self._need_reset = False
    if self.ahead is not None and (self._can_hold or not getattr(self.client.t, 'datagrams', False)):
      # This frame is with the kernel: the warp is free for the next one.
      # Over a phone's cable a frame ahead goes as datagrams, and its request
      # after it: a piece lost is the frame lost. So only once there is an
      # output to hold in its place, as for a frame sent whole there.
      self.ahead.plan(self._transforms, self._frame_id + 1)

  def end(self, after_enqueue: Callable[[], None] | None = None, unused: bool = False) -> dict[str, np.ndarray] | None:
    """The sent frame's output, as modeld blocks on a chestnut's, but not past
    HOLD_FRAME once there is an output to publish again: a frame that long
    is a dropped camera frame. Only a stall past the client's deadline, or an
    output that is not finite, raises, into the joining state's demotion to
    the small model.

    `unused` is a frame run behind the small model, whose output nobody
    publishes (joining's shadow): it never waits past HOLD_FRAME either, not
    even with no output yet (the first after a join), and gives None when it
    has none. Waiting out the round trip after the small model's own frame
    dropped a camera frame on every attempt."""
    frame, self._frame = self._frame, None
    self._unused = unused
    # publish health while the Jetson works
    if after_enqueue is not None:
      after_enqueue()
    waiting_from = time.perf_counter()
    if self.pipeline and not unused and self._can_hold:
      return self._end_pipelined(frame, waiting_from)
    self._prev = None if frame.seq is None else (self._frame_id, frame.seq)
    if frame.seq is None:
      model_output = None   # not sent (see send): held
    else:
      if self._can_hold:
        hold = self._hold_left(frame, ADAPTIVE_HOLD if self.adaptive and not unused else HOLD_FRAME)
      elif unused and HOLD_FRAME:
        hold = max(0.0, self._hold_left(frame))
      else:
        hold = None
      try:
        model_output = self.client.infer_end(frame.seq, hold=hold)
      except NotFinite:
        # answered, so the leave's summary counts it
        self.trips.record(time.perf_counter() - frame.t0, self.client.last_timings[2])
        raise
    t4 = time.perf_counter()
    held = self.held = model_output is None
    age = self._plan_age(held)
    if self.adaptive:
      self.plan_age = 0 if not held else 1 if age is None else min(max(age, 1), MAX_PLAN_AGE)
      if not unused:
        self._fresh.append(not held)
    self.behind = self._note_hold(held, age)
    self.trips.record(t4 - frame.t0, self.client.last_timings[2])
    if self.adaptive and held:
      # the answer published, a frame late, from its own warp's start (or the
      # wait of the first unanswered, past hold_ms): its wait for this frame's
      # own is always the line, which put every late frame at 41 of 40 ms
      answered = getattr(self.client, 'last_frame_id', None)
      trip = self._pipelined_trip(answered, age is None or age >= 2, t4)
      if trip is not None:
        self._status_ms.append(trip * 1e3)
    else:
      self._status_ms.append((t4 - frame.t0) * 1e3)
    self._note_box(frame, held, self._plan_age(held) if held else 0, t4)
    self._auto_pipeline(frame, held)
    if held and self.client.last_output is None:
      # unused, and nothing back yet: its reply is read by the next frame's drain
      return None
    return self._published(frame, held, model_output, waiting_from, t4)

  def _end_pipelined(self, frame: Frame, waiting_from: float) -> dict[str, np.ndarray]:
    """A pipelined frame (PIPELINE_SHIFT): the previous frame's answer,
    waited for no longer than this frame's hold. This frame's own stays out,
    for the next frame. Held when the newest answer is older than that."""
    prev, self._prev = self._prev, None if frame.seq is None else (self._frame_id, frame.seq)
    answered = getattr(self.client, 'last_frame_id', None)
    if prev is not None and (answered is None or answered < prev[0]):
      try:
        self.client.infer_end(prev[1], hold=max(0.0, PIPELINE_HOLD - (time.perf_counter() - frame.t0)))
      except NotFinite:
        self.trips.record(time.perf_counter() - frame.t0, self.client.last_timings[2])
        raise
    t4 = time.perf_counter()
    answered = getattr(self.client, 'last_frame_id', None)
    age = None if answered is None else max(0, self._frame_id - answered)
    held = self.held = age is None or age >= 2
    self.plan_age = 1 if age is None else min(max(age, 1), MAX_PLAN_AGE)
    self.behind = self._note_hold(held, age)
    self.trips.record(t4 - frame.t0, self.client.last_timings[2])
    self._note_box(frame, held, age, t4)
    trip = self._pipelined_trip(answered, held, t4)
    if trip is not None:
      self._status_ms.append(trip * 1e3)
    outputs = self._published(frame, held, None, waiting_from, t4, pipelined=True)
    self._auto_pipeline(frame, held)
    return outputs

  def _note_box(self, frame: Frame, held: bool, age: int | None, t4: float) -> None:
    """This frame into the black box, and the box to the log on the frame
    that says the large model is behind (once per model state)."""
    try:
      sample = getattr(getattr(self.client, 't', None), 'link_sample', lambda: None)()
      self.blackbox.note(self._frame_id, frame.seq is not None, held, age, frame.t0, t4,
                         self.client.last_timings[2], sample)
    except Exception as e:   # never the frame's problem
      self._log.warning("jetlink: black box failed: %s: %s", type(e).__name__, e)
      return
    if self.behind and not self._blackbox_dumped:
      self.dump_blackbox(self.behind)

  def dump_blackbox(self, why: str) -> None:
    """The black box to the log, once per model state: at its hand-back or
    let-go, or (from the joining model) a failed link."""
    if self._blackbox_dumped or not self.blackbox.rows:
      return
    self._blackbox_dumped = True
    line = self.blackbox.line(why, getattr(self.client, 'last_state', None))
    self._log.warning("%s", line)
    blackbox_file.FILE.write(line)

  def _fresh_pct(self) -> float | None:
    """Per frame: of the last frames, how many published their own answer, %."""
    if not self.adaptive or not self._fresh:
      return None
    return round(100.0 * sum(self._fresh) / len(self._fresh), 1)

  def _pipelined_trip(self, answered: int | None, held: bool, now: float) -> float | None:
    """For HOLD_STATUS, pipelined: the newest answer's round trip from its
    frame's warp start (its send's delay plus the client's last_rtt), or for
    a held frame the time the first unanswered frame has waited so far,
    which is past hold_ms. None when the frames' times are not known."""
    if held:
      times = self._frame_times.get((answered or 0) + 1)
      return None if times is None else now - times[0]
    times = self._frame_times.get(answered) if answered is not None else None
    if times is None:
      return None
    return (times[1] - times[0]) + getattr(self.client, 'last_rtt', 0.0)

  def _auto_pipeline(self, frame: Frame, held: bool) -> None:
    """Note this frame for AutoPipeline and switch for the next one if it says so."""
    if self.auto is None:
      return
    count = getattr(self.client, 'rtt_count', 0)
    estimate = None
    if count != self._rtt_seen and frame.seq is not None:
      self._rtt_seen = count
      estimate = (frame.sent - frame.t0) + getattr(self.client, 'last_rtt', 0.0)
    now = time.monotonic()
    self.auto.note(estimate, held, now)
    why = self.auto.decide(self.pipeline, now)
    if why is None:
      return
    self.auto.switch(now)
    self.pipeline = not self.pipeline
    self.plan_age = 1
    self._log.warning("jetlink: %s from the next frame: %s", 'pipelined' if self.pipeline else 'fresh', why)
    self._event("jetlinkPipeline", pipelined=self.pipeline, why=why, frame=self._frame_id)

  def _published(self, frame: Frame, held: bool, model_output, waiting_from: float, t4: float,
                 pipelined: bool = False) -> dict[str, np.ndarray]:
    """The frame's outputs as modeld reads them, and its log line."""
    if self.ahead is not None and not held and not pipelined:
      # by what became of the frame (used ahead, replaced, whole), for the early warp's report
      self.ahead.timed(self.client.last_timings[2], int((t4 - frame.t0) * 1e9))
    outputs = self._outputs(self.client.last_output if held or pipelined else model_output)
    # a frame past the budget is a dropped camera frame; send against reply
    # says which end it was. Held frames are a steady few on a marginal host,
    # so after the first they go to the log at TELEMETRY_PERIOD
    log_hold = held and (self.trips.held <= 3 or t4 - self._last_hold_logged >= TELEMETRY_PERIOD)
    if self._frame_id <= 3 or t4 - frame.t0 > SLOW_FRAME or log_hold:
      note = ''
      if held:
        self._last_hold_logged = t4
        note = f', held ({self.trips.held} so far{", not sent" if frame.seq is None else ""})'
      # persisted on the comma so a drive can separate server execution from
      # receive stalls once the Jetson is offline; server total excludes USB
      gpu_us, queue_us, total_us = self.client.last_timings
      receive = getattr(self.client.t, 'last_receive', {})
      # over the cable: how frames go, how many never came back, and what the
      # kernel dropped on the way in (softnet), since the link came up
      drops = getattr(self.client.t, 'net_drops', lambda: None)()
      cable = (f"; frames {'as datagrams' if self.client.t.datagrams else 'on the stream'}, "
               f"{self.client.frames_lost} lost, net drops {drops}" if drops is not None else '')
      self._log.warning("jetlink: frame %d warp %.1f data %.1f send %.1f wait %.1f ms%s; "
                        "server gpu %.1f queue %.1f total %.1f ms; ffs maxima prepare %.1f read_wait %.1f handoff %.1f ms%s",
                        self._frame_id, (frame.t1 - frame.t0) * 1e3, (frame.t2 - frame.t1) * 1e3,
                        (frame.sent - frame.t2) * 1e3, (t4 - waiting_from) * 1e3,
                        note,
                        gpu_us / 1e3, queue_us / 1e3, total_us / 1e3, receive.get('prepare', 0.0) * 1e3,
                        receive.get('read_wait', 0.0) * 1e3, receive.get('handoff', 0.0) * 1e3, cable)
    return outputs

  def run(self, bufs: dict, transforms: dict[str, np.ndarray],
          inputs: dict[str, np.ndarray], after_enqueue: Callable[[], None] | None = None) -> dict[str, np.ndarray]:
    self.prepare(bufs, transforms, inputs)
    self.send(after_enqueue is not None)
    return self.end(after_enqueue)

  @property
  def _can_hold(self) -> bool:
    """Is there an output to publish again instead of waiting (HOLD_FRAME)?"""
    return bool(HOLD_FRAME) and self.client.last_output is not None

  @staticmethod
  def _hold_left(frame, line: float | None = None) -> float:
    """What is left of the hold for `frame`, from its warp's start."""
    return (HOLD_FRAME if line is None else line) - (time.perf_counter() - frame.t0)

  def _plan_age(self, held: bool) -> int | None:
    """How many frames old the plan this frame publishes is: 0 on time, None
    when held and the client cannot tell."""
    if not held:
      return 0
    answered = getattr(self.client, 'last_frame_id', None)
    return None if answered is None else max(0, self._frame_id - answered)

  def _note_hold(self, held: bool, age: int | None = None) -> str | None:
    """Why the large model should hand back after this frame, if it should:
    a held frame among its first PROVING_FRAMES past SETTLING_FRAMES,
    HOLDS_IN_A_ROW held frames running, or more than HOLDS_ALLOWED in
    HOLD_WINDOW, or what `rules` say instead (HoldRules). None while it is
    keeping up."""
    if not held:
      self._holds_in_a_row = 0
      self._proving_run = 0
      return None
    self.trips.held += 1
    rules = self.rules or strict()
    if rules.one_late_is_on_time and age is not None and age <= 1:
      self._holds_in_a_row = 0
      self._proving_run = 0
      return None
    now = time.monotonic()
    self._holds.append(now)
    while now - self._holds[0] > HOLD_WINDOW:
      self._holds.popleft()
    self._holds_in_a_row += 1
    if self._frame_id <= rules.settling:
      return None
    if self._frame_id <= rules.proving:
      self._proving_holds += 1
      self._proving_run += 1
      if self._proving_holds > rules.proving_allowed or self._proving_run >= rules.proving_in_a_row:
        return f'held frame {self._frame_id} of the first {rules.proving}'
      return None
    in_a_row, allowed = self._hold_limits(rules)
    if self._holds_in_a_row >= in_a_row:
      return f'held {self._holds_in_a_row} frames in a row'
    if len(self._holds) > allowed:
      return f'held {len(self._holds)} frames in {HOLD_WINDOW:.0f} s'
    return None

  def _hold_limits(self, rules: HoldRules) -> tuple[int, int]:
    """(held frames in a row, held frames in HOLD_WINDOW) allowed at this speed."""
    v = self.v_ego
    if v is not None and v < rules.slow_speed:
      return rules.in_a_row_slow, rules.allowed_slow
    return rules.in_a_row, rules.allowed

  def _outputs(self, model_output: np.ndarray) -> dict[str, np.ndarray]:
    """The output as modeld reads it. An array parsed before (a held frame's)
    gives the same dict again: the parser's softmax works in place on it."""
    if self._parsed is not None and self._parsed[0] is model_output:
      return self._parsed[1]
    # the server checks first (Status.NOT_FINITE, which the client raises as
    # this). This is for one that did not, or bytes the link changed: a raw
    # inf is a corrupt output even where the parser would clip it finite. A
    # sum allocates nothing, and any NaN or inf makes it one; these outputs
    # are far from overflow
    if not np.isfinite(model_output.sum()):
      raise NotFinite(f"frame {self._frame_id}: the output is not finite")
    outputs_dict = self.parser.parse_outputs(self.slice_outputs(model_output, self.output_slices))
    # a finite output can still parse to inf, by a parser that does not clip
    if not np.isfinite(sum(float(value.sum()) for value in outputs_dict.values())):
      raise NotFinite(f"frame {self._frame_id}: the parsed output is not finite")
    if SEND_RAW_PRED:
      outputs_dict['raw_pred'] = model_output.copy()
    self._parsed = (model_output, outputs_dict)
    return outputs_dict

  def stop_ahead(self, wait: bool = True) -> None:
    """The early warp's thread stops: this model is retired, whether or not
    its link is kept for the next join, and a thread left running would go
    on putting a frame on that link and holding the cameras and the warp.
    `wait=False` is the frame loop's, as it hands the model back: nothing
    more goes ahead from here, and the thread is waited out later."""
    ahead = self.ahead
    if ahead is None:
      return
    if not wait:
      ahead.stop()
      return
    self.ahead = None
    ahead.close()
    self._log.warning("jetlink: frames warped ahead of the publish: %s", ahead.summary())

  def close(self) -> None:
    """Let go of the link; the joining state calls this on a model it retires."""
    self.stop_ahead()
    self.client.close()


def _address(buf) -> int:
  """Where a camera buffer modeld hands over (a VisionBuf) keeps its bytes."""
  return np.frombuffer(buf.data, dtype=np.uint8).ctypes.data
