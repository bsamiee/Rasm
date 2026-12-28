"""Reference lighting drawn by a seed, found in a photograph or read from a file, and the picture it makes."""

from pathlib import Path
from typing import Final

import numpy
import pytest

from rasm.lighting_design.references.photographs import fitted_lighting
from rasm.lighting_design.references.presets import DISTRIBUTIONS, read_setup
from rasm.lighting_design.references.setups import Blinds, Dapples, Gel, Highlight, ReferenceLighting, Rim
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

WHITE: Final = Gel(color=(1.0, 1.0, 1.0))

# --- [TESTS] ----------------------------------------------------------------------------

# --- [HOSTS]


def test_seed_37_of_the_balanced_ranges_is_the_setup_every_host_draws() -> None:
    """The numbers stand in the C# suite too."""
    drawn = DISTRIBUTIONS["Balanced"].drawn(37)
    assert drawn.tint.color == (0.3, 0.5, 1.0)
    assert (drawn.level, *drawn.gradient, drawn.vignette) == pytest.approx((0.257373, 0.023215, 0.071378, 0.350685), abs=1e-6)
    assert drawn.rim is not None
    assert drawn.rim.amount == pytest.approx(0.176722, abs=1e-6)
    assert drawn.blinds == Blinds(slats=5.0, shade=0.45)
    assert drawn.dapples == Dapples(count=12, seed=37, sharpness=8.0, sharpness_spread=14.0, intensity=0.3, intensity_spread=0.5)
    assert [lamp.gel.color for lamp in drawn.highlights] == [(0.2, 0.72, 0.72), (1.0, 0.5, 0.2), (0.45, 0.95, 0.5)]
    numpy.testing.assert_allclose(
        [(*lamp.center, lamp.sharpness, lamp.intensity) for lamp in drawn.highlights],
        ((0.092843, -0.44668, 1.999773, 0.856975), (0.59906, 0.426122, 0.819887, 0.563762), (0.28922, -0.570375, 1.802891, 0.705718)),
        atol=1e-6,
    )


def test_a_setup_makes_the_picture_the_shader_makes() -> None:
    """The native suite draws this setup too, with the two dapples of seed 7 as they fall there. Rows 1, 4 and 5 lie behind a slat."""
    lighting = ReferenceLighting(
        tint=Gel(color=(1.0, 0.5, 0.25)),
        level=0.1,
        gradient=(0.5, -0.25),
        vignette=0.4,
        rim=Rim(amount=0.8, radius=0.75, falloff=2.0, gel=Gel(color=(0.0, 1.0, 0.5))),
        blinds=Blinds(slats=1.5, shade=0.25),
        dapples=Dapples(count=2, seed=7, sharpness=8.0, sharpness_spread=14.0, intensity=0.3, intensity_spread=0.5),
        highlights=(Highlight(center=(0.5, -0.25), sharpness=1.5, intensity=0.9, gel=Gel(color=(0.2, 0.4, 0.6))),),
    )
    x, y = numpy.meshgrid((2.0 * numpy.arange(7) + 1.0) / 7.0 - 1.0, 1.0 - (2.0 * numpy.arange(6) + 1.0) / 6.0)
    even = 0.1 + numpy.maximum(0.25 * (x + 1.0) - 0.125 * (y + 1.0), 0.0)
    for across, up, sharpness, intensity in ((0.059766471, 0.030157030, 0.967402518, 0.629895031), (0.896307111, 0.102429986, 0.033992052, 0.516571641)):
        distance = numpy.square(x - (2.0 * across - 1.0)) + numpy.square(y - (2.0 * up - 1.0))
        even += (0.3 + 0.5 * intensity) * numpy.exp(-(8.0 + 14.0 * sharpness) * distance)
    lamp = 0.9 * numpy.exp(-1.5 * (numpy.square(x - 0.5) + numpy.square(y + 0.25)))
    shade = numpy.array((0.25, 1.0, 1.0, 0.25, 0.25, 1.0))[:, None, None]
    reach = numpy.square(x) + numpy.square(y)
    rim = 0.8 * numpy.square(numpy.maximum(numpy.sqrt(reach) - 0.75, 0.0))
    lit = shade * (even[..., None] * (1.0, 0.5, 0.25) + lamp[..., None] * (0.2, 0.4, 0.6)) + rim[..., None] * (0.0, 1.0, 0.5)

    numpy.testing.assert_allclose(settled(lighting.plane(7, height=6)), lit * (1.0 - 0.4 * numpy.minimum(reach, 1.0))[..., None], rtol=1e-6)


def test_light_past_float64_is_a_fault() -> None:
    """A picture holds no infinite light."""
    refused(ReferenceLighting(level=1e308, tint=Gel(color=(10.0, 1.0, 1.0))).plane(8), Reason.OUTSIDE)


# --- [PHOTOGRAPHS]


def test_a_warm_lamp_at_the_upper_left_of_a_textured_photograph_is_found() -> None:
    """Fine texture averages out, and the lamp keeps its place, light and color."""
    lamp = Highlight(center=(-0.5, 0.45), sharpness=1.6, intensity=1.1, gel=Gel(color=(1.0, 0.78, 0.5)))
    texture = numpy.where(numpy.add.outer(numpy.arange(160), numpy.arange(240)) % 2, 0.6, 1.4)[..., None]
    found = settled(fitted_lighting(numpy.asarray(settled(ReferenceLighting(tint=WHITE, level=0.06, highlights=(lamp,)).plane(240, height=160)) * texture, dtype=numpy.float32)))
    assert found.highlights[0].center == pytest.approx(lamp.center, abs=0.12)
    assert found.highlights[0].gel.color == pytest.approx(lamp.gel.color, abs=0.03)
    assert found.highlights[0].intensity == pytest.approx(lamp.intensity, abs=0.15)
    assert found.level == pytest.approx(0.06, abs=0.04)


@pytest.mark.parametrize("sun, most", [(4000.0, 9.0), (numpy.inf, numpy.finfo(numpy.float32).max)])
def test_a_sun_is_a_lamp_at_its_place_and_the_rest_of_the_photograph_keeps_its_light(sun: float, most: float) -> None:
    """The sun outweighs all else in the light, half floats keep it as infinity, and a broken pixel is dark."""
    x, y = numpy.meshgrid((2.0 * numpy.arange(240) + 1.0) / 240.0 - 1.0, 1.0 - (2.0 * numpy.arange(160) + 1.0) / 160.0)
    plane = numpy.full((160, 240, 3), 0.2, dtype=numpy.float32)
    plane[numpy.hypot(x + 0.5, y - 0.6) < 0.05], plane[numpy.hypot(x - 0.7, y + 0.6) < 0.01] = sun, numpy.nan
    found = settled(fitted_lighting(plane, lamps=1))
    (lamp,) = found.highlights
    assert (*lamp.center, found.level) == pytest.approx((-0.5, 0.6, 0.2), abs=0.03)
    assert 7.0 < lamp.intensity * numpy.pi / (4.0 * lamp.sharpness) < most


def test_a_picture_is_read_by_the_light_of_what_it_covers() -> None:
    """Coverage multiplied into the light darkens nothing, an empty half says nothing, and a black photograph has a setup where an empty one has none."""
    plane = numpy.full((32, 48, 4), (0.4, 0.2, 0.1, 0.5), dtype=numpy.float32)
    plane[:, 24:] = 0.0
    found = settled(fitted_lighting(plane))
    assert (found.level, found.highlights) == (pytest.approx(0.8, abs=1e-3), ())
    assert found.tint.color == pytest.approx((1.0, 0.5, 0.25), abs=1e-3)
    assert settled(fitted_lighting(numpy.zeros((8, 12, 3), dtype=numpy.float32))) == ReferenceLighting(tint=WHITE)
    refused(fitted_lighting(numpy.zeros_like(plane)), Reason.ABSENT)


# --- [FILES]


def test_a_preset_of_another_host_names_itself_and_takes_a_gel_and_a_part_by_name(tmp_path: Path) -> None:
    """The stock look under a part supplies what the file leaves out."""
    path = tmp_path / "Hand.json"
    path.write_text('{"Id": "019b61c0-0000-7000-8000-000000000000", "Name": "Porch at dusk", "Value": {"tint": "cool", "level": 0.1, "rim": {"base": "edge", "amount": 0.25}}}', encoding="utf-8")
    assert settled(read_setup(path)) == ("Porch at dusk", ReferenceLighting(tint=Gel(color=(0.6, 0.72, 1.0)), level=0.1, rim=Rim(amount=0.25, radius=0.5, falloff=1.4, gel=WHITE)))


@pytest.mark.parametrize("text, reason", [('{"tint": "tungsten"}', Reason.ABSENT), ('{"tint": "cool", "brightness": 2}', Reason.INVALID), ("{", Reason.UNREADABLE)])
def test_a_file_no_host_knows_is_refused(tmp_path: Path, text: str, reason: Reason) -> None:
    """An unknown gel, an unknown control and broken text each say what is wrong."""
    path = tmp_path / "Odd.json"
    path.write_text(text, encoding="utf-8")
    refused(read_setup(path), reason)
