"""Host-free light rig radiometry, matched layout derivation, OCIO color grading, and preset placements."""

import math

from expression import NOTHING, Option, Some
from hypothesis import given, strategies
import numpy
import PyOpenColorIO
import pytest

from rasm.imaging.analysis.lighting import Lighting, LightingReading, PaletteEntry
from rasm.rendering.errors import RenderReason
from rasm.rendering.lighting.rigs import AmbientLight, Arranged, Disk, Light, LightRole, Matched, PlacedLight, Point, Rig, RIGS, Spot, Sun
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [RADIOMETRY]


@pytest.mark.parametrize(
    "emitter, expected_power",
    [(Disk(), math.pi * (3.5**2) * (1.0 + 0.5**2) * 7.0), (Point(), 4.0 * math.pi * (3.5**2) * (1.0 + 0.5**2) * 7.0), (Spot(), 4.0 * math.pi * (3.5**2) * (1.0 + 0.5**2) * 7.0), (Sun(), 7.0)],
)
def test_emitter_power_obeys_solid_angle_radiometry(emitter: Disk | Point | Spot | Sun, expected_power: float) -> None:
    """Disk uses pi, sphere emitters use 4*pi, and Sun preserves irradiance regardless of reach or subtended angle."""
    placed = PlacedLight(light=Light(emitter=emitter, size=math.pi / 3.0), reach=3.5, irradiance=7.0)
    assert settled(placed.power) == pytest.approx(expected_power, rel=1e-12)
    assert placed.radius == pytest.approx(3.5 * 0.5, rel=1e-12)


@given(
    reach=strategies.floats(min_value=0.1, max_value=1e4, allow_nan=False, allow_infinity=False),
    size=strategies.floats(min_value=0.0, max_value=math.pi, allow_nan=False, allow_infinity=False),
    irradiance=strategies.floats(min_value=0.0, max_value=1e4, allow_nan=False, allow_infinity=False),
)
def test_radiometric_ratios_hold_across_emitters(reach: float, size: float, irradiance: float) -> None:
    """Point and Spot emit four times Disk power at every reach and angular size, while Sun equals irradiance."""
    disk, point, spot, sun = (settled(PlacedLight(light=Light(emitter=emitter, size=size), reach=reach, irradiance=irradiance).power) for emitter in (Disk(), Point(), Spot(), Sun()))
    assert (point, spot, sun) == pytest.approx((4.0 * disk, 4.0 * disk, irradiance), rel=1e-12, abs=1e-12)


@pytest.mark.parametrize(
    "azimuth, elevation, expected",
    [(0.0, 0.0, (0.0, 0.0, 1.0)), (math.pi / 2.0, 0.0, (1.0, 0.0, 0.0)), (-math.pi / 2.0, 0.0, (-1.0, 0.0, 0.0)), (0.0, math.pi / 2.0, (0.0, 1.0, 0.0)), (math.pi, 0.0, (0.0, 0.0, -1.0))],
)
def test_light_direction_and_location_match_spherical_axes(azimuth: float, elevation: float, expected: tuple[float, float, float]) -> None:
    """Azimuth rotates right-to-back and elevation lifts along +Y, scaled by reach."""
    light = Light(azimuth=azimuth, elevation=elevation)
    placed = PlacedLight(light=light, reach=4.5, irradiance=1.0)
    assert light.direction == pytest.approx(expected, abs=1e-12)
    assert placed.location == pytest.approx(tuple(4.5 * component for component in expected), abs=1e-12)


# --- [MATCHED_LAYOUT]


@pytest.mark.parametrize("hardness", [0.0, -0.5])
def test_nonpositive_hardness_yields_ambient_only_layout(hardness: float) -> None:
    """Zero or negative directional hardness produces no directional lights and tints the normalized key into ambient."""
    reading = _reading(key=(0.4, 0.2, 0.1), hardness=hardness)
    arranged = settled(Matched(tint=(1.0, 0.5, 0.25)).arranged(reading))
    assert not arranged.lights
    assert arranged.ambient == AmbientLight(color=(1.0, 0.25, 0.0625))


def test_matched_fill_defaults_to_negative_contrast_or_uses_override() -> None:
    """Fill stops default to minus reading contrast when unset and obey explicit fill stops when provided."""
    reading = _reading(contrast=2.75, direction=(0.6, 0.2))
    defaulted = settled(Matched(count=2, rim=None, ambient=None).arranged(reading))
    overridden = settled(Matched(count=2, fill=-0.5, rim=None, ambient=None).arranged(reading))
    assert defaulted.lights[1].azimuth == pytest.approx(-defaulted.lights[0].azimuth, abs=1e-12)
    assert defaulted.lights[1].stops == pytest.approx(-2.75, abs=1e-12)
    assert overridden.lights[1].stops == pytest.approx(-0.5, abs=1e-12)


def test_rim_light_places_opposite_key_with_combined_stops() -> None:
    """When rim offset, reading rim color, and reading backlight all exist, rim sits opposite key with summed stops."""
    reading = _reading(direction=(0.5, 0.25), rim=Some((0.9, 0.6, 0.3)), backlight=Some(-0.25))
    arranged = settled(Matched(count=4, rim=0.5, ambient=None).arranged(reading))
    (rim_light,) = tuple(light for light in arranged.lights if light.role is LightRole.RIM)
    key_light = arranged.lights[0]
    assert rim_light.azimuth == pytest.approx(math.remainder(key_light.azimuth + math.pi, math.tau), abs=1e-12)
    assert rim_light.elevation == pytest.approx(key_light.elevation, abs=1e-12)
    assert rim_light.stops == pytest.approx(0.25, abs=1e-12)


@pytest.mark.parametrize("rim_offset, reading_rim, reading_backlight", [(None, Some((0.9, 0.6, 0.3)), Some(-0.25)), (0.5, NOTHING, Some(-0.25)), (0.5, Some((0.9, 0.6, 0.3)), NOTHING)])
def test_rim_light_is_omitted_when_any_input_is_absent(rim_offset: float | None, reading_rim: Option[tuple[float, float, float]], reading_backlight: Option[float]) -> None:
    """Omitting rim offset, reading rim color, or reading backlight alone suppresses the rim light."""
    reading = _reading(direction=(0.5, 0.25), rim=reading_rim, backlight=reading_backlight)
    arranged = settled(Matched(count=4, rim=rim_offset, ambient=None).arranged(reading))
    assert not any(light.role is LightRole.RIM for light in arranged.lights)


def test_accents_map_palette_past_key_and_respect_light_count() -> None:
    """Swatches past index 0 become accent lights whose stops reflect peak ratio to key, truncated by count."""
    palette = (
        PaletteEntry(color=numpy.array([0.8, 0.4, 0.2]), position=(0.5, 0.5), share=0.5),
        PaletteEntry(color=numpy.array([0.2, 0.4, 0.2]), position=(1.0, 0.0), share=0.3),
        PaletteEntry(color=numpy.array([0.1, 0.1, 0.2]), position=(0.0, 1.0), share=0.2),
    )
    reading = _reading(key=(0.8, 0.4, 0.2), rim=Some((0.8, 0.8, 0.8)), backlight=Some(0.0), palette=palette)
    full = settled(Matched(count=5, ambient=None).arranged(reading))
    truncated = settled(Matched(ambient=None).arranged(reading))
    assert tuple(light.role for light in full.lights) == (LightRole.KEY, LightRole.FILL, LightRole.RIM, LightRole.ACCENT, LightRole.ACCENT)
    assert tuple(light.role for light in truncated.lights) == (LightRole.KEY, LightRole.FILL, LightRole.RIM)
    assert [(accent.azimuth, accent.elevation, accent.stops) for accent in full.lights[3:]] == [
        pytest.approx((math.pi / 2.0, -math.pi / 2.0, -1.0), abs=1e-12),
        pytest.approx((-math.pi / 2.0, math.pi / 2.0, -2.0), abs=1e-12),
    ]


@pytest.mark.parametrize("ambient, world_radiance", [(None, ()), (2.0, (8.0 / math.pi, 1.0, 1.0, 1.0))])
def test_matched_rig_delivers_irradiance_and_optional_world(ocio_config: PyOpenColorIO.Config, ambient: float | None, world_radiance: tuple[float, ...]) -> None:
    """A block of light spanning one quarter of the frame yields a two-stop contrast and exact world radiance."""
    plane = numpy.full((16, 16, 3), 0.125, dtype=numpy.float32)
    plane[:, 12:] = 0.5
    (reading,) = settled(Lighting().read(ocio_config, plane)).to_list()
    rig = Rig(irradiance=8.0, distance=3.0, layout=Matched(count=2, fill=-1.0, rim=None, ambient=ambient))
    (placed,) = settled(rig.placements(ocio_config, 2.0, Some(reading))).to_list()
    key, fill = placed.lights
    assert reading.contrast == pytest.approx(2.0)
    assert (key.light.role, fill.light.role) == (LightRole.KEY, LightRole.FILL)
    assert (math.hypot(*key.location), math.hypot(*fill.location)) == pytest.approx((6.0, 6.0))
    assert (key.irradiance, fill.irradiance) == pytest.approx((8.0, 4.0))
    assert tuple(component for world in placed.background.to_list() for component in (world.strength, *world.color)) == pytest.approx(world_radiance, abs=1e-6)


# --- [PLACEMENTS_AND_GRADING]


def test_layout_dispatch_handles_absent_reading(ocio_config: PyOpenColorIO.Config) -> None:
    """Arranged rigs place lights without a reading, whereas Matched rigs return NOTHING."""
    arranged_rig = Rig(irradiance=4.0, distance=2.0, layout=Arranged(lights=(Light(stops=1.0),)))
    matched_rig = Rig(layout=Matched())
    (placed,) = settled(arranged_rig.placements(ocio_config, 3.0, NOTHING)).to_list()
    assert len(placed.lights) == 1
    assert placed.lights[0].reach == pytest.approx(6.0)
    assert placed.lights[0].irradiance == pytest.approx(8.0)
    assert settled(matched_rig.placements(ocio_config, 3.0, NOTHING)) == NOTHING


def test_color_strength_and_saturation_transform_light_colors(ocio_config: PyOpenColorIO.Config) -> None:
    """Zero strength flattens to white, unit preserves color, zero saturation preserves CIE luminance while equalizing channels, and boost clamps negatives."""
    source = (0.8, 0.3, 0.1)
    layout = Arranged(lights=(Light(color=source),))
    (flattened,) = settled(Rig(color_strength=0.0, layout=layout).placements(ocio_config, 1.0, NOTHING)).to_list()
    (identity,) = settled(Rig(color_strength=1.0, layout=layout).placements(ocio_config, 1.0, NOTHING)).to_list()
    (achromatic,) = settled(Rig(color_strength=1.0, color_saturation=0.0, layout=layout).placements(ocio_config, 1.0, NOTHING)).to_list()
    (boosted,) = settled(Rig(color_strength=3.0, layout=layout).placements(ocio_config, 1.0, NOTHING)).to_list()
    to_xyz = ocio_config.getProcessor(
        PyOpenColorIO.GroupTransform([
            PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
            PyOpenColorIO.BuiltinTransform("UTILITY - ACES-AP0_to_CIE-XYZ-D65_BFD"),
        ])
    ).getDefaultCPUProcessor()
    source_y = to_xyz.applyRGB(list(source))[1]
    achromatic_rgb = achromatic.lights[0].light.color
    achromatic_y = to_xyz.applyRGB(list(achromatic_rgb))[1]
    assert flattened.lights[0].light.color == pytest.approx((1.0, 1.0, 1.0), abs=1e-6)
    assert identity.lights[0].light.color == pytest.approx(source, abs=1e-6)
    assert achromatic_rgb[0] == pytest.approx(achromatic_rgb[1], abs=1e-6)
    assert achromatic_rgb[1] == pytest.approx(achromatic_rgb[2], abs=1e-6)
    assert achromatic_y == pytest.approx(source_y, rel=1e-5)
    assert min(boosted.lights[0].light.color) == pytest.approx(0.0, abs=1e-6)
    assert boosted.lights[0].light.color[0] > source[0]


@pytest.mark.parametrize(
    "rig, radius",
    [
        (Rig(irradiance=1e200, layout=Arranged(lights=(Light(stops=800.0),))), 1.0),
        (Rig(distance=1e200, layout=Arranged(lights=(Light(),))), 1e200),
        (Rig(irradiance=1e200, layout=Arranged(lights=(), ambient=AmbientLight(stops=800.0))), 1.0),
    ],
)
def test_scaling_overflow_returns_overflow_fault(ocio_config: PyOpenColorIO.Config, rig: Rig, radius: float) -> None:
    """Float64 overflow in reach, light irradiance, or world strength returns a `RenderReason.OVERFLOW` fault."""
    assert refused(rig.placements(ocio_config, radius, NOTHING), RenderReason.OVERFLOW)[0].reason is RenderReason.OVERFLOW


def test_placed_light_power_overflow_returns_overflow_fault() -> None:
    """Float64 overflow in radiant power computation returns a `RenderReason.OVERFLOW` fault."""
    assert len(refused(PlacedLight(light=Light(emitter=Point()), reach=1e200, irradiance=1e200).power, RenderReason.OVERFLOW)) == 1


def test_light_models_blender_54_exposure_normalize_spread_and_ies_profile() -> None:
    """Light and Disk hold Blender 5.4 exposure, normalize, area spread, and optional IES profile fields."""
    disk = Disk(spread=math.radians(60.0))
    light = Light(emitter=disk, exposure=1.5, normalize=False, ies_profile="/profiles/spot.ies")
    assert (light.exposure, light.normalize, light.ies_profile) == (1.5, False, "/profiles/spot.ies")
    assert disk.spread == pytest.approx(math.radians(60.0))


# --- [PRESETS]


@pytest.mark.parametrize("name, rig", list(RIGS.items()))
def test_every_preset_rig_places_finite_lights_and_power(ocio_config: PyOpenColorIO.Config, name: str, rig: Rig) -> None:
    """Every catalog rig produces finite non-negative light colors, unit directions, and finite radiant power."""
    reading = _reading(rim=Some((0.9, 0.85, 0.8)), backlight=Some(-0.5))
    outcome = settled(rig.placements(ocio_config, 1.5, Some(reading)))
    (placed,) = outcome.to_list()
    assert placed.lights, name
    assert [math.hypot(*entry.light.direction) for entry in placed.lights] == pytest.approx([1.0] * len(placed.lights), abs=1e-12)
    assert all(math.isfinite(channel) and channel >= 0.0 for entry in placed.lights for channel in entry.light.color), name
    assert all(math.isfinite(power) and power >= 0.0 for entry in placed.lights for power in (settled(entry.power),)), name
    match rig.layout:
        case Arranged():
            assert placed.lights[0].irradiance == pytest.approx(rig.irradiance, rel=1e-12), name
            assert settled(rig.placements(ocio_config, 1.5, NOTHING)).is_some()
        case _:
            pass
