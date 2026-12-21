"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

The settings jetlink reads straight off openpilot's params files: the Jetlink
setting and whether the car is parked, which every process reads, and whether
the owner charges an iPhone.

The owner cannot construct openpilot's Params: it imports swaglog, which costs
28 MB and brings numpy, capnp and zmq with it. So the fork's adapter says where
the store is and what the keys are called (OwnerConfig), and this reads the
files. params.cc writes a value to a temporary file, fsyncs it and renames it
over the key, so a plain read gets the old value or the new one and never a
torn one. The byte format is params.cc's put: b"1" or b"0" for a BOOL,
decimal ASCII for an INT. The fork's tests write with the real Params and read
back through here, so a change on either side fails there.

Every other process reads these two the same way, so they agree with the owner;
JSON values go through the adapter's get and put, which are the real Params.

The standard library only: the owner imports this module.
"""
from __future__ import annotations

import os
from pathlib import Path

from jetlink.openpilot.interface import MODES, PORT_MODES, WIFI_DIAL, Keys

# Where the wifi setting dials: with no dial file it finds the phone itself, so choosing Wi-Fi
# in the panels is all it takes: the newest beacon a phone's app sends on any
# network the comma is on (discovery), else the gateway on wlan0, which is the
# phone on its own hotspot (an iPhone's is WIFI_DIAL), else WIFI_DIAL.
# A dial file names one or more servers instead. Each is "host[:port]" (a LAN with
# static addresses, 192.168.61.2), a network interface whose default gateway is
# the phone (wlan0, on any phone's hotspot), the phone's name on a network both are
# on (a car's router whose DNS knows it, jetlink-phone.lan), or `auto` / `auto:<id>`:
# the phone found by the beacons its app sends (discovery), on any network.
# Several, by spaces, commas or lines, are tried in order, each only while its
# link is up: "192.168.61.2 wlan0" dials the phone over an Ethernet cable when
# one is plugged in and over its hotspot otherwise, with nothing to change.
# A server named here also makes a usb or ios setting wifi: a fork's comma side
# read this file before the wifi setting existed, with the link set to iOS, and
# that comma must not start holding the port (and drop a red panda on a hub)
# after an update. Absent or empty is the setting as it reads.
DIAL_FILE = Path('/data/jetlink_tcp_server')
DIAL_PORT = WIFI_DIAL[1]
# Over Wi-Fi each frame publishes the previous frame's answer
# (model_state.PIPELINE_SHIFT): on by default, as every drive over a hotspot
# has run since it proved itself, so a comma set to Wi-Fi from its panel needs
# no SSH. PIPELINE_OFF_FILE present turns it off; PIPELINE_FILE, the old way
# to turn it on, changes nothing now. Read when a large model is built
PIPELINE_FILE = Path('/data/jetlink_pipeline')
PIPELINE_OFF_FILE = Path('/data/jetlink_pipeline_off')
# Over an Ethernet cable a phone answers a frame in ~10 ms, inside the frame,
# so it is not pipelined and each frame publishes its own answer, 50 ms
# fresher, unless the fork's param says so (Keys.pipeline_lan). A phone in the
# background or warm misses the hold over a cable too, so a fork may default
# it on. PIPELINE_LAN_FILE present pipelines it as over Wi-Fi whatever the param
PIPELINE_LAN_FILE = Path('/data/jetlink_pipeline_lan')
# the kernel's IPv4 routing table, where an interface's default gateway is
ROUTE_FILE = Path('/proc/net/route')
# the network interfaces there are, by name: a name that is none is a host name
NET_DIR = Path('/sys/class/net')
# the dial file's word for: find the phone by its beacons (discovery)
AUTO = 'auto'
# where `auto` falls back to the gateway without a beacon: a phone's own hotspot
AUTO_IFACE = 'wlan0'
# how long a host name may take to resolve before the join tries again
RESOLVE_TIMEOUT = 2.0


class FileParams:
  """openpilot's params store, read as files. Nothing here writes."""

  def __init__(self, directory: Path):
    self.directory = Path(directory)

  def path(self, key: str) -> Path:
    return self.directory / key

  def raw(self, key: str) -> bytes | None:
    """A param's bytes, or None if it is unset or unreadable."""
    try:
      return self.path(key).read_bytes()
    except OSError:
      return None

  def get_bool(self, key: str) -> bool | None:
    """A param openpilot stores with put_bool. None when it is unset."""
    value = self.raw(key)
    if value is None:
      return None
    return value.strip() in (b'1', b'true', b'True')

  def get_int(self, key: str) -> int | None:
    """An INT param. None when it is unset or not a number."""
    value = self.raw(key)
    try:
      return int(value)
    except (TypeError, ValueError):
      return None


class Settings:
  """What jetlink reads of openpilot's params without the Params library."""

  def __init__(self, params: FileParams, keys: Keys):
    self.params = params
    self.keys = keys
    # the pick and the built model's record: a change to either is a reason
    # for the owner to look again. A stat, not a read: the owner does not parse
    # the catalog or the spec, it only notices they moved. Paths once, since
    # the owner stats them twice a second
    watched = (keys.big_model, keys.spec)
    self._watched = {k: str(params.path(k)) for k in watched if k}

  def mode(self) -> str:
    """The Jetlink setting, one of MODES. Unset or unreadable is 'off'; manager
    writes the default before anything runs."""
    index = self.params.get_int(self.keys.link)
    mode = MODES[index] if index is not None and 0 <= index < len(MODES) else 'off'
    if mode in PORT_MODES and dial_configured() is not None:
      return 'wifi'
    return mode

  def holds_port(self, mode: str | None = None) -> bool:
    """Does the setting take the comma's USB port (USB or iOS)? Off and Wi-Fi
    leave it alone. `mode` is the setting when the caller has read it already."""
    return (self.mode() if mode is None else mode) in PORT_MODES

  def offroad(self) -> bool:
    """Is the car parked? The owner runs onroad too, to keep hold of the gadget,
    and everything else jetlink does belongs to a parked car. A missing param
    is manager not having written one yet, which reads as parked."""
    value = self.params.get_bool(self.keys.offroad)
    return True if value is None else value

  def charge_phone(self) -> bool:
    """Is an iPhone on a direct cable asked to charge from the comma? Off when
    the param is unset or the fork declares none."""
    key = self.keys.charge_phone
    return bool(key) and self.params.get_bool(key) is True

  def pipeline_lan(self) -> bool:
    """Is a cable pipelined while the phone is slow (pipeline_mode 'auto')?
    The fork's param when it declares one; on without one, or when the param
    store does not know the key (a prebuilt build older than the key)."""
    key = getattr(self.keys, 'pipeline_lan', None)
    if not key:
      return True
    try:
      return self.params.get_bool(key) is not False
    except Exception:
      return True

  def marks(self) -> dict[str, int]:
    """When each watched param last changed, by key; 0 for one that is unset."""
    out = {}
    for key, path in self._watched.items():
      try:
        out[key] = os.stat(path).st_mtime_ns
      except OSError:
        out[key] = 0
    return out


def dial_configured() -> str | None:
  """What DIAL_FILE says, or None when it names nothing."""
  try:
    return DIAL_FILE.read_text().strip() or None
  except (OSError, UnicodeDecodeError):
    return None


def pipeline_mode(wired: bool = False, lan: bool = False, server: bool | str | None = None) -> str:
  """'on', 'off' or 'auto' (model_state.AutoPipeline: pipelined only while
  the phone is slow). PIPELINE_OFF_FILE: off. Else `server`, the phone's own
  setting at its hello (True, False or 'auto'), when it has one. Else Wi-Fi
  is on, a cable on with PIPELINE_LAN_FILE, auto with `lan`
  (Settings.pipeline_lan), off without."""
  try:
    if PIPELINE_OFF_FILE.exists():
      return 'off'
    lan_file = PIPELINE_LAN_FILE.exists()
  except OSError:
    lan_file = False
  if server is True or server is False:
    return 'on' if server else 'off'
  if server == 'auto':
    return 'auto'
  if not wired or lan_file:
    return 'on'
  return 'auto' if lan else 'off'


def pipelined(wired: bool = False, lan: bool = False, server: bool | str | None = None) -> bool:
  """Pipelined at all, always or while slow (pipeline_mode)."""
  return pipeline_mode(wired, lan, server) != 'off'


def _routes() -> list[list[str]]:
  """The kernel's IPv4 routes, one list of ROUTE_FILE's fields a route."""
  try:
    rows = ROUTE_FILE.read_text().splitlines()[1:]
  except OSError:
    return []
  return [fields for fields in (row.split() for row in rows) if len(fields) > 2]


def _ip(hex_field: str) -> str:
  import socket
  import struct
  return socket.inet_ntoa(struct.pack('<L', int(hex_field, 16)))


def _gateway(iface: str) -> str | None:
  """The default gateway on `iface`, from the kernel's routing table, or None."""
  for fields in _routes():
    if fields[0] == iface and fields[1] == '00000000':
      return _ip(fields[2])
  return None


def _resolve(name: str, timeout: float = RESOLVE_TIMEOUT) -> str | None:
  """`name`'s IPv4 address, or None when it does not resolve within `timeout`."""
  import socket
  from concurrent.futures import ThreadPoolExecutor
  from concurrent.futures import TimeoutError as Late
  pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix='jetlink-resolve')
  try:
    found = pool.submit(socket.getaddrinfo, name, None, socket.AF_INET, socket.SOCK_STREAM).result(timeout)
  except (OSError, UnicodeError, Late):
    return None
  finally:
    pool.shutdown(wait=False)
  return found[0][4][0] if found else None


def _discovered(ident: str | None, fallback: tuple[str, int] | None = None) -> tuple[str, int]:
  """The phone by its beacons (dial file `auto`, or none at all), else the
  gateway on AUTO_IFACE, which is the phone on its own hotspot (an iPhone
  sends no beacons), else `fallback`. Raises ConnectionError when there is
  none of them."""
  from jetlink.openpilot import discovery
  found = discovery.find(ident)
  if found is not None:
    return found
  gateway = _gateway(AUTO_IFACE)
  if gateway is None:
    if fallback is not None:
      return fallback
    raise ConnectionError(f"no beacon from {'phone ' + ident if ident else 'a phone'} and no gateway on {AUTO_IFACE}")
  return gateway, DIAL_PORT


def _link_of(host: str) -> str | None:
  """The interface `host` sits on directly (a route with no gateway, the
  longest that covers it), or None when it is reached through a gateway or
  not at all."""
  import ipaddress
  addr = ipaddress.ip_address(host)
  best, best_len = None, -1
  for fields in _routes():
    if len(fields) < 8 or fields[2] != '00000000':
      continue
    try:
      net = ipaddress.ip_network(f"{_ip(fields[1])}/{_ip(fields[7])}", strict=False)
    except ValueError:
      continue
    if addr in net and net.prefixlen > best_len and net.prefixlen > 0:
      best, best_len = fields[0], net.prefixlen
  return best


def _carrier(iface: str) -> bool:
  """Has `iface` a link (a cable in, a radio associated)? One that cannot say
  counts as up."""
  try:
    return (NET_DIR / iface / 'carrier').read_text().strip() != '0'
  except (OSError, ValueError):
    return True


def dial_targets() -> list[str]:
  """DIAL_FILE's servers in the order they are tried; empty when it names none."""
  value = dial_configured()
  return value.replace(',', ' ').split() if value else []


def wifi_dials(default: tuple[str, int] = WIFI_DIAL) -> list[tuple[str, int, str]]:
  """Where the wifi setting dials now, in order: (host, port, interface) for
  each of DIAL_FILE's servers whose link is up, else `default`. A host named
  by its address is up while an interface with a link has a route straight to
  it; an interface, while it has a default gateway; a name, while it resolves;
  `auto`, while a phone's beacon is heard. The interface is '' where that is
  not known. With one server named it is dialed whatever its link says,
  as before there could be more. Raises ConnectionError while none is up, so
  the join tries again rather than dials somewhere else."""
  import ipaddress
  targets = dial_targets()
  if not targets:
    # WIFI_DIAL stands for no server named: find the phone (its beacons, else
    # the hotspot's gateway). A caller that names its own server (a bench, a
    # test) is dialed as it says
    host, port_n = _discovered(None, fallback=WIFI_DIAL) if default == WIFI_DIAL else default
    return [(host, port_n, _link_of(host) or '')]
  out = []
  why = None
  for target in targets:
    if target == AUTO or target.startswith(AUTO + ':'):
      try:
        host, port_n = _discovered(target[len(AUTO) + 1:] or None)
      except ConnectionError as e:
        why = str(e)
        continue   # no beacon yet: the next target, or the join tries again
      out.append((host, port_n, _link_of(host) or ''))
      continue
    host, sep, port = target.rpartition(':')
    if not sep:
      host, port = target, ''
    port_n = int(port) if port.isdigit() else DIAL_PORT
    try:
      ipaddress.ip_address(host)
    except ValueError:
      if (NET_DIR / host).exists():
        gateway = _gateway(host)
        if gateway is not None and (len(targets) == 1 or _carrier(host)):
          out.append((gateway, port_n, host))
      else:
        # not an interface here: the phone's name, on a network whose DNS knows it
        address = _resolve(host)
        if address is not None:
          out.append((address, port_n, _link_of(address) or ''))
        else:
          why = f"{host} (from {DIAL_FILE}) is no interface and does not resolve"
      continue
    iface = _link_of(host)
    if len(targets) == 1:
      out.append((host, port_n, iface or ''))
    elif iface is not None and _carrier(iface):
      out.append((host, port_n, iface))
  if not out:
    if why is not None and len(targets) == 1:
      raise ConnectionError(why)
    what = targets[0] if len(targets) == 1 else 'any of ' + ' '.join(targets)
    raise ConnectionError(f"{what} (from {DIAL_FILE}) is down or has no gateway")
  return out


def wifi_dial(default: tuple[str, int] = WIFI_DIAL) -> tuple[str, int]:
  """The first of wifi_dials: where the wifi setting dials now."""
  host, port, _ = wifi_dials(default)[0]
  return host, port
