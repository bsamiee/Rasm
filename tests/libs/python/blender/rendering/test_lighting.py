"""Host-free light placement from scene-linear references."""

import math

from expression import Some
import numpy as np
import PyOpenColorIO
import pytest

from rasm.imaging import Lighting
from rasm.rendering import LightRole, Matched, Rig
from rasm.testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("ambient", [None, 2.0])
def test_a_matched_rig_delivers_its_irradiance_and_optional_world(ambient: float | None) -> None:
    """A block of light spanning one quarter of the frame yields a two-stop contrast."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.full((16, 16, 3), 0.125, dtype=np.float32)
    plane[:, 12:] = 0.5
    (reading,) = settled(Lighting().read(config, plane)).to_list()
    rig = Rig(irradiance=8.0, distance=3.0, layout=Matched(count=2, fill=-1.0, rim=None, ambient=ambient))
    (placed,) = settled(rig.placements(config, 2.0, Some(reading))).to_list()
    key, fill = placed.lights
    assert reading.contrast == pytest.approx(2.0)
    assert (key.light.role, fill.light.role) == (LightRole.KEY, LightRole.FILL)
    assert (math.hypot(*key.location), math.hypot(*fill.location)) == pytest.approx((6.0, 6.0))
    assert (key.irradiance, fill.irradiance) == pytest.approx((8.0, 4.0))
    if ambient is None:
        assert placed.background.is_none()
    else:
        (world,) = placed.background.to_list()
        assert world.strength == pytest.approx(8.0 / math.pi)
        assert world.color == pytest.approx((1.0, 1.0, 1.0), abs=1e-6)
