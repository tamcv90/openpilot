"""vf: ease the steering over when Jetlink's large model hands back to the small one.

The large model takes over only with the wheel near straight and both models
agreeing (jetlink joining.py), but it hands back the moment it falls behind:
a lost link or a run of late frames. The small model's curvature can then be
a fair way from the large one's, and with LAT_SMOOTH_SECONDS at 0 for these
models the wheel jumps to it in one frame (2026-12-16 18:00:23 at 44 km/h,
models 0.18 m/s^2 apart, the owner felt the wheel jerk).

The small model's history is reset at a hand-back, and cold it swings: on
that drive its curvature went to -0.75 m/s^2 in 0.4 s on a straight road
and the wheel from -3 to +12 deg in 0.6 s. For FADE_SECONDS after a
hand-back the desired curvature is smoothed from the previous frame's, with
a time constant that starts at TAU_START and shrinks to nothing: replayed on
that hand-back the first second's peak halves (-0.75 to -0.36 m/s^2) and the
largest step falls from 3.7 to 2.0 m/s^3. A real bend keeps the large
model's last curvature to start from. Only lateral: the longitudinal action
already has its own 0.3 s smoothing.
"""
from openpilot.selfdrive.controls.lib.drive_helpers import smooth_value
from openpilot.common.realtime import DT_MDL

DT = DT_MDL  # one model frame, 50 ms
FADE_SECONDS = 2.5
TAU_START = 1.0
# ModelState.MIN_LAT_CONTROL_SPEED, kept here: Jetlink's model states have no such
# attribute (2026-12-16 a2620f9211 crashed modeld on its first frame reading it)
MIN_SPEED = 0.3


class HandbackFade:
  def __init__(self):
    self.left = 0.0
    self.was_big = False

  def update(self, big: bool) -> float:
    """Call once per published frame with whether the large model made it.
    Returns the smoothing time constant (s) for this frame, 0 for none."""
    if self.was_big and not big:
      self.left = FADE_SECONDS
    self.was_big = big
    if self.left <= 0.0:
      return 0.0
    tau = TAU_START * self.left / FADE_SECONDS
    self.left = max(0.0, self.left - DT)
    return tau

  def apply(self, big: bool, curvature: float, prev_curvature: float, lat_active: bool) -> float:
    """The curvature to publish: eased from prev_curvature while fading and
    lateral control is on (off, modeld already starts from the car's own)."""
    tau = self.update(big)
    if tau <= 0.0 or not lat_active:
      return curvature
    return float(smooth_value(curvature, prev_curvature, tau, DT))
