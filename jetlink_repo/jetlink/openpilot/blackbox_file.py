"""The black box's lines in files on the comma's /data, which outlive a
reboot and are never uploaded and deleted as swaglog's are: a drive's
hand-backs can still be read days later. TEMPORARY, for finding why the
large model hands back over the cable (2026-12-15); remove once that is
found and fixed.

Lines are queued and written by one daemon thread, so the frame loop never
waits on the disk. One file a day; past MAX_BYTES all told the oldest go.
Off (every call a no-op) where the directory cannot be made, as off a comma.
"""
from __future__ import annotations

import os
import queue
import threading
import time

DIR = os.environ.get('JETLINK_BLACKBOX_DIR', '/data/jetlink_blackbox')
MAX_BYTES = 50 << 20
QUEUE_LIMIT = 1000


class BlackBoxFile:
  def __init__(self, directory: str = DIR, max_bytes: int = MAX_BYTES):
    self.directory = directory
    self.max_bytes = max_bytes
    self._queue: queue.Queue[str] = queue.Queue(QUEUE_LIMIT)
    self._thread: threading.Thread | None = None
    self._lock = threading.Lock()
    self.off = False

  def write(self, line: str) -> None:
    """Queue one line, stamped now; dropped if the writer is that far behind.
    Nothing else: the frame thread calls it, and start() is not for it."""
    if self.off:
      return
    stamp = time.strftime('%Y-%m-%d %H:%M:%S', time.localtime()) + f' {time.monotonic():.3f}'
    try:
      self._queue.put_nowait(f'{stamp} {line}\n')
    except queue.Full:
      pass

  def flush(self, timeout: float = 2.0) -> None:
    """Wait until the queued lines are written (tests, and a clean exit)."""
    end = time.monotonic() + timeout
    while self._queue.unfinished_tasks and time.monotonic() < end:
      time.sleep(0.005)

  def start(self) -> None:
    """The writer thread, once (the joining model starts it, off the frame
    thread). It makes the directory, or turns the file off."""
    with self._lock:
      if self._thread is not None:
        return
      self._thread = threading.Thread(target=self._run, name='jetlink-blackbox', daemon=True)
      self._thread.start()

  def _run(self) -> None:
    try:
      os.makedirs(self.directory, exist_ok=True)
    except OSError:
      self.off = True
      while True:   # drop what was queued, so flush() returns
        self._queue.get()
        self._queue.task_done()
    while True:
      line = self._queue.get()
      try:
        path = os.path.join(self.directory, time.strftime('%Y-%m-%d', time.localtime()) + '.log')
        new = not os.path.exists(path)
        with open(path, 'a') as f:
          f.write(line)
        if new:
          self._trim()
      except OSError:
        pass
      finally:
        self._queue.task_done()

  def _trim(self) -> None:
    """Oldest files out until the rest fit in max_bytes."""
    files = sorted(os.path.join(self.directory, n) for n in os.listdir(self.directory) if n.endswith('.log'))
    sizes = {p: os.path.getsize(p) for p in files}
    total = sum(sizes.values())
    for p in files[:-1]:
      if total <= self.max_bytes:
        break
      os.remove(p)
      total -= sizes[p]


# the one the model states write to
FILE = BlackBoxFile()
