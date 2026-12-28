"""Rig radiometry, metering, angles, measured fixtures, matching to a picture, color grading and the rig catalog."""

import math

from expression import NOTHING, Option, Some
import msgspec
import numpy
import PyOpenColorIO
import pytest

from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Area, Card, Emitter, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import Fixture, LUMENS_PER_WATT, PlacedLight, Rig
from rasm.lighting_design.rigs.presets import daylight, Matched, RIGS
from rasm.rasters.analysis.lighting import Lighting, LightingReading, PaletteEntry
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _reading(
    *,
    key: tuple[float, float, float] = (0.8, 0.4, 0.2),
    rim: Option[tuple[float, float, float]] = NOTHING,
    backlight: Option[float] = NOTHING,
    contrast: float = 2.0,
    direction: tuple[float, float] = (0.5, 0.25),
    hardness: float = 1.5,
    palette: tuple[PaletteEntry, ...] = (),
) -> LightingReading:
    return LightingReading(
        key=numpy.asarray(key, dtype=numpy.float64),
        fill=numpy.asarray((0.2, 0.3, 0.4), dtype=numpy.float64),
        ambient=numpy.asarray((0.1, 0.1, 0.2), dtype=numpy.float64),
        rim=rim.map(lambda color: numpy.asarray(color, dtype=numpy.float64)),
        contrast=contrast,
        dynamic_range=contrast,
        metered_exposure=0.0,
        mean_luminance=0.25,
        direction=direction,
        split=0.4,
        backlight=backlight,
        backlit=backlight.is_some(),
        hardness=hardness,
        key_white=NOTHING,
        palette=palette,
    )


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RADIOMETRY]


@pytest.mark.parametrize(
    "emitter, flux, half",
    [
        (Area(), math.pi / math.cos(math.radians(30.0)) ** 2, math.tan(math.radians(30.0))),
        (Point(), 4.0 * math.pi * (1.0 + 0.5**2), 0.5),
        (Spot(), 4.0 * math.pi * (1.0 + 0.5**2), 0.5),
        (Sun(), None, 0.5),
    ],
)
def test_lamp_power_follows_the_solid_angle_its_shape_spans(emitter: Emitter, flux: float | None, half: float) -> None:
    """A disk spanning 60 degrees reaches its tangent and a ball its sine, a panel emits over a half sphere and a bulb over a whole one."""
    placed = PlacedLight(light=Light(emitter=emitter, size=math.pi / 3.0), distance=3.5, irradiance=7.0)
    assert settled(placed.power) == pytest.approx(7.0 if flux is None else 7.0 * 3.5**2 * flux, rel=1e-12)
    assert placed.light.width(3.5) == pytest.approx(2.0 * 3.5 * half, rel=1e-12)


@pytest.mark.parametrize("aspect", [1.0, 4.0])
def test_rectangular_panel_power_matches_the_differential_form_factor(aspect: float) -> None:
    """A centered rectangle delivers its closed form factor, unlike an ellipse of the same width."""
    half, short = 0.6, 0.6 / aspect
    cosines = (half / math.hypot(1.0, half), short / math.hypot(1.0, short))
    factor = 2.0 / math.pi * (cosines[0] * math.atan(short / math.hypot(1.0, half)) + cosines[1] * math.atan(half / math.hypot(1.0, short)))
    panel = PlacedLight(light=Light(emitter=Area(shape="RECTANGLE", aspect=aspect), size=2.0 * math.atan(half)), distance=1.0, irradiance=1.0)
    assert settled(panel.power) == pytest.approx(4.0 * half * short / factor, rel=1e-9)


def test_grid_concentrates_a_panel_by_its_normalized_falloff() -> None:
    """Cycles spreads a gridded panel's power over the linear tangent falloff of half its spread, so a small one needs the share that integral leaves."""
    narrow, bare = (settled(PlacedLight(light=Light(emitter=Area(spread=spread), size=1e-4), distance=2.0, irradiance=1.0).power) for spread in (math.pi / 2.0, math.pi))
    assert narrow / bare == pytest.approx(1.0 - math.pi / 4.0, rel=1e-3)


@pytest.mark.parametrize("light, distance", [(Light(emitter=Point()), 1e200), (Light(size=0.0), 1.0)])
def test_power_no_lamp_can_have_is_a_fault(light: Light, distance: float) -> None:
    """A distance past float64 and a panel without area each refuse."""
    refused(PlacedLight(light=light, distance=distance, irradiance=1e200).power, Reason.OUTSIDE)


# --- [FIXTURES]


@pytest.mark.parametrize("offset, location, radius, watts_per_pi", [((3.0, -4.0, 12.0), (3.0, 12.0, 4.0), 3.0, 890.0), ((3.0, -4.0, 0.0), (3.0, 0.0, 4.0), 12.0, 845.0)])
def test_fixture_places_a_measured_disk_at_its_actual_offset_and_power(offset: tuple[float, float, float], location: tuple[float, float, float], radius: float, watts_per_pi: float) -> None:
    """Both disks deliver five watts per square meter, including one with radius exceeding its axial distance."""
    watts = watts_per_pi * math.pi
    light = settled(Fixture(role=LightRole.FILL, offset=offset, width=2.0 * radius, power=watts, temperature=4800.0).placed())
    assert light.light.location(light.distance) == pytest.approx(location)
    assert light.light.width(light.distance) == pytest.approx(2.0 * radius)
    assert light.irradiance == pytest.approx(5.0)
    assert settled(light.power) == pytest.approx(watts)


def test_measured_rig_states_the_key_in_lux_and_the_rest_in_stops_against_it() -> None:
    """The same lamp at twice the distance falls close to two stops, as its disk spans little of the view."""
    key = Fixture(role=LightRole.KEY, offset=(0.0, -10.0, 0.0), power=101.0 * math.pi, width=2.0)
    rig = settled(Rig.measured(key, Fixture(role=LightRole.FILL, offset=(-20.0, 0.0, 0.0), power=101.0 * math.pi, width=2.0)))
    assert rig.illuminance == pytest.approx(LUMENS_PER_WATT)
    assert [light.stops for light in rig.lights] == pytest.approx([0.0, math.log2(101.0 / 401.0)])


# --- [ANGLES]


@pytest.mark.parametrize(
    "azimuth, elevation, expected",
    [(0.0, 0.0, (0.0, 0.0, 1.0)), (math.pi / 2.0, 0.0, (1.0, 0.0, 0.0)), (-math.pi / 2.0, 0.0, (-1.0, 0.0, 0.0)), (0.0, math.pi / 2.0, (0.0, 1.0, 0.0)), (math.pi, 0.0, (0.0, 0.0, -1.0))],
)
def test_angle_runs_from_the_camera_to_its_right_and_up(azimuth: float, elevation: float, expected: tuple[float, float, float]) -> None:
    """Zero stands at the camera, a quarter turn at its right and a half turn behind the target."""
    angle = Angle(azimuth=azimuth, elevation=elevation)
    assert angle.direction == pytest.approx(expected, abs=1e-12)
    assert angle.location(4.5) == pytest.approx(tuple(4.5 * component for component in expected), abs=1e-12)


def test_rig_turns_as_one_and_mirrors_its_first_lamp_into_a_view() -> None:
    """Turning past a half turn stays within the azimuth range, and a level surface reflects the mirrored lamp into the view."""
    rig = Rig(lights=(Light(azimuth=math.radians(170.0), elevation=0.3), Light(role=LightRole.FILL)), cards=(Card(azimuth=math.radians(-170.0)),))
    turned = rig.turned(math.radians(20.0))
    assert [math.degrees(held.azimuth) for held in (*turned.lights, *turned.cards)] == pytest.approx([-170.0, 20.0, -150.0])
    assert rig.same_angles(rig.turned(math.radians(4.0)))
    assert not rig.same_angles(turned)
    assert not rig.same_angles(Rig(lights=rig.lights[:1]))

    view = Angle(azimuth=math.radians(25.0), elevation=math.radians(15.0))
    (right, up, back), (seen_right, seen_up, seen_back) = view.direction, rig.mirrored(view).lights[0].direction
    assert (seen_right, seen_up, seen_back) == pytest.approx((-right, up, -back), abs=1e-12)
    assert rig.mirrored(view).lights[1:] == rig.lights[1:]


# --- [DAYLIGHT]


@pytest.mark.parametrize("degrees, ratio, lux", [(5.0, 4.2, 6_660.0), (20.0, 0.42, 33_600.0), (60.0, 0.175, 102_000.0)])
def test_sky_follows_the_height_of_the_sun(degrees: float, ratio: float, lux: float, ocio_config: PyOpenColorIO.Config) -> None:
    """The sky gives level ground four times the light of a sun at 5 degrees and a sixth of it at 60, and haze adds its stops to the sky alone."""

    def level(haze: float) -> tuple[float, float]:
        placed = settled(daylight(math.radians(degrees), haze=haze).place(1.0, ocio_config))
        assert placed.background is not None
        (sun,) = placed.lights
        return sun.irradiance * math.sin(math.radians(degrees)) * LUMENS_PER_WATT, math.pi * placed.background.strength * LUMENS_PER_WATT

    (sun, sky), (hazed_sun, hazed_sky) = level(0.0), level(1.0)
    assert sky / sun == pytest.approx(ratio, rel=0.03)
    assert sun + sky == pytest.approx(lux, rel=0.02)
    assert (hazed_sun, hazed_sky) == pytest.approx((sun, 2.0 * sky))


def test_low_sun_is_warm_and_the_sky_blue_at_the_same_lux() -> None:
    """At 8.5 degrees the sun has 1.18 to 1.35 red and 0.48 to 0.50 blue to its green, above 35 it is white, and no color changes the luminance."""
    low, high = (daylight(math.radians(degrees)) for degrees in (8.5, 40.0))
    red, green, blue = low.lights[0].color
    assert 1.18 <= red / green <= 1.35
    assert 0.48 <= blue / green <= 0.50
    assert high.lights[0].color == pytest.approx((1.0, 1.0, 1.0), abs=1e-3)
    assert low.ambient is not None
    for color in (low.lights[0].color, low.ambient.color):
        assert math.sumprod(color, (0.2126, 0.7152, 0.0722)) == pytest.approx(1.0, abs=1e-3)


# --- [METERING]


def test_shares_of_a_stated_lux_add_up_on_a_card_facing_up(ocio_config: PyOpenColorIO.Config) -> None:
    """Two distant lamps and a sky at 0.5, 0.3 and 0.2 of 2,000 lux light a level card with all of it, and the rig's exposure shows that card as one."""
    lamps = tuple(Light(emitter=Sun(), azimuth=azimuth, elevation=elevation, stops=math.log2(share)) for azimuth, elevation, share in ((-2.4, 0.9, 0.5), (1.9, -0.6, 0.3)))
    rig = Rig(illuminance=2_000.0, meter=Angle(elevation=math.pi / 2.0), lights=lamps, ambient=AmbientLight(temperature=5000.0, stops=math.log2(0.2)))
    placed = settled(rig.place(0.1, ocio_config))
    assert placed.background is not None
    assert placed.background.temperature == 5000.0
    card = math.fsum((*(lamp.irradiance * abs(lamp.light.direction[1]) for lamp in placed.lights), math.pi * placed.background.strength))
    assert card * LUMENS_PER_WATT == pytest.approx(2_000.0)
    assert card / math.pi * 2.0**rig.exposure == pytest.approx(1.0)
    refused(rig.irradiance(Light(emitter=Sun())), Reason.OUTSIDE)


def test_flag_stands_between_the_lamps_and_the_target(ocio_config: PyOpenColorIO.Config) -> None:
    """A flag spanning 60 degrees two radii from a 0.1 m target is 0.231 m wide."""
    (card,) = settled(Rig(cards=(Card(elevation=math.radians(30.0), size=math.radians(60.0)),)).place(0.1, ocio_config)).cards
    assert (card.distance, card.card.width(card.distance)) == pytest.approx((0.2, 0.4 / math.sqrt(3.0)))
    assert card.card.location(card.distance) == pytest.approx((0.0, 0.1, 0.1 * math.sqrt(3.0)))


# --- [MATCHING]


@pytest.mark.parametrize("hardness", [0.0, -0.5])
def test_shadowless_picture_gives_a_sky_alone(hardness: float) -> None:
    """Zero or negative hardness gives no lamps and tints the normalized key into the sky."""
    rig = settled(Matched(tint=(1.0, 0.5, 0.25)).arrange(_reading(key=(0.4, 0.2, 0.1), hardness=hardness)))
    assert not rig.lights
    assert rig.ambient == AmbientLight(color=(1.0, 0.25, 0.0625))


def test_matched_fill_keeps_the_contrast_of_the_picture_or_the_stops_given() -> None:
    """The fill stands across the camera axis at minus the picture's contrast unless stops are stated."""
    reading = _reading(contrast=2.75, direction=(0.6, 0.2))
    followed, stated = (settled(Matched(count=2, fill=fill).arrange(reading)).lights for fill in (None, -0.5))
    assert followed[1].azimuth == pytest.approx(-followed[0].azimuth, abs=1e-12)
    assert (followed[1].stops, stated[1].stops) == pytest.approx((-2.75, -0.5), abs=1e-12)


def test_matched_lamps_keep_what_the_rig_stands_in_each_role() -> None:
    """A picture moves, tints and dims a gridded strip and leaves its shape, a top light stays where the rig has it, and a flag and a bounce follow the key."""
    strip = Area(shape="RECTANGLE", aspect=0.25, spread=math.radians(40.0))
    lamps = tuple(Light(role=role, emitter=strip, size=math.radians(30.0), azimuth=0.1, elevation=1.2) for role in (LightRole.KEY, LightRole.TOP, LightRole.RIM))
    rig = Rig(lights=lamps, cards=(Card(azimuth=0.5), Card(azimuth=0.1 + math.pi, color=(0.9, 0.9, 0.9))))
    key, top, rim = settled(Matched(rig=rig).arrange(_reading(rim=Some((0.9, 0.6, 0.3)), backlight=Some(-0.25)))).lights
    assert all((lamp.emitter, lamp.size) == (strip, math.radians(30.0)) for lamp in (key, top, rim))
    assert (top.azimuth, top.elevation, top.stops) == (0.1, 1.2, 0.0)
    flag, bounce = settled(Matched(rig=rig).arrange(_reading())).cards
    assert flag.azimuth - key.azimuth == pytest.approx(0.4)
    assert abs(bounce.azimuth - key.azimuth) == pytest.approx(math.pi)


def test_rim_stands_opposite_the_key_with_both_stops() -> None:
    """The rim adds its offset to the picture's backlight."""
    matched = Matched(rig=Rig(lights=(Light(), Light(role=LightRole.RIM, stops=0.5))))
    key, rim = settled(matched.arrange(_reading(rim=Some((0.9, 0.6, 0.3)), backlight=Some(-0.25)))).lights
    assert rim.role is LightRole.RIM
    assert (rim.direction[0], rim.direction[2]) == pytest.approx((-key.direction[0], -key.direction[2]), abs=1e-12)
    assert rim.stops == pytest.approx(0.25, abs=1e-12)


@pytest.mark.parametrize("rim, backlight", [(NOTHING, Some(-0.25)), (Some((0.9, 0.6, 0.3)), NOTHING)])
def test_rim_is_left_out_where_the_picture_shows_none(rim: Option[tuple[float, float, float]], backlight: Option[float]) -> None:
    """No rim color or no backlight alone removes it."""
    assert not any(light.role is LightRole.RIM for light in settled(Matched(count=4).arrange(_reading(rim=rim, backlight=backlight))).lights)


def test_accents_follow_the_palette_past_the_key_up_to_the_lamp_count() -> None:
    """Later swatches become accents in stops against the key, cut at the count."""
    palette = (
        PaletteEntry(color=numpy.array([0.8, 0.4, 0.2]), position=(0.5, 0.5), share=0.5),
        PaletteEntry(color=numpy.array([0.2, 0.4, 0.2]), position=(1.0, 0.0), share=0.3),
        PaletteEntry(color=numpy.array([0.1, 0.1, 0.2]), position=(0.0, 1.0), share=0.2),
    )
    reading = _reading(rim=Some((0.8, 0.8, 0.8)), backlight=Some(0.0), palette=palette)
    full, cut = (settled(Matched(count=count).arrange(reading)).lights for count in (5, 3))
    assert tuple(light.role for light in full) == (LightRole.KEY, LightRole.FILL, LightRole.RIM, LightRole.ACCENT, LightRole.ACCENT)
    assert cut == full[:3]
    assert [(accent.azimuth, accent.elevation, accent.stops) for accent in full[3:]] == [
        pytest.approx((math.pi / 2.0, -math.pi / 2.0, -1.0), abs=1e-12),
        pytest.approx((-math.pi / 2.0, math.pi / 2.0, -2.0), abs=1e-12),
    ]


def test_picture_lit_from_one_side_places_a_rig_two_stops_apart(ocio_config: PyOpenColorIO.Config) -> None:
    """A block of light over a quarter of the frame reads two stops of contrast, and its sky gives exact world radiance."""
    plane = numpy.full((16, 16, 3), 0.125, dtype=numpy.float32)
    plane[:, 12:] = 0.5
    (reading,) = settled(Lighting().read(ocio_config, plane)).to_list()
    assert reading.contrast == pytest.approx(2.0)
    lamps = (Light(), Light(role=LightRole.FILL))
    matched = Matched(rig=Rig(illuminance=8.0 * LUMENS_PER_WATT, distance=3.0, lights=lamps, ambient=AmbientLight(stops=2.0)), fill=-1.0)
    placed = settled(settled(matched.arrange(reading)).place(2.0, ocio_config))
    assert [light.distance for light in placed.lights] == pytest.approx([6.0, 6.0])
    assert [light.irradiance for light in placed.lights] == pytest.approx([8.0, 4.0])
    assert placed.background is not None
    assert (placed.background.strength, *placed.background.color) == pytest.approx((8.0 / math.pi, 1.0, 1.0, 1.0), abs=1e-6)


# --- [GRADING]


def test_color_strength_and_saturation_transform_light_colors(ocio_config: PyOpenColorIO.Config) -> None:
    """Zero strength flattens to white, unit preserves color, zero saturation preserves CIE luminance while equalizing channels, and boost clamps negatives."""
    source = (0.8, 0.3, 0.1)

    def color(strength: float, saturation: float = 1.0) -> tuple[float, float, float]:
        rig = Rig(color_strength=strength, color_saturation=saturation, lights=(Light(color=source),))
        return settled(rig.place(1.0, ocio_config)).lights[0].light.color

    to_xyz = ocio_config.getProcessor(
        PyOpenColorIO.GroupTransform([
            PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
            PyOpenColorIO.BuiltinTransform("UTILITY - ACES-AP0_to_CIE-XYZ-D65_BFD"),
        ])
    ).getDefaultCPUProcessor()
    gray, boosted = color(1.0, 0.0), color(3.0)
    assert color(0.0) == pytest.approx((1.0, 1.0, 1.0), abs=1e-6)
    assert color(1.0) == pytest.approx(source, abs=1e-6)
    assert gray == pytest.approx((gray[0],) * 3, abs=1e-6)
    assert to_xyz.applyRGB(list(gray))[1] == pytest.approx(to_xyz.applyRGB(list(source))[1], rel=1e-5)
    assert min(boosted) == pytest.approx(0.0, abs=1e-6)
    assert boosted[0] > source[0]


def test_a_gel_covers_every_lamp_and_the_sky(ocio_config: PyOpenColorIO.Config) -> None:
    """Each primary of the graded colors is multiplied by its own number."""
    rig = Rig(color_strength=1.0, lights=(Light(color=(0.8, 0.3, 0.1)),), ambient=AmbientLight(color=(0.2, 0.4, 0.8)))
    placed = settled(rig.place(1.0, ocio_config, gel=(0.5, 1.0, 0.0)))
    assert placed.background is not None
    assert (*placed.lights[0].light.color, *placed.background.color) == pytest.approx((0.4, 0.3, 0.0, 0.1, 0.4, 0.0), abs=1e-6)


@pytest.mark.parametrize(
    "rig, radius", [(Rig(illuminance=1e200, lights=(Light(stops=800.0),)), 1.0), (Rig(distance=1e200), 1e200), (Rig(illuminance=1e200, lights=(), ambient=AmbientLight(stops=800.0)), 1.0)]
)
def test_light_past_float64_is_a_fault(ocio_config: PyOpenColorIO.Config, rig: Rig, radius: float) -> None:
    """A lamp, a distance and a sky past float64 each refuse."""
    refused(rig.place(radius, ocio_config), Reason.OUTSIDE)


# --- [CATALOG]


@pytest.mark.parametrize("name, rig", list(RIGS.items()))
def test_every_catalog_rig_places_lamps_blender_can_hold(ocio_config: PyOpenColorIO.Config, name: str, rig: Rig | Matched) -> None:
    """Every rig survives storage and places lamps with finite power within the 32 stops of `Light.exposure`."""
    assert msgspec.msgpack.decode(msgspec.msgpack.encode(rig), type=Rig | Matched) == rig
    stated = rig if isinstance(rig, Rig) else settled(rig.arrange(_reading(rim=Some((0.9, 0.85, 0.8)), backlight=Some(-0.5))))
    placed = settled(stated.place(1.5, ocio_config))
    assert placed.lights, name
    assert all(math.isfinite(settled(entry.power)) and abs(entry.light.stops) <= 32.0 and min(entry.light.color) >= 0.0 for entry in placed.lights), name
