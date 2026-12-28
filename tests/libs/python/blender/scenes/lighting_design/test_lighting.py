"""Rig radiometry, measured fixtures, daylight, rigs that follow a picture, color grading and the rig catalog."""

import math
from typing import Final

from expression import NOTHING, Some
import msgspec
import numpy
import PyOpenColorIO
import pytest

from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Area, Card, Emitter, Light, LightRole, Point
from rasm.lighting_design.rigs.placement import Fixture, LUMENS_PER_WATT, PlacedLight, PlacedRig, Rig
from rasm.lighting_design.rigs.presets import CLEAR_HAZE, daylight, Matched, RIGS
from rasm.rasters.analysis.lighting import Lighting, LightingReading, PaletteEntry
from rasm.rasters.color.processors import luma
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

OVERHEAD: Final = Angle(elevation=math.pi / 2.0)
READING: Final = LightingReading(
    key=numpy.array((0.8, 0.4, 0.2)),
    fill=numpy.array((0.2, 0.3, 0.4)),
    ambient=numpy.array((0.1, 0.1, 0.2)),
    rim=Some(numpy.array((0.9, 0.6, 0.3))),
    contrast=2.0,
    dynamic_range=2.0,
    metered_exposure=0.0,
    mean_luminance=0.25,
    direction=(0.5, 0.25),
    split=0.4,
    backlight=Some(-0.25),
    backlit=True,
    hardness=1.5,
    key_white=NOTHING,
    palette=tuple(
        PaletteEntry(color=numpy.array(color), position=position, share=share)
        for color, position, share in (((0.8, 0.4, 0.2), (0.5, 0.5), 0.5), ((0.2, 0.4, 0.2), (1.0, 0.0), 0.3), ((0.1, 0.1, 0.2), (0.0, 1.0), 0.2))
    ),
)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [RADIOMETRY]


@pytest.mark.parametrize("emitter, radius, power", [(Area(), 20.0, 2845.0 * math.pi), (Point(), 5.0, 3880.0 * math.pi)])
def test_a_lamp_measured_on_set_stands_where_it_stood_and_is_as_bright(emitter: Emitter, radius: float, power: float) -> None:
    """A disk wider than its distance of 13 m and a ball each deliver five watts per square meter."""
    held = settled(Fixture(role=LightRole.FILL, emitter=emitter, offset=(3.0, -4.0, 12.0), width=2.0 * radius, power=power).placed())
    assert held.light.location(held.distance) == pytest.approx((3.0, 12.0, 4.0))
    assert held.light.width(held.distance) == pytest.approx(2.0 * radius)
    assert (held.irradiance, settled(held.power)) == pytest.approx((5.0, power))


def test_rectangular_panel_power_matches_the_differential_form_factor() -> None:
    """A centered rectangle delivers its closed form factor, unlike an ellipse of the same width."""
    half, short = 0.6, 0.15
    cosines = (half / math.hypot(1.0, half), short / math.hypot(1.0, short))
    factor = 2.0 / math.pi * (cosines[0] * math.atan(short / math.hypot(1.0, half)) + cosines[1] * math.atan(half / math.hypot(1.0, short)))
    panel = PlacedLight(light=Light(emitter=Area(shape="RECTANGLE", aspect=4.0), size=2.0 * math.atan(half)), distance=1.0, irradiance=1.0)
    assert settled(panel.power) == pytest.approx(4.0 * half * short / factor, rel=1e-9)


def test_grid_concentrates_a_panel_by_its_normalized_falloff() -> None:
    """Cycles spreads a gridded panel's power over the linear tangent falloff of half its spread, so a small one needs the share that integral leaves."""
    narrow, bare = (settled(PlacedLight(light=Light(emitter=Area(spread=spread), size=1e-4), distance=2.0, irradiance=1.0).power) for spread in (math.pi / 2.0, math.pi))
    assert narrow / bare == pytest.approx(1.0 - math.pi / 4.0, rel=1e-3)


def test_measured_rig_states_the_key_in_lux_and_the_rest_in_stops_against_it() -> None:
    """The same lamp at twice the distance falls close to two stops, as its disk spans little of the view."""
    key = Fixture(role=LightRole.KEY, offset=(0.0, -10.0, 0.0), power=101.0 * math.pi, width=2.0)
    rig = settled(Rig.measured(key, Fixture(role=LightRole.FILL, offset=(-20.0, 0.0, 0.0), power=101.0 * math.pi, width=2.0)))
    assert rig.illuminance == pytest.approx(LUMENS_PER_WATT)
    assert [light.stops for light in rig.lights] == pytest.approx([0.0, math.log2(101.0 / 401.0)])


def test_light_no_lamp_can_give_is_a_fault(ocio_config: PyOpenColorIO.Config) -> None:
    """A panel without a face, a lamp inside its target, one edge-on to the metered card and a sky past float64 each refuse."""
    refused(PlacedLight(light=Light(size=0.0), distance=1.0, irradiance=1.0).power, Reason.OUTSIDE)
    refused(Fixture(role=LightRole.KEY, offset=(0.0, 0.0, 0.0), power=1.0, width=1.0).placed(), Reason.OUTSIDE)
    refused(Rig(meter=OVERHEAD).irradiance(Light()), Reason.OUTSIDE)
    refused(Rig(illuminance=1e200, lights=(), ambient=AmbientLight(stops=800.0)).place(1.0, ocio_config), Reason.OUTSIDE)


# --- [ANGLES]


def test_rig_turns_as_one_and_mirrors_its_first_lamp_into_a_view() -> None:
    """Turning past a half turn stays within the azimuth range, and a level surface reflects the mirrored lamp into the view."""
    rig = Rig(lights=(Light(azimuth=math.radians(170.0), elevation=0.3), Light(role=LightRole.FILL)), cards=(Card(azimuth=math.radians(-170.0)),))
    turned = rig.turned(math.radians(20.0))
    assert [math.degrees(held.azimuth) for held in (*turned.lights, *turned.cards)] == pytest.approx([-170.0, 20.0, -150.0])
    assert (rig.same_angles(rig.turned(math.radians(4.0))), rig.same_angles(turned)) == (True, False)

    view = Angle(azimuth=math.radians(25.0), elevation=math.radians(15.0))
    (right, up, back), (mirrored, *others) = view.direction, rig.mirrored(view).lights
    assert mirrored.direction == pytest.approx((-right, up, -back), abs=1e-12)
    assert tuple(others) == rig.lights[1:]


# --- [DAYLIGHT]


def _outdoors(degrees: float, config: PyOpenColorIO.Config, haze: float = CLEAR_HAZE) -> tuple[float, float]:
    placed = settled(daylight(math.radians(degrees), haze=haze).place(1.0, config))
    assert placed.background is not None
    return LUMENS_PER_WATT * math.sin(math.radians(degrees)) * placed.lights[0].irradiance, LUMENS_PER_WATT * math.pi * placed.background.strength


@pytest.mark.parametrize("degrees, sun, sky", [(5.0, 1_280.0, 5_380.0), (60.0, 86_700.0, 15_200.0)])
def test_sun_and_sky_bring_level_ground_the_lux_of_a_clear_day(degrees: float, sun: float, sky: float, ocio_config: PyOpenColorIO.Config) -> None:
    """IES states `127.5 exp(-0.21 m) sin h` klx for the sun and `0.8 + 15.5 sqrt(sin h)` for the sky."""
    assert _outdoors(degrees, ocio_config) == pytest.approx((sun, sky), rel=0.01)


@pytest.mark.parametrize("haze, shift, dimmed", [(0.05, -0.4, 0.09), (0.15, 0.6, -0.17), (0.27, 1.4, -0.5), (0.45, 2.2, -0.95)])
def test_haze_moves_light_from_the_sun_to_the_sky_as_photometers_read_it(haze: float, shift: float, dimmed: float, ocio_config: PyOpenColorIO.Config) -> None:
    """Under a sun at 34 degrees, skies from clear to a hazy city gain on the sun by these stops, and the sun dims by these."""
    (clear_sun, clear_sky), (sun, sky) = _outdoors(34.0, ocio_config), _outdoors(34.0, ocio_config, haze)
    assert (math.log2(sky / sun * clear_sun / clear_sky), math.log2(sun / clear_sun)) == pytest.approx((shift, dimmed), abs=0.06)
    assert sun + sky < clear_sun + clear_sky or haze < CLEAR_HAZE


def test_low_sun_is_warm_and_the_sky_blue_at_the_same_lux() -> None:
    """Skies photographed at 8 to 9 degrees hold a sun of 1.18 to 1.35 red and 0.48 to 0.50 blue to its green, white above 35."""
    low, high = (daylight(math.radians(degrees)) for degrees in (8.5, 40.0))
    red, green, blue = low.lights[0].color
    assert 1.18 <= red / green <= 1.35
    assert 0.48 <= blue / green <= 0.50
    assert high.lights[0].color == pytest.approx((1.0, 1.0, 1.0), abs=1e-3)
    assert low.ambient is not None
    for color in (low.lights[0].color, low.ambient.color):
        assert math.sumprod(color, (0.2126, 0.7152, 0.0722)) == pytest.approx(1.0, abs=1e-3)


# --- [MATCHING]


def test_picture_lit_from_one_side_places_a_rig_two_stops_apart(ocio_config: PyOpenColorIO.Config) -> None:
    """A block of light over a quarter of the frame reads two stops of contrast, and its sky gives exact world radiance."""
    plane = numpy.full((16, 16, 3), 0.125, dtype=numpy.float32)
    plane[:, 12:] = 0.5
    (reading,) = settled(Lighting().read(ocio_config, plane)).to_list()
    assert reading.contrast == pytest.approx(2.0)

    def lit(*, keeps_fill: bool, stops: float) -> PlacedRig:
        rig = Rig(illuminance=8.0 * LUMENS_PER_WATT, distance=3.0, lights=(Light(), Light(role=LightRole.FILL, stops=stops)), ambient=AmbientLight(stops=2.0))
        return settled(settled(Matched(rig=rig, keeps_fill=keeps_fill).arrange(reading)).place(2.0, ocio_config))

    followed, stated = lit(keeps_fill=False, stops=0.0), lit(keeps_fill=True, stops=-1.0)
    assert [light.distance for light in followed.lights] == pytest.approx([6.0, 6.0])
    assert [light.irradiance for light in (*followed.lights, *stated.lights)] == pytest.approx([8.0, 2.0, 8.0, 4.0])
    assert followed.background is not None
    assert (followed.background.strength, *followed.background.color) == pytest.approx((8.0 / math.pi, 1.0, 1.0, 1.0), abs=1e-6)


def test_shadowless_picture_gives_a_sky_alone() -> None:
    """Light without a direction gives no lamps, and tints its color at full strength into the sky."""
    rig = settled(Matched(tint=(1.0, 0.5, 0.25)).arrange(msgspec.structs.replace(READING, hardness=0.0)))
    assert (rig.lights, rig.ambient) == ((), AmbientLight(color=(1.0, 0.25, 0.0625)))


def test_matched_lamps_keep_what_the_rig_stands_in_each_role() -> None:
    """A picture moves, tints and dims a gridded strip and leaves its shape, a top light stays where the rig has it, the rim faces the key, and cards turn with it."""
    strip = Area(shape="RECTANGLE", aspect=0.25, spread=math.radians(40.0))
    lamps = tuple(Light(role=role, emitter=strip, size=math.radians(30.0), azimuth=0.1, elevation=1.2, stops=0.5) for role in (LightRole.KEY, LightRole.TOP, LightRole.RIM))
    matched = Matched(rig=Rig(lights=lamps, cards=(Card(azimuth=0.5),)))
    rig = settled(matched.arrange(READING))
    key, top, rim = rig.lights
    assert {(lamp.emitter, lamp.size) for lamp in rig.lights} == {(strip, math.radians(30.0))}
    assert (top.azimuth, top.elevation) == (0.1, 1.2)
    assert (rim.direction[0], rim.direction[2]) == pytest.approx((-key.direction[0], -key.direction[2]), abs=1e-12)
    assert [lamp.stops for lamp in rig.lights] == pytest.approx([0.5, 0.5, 0.25])
    assert rig.cards[0].azimuth - key.azimuth == pytest.approx(0.4)
    for unseen in ({"rim": NOTHING}, {"backlight": NOTHING}):
        assert [lamp.role for lamp in settled(matched.arrange(msgspec.structs.replace(READING, **unseen))).lights] == [LightRole.KEY, LightRole.TOP]


def test_accents_follow_the_palette_past_the_key_up_to_the_lamp_count() -> None:
    """Later swatches become accents where they lie in the picture, in stops against the key."""
    full, cut = (settled(Matched(count=count).arrange(READING)).lights for count in (5, 3))
    assert [light.role for light in full] == [LightRole.KEY, LightRole.FILL, LightRole.RIM, LightRole.ACCENT, LightRole.ACCENT]
    assert cut == full[:3]
    quarter = math.pi / 2.0
    assert [value for accent in full[3:] for value in (accent.azimuth, accent.elevation, accent.stops)] == pytest.approx([quarter, -quarter, -1.0, -quarter, quarter, -2.0], abs=1e-12)


# --- [GRADING]


def test_colors_are_graded_as_the_rig_asks_and_seen_through_a_gel(ocio_config: PyOpenColorIO.Config) -> None:
    """No strength is white, no saturation keeps the luminance, strength past a color stops at zero, and a gel takes its share of every lamp and the sky."""
    source = (0.8, 0.3, 0.1)

    def shown(strength: float, saturation: float = 1.0, gel: tuple[float, float, float] = (1.0, 1.0, 1.0)) -> tuple[float, float, float]:
        rig = Rig(color_strength=strength, color_saturation=saturation, lights=(Light(color=source),), ambient=AmbientLight(color=source))
        placed = settled(rig.place(1.0, ocio_config, gel=gel))
        assert placed.background is not None
        assert placed.background.color == placed.lights[0].light.color
        return placed.background.color

    gray = float(settled(luma(ocio_config)) @ source)
    assert shown(0.0) == pytest.approx((1.0, 1.0, 1.0), abs=1e-6)
    assert shown(1.0, 0.0) == pytest.approx((gray, gray, gray), abs=1e-6)
    assert min(shown(3.0)) == pytest.approx(0.0, abs=1e-6)
    assert shown(1.0, gel=(0.5, 1.0, 0.0)) == pytest.approx((0.4, 0.3, 0.0), abs=1e-6)


# --- [CATALOG]


@pytest.mark.parametrize("name", RIGS)
def test_every_catalog_rig_places_lamps_blender_can_hold(ocio_config: PyOpenColorIO.Config, name: str) -> None:
    """The document is written for every host, and `Light.exposure` ends at 32 stops."""
    held = RIGS[name]
    placed = settled((held if isinstance(held, Rig) else settled(held.arrange(READING))).place(1.5, ocio_config))
    assert placed.lights
    assert all(math.isfinite(settled(entry.power)) and abs(entry.light.stops) <= 32.0 for entry in placed.lights)
