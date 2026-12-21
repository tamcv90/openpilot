"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of zoompilot and is licensed under the MIT License.
See the LICENSE.md file in the root directory for more details.

jetlink on this fork: the one module that holds every openpilot import
jetlink needs, and the functions the hooks call (jetlink API 4,
jetlink_repo/docs/porting.md).

jetlink (jetlink_repo) runs the large driving model on an attached Jetson,
Mac or iPhone and never imports openpilot. Its Stock class is the adapter
over stock openpilot's paths; Adapter below overrides what qmpilot does
differently: its param names, its model manager, MADS, the camera and Paths
under system.hardware, cereal at the top level, and a warp of its own
(compile_warp.py), since qmpilot's modeld builds no driving warp.

Every hook line calls hooks(), which answers as the link off when jetlink is
missing, speaks another API, or fails: a jetlink bug never takes manager,
modeld, hardwared or the UI down.

manager imports this module to build the process list, and runs it as
jetlinkd, the resident gadget owner, which stays at about 10 MB for the whole
drive. So the top level is the standard library only; everything else is
imported where it is used. tests/test_adapter.py holds the line.
"""
from __future__ import annotations

import functools
import os
import sys
import time
from collections import namedtuple
from pathlib import Path

# the version of jetlink.openpilot's API this adapter is written to
API = 4

# the gadget owner, as manager names the process and selfdrived lists it
OWNER = 'jetlinkd'

# the Jetlink setting, stored as an index into jetlink.openpilot.MODES. The
# panels offer all four. 3 is Wi-Fi: the newest phone beacon, else the gateway
# on wlan0, else 172.20.10.1. /data/jetlink_tcp_server still names another
# server, or auto:<id> for one phone
MODES = ('off', 'usb', 'ios', 'wifi')

# the params jetlink reads and writes, all declared in params_keys.h. big_model
# and catalog are the model manager's big-model slot and catalog
# (models.helpers.ACTIVE_BUNDLE_KEYS['chestnut'] and ModelFetcher's cache)
_Keys = namedtuple('_Keys', 'link offroad progress spec pointers big_model catalog charge_phone')
KEYS = _Keys(link='JetlinkLink', offroad='IsOffroad', progress='AcceleratorProgress', spec='JetlinkSpec',
             pointers='JetlinkModelPointers', big_model='ModelManager_ActiveBundleChestnut',
             catalog='ModelManager_ModelsCacheChestnut', charge_phone='JetlinkChargePhone')

# comma's chestnut, running and in its ROM (common.hardware.usb)
CHESTNUT_IDS = frozenset({(0xADD1, 0x0001), (0x3801, 0x0001), (0x174C, 0x2464), (0x174C, 0x2463)})

# what the adapter's in_control() reads; carState too, so a dead card counts as in control
IN_CONTROL = ('carState', 'carControl', 'carControlSP')
# the phone's set speed buttons (Adapter.command), km/h
PHONE_KPH_MIN = 20
PHONE_KPH_MAX = 100

# where the build puts the warp for each camera (SConscript, compile_warp.py)
# and jetlink loads it from: in the fork's tree, never in jetlink_repo, and
# under the *.pkl ignore. Not Paths.comma_home(), a tmpfs overlay on AGNOS
WARP_DIR = Path(__file__).resolve().parent / 'models'

OWNER_LOG = Path('/data/log/jetlink-owner.log')

_AGNOS = os.path.isfile('/AGNOS')

# modeld's own SubMaster (share_submaster), which in_control() reads when
# there is one. A SubMaster of the adapter's own is one more reader on
# carState: msgq has 15 a queue, and past them it evicts every reader, over
# and over, so calibrationd and locationd lose carState and nothing engages
_MODELD_SM = None


def share_submaster(sm) -> None:
  """modeld, once: its SubMaster, which has IN_CONTROL's services and is
  updated every frame, so in_control() opens no reader of its own."""
  global _MODELD_SM
  _MODELD_SM = sm


def _params_dir() -> Path:
  """The params store's directory, by params.cc and hw.h's rule. The
  environment only, so it never raises."""
  prefix = os.environ.get('OPENPILOT_PREFIX', '')
  root = os.environ.get('PARAMS_ROOT')
  if root is None:
    root = '/data/params' if _AGNOS else os.path.join(os.environ.get('HOME', ''), '.comma' + prefix, 'params')
  return Path(root) / os.environ.get('OPENPILOT_PREFIX', 'd')


def warp_path(cam_w: int, cam_h: int, model_w: int, model_h: int) -> Path:
  """The warp for one geometry: the build's target and what jetlink loads."""
  return WARP_DIR / f'jetlink_warp_{cam_w}x{cam_h}_{model_w}x{model_h}_tinygrad.pkl'


def link_on() -> bool:
  """The Jetlink setting, read as a file, so it works with no jetlink at all."""
  try:
    return (_params_dir() / KEYS.link).read_text().strip() not in ('', '0')
  except (OSError, ValueError):
    return False


@functools.cache
def _phone_speed():
  """The car interface's module that presses the car's speed buttons for the
  phone (request(id, kph), phone_result()), or None where there is none."""
  try:
    import importlib
    return importlib.import_module('openpilot.sunnypilot.selfdrive.car.vf_phone_speed')
  except Exception:
    return None


@functools.cache
def adapter_class():
  """Adapter, defined on first use: its base is jetlink's."""
  from jetlink.openpilot.interface import Keys
  from jetlink.openpilot.stock import RETRY_S, Stock

  class Adapter(Stock):
    """jetlink.openpilot.stock.Stock over qmpilot."""
    ADAPTER_MODULE = __name__
    KEYS = Keys(**KEYS._asdict())
    CHESTNUT_IDS = CHESTNUT_IDS
    IN_CONTROL_SERVICES = IN_CONTROL
    OWNER_LOG = OWNER_LOG

    def params_dir(self) -> Path:
      return _params_dir()

    def camera(self) -> tuple[int, int, int, int]:
      # the choice SConscript makes for a source build
      from openpilot.common.transformations.camera import _ar_ox_fisheye, _os_fisheye
      from openpilot.common.transformations.model import MEDMODEL_INPUT_SIZE
      from openpilot.system.hardware import HARDWARE
      camera = _os_fisheye if HARDWARE.get_device_type() == "mici" else _ar_ox_fisheye
      return camera.width, camera.height, *MEDMODEL_INPUT_SIZE

    def warp_path(self, cam_w: int, cam_h: int, model_w: int, model_h: int) -> Path:
      return warp_path(cam_w, cam_h, model_w, model_h)

    def model_root(self) -> Path:
      from openpilot.system.hardware.hw import Paths
      return Path(Paths.model_root())

    @property
    def catalog_selector(self) -> int:
      from openpilot.sunnypilot.models.helpers import REQUIRED_JSON_VERSION
      return REQUIRED_JSON_VERSION

    def model_constants(self):
      # modeld_v2's, which its tinygrad runner reads off the model
      from openpilot.sunnypilot.modeld_v2.constants import ModelConstants
      return ModelConstants

    def camera_clients(self):
      # the early warp's cameras (jetlink.openpilot.ahead): modeld's two, as
      # modeld_v2 pairs them, connected and conflating. None leaves every
      # frame warped when camerad publishes it, as before
      from msgq.visionipc import VisionIpcClient, VisionStreamType
      available = VisionIpcClient.available_streams("camerad", block=False)
      if not available:
        return None
      main_kind = VisionStreamType.VISION_STREAM_ROAD
      if main_kind not in available:
        main_kind = VisionStreamType.VISION_STREAM_WIDE_ROAD
      extra_kind = VisionStreamType.VISION_STREAM_WIDE_ROAD if VisionStreamType.VISION_STREAM_WIDE_ROAD in available else main_kind
      kinds = [main_kind] if extra_kind == main_kind else [main_kind, extra_kind]
      clients = [VisionIpcClient("camerad", kind, True) for kind in kinds]
      end = time.monotonic() + 5.0
      for client in clients:
        while not client.connect(False):
          if time.monotonic() > end:
            return None
          time.sleep(0.05)
      return clients[0], clients[-1]

    def engaged(self, sm) -> bool:
      # selfdrived's own answer (enabled or mads.enabled), as controlsd
      # republishes it. MADS counts with its lateral paused: it steers again on its own
      return bool(sm['carControl'].enabled or sm['carControlSP'].mads.enabled)

    def small_reset(self, small):
      # Native modeld_v2 swaps each recurrent state with its output buffer every
      # frame. jetlink's prepare_reset snapshots the tensors then in input_queues,
      # so about half of the hand-backs clear the idle buffer and the small model
      # resumes on the history from when the large model took over. Capture both
      # sides of every pair, plus prev_desire. Other shapes stay with jetlink.
      pairs = getattr(small, '_state_pairs', None)
      outputs = getattr(small, '_native_outputs', None)
      queues = getattr(small, 'input_queues', None)
      if not pairs or outputs is None or queues is None:
        return None
      held = []
      for name, next_name in pairs.items():
        if name not in queues or next_name not in outputs:
          return None
        held.append(queues[name])
        held.append(outputs[next_name])
      from jetlink.openpilot.warp import reset_queues
      return reset_queues(held, (), getattr(small, 'prev_desire', None))

    def in_control(self) -> bool:
      # Stock's, over cereal at the top level (qmpilot has no openpilot.cereal):
      # a poll that never waits; late, invalid or failing counts as in control
      try:
        if _MODELD_SM is not None:
          # modeld's, updated by modeld: read, never updated here
          sm = _MODELD_SM
          return bool(not (sm.all_alive(IN_CONTROL) and sm.all_valid(IN_CONTROL)) or self.engaged(sm))
        if self._sm is None:
          if time.monotonic() < self._sm_after:
            return True
          self._sm_after = time.monotonic() + RETRY_S
          from cereal import messaging
          self._sm = messaging.SubMaster(list(IN_CONTROL))
        self._sm.update(0)
        result = not (self._sm.all_alive(IN_CONTROL) and self._sm.all_valid(IN_CONTROL)) or self.engaged(self._sm)
      except Exception as e:
        if self._in_control_error != (text := f"{type(e).__name__}: {e}"):
          self._in_control_error = text
          try:
            self.log.exception("jetlink: in_control() failed: %s", text)
          except Exception:
            pass
        return True
      self._in_control_error = None
      return bool(result)

    def car_status(self) -> dict:
      # What the phone shows while it drives (HOLD_STATUS), from modeld's own
      # SubMaster: nothing when there is none (no reader of our own, see
      # _MODELD_SM). Display only
      sm = _MODELD_SM
      if sm is None:
        return {}
      cs, cc = sm['carState'], sm['carControl']
      engaged = self.engaged(sm)
      if not engaged:
        wheel = 'off'
      elif cs.steeringPressed or cs.gasPressed:
        wheel = 'override'
      elif cc.latActive:
        wheel = 'active'
      else:
        wheel = 'paused'   # MADS with its lateral paused (blinker, brake)
      v = cs.vCruiseCluster
      # longActive too: a car whose openpilot long reports cruiseState.enabled false still has a set speed
      set_kph = int(round(v)) if (cs.cruiseState.enabled or cc.longActive) and 0 < v < 250 else 0
      # vEgoCluster: what the comma's own screen shows (vEgo with card's hysteresis)
      out = {'engaged': engaged, 'lat_active': bool(cc.latActive), 'wheel': wheel, 'set_kph': set_kph,
             'v_kph': int(round(max(0., float(cs.vEgoCluster)) * 3.6))}
      cs_sp = sm.data.get('carStateSP') if hasattr(sm, 'data') else None
      if cs_sp is not None:
        out.update(self._limit(cs_sp))
        out.update(self._tires(cs_sp))
      # Whether the phone should offer its set speed buttons at all: only a car
      # with the module below can press its own speed buttons
      phone = _phone_speed()
      out['set_speed_ok'] = phone is not None
      if phone is not None and (said := phone.phone_result()) is not None:
        out['cmd'] = said   # the car's: pressing, done, rejected:<why>
      return out

    @staticmethod
    def _tires(cs_sp) -> dict:
      # Tire pressures where the car interface reports them (carStateSP), bar
      # FL FR RL RR, None a wheel with no reading; nothing otherwise
      bars = list(getattr(cs_sp, 'vinfastTirePressure', None) or [])
      if len(bars) != 4:
        return {}
      return {'tire_bar': [round(float(b), 2) if b > 0 else None for b in bars],
              'tire_warn': bool(getattr(cs_sp, 'vinfastTireAlarm', False))}

    @staticmethod
    def _limit(cs_sp) -> dict:
      # The speed limit the car reads off its camera's sign (carStateSP, m/s)
      car = float(getattr(cs_sp, 'speedLimit', 0.)) * 3.6
      if 0 < car < 200:
        return {'limit_kph': int(round(car)), 'limit_src': 'car'}
      return {'limit_kph': 0}

    def command(self, cmd: dict) -> str:
      # The phone's set speed buttons. Whether the car can press its own
      # speed buttons is the car's: a fork without the module below says so
      if cmd.get('cmd') != 'set_speed':
        return 'rejected:bad'
      try:
        kph = int(cmd['kph'])
      except (KeyError, TypeError, ValueError):
        return 'rejected:bad'
      if (phone := _phone_speed()) is None:
        return 'rejected:unsupported'
      sm = _MODELD_SM
      if sm is None:
        return 'rejected:not_engaged'
      cs, cc = sm['carState'], sm['carControl']
      if not self.engaged(sm):
        return 'rejected:not_engaged'
      if not cc.longActive:
        return 'rejected:not_long'
      target = min(max(kph, PHONE_KPH_MIN), PHONE_KPH_MAX)
      phone.request(int(cmd.get('id') or 0), target)
      _cloudlog().event('jetlink_phone_set_speed', id=cmd.get('id'), asked=kph, target=target,
                        set_kph=round(float(cs.vCruiseCluster), 1), v_ego_kph=round(float(cs.vEgo) * 3.6, 1))
      return 'pressing'

  return Adapter


def adapter():
  """The adapter, for jetlink's entry points that run as their own process."""
  return adapter_class()()


def owner_config():
  return adapter_class().owner_config()


def main() -> None:
  """jetlinkd: hold the USB gadget until manager stops this process."""
  adapter_class().main()


def _cloudlog():
  from openpilot.common.swaglog import cloudlog
  return cloudlog


class _NoJetlink:
  """The hooks with no usable jetlink checkout: the link off on every one."""

  def __init__(self, why: str | None):
    self._why = why

  def should_run(self, started, params, CP) -> bool:
    return False

  def status(self):
    return None

  def reason(self) -> str | None:
    return self._why if self._why and link_on() else None

  def prepare(self, chestnut: bool) -> bool:
    return False

  def attach(self, model, small, cam_w: int, cam_h: int):
    return model

  def handed_over(self, model) -> bool:
    return False

  def state(self, model) -> str:
    return 'none'

  def shutdown_step(self, should_shutdown: bool, reason: str = '') -> bool:
    return should_shutdown

  def request_shutdown(self, reason: str = '') -> bool:
    return False

  def shutdown_pending(self) -> bool:
    return False

  def model_state(self, ref: str) -> str | None:
    return None

  def lists_big_models(self) -> bool:
    return False

  def big_catalog(self, selector: int) -> dict | None:
    return None

  def listed_ref(self, ref: str) -> str | None:
    return None

  def runtime(self):
    return None

  def swap_events(self, tick_s: float):
    return None


def _log_failure(what: str, error: Exception) -> None:
  try:
    _cloudlog().error("jetlink: %s", what, exc_info=error)
  except Exception:
    pass


@functools.cache
def hooks():
  """What every hook line calls, one per process. Never raises."""
  try:
    import jetlink
    if getattr(jetlink, '__file__', None) is None:
      return _NoJetlink(None)   # an empty jetlink_repo, which Python takes for a namespace package
  except ModuleNotFoundError:
    return _NoJetlink(None)     # no checkout: the link does not exist on this device
  except Exception as e:
    _log_failure("jetlink failed to load", e)
    return _NoJetlink(f"jetlink failed to load: {type(e).__name__}: {e}")
  try:
    from jetlink.openpilot.hooks import Hooks
    return Hooks(API, adapter, link_on=link_on, log=_cloudlog)
  except Exception as e:
    _log_failure("jetlink unusable", e)
    try:
      from jetlink.openpilot.hooks import Off
    except Exception:
      return _NoJetlink(f"jetlink package too old for this build: {e}")
    return Off(str(e), link_on=link_on)


# -- what the hook lines call ----------------------------------------------------
# hooks() answers each as the link off on any failure; these only name them.

def should_run(started: bool, params, CP) -> bool:
  """manager's rule for jetlinkd: the link is on and no chestnut is fitted.
  jetlinkd runs onroad too: a gadget whose owner exits leaves the bus."""
  return hooks().should_run(started, params, CP)


def status():
  """One snapshot for the UI (jetlink.openpilot.Status), or None."""
  return hooks().status()


def reason() -> str | None:
  """Why the link the user turned on cannot run: hardwared's offroad alert."""
  return hooks().reason()


def prepare(chestnut: bool = False) -> bool:
  """modeld, before config_realtime_process: will the link join this modeld?"""
  return hooks().prepare(chestnut)


def attach(model, small, cam_w: int, cam_h: int):
  """modeld, once `small` is built: the model to run, `model` unless the link joined."""
  return hooks().attach(model, small, cam_w, cam_h)


def before_recv() -> None:
  """modeld, before it waits for a camera frame: VisionIPC's recv waits
  holding the interpreter, so the early warp (jetlink.openpilot.ahead), if
  this modeld runs one, gets its time here first. Nothing where it is not
  loaded; never raises."""
  ahead = sys.modules.get('jetlink.openpilot.ahead')
  if ahead is not None:
    ahead.before_recv()


def handed_over(model) -> bool:
  """modeld, after every run(): did the joining model change which model drives?"""
  return hooks().handed_over(model)


def state(model) -> str:
  """The big model's state, one of jetlink.openpilot.interface.STATES."""
  return hooks().state(model)


def request_shutdown(reason: str = '') -> bool:
  """hardwared, once, when the comma is about to power off for good."""
  return hooks().request_shutdown(reason)


def shutdown_pending() -> bool:
  """hardwared, every loop after request_shutdown(), until it puts DoShutdown."""
  return hooks().shutdown_pending()


def model_state(ref: str) -> str | None:
  """The big-model list: 'ready', 'downloaded' or None."""
  return hooks().model_state(ref)


def lists_big_models() -> bool:
  """Is the big-model list jetlink's model index (no chestnut fitted)?"""
  return hooks().lists_big_models()


def big_catalog(selector: int) -> dict | None:
  """The model index as a big-model catalog in sunnypilot's shape; None keeps the list."""
  return hooks().big_catalog(selector)


def listed_ref(ref: str) -> str | None:
  """The ref the list names a pick's ONNX under, for a pick it no longer names."""
  return hooks().listed_ref(ref)
