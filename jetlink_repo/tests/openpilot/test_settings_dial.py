"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

The Wi-Fi dial file (settings.DIAL_FILE): where the wifi setting dials, and a
usb or ios setting that names a server there reading as wifi.
"""
from __future__ import annotations

from unittest import mock

import pytest

from jetlink.openpilot import link, settings, status
from jetlink.openpilot.interface import MODES, WIFI_DIAL, Keys


def make_settings(tmp_path, mode: str) -> settings.Settings:
  params = tmp_path / 'params'
  params.mkdir()
  (params / 'JetlinkLink').write_text(str(MODES.index(mode)))
  keys = Keys(link='JetlinkLink', offroad='IsOffroad', progress='JetlinkProgress', spec='JetlinkSpec')
  return settings.Settings(settings.FileParams(params), keys)


def test_without_the_file_and_nothing_found_the_iphones_hotspot_is_dialed():
  assert settings.dial_configured() is None
  assert settings.wifi_dial() == WIFI_DIAL


def test_without_the_file_a_beacon_finds_the_phone():
  # Wi-Fi chosen in the panels and nothing over SSH: a phone on a car's router
  from jetlink.openpilot import discovery
  with mock.patch.object(discovery, 'find', return_value=('192.168.1.50', 5599)) as find:
    assert settings.wifi_dial() == ('192.168.1.50', 5599)
  assert find.call_args.args[0] is None


def test_without_the_file_or_a_beacon_the_gateway_on_wlan0_is_the_phone():
  # an Android phone's own hotspot, wherever it put its network
  with mock.patch.object(settings, '_gateway', return_value='10.71.5.1') as gateway:
    assert settings.wifi_dial() == ('10.71.5.1', 5599)
  assert gateway.call_args.args[0] == settings.AUTO_IFACE


def test_a_server_the_caller_names_is_dialed_without_looking():
  from jetlink.openpilot import discovery
  with mock.patch.object(discovery, 'find') as find:
    assert settings.wifi_dial(('127.0.0.1', 7000)) == ('127.0.0.1', 7000)
  find.assert_not_called()


@pytest.mark.parametrize('line, dial', [('192.168.61.2\n', ('192.168.61.2', 5599)), ('10.0.0.2:6000', ('10.0.0.2', 6000)),
                                        ('  ', WIFI_DIAL)])
def test_the_file_names_a_host_and_a_port(line, dial):
  settings.DIAL_FILE.write_text(line)
  assert settings.wifi_dial() == dial


@pytest.fixture
def interfaces(tmp_path):
  """A /sys/class/net with wlan0 alone."""
  net = tmp_path / 'net'
  (net / 'wlan0').mkdir(parents=True)
  with mock.patch.object(settings, 'NET_DIR', net):
    yield net


def test_an_interface_is_its_default_gateway(tmp_path, interfaces):
  routes = tmp_path / 'route'
  routes.write_text('Iface\tDestination\tGateway\tFlags\n'
                    'wlan0\t000A14AC\t00000000\t0001\n'
                    'wlan0\t00000000\t010A14AC\t0003\n')
  settings.DIAL_FILE.write_text('wlan0')
  with mock.patch.object(settings, 'ROUTE_FILE', routes):
    assert settings.wifi_dial() == ('172.20.10.1', 5599)


def test_an_interface_with_no_gateway_is_not_dialed_elsewhere(interfaces):
  (interfaces / 'wlan9').mkdir()
  settings.DIAL_FILE.write_text('wlan9')
  with mock.patch.object(settings, '_gateway', return_value=None), pytest.raises(ConnectionError, match='wlan9'):
    settings.wifi_dial()


@pytest.mark.parametrize('line, dial', [('jetlink-phone.lan', ('192.168.1.50', 5599)),
                                        ('jetlink-phone:6000', ('192.168.1.50', 6000))])
def test_a_name_that_is_no_interface_is_the_phones_host_name(interfaces, line, dial):
  # a car's router, whose DNS knows the phone: its address there, not a gateway
  settings.DIAL_FILE.write_text(line)
  with mock.patch.object(settings, '_resolve', return_value='192.168.1.50') as resolve, \
       mock.patch.object(settings, '_gateway') as gateway:
    assert settings.wifi_dial() == dial
  assert resolve.call_args.args[0] == line.split(':')[0]
  gateway.assert_not_called()


def test_a_name_that_does_not_resolve_is_not_dialed_elsewhere(interfaces):
  settings.DIAL_FILE.write_text('jetlink-phone.lan')
  with mock.patch.object(settings, '_resolve', return_value=None), pytest.raises(ConnectionError, match='does not resolve'):
    settings.wifi_dial()


def test_resolve_gives_an_ipv4_address_or_none():
  assert settings._resolve('localhost') == '127.0.0.1'
  assert settings._resolve('no-such-host.invalid', timeout=1.0) is None


@pytest.mark.parametrize('mode, named, read', [('ios', True, 'wifi'), ('usb', True, 'wifi'), ('ios', False, 'ios'),
                                               ('off', True, 'off'), ('wifi', True, 'wifi')])
def test_a_server_named_makes_a_port_setting_wifi(tmp_path, mode, named, read):
  # a fork's comma set to iOS with the file must not take the port after an update
  if named:
    settings.DIAL_FILE.write_text('wlan0')
  made = make_settings(tmp_path, mode)
  assert made.mode() == read
  assert made.holds_port() == (read in ('usb', 'ios'))


def test_the_panel_names_the_server_the_file_names():
  settings.DIAL_FILE.write_text('192.168.61.2')
  assert status.link_transport('wifi') == 'Wi-Fi (192.168.61.2)'


class Log:
  def __init__(self):
    self.lines = []

  def info(self, msg, *args):
    self.lines.append(msg % args)

  warning = info


def test_a_dial_tunes_the_route_first_and_not_every_time():
  made = link.Link(Log(), dial=WIFI_DIAL)
  settings.DIAL_FILE.write_text('192.168.61.2:5599')
  calls = []
  with mock.patch('jetlink.comma.root.run', side_effect=lambda *a, **k: calls.append(a) or True), \
       mock.patch('jetlink.client.JetlinkClient.open_tcp', side_effect=ConnectionRefusedError) as dial:
    for _ in range(2):
      with pytest.raises(ConnectionRefusedError):
        made.open()
  assert calls == [('wifi', 'tune', '192.168.61.2')]
  assert dial.call_args.args[:2] == ('192.168.61.2', 5599)


def test_pipelined_over_wifi_by_default():
  assert settings.pipelined()


def test_the_off_file_turns_pipelining_off():
  settings.PIPELINE_OFF_FILE.write_text('')
  assert not settings.pipelined()


def test_the_old_on_file_changes_nothing():
  settings.PIPELINE_FILE.write_text('')
  assert settings.pipelined()
  settings.PIPELINE_OFF_FILE.write_text('')
  assert not settings.pipelined()


# the comma with a phone on an Ethernet cable (192.168.61.0/24 on eth0) and on
# its hotspot (wlan0, gateway 172.20.10.1), as /proc/net/route lays them out
ROUTES_BOTH = ('Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'
               'wlan0\t00000000\t010A14AC\t0003\t0\t0\t600\t00000000\t0\t0\t0\n'
               'wlan0\t000A14AC\t00000000\t0001\t0\t0\t600\tF0FFFFFF\t0\t0\t0\n'
               'eth0\t003DA8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0\n')
ROUTES_WIFI = ''.join(line + '\n' for line in ROUTES_BOTH.splitlines() if not line.startswith('eth0'))


def both(tmp_path, routes: str = ROUTES_BOTH, eth_carrier: str = '1'):
  """The routing table and each interface's carrier, patched in."""
  (tmp_path / 'route').write_text(routes)
  net = tmp_path / 'net'
  for iface, carrier in (('eth0', eth_carrier), ('wlan0', '1')):
    (net / iface).mkdir(parents=True, exist_ok=True)
    (net / iface / 'carrier').write_text(carrier + '\n')
  settings.DIAL_FILE.write_text('192.168.61.2 wlan0\n')
  return mock.patch.multiple(settings, ROUTE_FILE=tmp_path / 'route', NET_DIR=net)


def test_with_a_cable_in_the_cable_is_dialed_first(tmp_path):
  with both(tmp_path):
    assert settings.wifi_dials() == [('192.168.61.2', 5599, 'eth0'), ('172.20.10.1', 5599, 'wlan0')]
    assert settings.wifi_dial() == ('192.168.61.2', 5599)


@pytest.mark.parametrize('routes, carrier', [(ROUTES_BOTH, '0'), (ROUTES_WIFI, '1')])
def test_with_no_cable_the_hotspot_is_dialed(tmp_path, routes, carrier):
  # the adapter unplugged from the phone (no carrier), or gone from the hub (no route)
  with both(tmp_path, routes, carrier):
    assert settings.wifi_dials() == [('172.20.10.1', 5599, 'wlan0')]


def test_the_servers_may_be_split_by_commas_or_lines(tmp_path):
  with both(tmp_path):
    for line in ('192.168.61.2,wlan0', '192.168.61.2\nwlan0\n', ' 192.168.61.2 , wlan0 '):
      settings.DIAL_FILE.write_text(line)
      assert [d[2] for d in settings.wifi_dials()] == ['eth0', 'wlan0']


def test_with_neither_up_nothing_is_dialed(tmp_path):
  with both(tmp_path, 'Iface\tDestination\tGateway\tFlags\n'), pytest.raises(ConnectionError, match='any of 192.168.61.2 wlan0'):
    settings.wifi_dials()


def test_one_host_named_is_dialed_whatever_its_link_says(tmp_path):
  # as before several could be named: the join keeps dialing it
  with both(tmp_path, ROUTES_WIFI):
    settings.DIAL_FILE.write_text('192.168.61.2')
    assert settings.wifi_dials() == [('192.168.61.2', 5599, '')]


def test_a_dial_falls_back_to_the_hotspot_when_the_cable_does_not_answer(tmp_path):
  log = Log()
  made = link.Link(log, dial=WIFI_DIAL)
  client = mock.Mock()

  def answer(host, port, **kw):
    if host == '192.168.61.2':
      raise ConnectionRefusedError('refused')
    return client

  with both(tmp_path), mock.patch('jetlink.comma.root.run', return_value=True), \
       mock.patch('jetlink.client.JetlinkClient.open_tcp', side_effect=answer):
    assert made.open() is client
  assert any('no answer from the phone at 192.168.61.2:5599 (eth0)' in line for line in log.lines)
  assert any(line.endswith('over Wi-Fi (wlan0)') for line in log.lines)


def test_a_dial_over_the_cable_says_lan(tmp_path):
  log = Log()
  made = link.Link(log, dial=WIFI_DIAL)
  with both(tmp_path), mock.patch('jetlink.comma.root.run', return_value=True), \
       mock.patch('jetlink.client.JetlinkClient.open_tcp', return_value=mock.Mock()) as dial:
    made.open()
  assert dial.call_count == 1
  assert made.client.lan_info == {'iface': 'eth0'}
  assert log.lines[-1] == 'jetlink: dialed the phone at 192.168.61.2:5599 over LAN (eth0)'


def test_when_none_answers_the_last_failure_is_raised(tmp_path):
  made = link.Link(Log(), dial=WIFI_DIAL)
  with both(tmp_path), mock.patch('jetlink.comma.root.run', return_value=True), \
       mock.patch('jetlink.client.JetlinkClient.open_tcp', side_effect=[ConnectionRefusedError('a'), TimeoutError('b')]), \
       pytest.raises(TimeoutError):
    made.open()
  assert made.client is None


@pytest.mark.parametrize('wired, lan_file, off_file, want', [(False, False, False, True), (True, False, False, False),
                                                             (True, True, False, True), (True, True, True, False),
                                                             (False, False, True, False)])
def test_over_a_cable_not_pipelined_unless_asked(wired, lan_file, off_file, want):
  if lan_file:
    settings.PIPELINE_LAN_FILE.write_text('')
  if off_file:
    settings.PIPELINE_OFF_FILE.write_text('')
  assert settings.pipelined(wired=wired) is want


@pytest.mark.parametrize('wired, lan, server, off_file, want', [(True, True, False, False, False), (True, False, True, False, True),
                                                                (False, False, False, False, False), (True, False, None, False, False),
                                                                (False, False, True, True, False)])
def test_the_phones_say_decides_but_the_off_file_wins(wired, lan, server, off_file, want):
  if off_file:
    settings.PIPELINE_OFF_FILE.write_text('')
  assert settings.pipelined(wired=wired, lan=lan, server=server) is want


@pytest.mark.parametrize('wired, lan, off_file, want', [(True, True, False, True), (True, False, False, False),
                                                        (False, True, False, True), (True, True, True, False)])
def test_the_forks_param_pipelines_a_cable(wired, lan, off_file, want):
  if off_file:
    settings.PIPELINE_OFF_FILE.write_text('')
  assert settings.pipelined(wired=wired, lan=lan) is want


@pytest.mark.parametrize('iface, wired', [('eth0', True), ('wlan0', False), ('', False)])
def test_a_link_knows_a_cable_from_the_hotspot(tmp_path, iface, wired):
  made = link.Link(Log(), dial=WIFI_DIAL)
  routes = ROUTES_BOTH if iface == 'eth0' else ROUTES_WIFI
  with both(tmp_path, routes), mock.patch('jetlink.comma.root.run', return_value=True), \
       mock.patch('jetlink.client.JetlinkClient.open_tcp', return_value=mock.Mock()):
    if not iface:
      settings.DIAL_FILE.write_text('192.168.61.2')
      made.open()
      assert made.iface == '' and not made.wired
      return
    made.open()
  assert made.iface == iface and made.wired is wired


@pytest.mark.parametrize('wired, lan, server, want', [(True, True, None, 'auto'), (True, False, None, 'off'),
                                                      (False, False, None, 'on'), (False, True, 'auto', 'auto'),
                                                      (True, True, True, 'on'), (True, True, False, 'off')])
def test_pipeline_mode(wired, lan, server, want):
  assert settings.pipeline_mode(wired=wired, lan=lan, server=server) == want


def test_the_cable_first_then_the_phone_its_beacons_name(tmp_path):
  # "192.168.61.2 auto": the cable while it is plugged in, else whichever phone is heard
  from jetlink.openpilot import discovery
  with both(tmp_path), mock.patch.object(discovery, 'find', return_value=('172.20.10.1', 5599)):
    settings.DIAL_FILE.write_text('192.168.61.2 auto')
    assert settings.wifi_dials() == [('192.168.61.2', 5599, 'eth0'), ('172.20.10.1', 5599, 'wlan0')]
  with both(tmp_path, ROUTES_WIFI), mock.patch.object(discovery, 'find', return_value=('172.20.10.1', 5599)):
    settings.DIAL_FILE.write_text('192.168.61.2 auto')
    assert settings.wifi_dials() == [('172.20.10.1', 5599, 'wlan0')]


def test_auto_with_no_beacon_and_no_gateway_is_not_dialed_elsewhere(tmp_path):
  from jetlink.openpilot import discovery
  with both(tmp_path), mock.patch.object(discovery, 'find', return_value=None), \
       mock.patch.object(settings, '_gateway', return_value=None):
    settings.DIAL_FILE.write_text('auto:abc')
    with pytest.raises(ConnectionError, match='no beacon'):
      settings.wifi_dials()
