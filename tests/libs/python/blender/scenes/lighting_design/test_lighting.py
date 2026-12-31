"""Rig radiometry, measured fixtures, matching to a picture, color grading, daylight and the rig catalog."""

import math

from expression import NOTHING, Option, Some
from hypothesis import given, strategies
import numpy
import PyOpenColorIO
import pytest

from rasm.lighting_design.rigs.emitters import Area, Emitter, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import LUMENS_PER_WATT, Matched, PlacedLight, Rig
from rasm.lighting_design.rigs.skies import OvercastSky
from rasm.lighting_design.rigs.stated import RIGS
from rasm.rasters.analysis.lighting import Lighting, LightingReading, PaletteEntry
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

_RIM = Some((0.9, 0.6, 0.3))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _outdoors(degrees: float, config: PyOpenColorIO.Config, **air: float) -> tuple[float, float]:
    elevation = math.radians(degrees)
    placed = settled(Rig.daylight(elevation, **air).place(1.0, config))
    assert placed.sky is not None
    assert placed.sky.level is not None
    return LUMENS_PER_WATT * math.sin(elevation) * placed.lights[0].irradiance, LUMENS_PER_WATT * placed.strength * placed.sky.level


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
    "emitter, width, expected_power",
    [(Area(), 7.0 / math.sqrt(3.0), 4 * math.pi / 3 * 3.5**2 * 7.0), (Point(), 3.5, 5 * math.pi * 3.5**2 * 7.0), (Spot(), 3.5, 5 * math.pi * 3.5**2 * 7.0), (Sun(), 3.5, 7.0)],
)
def test_emitter_power_obeys_solid_angle_radiometry(emitter: Emitter, width: float, expected_power: float) -> None:
    """A disk uses pi and spans the tangent of its half angle, sphere emitters use 4*pi and span its sine, and Sun preserves irradiance at any distance and angle."""
    placed = PlacedLight(light=Light(emitter=emitter, size=math.pi / 3.0), distance=3.5, irradiance=7.0)
    assert settled(placed.power) == pytest.approx(expected_power, rel=1e-12)
    assert placed.light.width(3.5) == pytest.approx(width, rel=1e-12)


@given(distance=strategies.floats(min_value=0.1, max_value=1e4), half=strategies.floats(min_value=1e-3, max_value=1.0), irradiance=strategies.floats(min_value=0.0, max_value=1e4))
def test_radiometric_ratios_hold_across_emitters(distance: float, half: float, irradiance: float) -> None:
    """Point and Spot emit four times the power of a disk as wide at every distance and width, while Sun equals irradiance."""
    ball = 2.0 * math.asin(half)
    disk, point, spot, sun = (
        settled(PlacedLight(light=Light(emitter=emitter, size=size), distance=distance, irradiance=irradiance).power)
        for emitter, size in ((Area(), 2.0 * math.atan(half)), (Point(), ball), (Spot(), ball), (Sun(), ball))
    )
    assert (point, spot, sun) == pytest.approx((4.0 * disk, 4.0 * disk, irradiance), rel=1e-12, abs=1e-12)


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


@pytest.mark.parametrize(
    "azimuth, elevation, expected",
    [(0.0, 0.0, (0.0, 0.0, 1.0)), (math.pi / 2.0, 0.0, (1.0, 0.0, 0.0)), (-math.pi / 2.0, 0.0, (-1.0, 0.0, 0.0)), (0.0, math.pi / 2.0, (0.0, 1.0, 0.0)), (math.pi, 0.0, (0.0, 0.0, -1.0))],
)
def test_light_direction_and_location_match_spherical_axes(azimuth: float, elevation: float, expected: tuple[float, float, float]) -> None:
    """Azimuth rotates right-to-back and elevation lifts along +Y, scaled by distance."""
    light = Light(azimuth=azimuth, elevation=elevation)
    assert light.direction == pytest.approx(expected, abs=1e-12)
    assert light.location(4.5) == pytest.approx(tuple(4.5 * component for component in expected), abs=1e-12)


def test_placed_light_power_overflow_returns_a_fault() -> None:
    """Float64 overflow in radiant power computation returns a fault."""
    assert len(refused(PlacedLight(light=Light(emitter=Point()), distance=1e200, irradiance=1e200).power, Reason.OUTSIDE)) == 1


def test_lamp_without_a_face_or_a_distance_is_refused() -> None:
    """A panel of no size and a lamp measured at its target both divide by zero."""
    refused(PlacedLight(light=Light(size=0.0), distance=1.0, irradiance=1.0).power, Reason.OUTSIDE)
    refused(PlacedLight.measured(Light(), (0.0, 0.0, 0.0), power=1.0, width=1.0), Reason.OUTSIDE)


# --- [MEASUREMENTS]


@pytest.mark.parametrize("offset, location, radius, watts_per_pi", [((3.0, -4.0, 12.0), (3.0, 12.0, 4.0), 3.0, 890.0), ((3.0, -4.0, 0.0), (3.0, 0.0, 4.0), 12.0, 845.0)])
def test_measured_disk_stands_at_its_actual_offset_and_power(offset: tuple[float, float, float], location: tuple[float, float, float], radius: float, watts_per_pi: float) -> None:
    """Both disks deliver five watts per square meter, including one with radius exceeding its axial distance."""
    watts = watts_per_pi * math.pi
    placed = settled(PlacedLight.measured(Light(role=LightRole.FILL, temperature=4800.0), offset, power=watts, width=2.0 * radius))
    assert placed.light.location(placed.distance) == pytest.approx(location)
    assert placed.light.width(placed.distance) == pytest.approx(2.0 * radius)
    assert placed.irradiance == pytest.approx(5.0)
    assert settled(placed.power) == pytest.approx(watts)


def test_measured_rig_states_the_key_in_lux_and_the_rest_in_stops_against_it() -> None:
    """The same lamp at twice the distance falls close to two stops, as its disk spans little of the view."""
    key, fill = (
        settled(PlacedLight.measured(Light(role=role), offset, power=101.0 * math.pi, width=2.0)) for role, offset in ((LightRole.KEY, (0.0, -10.0, 0.0)), (LightRole.FILL, (-20.0, 0.0, 0.0)))
    )
    rig = Rig.measured(key, fill)
    assert rig.illuminance == pytest.approx(683.0)
    assert [light.stops for light in rig.lights] == pytest.approx([0.0, math.log2(101.0 / 401.0)])


# --- [MATCHING]


@pytest.mark.parametrize("hardness", [0.0, -0.5])
def test_nonpositive_hardness_yields_a_rig_of_an_even_sky_alone(hardness: float) -> None:
    """Zero or negative directional hardness produces no directional lights and tints the key into the sky at a luminance of one."""
    rig = settled(Matched(rig=Rig(color_strength=1.0), tint=(1.0, 0.5, 0.25)).arrange(_reading(key=(0.4, 0.2, 0.1), hardness=hardness)))
    assert not rig.lights
    assert isinstance(rig.sky, OvercastSky)
    assert (rig.sky.horizon, rig.sky.stops) == (1.0, 0.0)
    assert rig.sky.color == pytest.approx(tuple(channel / (0.2126 + 0.7152 * 0.25 + 0.0722 * 0.0625) for channel in (1.0, 0.25, 0.0625)), rel=1e-3)


def test_matched_fill_defaults_to_negative_contrast_or_keeps_its_own_stops() -> None:
    """Fill stands across the camera axis at minus reading contrast, or at the stops of the rig when it keeps them."""
    reading = _reading(contrast=2.75, direction=(0.6, 0.2))
    defaulted = settled(Matched(count=2).arrange(reading))
    kept = settled(Matched(rig=Rig(lights=(Light(), Light(role=LightRole.FILL, stops=-0.5))), keeps_fill=1.0).arrange(reading))
    assert defaulted.lights[1].azimuth == pytest.approx(-defaulted.lights[0].azimuth, abs=1e-12)
    assert defaulted.lights[1].stops == pytest.approx(-2.75, abs=1e-12)
    assert kept.lights[1].stops == pytest.approx(-0.5, abs=1e-12)


@pytest.mark.parametrize("contrast, hardness", [(3.0, 0.5), (0.0, 4.0)])
def test_matched_lamps_keep_the_width_the_rig_states_whatever_the_picture(contrast: float, hardness: float) -> None:
    """The steepest edge of a picture does not follow the size of its light, so it sizes no lamp."""
    sizes = {LightRole.KEY: math.radians(30.0), LightRole.RIM: math.radians(12.0)}
    rig = Rig(lights=tuple(Light(role=role, size=size) for role, size in sizes.items()))
    matched = settled(Matched(rig=rig).arrange(_reading(contrast=contrast, hardness=hardness, rim=_RIM, backlight=Some(0.5))))
    assert {light.role: light.size for light in matched.lights} == sizes


def test_rim_light_places_opposite_key_with_combined_stops() -> None:
    """When the rig holds a rim light and the reading a rim color and a backlight, rim sits opposite key with summed stops."""
    reading = _reading(rim=_RIM, backlight=Some(0.75))
    key_light, rim_light = settled(Matched(rig=Rig(lights=(Light(), Light(role=LightRole.RIM, stops=0.5)))).arrange(reading)).lights
    assert rim_light.role is LightRole.RIM
    assert rim_light.azimuth == pytest.approx(math.remainder(key_light.azimuth + math.pi, math.tau), abs=1e-12)
    assert rim_light.elevation == pytest.approx(key_light.elevation, abs=1e-12)
    assert rim_light.stops == pytest.approx(1.25, abs=1e-12)


@pytest.mark.parametrize(
    "second, reading_rim, reading_backlight, expected",
    [
        pytest.param(LightRole.FILL, _RIM, Some(0.75), (LightRole.KEY, LightRole.FILL), id="no-rim-lamp"),
        pytest.param(LightRole.RIM, NOTHING, Some(0.75), (LightRole.KEY,), id="no-rim-color"),
        pytest.param(LightRole.RIM, _RIM, NOTHING, (LightRole.KEY,), id="no-backlight"),
        pytest.param(LightRole.RIM, _RIM, Some(0.25), (LightRole.KEY,), id="weak-backlight"),
    ],
)
def test_rim_light_is_omitted_when_any_input_is_absent(second: LightRole, reading_rim: Option[tuple[float, float, float]], reading_backlight: Option[float], expected: tuple[LightRole, ...]) -> None:
    """The remaining lamps stay in place when the rig lacks a rim lamp or the picture lacks a bright enough rim."""
    reading = _reading(rim=reading_rim, backlight=reading_backlight)
    rig = settled(Matched(rig=Rig(lights=(Light(), Light(role=second)))).arrange(reading))
    assert tuple(light.role for light in rig.lights) == expected


def test_accents_map_palette_past_key_and_respect_light_count() -> None:
    """Swatches past index 0 become accent lights whose stops reflect their luminance over that of the key, truncated by count."""
    palette = (
        PaletteEntry(color=numpy.array([0.8, 0.4, 0.2]), position=(0.5, 0.5), share=0.5),
        PaletteEntry(color=numpy.array([0.2, 0.4, 0.2]), position=(1.0, 0.0), share=0.3),
        PaletteEntry(color=numpy.array([0.1, 0.1, 0.2]), position=(0.0, 1.0), share=0.2),
    )
    reading = _reading(rim=Some((0.8, 0.8, 0.8)), backlight=Some(0.5), palette=palette)
    full, truncated = (settled(Matched(count=count).arrange(reading)) for count in (5, 3))
    assert tuple(light.role for light in full.lights) == (LightRole.KEY, LightRole.FILL, LightRole.RIM, LightRole.ACCENT, LightRole.ACCENT)
    assert tuple(light.role for light in truncated.lights) == (LightRole.KEY, LightRole.FILL, LightRole.RIM)
    assert [(accent.azimuth, accent.elevation, accent.stops) for accent in full.lights[3:]] == [
        pytest.approx((math.pi / 2.0, -math.pi / 2.0, math.log2(0.34304 / 0.47060)), abs=1e-3),
        pytest.approx((-math.pi / 2.0, math.pi / 2.0, math.log2(0.10722 / 0.47060)), abs=1e-3),
    ]


# --- [PLACEMENTS]


@pytest.mark.parametrize("sky, world_radiance", [(None, ()), (OvercastSky(horizon=1.0), (2.0 / math.pi, 1.0, 1.0, 1.0))])
def test_matched_rig_delivers_irradiance_and_optional_world(ocio_config: PyOpenColorIO.Config, sky: OvercastSky | None, world_radiance: tuple[float, ...]) -> None:
    """A block of light spanning one quarter of the frame yields a two-stop contrast and exact world radiance."""
    plane = numpy.full((16, 16, 3), 0.125, dtype=numpy.float32)
    plane[:, 12:] = 0.5
    (reading,) = settled(Lighting().read(ocio_config, plane)).to_list()
    rig = Rig(illuminance=8.0 * LUMENS_PER_WATT, distance=3.0, lights=(Light(), Light(role=LightRole.FILL, stops=-1.0)), sky=sky)
    placed = settled(settled(Matched(rig=rig, keeps_fill=1.0).arrange(reading)).place(2.0, ocio_config))
    key, fill = placed.lights
    assert reading.contrast == pytest.approx(2.0)
    assert (key.light.role, fill.light.role) == (LightRole.KEY, LightRole.FILL)
    assert (math.hypot(*key.light.location(key.distance)), math.hypot(*fill.light.location(fill.distance))) == pytest.approx((6.0, 6.0))
    assert (key.irradiance, fill.irradiance) == pytest.approx((8.0, 4.0))
    world = placed.sky
    assert (() if world is None else (placed.strength, *world.color)) == pytest.approx(world_radiance, abs=1e-6)


def test_stated_rig_places_a_lamp_in_radii_and_stops(ocio_config: PyOpenColorIO.Config) -> None:
    """A lamp two radii from a target of three meters stands six meters away, and its stop doubles the irradiance of the rig."""
    (placed,) = settled(Rig(illuminance=4.0 * LUMENS_PER_WATT, distance=2.0, lights=(Light(stops=1.0),)).place(3.0, ocio_config)).lights
    assert placed.distance == pytest.approx(6.0)
    assert placed.irradiance == pytest.approx(8.0)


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
    achromatic, boosted = color(1.0, 0.0), color(3.0)
    assert color(0.0) == pytest.approx((1.0, 1.0, 1.0), abs=1e-6)
    assert color(1.0) == pytest.approx(source, abs=1e-6)
    assert achromatic == pytest.approx((achromatic[0],) * 3, abs=1e-6)
    assert to_xyz.applyRGB(list(achromatic))[1] == pytest.approx(to_xyz.applyRGB(list(source))[1], rel=1e-5)
    assert min(boosted) == pytest.approx(0.0, abs=1e-6)
    assert boosted[0] > source[0]


@pytest.mark.parametrize(
    "rig, radius",
    [(Rig(illuminance=1e200, lights=(Light(stops=800.0),)), 1.0), (Rig(distance=1e200, lights=(Light(),)), 1e200), (Rig(illuminance=1e200, lights=(), sky=OvercastSky(stops=800.0)), 1.0)],
)
def test_scaling_overflow_returns_a_fault(ocio_config: PyOpenColorIO.Config, rig: Rig, radius: float) -> None:
    """Float64 overflow in distance, light irradiance, or world strength returns a fault."""
    refused(rig.place(radius, ocio_config), Reason.OUTSIDE)


@pytest.mark.parametrize("name", RIGS)
def test_every_catalog_rig_places_finite_lights_and_power_as_stated_and_after_a_picture(ocio_config: PyOpenColorIO.Config, name: str) -> None:
    """Every catalog rig produces finite non-negative light colors, unit directions, finite radiant power and stops within the 32 of `Light.exposure`."""
    followed = settled(Matched.of(RIGS[name]).arrange(_reading(rim=Some((0.9, 0.85, 0.8)), backlight=Some(0.5))))
    for rig in (Rig.of(RIGS[name]), followed):
        lights = settled(rig.place(1.5, ocio_config)).lights
        assert (bool(lights) or rig.sky is not None) == (name != "Unlit")
        assert [math.hypot(*entry.light.direction) for entry in lights] == pytest.approx([1.0] * len(lights), abs=1e-12)
        assert all(math.isfinite(channel) and channel >= 0.0 for entry in lights for channel in entry.light.color)
        assert all(math.isfinite(power) and power >= 0.0 for entry in lights for power in (settled(entry.power),))
        assert all(abs(entry.light.stops) <= 32.0 for entry in lights)
        assert [entry.irradiance * LUMENS_PER_WATT for entry in lights] == pytest.approx([rig.illuminance * 2.0**light.stops for light in rig.lights], rel=1e-12)


# --- [DAYLIGHT]


@pytest.mark.parametrize("degrees, lux", [(5.0, 1_276.0), (10.0, 6_851.0), (30.0, 41_940.0), (60.0, 86_660.0)])
def test_sun_brings_level_ground_the_lux_of_a_clear_day(degrees: float, lux: float, ocio_config: PyOpenColorIO.Config) -> None:
    """Gillette, Pierpoint and Treado measured `127.5 exp(-0.21 m) sin h` klx through an air mass `m`."""
    assert _outdoors(degrees, ocio_config)[0] == pytest.approx(lux, rel=0.035)


@pytest.mark.parametrize(
    "haze, altitude, ratios",
    [
        (0.02, 2_400.0, (3.25, 4.96, 6.70, 9.01, 10.6)),
        (0.05, 0.0, (2.08, 3.18, 4.19, 5.44, 6.70)),
        (0.084, 0.0, (1.50, 2.36, 3.11, 4.11, 4.93)),
        (0.15, 0.0, (0.93, 1.49, 2.01, 2.70, 3.11)),
        (0.27, 0.0, (0.45, 0.81, 1.17, 1.54, 1.85)),
        (0.45, 0.0, (0.19, 0.40, 0.61, 0.88, 1.07)),
    ],
)
def test_haze_moves_light_from_the_sun_to_the_sky_as_photometers_read_it(haze: float, altitude: float, ratios: tuple[float, ...], ocio_config: PyOpenColorIO.Config) -> None:
    """AERONET read these ratios of sun over sky with the sun at 14 to 40 degrees, single readings 2 to 8 percent apart and the clearest from a mountain."""
    drawn = (_outdoors(degrees, ocio_config, haze=haze, altitude=altitude) for degrees in (14.0, 20.0, 26.0, 34.0, 40.0))
    assert [math.log2(sun / sky) for sun, sky in drawn] == pytest.approx([math.log2(ratio) for ratio in ratios], abs=0.12)
