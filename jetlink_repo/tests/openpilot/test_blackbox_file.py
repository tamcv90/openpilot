"""blackbox_file: the black box's lines in day files on /data, trimmed."""
import os

from jetlink.openpilot import blackbox_file


def test_lines_land_in_todays_file_stamped(tmp_path):
  f = blackbox_file.BlackBoxFile(str(tmp_path / 'bb'))
  f.start()
  f.write('handback stall #1 at 30 km/h: held 12 frames in a row')
  f.flush()
  (name,) = os.listdir(tmp_path / 'bb')
  text = (tmp_path / 'bb' / name).read_text()
  assert name.endswith('.log')
  assert text.endswith('handback stall #1 at 30 km/h: held 12 frames in a row\n')


def test_the_oldest_files_go_past_the_cap(tmp_path):
  d = tmp_path / 'bb'
  d.mkdir()
  for day in ('2026-12-01', '2026-12-02'):
    (d / f'{day}.log').write_text('x' * 1000)
  f = blackbox_file.BlackBoxFile(str(d), max_bytes=1500)
  f.start()
  f.write('new day')
  f.flush()
  names = sorted(os.listdir(d))
  assert '2026-12-01.log' not in names
  assert '2026-12-02.log' in names


def test_off_where_the_directory_cannot_be_made(tmp_path):
  blocker = tmp_path / 'file'
  blocker.write_text('')
  f = blackbox_file.BlackBoxFile(str(blocker / 'bb'))
  f.start()
  f.write('nothing')
  f.flush()
  assert f.off
