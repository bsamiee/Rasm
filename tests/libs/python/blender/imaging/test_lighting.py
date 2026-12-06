"""Host-free lighting from analytic scene-linear images."""

import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import Lighting
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("size", [15, 16])
def test_a_centered_plateau_has_no_preferred_light_direction(size: int) -> None:
    """Every bright pixel has an equally bright reflected partner in both axes."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.full((size, size, 3), 0.125, dtype=np.float32)
    inset = size // 3
    plane[inset:-inset, inset:-inset] = 0.5
    (reading,) = settled(Lighting().read(config, plane)).to_list()
    assert reading.hardness > 0.0
    assert reading.direction == pytest.approx((0.0, 0.0), abs=1e-12)


def test_an_offset_plateau_tracks_reflection_in_each_axis() -> None:
    """A light above and right moves below and left when rotating the frame 180 degrees."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.full((24, 28, 3), 0.125, dtype=np.float32)
    plane[5:10, 17:23] = 0.5
    lighting = Lighting()
    (first,) = settled(lighting.read(config, plane)).to_list()
    (reflected,) = settled(lighting.read(config, np.ascontiguousarray(plane[::-1, ::-1]))).to_list()
    assert min(first.direction) > 0.0
    assert reflected.direction == pytest.approx(tuple(-component for component in first.direction), abs=1e-12)
