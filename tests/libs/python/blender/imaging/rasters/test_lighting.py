"""Where the light of a picture comes from, what color it has, and what lies too dark before it."""

from expression import NOTHING
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.lighting import Lighting
from rasm.rasters.frames import Rectangle
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_light_comes_from_the_brighter_side_whichever_way_the_picture_turns(ocio_config: PyOpenColorIO.Config) -> None:
    """A light above and right moves below and left when rotating the frame 180 degrees."""
    plane = numpy.full((24, 28, 3), 0.125, dtype=numpy.float32)
    plane[5:10, 17:23] = 0.5
    (first,), (turned,) = (settled(Lighting().read(ocio_config, view)).to_list() for view in (plane, numpy.ascontiguousarray(plane[::-1, ::-1])))
    assert min(first.direction) > 0.0
    assert turned.direction == pytest.approx(tuple(-component for component in first.direction), abs=1e-12)


def test_a_dark_subject_before_a_bright_border_is_backlit(ocio_config: PyOpenColorIO.Config) -> None:
    """Five times the light is 2.3 stops, and an even plane has neither contrast nor a light behind it."""
    even = numpy.full((32, 32, 3), 1.0, dtype=numpy.float32)
    dark = even.copy()
    dark[8:24, 8:24] = 0.2
    (flat,), (backlit,) = (settled(Lighting().read(ocio_config, plane)).to_list() for plane in (even, dark))
    assert (flat.backlit, backlit.backlit) == (False, True)
    assert (flat.contrast, flat.dynamic_range, flat.hardness, *flat.backlight.to_list()) == pytest.approx((0.0, 0.0, 0.0, 0.0), abs=1e-12)
    assert backlit.backlight.to_list() == pytest.approx([numpy.log2(5.0)], abs=1e-5)


def test_two_colors_become_gels_led_by_the_brighter_one(ocio_config: PyOpenColorIO.Config) -> None:
    """Blue covers more of the frame, but red shines brighter from the left."""
    plane = numpy.zeros((24, 24, 3), dtype=numpy.float32)
    plane[:, :9], plane[:, 9:] = (0.8, 0.05, 0.05), (0.05, 0.05, 0.9)
    lighting = Lighting(subject=Rectangle())
    (reading,) = settled(lighting.read(ocio_config, plane)).to_list()
    blue, red = reading.palette
    assert (blue.share, red.share, *blue.position, *red.position) == pytest.approx((5 / 8, 3 / 8, 11 / 16, 0.5, 3 / 16, 0.5))
    numpy.testing.assert_allclose((blue.color, red.color), ((0.05, 0.05, 0.9), (0.8, 0.05, 0.05)))
    ((key, accent),) = lighting.gels(reading).to_list()
    assert key is red
    assert accent is blue


@pytest.mark.parametrize("sample", [(0.5, 0.5, 0.5, 0.0), (numpy.nan, numpy.nan, numpy.nan, 1.0)], ids=("transparent", "nan"))
def test_a_subject_without_light_has_no_reading(ocio_config: PyOpenColorIO.Config, sample: tuple[float, float, float, float]) -> None:
    """Nothing covers the subject, so no color stands for its light."""
    assert settled(Lighting().read(ocio_config, numpy.full((16, 16, 4), sample, dtype=numpy.float32))) is NOTHING
