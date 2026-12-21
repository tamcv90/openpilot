"""TcpTransport.radio_stats' readers: TCP_INFO's fields and the Wi-Fi level."""
import struct

from jetlink.transport import tcp


def test_tcp_info_reads_rtt_window_and_retransmits():
  fields = [0] * 24
  fields[15], fields[18], fields[23] = 4200, 37, 9
  raw = struct.pack('<8B24I', *([0] * 8), *fields)
  assert len(raw) == tcp.TCP_INFO_LEN
  assert tcp.tcp_info(raw) == {'rtt_us': 4200, 'snd_cwnd': 37, 'total_retrans': 9}


def test_wifi_level_is_wlan0s_dbm(tmp_path):
  path = tmp_path / 'wireless'
  path.write_text('Inter-| sta-|   Quality        |   Discarded packets\n'
                  ' face | tus | link level noise |  nwid  crypt   frag  retry   misc | beacon | 22\n'
                  ' wlan0: 0000   57.  -53.  -256        0      0      0      0      0        0\n')
  assert tcp.wifi_level(str(path)) == -53


def test_wifi_level_is_none_without_the_device(tmp_path):
  path = tmp_path / 'wireless'
  path.write_text('Inter-| sta-|\n face | tus |\n')
  assert tcp.wifi_level(str(path)) is None
  assert tcp.wifi_level(str(tmp_path / 'missing')) is None


class _Sock:
  """A socket whose TCP_INFO is given, and whose queue ioctls go to `queues`."""

  def __init__(self, raw):
    self.raw = raw

  def getsockopt(self, level, opt, size):
    return self.raw

  def fileno(self):
    return 99


def test_link_sample_reads_the_queues_and_tcp_info(monkeypatch):
  fields = [0] * 24
  fields[4], fields[6], fields[11], fields[12], fields[15], fields[23] = 120, 2, 60, 45, 14000, 31
  raw = struct.pack('<8B24I', *([0] * 8), *fields)
  t = tcp.TcpTransport.__new__(tcp.TcpTransport)
  t.sock = _Sock(raw)
  queues = {'out': 180_000, 'in': 512}
  monkeypatch.setattr(tcp.termios, 'TIOCOUTQ', 1, raising=False)
  monkeypatch.setattr(tcp.termios, 'FIONREAD', 2, raising=False)
  monkeypatch.setattr(tcp.socket, 'TCP_INFO', 11, raising=False)
  monkeypatch.setattr(tcp.fcntl, 'ioctl', lambda fd, req, buf: (queues['out'] if req == 1 else queues['in']).to_bytes(4, 'little'))
  assert t.link_sample() == (180_000, 512, 120, 2, 31, 45, 60, 14000)


def test_link_sample_is_none_when_unreadable(monkeypatch):
  t = tcp.TcpTransport.__new__(tcp.TcpTransport)
  t.sock = _Sock(b'')

  def fails(*a):
    raise OSError('not a socket')
  monkeypatch.setattr(tcp.fcntl, 'ioctl', fails)
  monkeypatch.setattr(tcp.socket, 'TCP_INFO', 11, raising=False)
  assert t.link_sample() is None
