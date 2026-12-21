"""
The phone's status and set speed buttons, and the modeld hook lines Jetlink
adds. Portable: none of it needs a comma, a built params library or cereal.
"""
import os
from pathlib import Path
from types import SimpleNamespace
from unittest import mock  # noqa: TID251  (mock.patch only)

import pytest

from jetlink.openpilot import testing

from openpilot.common.basedir import BASEDIR
from openpilot.sunnypilot import jetlink_adapter

MODELD = Path(BASEDIR) / 'sunnypilot/modeld_v2/modeld.py'


class ParamsDir:
  """Every test under a params store of its own: link_on() reads the setting."""

  @pytest.fixture(autouse=True)
  def params_dir(self, tmp_path):
    with mock.patch.dict(os.environ, {'PARAMS_ROOT': str(tmp_path), 'OPENPILOT_PREFIX': 'jl4test'}):
      self.store = tmp_path / 'jl4test'
      self.store.mkdir()
      jetlink_adapter.hooks.cache_clear()
      yield
    jetlink_adapter.hooks.cache_clear()

  def link(self, value: int) -> None:
    (self.store / jetlink_adapter.KEYS.link).write_text(str(value))


def car(enabled=True, lat=True, long=True, cruise=True, steering=False, gas=False, v_cruise=60.0, limit_ms=0.0, tires=(), tire_alarm=False):
  return {'carState': SimpleNamespace(steeringPressed=steering, gasPressed=gas, vCruiseCluster=v_cruise, vEgo=15.0, vEgoCluster=15.0,
                                      cruiseState=SimpleNamespace(enabled=cruise)),
          'carControl': SimpleNamespace(enabled=enabled, latActive=lat, longActive=long),
          'carControlSP': SimpleNamespace(mads=SimpleNamespace(enabled=False)),
          'carStateSP': SimpleNamespace(speedLimit=limit_ms, vinfastTirePressure=tires, vinfastTireAlarm=tire_alarm)}


class FakePhoneSpeed:
  """What a car interface's phone_speed module offers (request, phone_result)."""

  def __init__(self):
    self.asked = []
    self.said = None

  def request(self, ident, kph):
    self.asked.append((ident, kph))

  def phone_result(self):
    return self.said


class TestThePhone(ParamsDir):
  """The phone's status and its set speed buttons."""

  @pytest.fixture(autouse=True)
  def _car(self):
    self.car = FakePhoneSpeed()
    jetlink_adapter._phone_speed.cache_clear()
    with mock.patch.object(jetlink_adapter, '_phone_speed', lambda: self.car):
      yield

  def with_sm(self, **kw):
    return mock.patch.object(jetlink_adapter, '_MODELD_SM', testing.FakeSubMaster(**car(**kw)))

  def test_status(self):
    with self.with_sm():
      st = jetlink_adapter.adapter().car_status()
      assert {k: st[k] for k in ('engaged', 'lat_active', 'wheel', 'set_kph')} == {
        'engaged': True, 'lat_active': True, 'wheel': 'active', 'set_kph': 60}
      assert st['v_kph'] == 54
    with self.with_sm(steering=True):
      assert jetlink_adapter.adapter().car_status()['wheel'] == 'override'
    with self.with_sm(lat=False):
      assert jetlink_adapter.adapter().car_status()['wheel'] == 'paused'
    # a car whose openpilot long reports cruiseState.enabled false still has a set speed
    with self.with_sm(cruise=False):
      st = jetlink_adapter.adapter().car_status()
      assert (st['engaged'], st['set_kph']) == (True, 60)
    with self.with_sm(cruise=False, long=False):
      assert jetlink_adapter.adapter().car_status()['set_kph'] == 0
    with self.with_sm(enabled=False, cruise=False, v_cruise=255.0):
      st = jetlink_adapter.adapter().car_status()
      assert (st['wheel'], st['set_kph'], st['engaged']) == ('off', 0, False)

  def test_the_limit_is_the_cameras(self):
    with self.with_sm(limit_ms=50 / 3.6):
      st = jetlink_adapter.adapter().car_status()
    assert (st['limit_kph'], st['limit_src']) == (50, 'car')
    with self.with_sm():
      assert jetlink_adapter.adapter().car_status()['limit_kph'] == 0

  def test_tires(self):
    with self.with_sm(tires=[2.58, 2.58, 0., 2.64], tire_alarm=True):
      st = jetlink_adapter.adapter().car_status()
      assert (st['tire_bar'], st['tire_warn']) == ([2.58, 2.58, None, 2.64], True)
    with self.with_sm():
      assert 'tire_bar' not in jetlink_adapter.adapter().car_status()

  def test_no_submaster_is_no_status(self):
    with mock.patch.object(jetlink_adapter, '_MODELD_SM', None):
      assert jetlink_adapter.adapter().car_status() == {}

  def test_a_submaster_without_carstatesp_still_has_a_status(self):
    sm = testing.FakeSubMaster(**car())
    del sm.data['carStateSP']
    with mock.patch.object(jetlink_adapter, '_MODELD_SM', sm):
      st = jetlink_adapter.adapter().car_status()
    assert st['engaged'] and 'limit_kph' not in st

  @pytest.mark.parametrize('kw, cmd, result', [
    ({}, {'id': 1, 'cmd': 'set_speed', 'kph': 50}, 'pressing'),
    ({}, {'id': 1, 'cmd': 'set_speed', 'kph': 'x'}, 'rejected:bad'),
    ({}, {'id': 1, 'cmd': 'reboot'}, 'rejected:bad'),
    ({'enabled': False}, {'id': 1, 'cmd': 'set_speed', 'kph': 50}, 'rejected:not_engaged'),
    ({'long': False}, {'id': 1, 'cmd': 'set_speed', 'kph': 50}, 'rejected:not_long'),
    # openpilot long has cruiseState.enabled false and still accepts the phone's set speed
    ({'cruise': False}, {'id': 1, 'cmd': 'set_speed', 'kph': 50}, 'pressing'),
  ])
  def test_set_speed_goes_to_the_car(self, kw, cmd, result):
    logged = []
    log = SimpleNamespace(event=lambda name, **f: logged.append((name, f)))
    with self.with_sm(**kw), mock.patch.object(jetlink_adapter, '_cloudlog', lambda: log):
      assert jetlink_adapter.adapter().command(cmd) == result
    assert bool(logged) == (result == 'pressing')
    assert self.car.asked == ([(1, 50)] if result == 'pressing' else [])

  def test_set_speed_is_clamped(self):
    log = SimpleNamespace(event=lambda name, **f: None)
    with self.with_sm(), mock.patch.object(jetlink_adapter, '_cloudlog', lambda: log):
      jetlink_adapter.adapter().command({'id': 2, 'cmd': 'set_speed', 'kph': 130})
    assert self.car.asked == [(2, 100)]

  def test_a_car_with_no_such_module_refuses_the_set_speed(self):
    with self.with_sm(), mock.patch.object(jetlink_adapter, '_phone_speed', lambda: None):
      assert jetlink_adapter.adapter().command({'id': 1, 'cmd': 'set_speed', 'kph': 50}) == 'rejected:unsupported'
      st = jetlink_adapter.adapter().car_status()
      assert 'cmd' not in st
      assert st['set_speed_ok'] is False   # the phone hides its set speed buttons

  def test_a_car_with_the_module_says_the_set_speed_is_ok(self):
    with self.with_sm():
      assert jetlink_adapter.adapter().car_status()['set_speed_ok'] is True

  def test_the_cars_word_is_in_the_status(self):
    self.car.said = {'id': 7, 'result': 'done'}
    with self.with_sm():
      assert jetlink_adapter.adapter().car_status()['cmd'] == {'id': 7, 'result': 'done'}


class TestTheHooks(ParamsDir):
  def test_the_modeld_seam(self):
    assert testing.check_seam(MODELD) == []

  def test_the_gate_on_the_early_warp_is_free_with_nothing_loaded(self):
    import sys
    with mock.patch.dict(sys.modules, {'jetlink.openpilot.ahead': None}):
      jetlink_adapter.before_recv()   # no early warp loaded: nothing, no error


