"""
Copyright (c) 2026-, Zeph Leggett.

This file is part of jetlink and is licensed under the MIT License.
See the LICENSE file in the root directory for more details.

The comma's client over a live socket pair: the leave, and what a close does
to a connection another process still holds a copy of.
"""
import json
import os
import socket
import threading
import time
import unittest
from unittest import mock

import numpy as np

from jetlink import codec
from jetlink import protocol as P
from jetlink.client import JetlinkClient
from jetlink.transport.base import LinkError
from jetlink.transport.tcp import TcpTransport
from tests.test_protocol import _spec, make_pair, reply


class SocketPairTest(unittest.TestCase):
  def setUp(self):
    self.ours, self.peer = make_pair()
    self.addCleanup(self.ours.close)
    self.addCleanup(self.peer.close)
    self.client = JetlinkClient(self.ours)

  def pong_once(self) -> threading.Thread:
    """The far end answers one PING."""
    def serve():
      msg = self.peer.recv(timeout=2.0)
      assert msg.msg_type == P.Msg.PING
      self.peer.send(P.Msg.PONG, msg.seq)
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return t


class TheLeave(SocketPairTest):
  def test_a_dead_link_carries_no_leave(self):
    self.client.dead = True
    self.client.leave('lost')
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.2)

  def test_it_says_why_with_what_was_measured_and_wants_no_answer(self):
    self.client.leave('behind', frames=3, p50_ms=41.2)
    msg = self.peer.recv(timeout=1.0)
    self.assertEqual(msg.msg_type, P.Msg.LEAVE)
    self.assertEqual(json.loads(bytes(msg.payload)), {'reason': 'behind', 'frames': 3, 'p50_ms': 41.2})
    self.assertFalse(self.client.dead)

  def test_an_older_servers_error_to_it_is_not_this_links_failure(self):
    # a v0.8.0 server answers unknown_message; the next exchange, a hello or a
    # ping, reads the socket next and must not take that as its own failure
    self.client.leave('stopped')
    msg = self.peer.recv(timeout=1.0)
    self.peer.send_json(P.Msg.ERROR, msg.seq, {'error': 'unknown_message', 'detail': 'type 19'})
    t = self.pong_once()
    self.client.ping(timeout=2.0)
    t.join(2.0)
    self.assertFalse(self.client.dead)

  def test_an_error_to_anything_else_still_is(self):
    self.peer.send_json(P.Msg.ERROR, 999, {'error': 'no_hello', 'detail': 'say hello again'})
    with self.assertRaises(LinkError):
      self.client.ping(timeout=1.0)


class TheHellosPipeline(SocketPairTest):
  def _hello(self, resp: dict):
    def serve():
      msg = self.peer.recv(timeout=2.0)
      self.peer.send_json(P.Msg.HELLO_RESP, msg.seq, resp)
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    self.client.hello(timeout=2.0)
    t.join(2.0)

  def test_lan_requests_stream_parts_without_udp_and_renegotiates(self):
    self.client.lan = True
    self.client.allow_datagrams = False
    with mock.patch.object(self.ours, 'send_json', wraps=self.ours.send_json) as send:
      self._hello({'frame_parts': True, 'lan_ahead_tcp': True})
      link = send.call_args.args[2]['client']['link']
      self.assertEqual(link, {'kind': 'tcp', 'lan_ahead_tcp': True})
    self.assertTrue(self.ours.frames_ahead and self.client.ahead_split)
    self.assertFalse(self.ours.datagrams or self.client.compress_parts)
    self._hello({'frame_parts': True})  # old server on a reused connection
    self.assertFalse(self.ours.frames_ahead or self.client.ahead_split)
    self._hello({'lan_ahead_tcp': True})  # missing frame_parts
    self.assertFalse(self.ours.frames_ahead)
    self.client.lan = False
    self._hello({'lan_ahead_tcp': True, 'frame_parts': True})
    self.assertFalse(self.ours.frames_ahead)

  def test_the_phones_say_is_kept(self):
    self._hello({'pipeline': False})
    self.assertIs(self.client.pipeline_wanted, False)
    self._hello({'pipeline': True})
    self.assertIs(self.client.pipeline_wanted, True)

  def test_no_say_or_not_a_bool_is_none(self):
    self._hello({})
    self.assertIsNone(self.client.pipeline_wanted)
    self._hello({'pipeline': 'yes'})
    self.assertIsNone(self.client.pipeline_wanted)


class TheHoldStatus(SocketPairTest):
  def test_it_goes_as_json_and_wants_no_answer(self):
    self.client.hold_status({'margin_ms': 8.5, 'held_window': 2})
    msg = self.peer.recv(timeout=1.0)
    self.assertEqual(msg.msg_type, P.Msg.HOLD_STATUS)
    self.assertEqual(json.loads(bytes(msg.payload)), {'margin_ms': 8.5, 'held_window': 2})
    self.assertFalse(self.client.dead)

  def test_an_older_server_stops_it_and_the_link_lives(self):
    self.client.hold_status({'margin_ms': 8.5})
    msg = self.peer.recv(timeout=1.0)
    self.peer.send_json(P.Msg.ERROR, msg.seq, {'error': 'unknown_message', 'detail': 'type 23'})
    t = self.pong_once()
    self.client.ping(timeout=2.0)
    t.join(2.0)
    self.assertFalse(self.client.dead)
    self.assertTrue(self.client.hold_status_off)
    self.client.hold_status({'margin_ms': 1.0})
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.2)


class TheCommands(SocketPairTest):
  """COMMAND: the phone asks, the comma takes the newest when it reads."""

  def test_the_newest_is_taken_once_and_an_older_never_wins(self):
    self.peer.send_json(P.Msg.COMMAND, 0, {'id': 5, 'cmd': 'set_speed', 'kph': 50})
    self.peer.send_json(P.Msg.COMMAND, 0, {'id': 4, 'cmd': 'set_speed', 'kph': 30})
    self.peer.send_json(P.Msg.COMMAND, 0, {'id': 'x'})
    t = self.pong_once()
    self.client.ping(timeout=2.0)
    t.join(2.0)
    self.assertEqual(self.client.take_command(), {'id': 5, 'cmd': 'set_speed', 'kph': 50})
    self.assertIsNone(self.client.take_command())
    self.assertFalse(self.client.dead)


  def test_with_no_frame_out_a_command_is_read_without_waiting(self):
    # the small model drives: no frame is out, nothing else reads the link
    self.assertEqual(self.client.read_waiting(), 0)
    self.peer.send_json(P.Msg.COMMAND, 0, {'id': 9, 'cmd': 'set_speed', 'kph': 60})
    import time as _time
    deadline = _time.monotonic() + 2.0
    while self.client.read_waiting() == 0 and _time.monotonic() < deadline:
      _time.sleep(0.01)
    self.assertEqual(self.client.take_command(), {'id': 9, 'cmd': 'set_speed', 'kph': 60})
    self.assertFalse(self.client.dead)


class OverALanCable(SocketPairTest):
  """A phone dialed over an Ethernet cable (client.lan): frames plain unless
  it asks (compress_lan), and frames ahead on the stream either way."""

  HELLO = {'frame_port': 5600, 'frame_token': 7, 'frame_codecs': [codec.CODEC], 'frame_part_codecs': [codec.CODEC]}

  def take(self, lan: bool, **extra) -> JetlinkClient:
    c = self.client
    c.lan = lan
    def use(port, token, wifi=False):
      if not wifi:
        return False
      c.t._udp = (mock.Mock(name='udp'), token)
      return True
    c.t.use_datagrams = mock.Mock(side_effect=use)
    c._take_datagrams({**self.HELLO, **extra})
    c._take_codec({**self.HELLO, **extra})
    return c

  @unittest.skipUnless(codec.available(), 'zstandard')
  def test_plain_and_ahead_on_the_stream_by_default(self):
    c = self.take(True)
    self.assertFalse(c.compress)
    self.assertFalse(c.compress_parts)
    self.assertTrue(c.t.ahead_on_stream)
    self.assertTrue(c.ahead_split, 'halves ahead with the early-warp hold, plain')
    c.t.use_datagrams.assert_not_called()

  @unittest.skipUnless(codec.available(), 'zstandard')
  def test_compressed_when_the_phone_asks(self):
    c = self.take(True, compress_lan=True)
    self.assertTrue(c.compress)
    self.assertTrue(c.compress_parts)
    self.assertTrue(c.ahead_split)

  @unittest.skipUnless(codec.available(), 'zstandard')
  def test_compression_off_on_the_phone_still_sends_ahead(self):
    c = self.take(True, frame_codecs=[], frame_part_codecs=[], compress_lan=True)
    self.assertFalse(c.compress_parts)
    self.assertTrue(c.t.ahead_on_stream)
    self.assertTrue(c.ahead_split)

  def test_lan_stream_without_a_datagram_offer(self):
    for compressed in (False, True):
      c = self.take(True, frame_parts=True, lan_ahead_tcp=True, frame_port=None, frame_token=None, compress_lan=compressed)
      self.assertTrue(c.t.ahead_on_stream and c.ahead_split)
      self.assertFalse(c.t.datagrams)
      self.assertEqual(c.compress_parts, compressed and codec.available())
      self.assertEqual(c.compress, compressed and codec.available())
      c.t.use_datagrams.assert_not_called()

  def test_explicit_refusal_cannot_fall_back_to_wifi_datagrams(self):
    c = self.take(True, frame_parts=True, lan_ahead_tcp=False)
    self.assertFalse(c.t.frames_ahead or c.ahead_split)
    c.t.use_datagrams.assert_not_called()

  def test_no_frames_ahead_offered_none_go(self):
    c = self.take(True, frame_port=None)
    self.assertFalse(c.t.ahead_on_stream)
    self.assertFalse(c.ahead_split)

  @unittest.skipUnless(codec.available(), 'zstandard')
  def test_over_wifi_as_before(self):
    c = self.take(False)
    self.assertTrue(c.compress)
    self.assertTrue(c.compress_parts)
    self.assertTrue(c.ahead_split)
    self.assertTrue(c.t.ahead_on_stream)

  def test_over_wifi_without_compression_nothing_goes_ahead(self):
    c = self.take(False, frame_part_codecs=[])
    self.assertFalse(c.ahead_split)
    self.assertFalse(c.t.ahead_on_stream)


class ClosingTheSocket(SocketPairTest):
  def test_the_peer_hears_a_close_though_another_process_holds_a_copy(self):
    # the comma's owner keeps a copy of the phone's dial for the drive; a
    # plain close here left the phone connected to nobody until the owner let
    # its copy go, at the next join attempt, seconds to a minute later
    copy = socket.socket(fileno=os.dup(self.ours.sock.fileno()))
    self.addCleanup(copy.close)
    self.ours.close()
    with self.assertRaises(LinkError) as closed:
      self.peer.recv(timeout=1.0)
    self.assertIn('peer closed', str(closed.exception))


class FramesInFlight(SocketPairTest):
  """Frames the comma stops waiting for (a held frame), and how their answers
  are read later."""

  def setUp(self):
    super().setUp()
    self.client.spec = _spec()
    self.client.deadline = 0.5

  def send(self, frame_id: int) -> int:
    spec = self.client.spec
    return self.client.infer_begin(bytes(spec.warped_nbytes), bytes(spec.packed_nbytes), frame_id=frame_id)

  def answer(self, status=P.Status.OK) -> None:
    """The far end takes one request and answers it with its frame id in
    every output."""
    msg = self.peer.recv(timeout=2.0)
    self.assertEqual(msg.msg_type, P.Msg.INFER_REQ)
    frame_id = P.unpack_infer_req(msg.payload)[0]
    payload = reply(np.full(self.client.spec.reply_nelem, frame_id, np.float32), frame_id=frame_id)
    if status != P.Status.OK:
      payload = P.pack_infer_resp(frame_id, status, 0, 0, 0) + payload[P.INFER_RESP_SIZE:]
    self.peer.send(P.Msg.INFER_RESP, msg.seq, (payload,))

  def answering(self, n: int) -> threading.Thread:
    """The far end answering `n` requests as they come: a 393 KB frame does
    not fit a Linux loopback socket's buffers twice over, so a peer that
    only reads afterwards blocks the second send."""
    t = threading.Thread(target=lambda: [self.answer() for _ in range(n)], daemon=True)
    t.start()
    return t

  def test_a_drain_takes_what_has_arrived_and_waits_for_nothing(self):
    t0 = time.monotonic()
    self.assertEqual(self.client.drain(), 0)
    self.assertLess(time.monotonic() - t0, 0.05, 'a drain with nothing to read waited')
    t = self.answering(2)
    self.send(1)
    self.send(2)
    t.join(2.0)
    for _ in range(50):   # the replies cross a socket; give them a moment
      if self.client.drain():
        break
      time.sleep(0.005)
    self.assertEqual(self.client.waiting_for(), 0.0)
    self.assertEqual(self.client.last_output[0], 2.0, 'the newest reply is what a held frame publishes')
    self.assertFalse(self.client.dead)

  def test_a_frame_given_up_on_is_read_quietly_by_the_next(self):
    seq1 = self.send(1)
    request = self.peer.recv(timeout=2.0)   # not answered yet
    self.assertIsNone(self.client.infer_end(seq1, hold=0.01))
    self.assertFalse(self.client.dead, 'a hold that passed is not a failure')
    self.assertGreater(self.client.waiting_for(), 0.0)
    # the late answer lands, then the next frame goes out and is answered
    frame_id = P.unpack_infer_req(request.payload)[0]
    self.peer.send(P.Msg.INFER_RESP, request.seq, (reply(np.ones(self.client.spec.reply_nelem), frame_id=frame_id),))
    seq2 = self.send(2)
    self.answer()
    with self.assertNoLogs('jetlink.client', level='WARNING'):
      out = self.client.infer_end(seq2)
    self.assertEqual(out[0], 2.0)
    self.assertEqual(self.client.waiting_for(), 0.0)

  def test_a_quiet_host_shows_in_how_long_the_oldest_frame_has_waited(self):
    self.send(1)
    time.sleep(0.02)
    self.assertGreater(self.client.waiting_for(), 0.015)
    self.assertEqual(self.client.drain(), 0)

  def test_a_host_that_answers_nothing_for_the_deadline_fails_the_link_before_the_next_frame(self):
    # held frames keep going out without waiting, so a quiet host shows
    # here, not in a wait
    self.client.deadline = 0.05
    self.send(1)
    time.sleep(0.06)
    with self.assertRaises(LinkError) as quiet:
      self.send(2)
    self.assertIn('no answer to 1 frames', str(quiet.exception))
    self.assertTrue(self.client.dead)

  def test_a_frame_the_server_failed_fails_the_link_when_drained(self):
    self.send(1)
    self.answer(status=P.Status.INFER_FAILED)
    time.sleep(0.02)
    with self.assertRaises(LinkError):
      self.client.drain()
    self.assertTrue(self.client.dead)

  def test_a_frame_the_server_found_not_finite_is_raised_and_the_link_kept(self):
    # the server's session goes on, keeping nothing of that frame
    # (Session.infer), so the next frame is answered over the same link
    for i, status in enumerate((P.Status.OK, P.Status.NOT_FINITE, P.Status.OK), 1):
      seq = self.send(i)
      self.answer(status)
      if status == P.Status.OK:
        self.assertEqual(self.client.infer_end(seq)[0], i)
        continue
      with self.assertRaisesRegex(P.NotFinite, 'frame 2'):
        self.client.infer_end(seq)
      self.assertFalse(self.client.dead)
      self.assertEqual(self.client.waiting_for(), 0.0)
      self.assertEqual(self.client.last_output[0], 1.0, 'a held frame publishes the last good one')

  def test_a_hello_forgets_the_frames_of_the_session_before(self):
    self.send(1)

    def serve():
      msg = self.peer.recv(timeout=2.0)   # the frame
      msg = self.peer.recv(timeout=2.0)
      assert msg.msg_type == P.Msg.HELLO_REQ
      self.peer.send_json(P.Msg.HELLO_RESP, msg.seq, {'device': 'test'})
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    self.client.hello(timeout=2.0)
    t.join(2.0)
    self.assertEqual(self.client.waiting_for(), 0.0)
    self.assertIsNone(self.client.last_output)


if __name__ == '__main__':
  unittest.main()


class FramesAsDatagrams(FramesInFlight):
  """Over the cable a phone's server offers a UDP port in its hello, and
  frames the comma may lose go there as datagrams; everything else, and any
  frame it cannot lose, stays on the stream. Loopback stands in for the
  cable."""

  def setUp(self):
    super().setUp()
    cable = mock.patch.object(TcpTransport, 'on_the_cable', return_value=True)
    cable.start()
    self.addCleanup(cable.stop)
    self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    self.udp.bind(('127.0.0.1', 0))
    self.udp.settimeout(2.0)
    self.addCleanup(self.udp.close)

  def greet(self, **offer) -> None:
    """A hello the far end answers with `offer` in it."""
    def serve():
      msg = self.peer.recv(timeout=2.0)
      self.peer.send_json(P.Msg.HELLO_RESP, msg.seq, {'device': 'test', **offer})
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    self.client.hello(timeout=2.0)
    t.join(2.0)

  def offer(self) -> dict:
    return {'frame_port': self.udp.getsockname()[1], 'frame_token': 77}

  def lose(self, frame_id: int) -> int:
    spec = self.client.spec
    return self.client.infer_begin(bytes(spec.warped_nbytes), bytes(spec.packed_nbytes), frame_id=frame_id,
                                   skip_if_busy=True)

  def take_frame(self) -> tuple[int, bytes]:
    """One frame off the UDP socket, put back together: (seq, its stream bytes)."""
    got, total, seq = {}, None, None
    while total is None or sum(len(b) for b in got.values()) < total:
      datagram = self.udp.recv(1 << 16)
      token, seq, offset, total = P.unpack_datagram_header(datagram)
      self.assertEqual(token, 77)
      got[offset] = datagram[P.DATAGRAM_HEADER_SIZE:]
    return seq, b''.join(got[o] for o in sorted(got))

  def test_an_offer_sends_a_frame_that_may_be_lost_as_the_streams_bytes(self):
    self.greet(**self.offer())
    self.assertTrue(self.client.t.datagrams)
    seq = self.lose(5)
    got_seq, data = self.take_frame()
    self.assertEqual(got_seq, seq)
    spec = self.client.spec
    stream = b''.join(bytes(b) for b in self.client.t._frame(
      P.Msg.INFER_REQ, seq, (P.pack_infer_req(5, 0), bytes(spec.warped_nbytes), bytes(spec.packed_nbytes)), 0))
    self.assertEqual(data, stream)
    self.assertGreater(len(P.datagram_pieces(len(stream))), 1)
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.1)   # nothing on the stream

  def test_a_frame_that_cannot_be_lost_stays_on_the_stream(self):
    self.greet(**self.offer())
    self.send(1)
    self.assertEqual(self.peer.recv(timeout=2.0).msg_type, P.Msg.INFER_REQ)

  def test_no_offer_no_cable_or_turned_off_keeps_frames_on_the_stream(self):
    self.greet()
    self.assertFalse(self.client.t.datagrams)
    self.client.allow_datagrams = False
    self.greet(**self.offer())
    self.assertFalse(self.client.t.datagrams)
    self.client.allow_datagrams = True
    with mock.patch.object(TcpTransport, 'on_the_cable', return_value=False):
      self.greet(**self.offer())
    self.assertFalse(self.client.t.datagrams, 'off the cable')
    self.lose(1)
    self.assertEqual(self.peer.recv(timeout=2.0).msg_type, P.Msg.INFER_REQ)

  def test_a_lost_frame_is_taken_out_of_flight_by_the_next_reply(self):
    self.greet(**self.offer())
    first = self.lose(1)
    self.take_frame()   # the phone never got it whole
    self.assertIsNone(self.client.infer_end(first, hold=0.01))
    second = self.lose(2)
    seq, _ = self.take_frame()
    self.peer.send(P.Msg.INFER_RESP, seq, (reply(np.full(self.client.spec.reply_nelem, 2.0), frame_id=2),))
    self.assertEqual(self.client.infer_end(second)[0], 2.0)
    self.assertEqual((self.client.frames_lost, self.client.waiting_for()), (1, 0.0))
    self.assertTrue(self.client.t.datagrams, 'a lost frame is a held one, nothing more')

  def test_a_send_the_kernel_refuses_fails_the_link(self):
    # the phone's port is gone with its server, and the stream with it
    port = self.udp.getsockname()[1]
    self.udp.close()
    self.greet(frame_port=port, frame_token=77)
    with self.assertRaises(LinkError):
      for frame_id in range(1, 4):
        self.lose(frame_id)
    self.assertTrue(self.client.dead)

  # -- a frame's image ahead of its request (openpilot.ahead) ----------------

  def ahead(self, frame_id: int, fill: int = 3) -> bool:
    spec = self.client.spec
    return self.client.send_frame_part(frame_id, spec.warped_nbytes, [(0, bytes([fill]) * spec.warped_nbytes)], wait=False)

  def request(self, frame_id: int) -> int:
    """The request of a frame whose image went ahead, asked for as one modeld cannot lose."""
    return self.client.infer_begin(None, bytes(self.client.spec.packed_nbytes), frame_id=frame_id, preloaded=True)

  def test_an_image_ahead_goes_as_datagrams_and_its_request_behind_it(self):
    self.greet(**self.offer())
    self.assertTrue(self.client.t.frames_ahead)
    spec = self.client.spec
    self.assertTrue(self.ahead(7))
    part_seq, part = self.take_frame()
    _, _, msg_type, seq, _, length, _ = P.unpack_header(part)
    self.assertEqual((msg_type, seq), (P.Msg.FRAME_PART, part_seq))
    self.assertEqual(part[P.HEADER_SIZE + length - spec.warped_nbytes:P.HEADER_SIZE + length], bytes([3]) * spec.warped_nbytes)
    self.assertGreater(len(P.datagram_pieces(len(part))), 1)
    # the request after it, on the same channel, with a later seq: nothing can pass the image
    req_seq = self.request(7)
    got_seq, req = self.take_frame()
    _, _, msg_type, _, _, _, _ = P.unpack_header(req)
    frame_id, flags = P.unpack_infer_req(req, P.HEADER_SIZE)
    self.assertEqual((msg_type, got_seq, frame_id), (P.Msg.INFER_REQ, req_seq, 7))
    self.assertTrue(flags & P.Flag.FRAME_PRELOADED)
    self.assertGreater(req_seq, part_seq)
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.1)   # nothing on the stream

  def test_a_request_follows_only_the_image_that_went_before_it(self):
    self.greet(**self.offer())
    self.assertTrue(self.ahead(7))
    self.take_frame()
    # frame 8's image never went ahead as datagrams: its request is the stream's
    self.request(8)
    self.assertEqual(self.peer.recv(timeout=2.0).msg_type, P.Msg.INFER_REQ)

  def test_nothing_goes_ahead_on_a_socket_without_datagrams(self):
    # a stream's send can wait for the phone, with the frame loop behind it
    self.greet()
    self.assertFalse(self.client.t.frames_ahead)
    self.assertFalse(self.ahead(7))
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.1)
    # a part the caller waits for still goes, and its request with it, on the stream
    spec = self.client.spec
    self.assertTrue(self.client.send_frame_part(7, spec.warped_nbytes, [(0, bytes(spec.warped_nbytes))]))
    self.request(7)
    self.assertEqual([self.peer.recv(timeout=2.0).msg_type for _ in range(2)], [P.Msg.FRAME_PART, P.Msg.INFER_REQ])

  def test_an_image_the_kernel_has_no_room_for_did_not_go_and_nothing_waited(self):
    self.greet(**self.offer())
    udp, token = self.client.t._udp
    sent = []

    def sendmsg(bufs, ancdata=(), flags=0):
      self.assertTrue(flags & socket.MSG_DONTWAIT)
      if sent:
        raise BlockingIOError
      sent.append(1)
      return sum(memoryview(b).nbytes for b in bufs)
    self.client.t._udp = (mock.Mock(sendmsg=sendmsg), token)
    self.assertFalse(self.ahead(7))
    self.client.t._udp = (udp, token)
    self.assertFalse(self.client.dead)
    # so the frame goes whole, and a request for it would not be sent after datagrams that never were
    self.request(7)
    self.assertEqual(self.peer.recv(timeout=2.0).msg_type, P.Msg.INFER_REQ)


@unittest.skipUnless(codec.available(), 'needs zstandard')
class FramesCompressed(FramesInFlight):
  """A server that lists codec.CODEC in its hello gets the warped frame
  compressed, Flag.COMPRESSED set, and the packed inputs unchanged after it."""

  def greet(self, **offer) -> None:
    def serve():
      msg = self.peer.recv(timeout=2.0)
      self.peer.send_json(P.Msg.HELLO_RESP, msg.seq, {'device': 'test', **offer})
    t = threading.Thread(target=serve, daemon=True)
    t.start()
    self.client.hello(timeout=2.0)
    t.join(2.0)

  def frame(self):
    spec = self.client.spec
    rng = np.random.default_rng(1)
    # a smooth picture with some noise, as a road is
    base = np.linspace(0, 200, spec.warped_shape[-1], dtype=np.float32)
    warped = (base + rng.normal(0, 2, spec.warped_shape)).clip(0, 255).astype(np.uint8)
    packed = rng.normal(size=spec.packed_nbytes // 4).astype(np.float32)
    return warped, packed

  def test_an_offer_compresses_the_frame_and_it_decodes_to_the_same_bytes(self):
    self.greet(frame_codecs=[codec.CODEC])
    self.assertTrue(self.client.compress)
    warped, packed = self.frame()
    self.client.infer_begin(warped, packed, frame_id=3)
    msg = self.peer.recv(timeout=2.0)
    frame_id, flags = P.unpack_infer_req(msg.payload)
    self.assertEqual(frame_id, 3)
    self.assertTrue(flags & P.Flag.COMPRESSED)
    body = bytes(msg.payload)[P.INFER_REQ_SIZE:]
    encoded, tail = body[:-len(packed.tobytes())], body[-len(packed.tobytes()):]
    self.assertEqual(tail, packed.tobytes())
    np.testing.assert_array_equal(codec.decode(encoded, self.client.spec.warped_shape), warped)
    self.assertLess(len(encoded), warped.nbytes)
    self.assertEqual(self.client.codec_stats()['codec'], codec.CODEC)

  def test_no_offer_or_turned_off_sends_the_frame_as_it_is(self):
    self.greet()
    self.assertFalse(self.client.compress)
    self.client.allow_compression = False
    self.greet(frame_codecs=[codec.CODEC])
    self.assertFalse(self.client.compress)
    warped, packed = self.frame()
    self.client.infer_begin(warped, packed, frame_id=4)
    msg = self.peer.recv(timeout=2.0)
    self.assertFalse(P.unpack_infer_req(msg.payload)[1] & P.Flag.COMPRESSED)
    self.assertEqual(bytes(msg.payload)[P.INFER_REQ_SIZE:], warped.tobytes() + packed.tobytes())
    self.assertEqual(self.client.codec_stats(), {})


class SkipWhenBehind(FramesInFlight):
  """Over Wi-Fi or a LAN a frame the comma can do without is not queued
  behind two unanswered ones (TcpTransport.max_in_flight): it is held, not
  encoded or sent, and counted."""

  def hold(self, frame_id: int):
    spec = self.client.spec
    return self.client.infer_begin(bytes(spec.warped_nbytes), bytes(spec.packed_nbytes), frame_id=frame_id,
                                   skip_if_busy=True)

  def test_a_third_frame_behind_two_unanswered_is_skipped(self):
    self.assertEqual(self.client.t.max_in_flight, 2)
    t = threading.Thread(target=lambda: [self.peer.recv(timeout=2.0) for _ in range(2)], daemon=True)
    t.start()
    self.assertIsNotNone(self.hold(1))
    self.assertIsNotNone(self.hold(2))
    t.join(2.0)
    self.assertIsNone(self.hold(3))
    self.assertEqual(self.client.frames_skipped, 1)
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.1)   # nothing more on the stream

  def ahead(self, frame_id: int) -> bool:
    """A frame's image going ahead without waiting, as AheadWarp sends it."""
    spec = self.client.spec
    return self.client.send_frame_part(frame_id, spec.warped_nbytes, [(0, bytes(64))], wait=False)

  def test_a_frame_ahead_behind_two_unanswered_does_not_go(self):
    """2026-12-16 18:00: frames ahead went into the kernel's 4 MB buffer
    behind two late ones, three queued, each answered late and twelve held
    in a row. Refused, the frame goes whole and is held by the rule above."""
    t = threading.Thread(target=lambda: [self.peer.recv(timeout=2.0) for _ in range(2)], daemon=True)
    t.start()
    self.assertIsNotNone(self.hold(1))
    self.assertIsNotNone(self.hold(2))
    t.join(2.0)
    self.assertFalse(self.ahead(3))
    self.assertEqual(self.client.ahead_refused, 1)
    self.assertIsNone(self.hold(3))
    with self.assertRaises(LinkError):
      self.peer.recv(timeout=0.1)   # nothing of frame 3 on the stream

  def test_a_frame_ahead_behind_one_unanswered_goes(self):
    self.client.t.ahead_on_stream = True
    t = threading.Thread(target=lambda: [self.peer.recv(timeout=2.0) for _ in range(2)], daemon=True)
    t.start()
    self.assertIsNotNone(self.hold(1))
    self.assertFalse(self.client._behind())
    self.assertTrue(self.ahead(2))
    t.join(2.0)
    self.assertEqual(self.client.ahead_refused, 0)

  def test_on_the_cable_a_frame_ahead_is_never_refused_for_frames_in_flight(self):
    with mock.patch.object(TcpTransport, 'on_the_cable', return_value=True):
      self.client.t._cable = None
      self.client._in_flight.extend([mock.Mock(), mock.Mock(), mock.Mock()])
      self.assertFalse(self.client._behind())

  def test_a_frame_that_cannot_be_held_is_never_skipped(self):
    t = self.answering(3)
    for i in (1, 2, 3):
      self.assertIsNotNone(self.send(i))
    t.join(2.0)

  def test_the_cable_has_no_such_limit(self):
    with mock.patch.object(TcpTransport, 'on_the_cable', return_value=True):
      self.client.t._cable = None
      self.assertEqual(self.client.t.max_in_flight, 0)

  def test_the_round_trip_line_splits_server_and_link_and_starts_over(self):
    t = self.answering(2)
    for i in (1, 2):
      self.client.infer_end(self.send(i))
    t.join(2.0)
    self.assertEqual(self.client.last_frame_id, 2)
    stats = self.client.rtt_stats()
    self.assertEqual(stats['n'], 2)
    self.assertEqual(stats['skipped'], 0)
    self.assertIn('link_p90', stats)
    self.assertEqual(self.client.rtt_stats(), {})
