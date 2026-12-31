"""Host-free lighting estimation, mood classification, gels, backlight, and palette clustering."""

import math

from expression import NOTHING, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.lighting import Lighting, LightingMood, LightingReading, PaletteEntry
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.frames import Rectangle
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _reading(*, mean_luminance: float = 0.12, contrast: float = 2.5, split: float = 0.2, direction: tuple[float, float] = (1.0, 0.0), palette: tuple[PaletteEntry, ...] = ()) -> LightingReading:
    unit = numpy.full(3, mean_luminance, dtype=numpy.float64)
    return LightingReading(
        key=unit,
        fill=unit,
        ambient=unit,
        rim=NOTHING,
        contrast=contrast,
        dynamic_range=contrast,
        metered_exposure=0.0,
        mean_luminance=mean_luminance,
        direction=direction,
        split=split,
        backlight=NOTHING,
        backlit=False,
        hardness=0.0,
        key_white=NOTHING,
        palette=palette,
    )


# --- [TESTS] ----------------------------------------------------------------------------

# --- [ESTIMATION]


@pytest.mark.parametrize("size", [15, 16])
def test_a_centered_plateau_has_no_preferred_light_direction(ocio_config: PyOpenColorIO.Config, size: int) -> None:
    """Every bright pixel has an equally bright reflected partner in both axes."""
    plane = numpy.full((size, size, 3), 0.125, dtype=numpy.float32)
    inset = size // 3
    plane[inset:-inset, inset:-inset] = 0.5
    (reading,) = settled(Lighting().read(ocio_config, plane)).to_list()
    assert reading.hardness > 0.0
    assert reading.direction == pytest.approx((0.0, 0.0), abs=1e-12)


def test_an_offset_plateau_tracks_reflection_in_each_axis(ocio_config: PyOpenColorIO.Config) -> None:
    """A light above and right moves below and left when rotating the frame 180 degrees."""
    plane = numpy.full((24, 28, 3), 0.125, dtype=numpy.float32)
    plane[5:10, 17:23] = 0.5
    lighting = Lighting()
    (first,) = settled(lighting.read(ocio_config, plane)).to_list()
    (reflected,) = settled(lighting.read(ocio_config, numpy.ascontiguousarray(plane[::-1, ::-1]))).to_list()
    assert min(first.direction) > 0.0
    assert reflected.direction == pytest.approx(tuple(-component for component in first.direction), abs=1e-12)


def test_backlight_triggers_on_bright_border_and_bright_subject_ring(ocio_config: PyOpenColorIO.Config) -> None:
    """Bright outer border or bright subject ring around a dark core both flag backlit."""
    lighting = Lighting()

    uniform = numpy.full((32, 32, 3), 0.25, dtype=numpy.float32)
    (flat,) = settled(lighting.read(ocio_config, uniform)).to_list()
    assert not flat.backlit
    (flat_backlight,) = flat.backlight.to_list()
    assert flat_backlight == pytest.approx(0.0, abs=1e-12)
    assert (flat.contrast, flat.dynamic_range, flat.hardness) == pytest.approx((0.0, 0.0, 0.0), abs=1e-12)

    bordered = numpy.full((32, 32, 3), 1.0, dtype=numpy.float32)
    bordered[8:24, 8:24] = 0.2
    (reading_border,) = settled(lighting.read(ocio_config, bordered)).to_list()
    assert reading_border.backlit
    (ratio_stops,) = reading_border.backlight.to_list()
    assert ratio_stops == pytest.approx(math.log2(5.0), abs=1e-5)

    ringed = numpy.full((40, 40, 3), 0.2, dtype=numpy.float32)
    ringed[5:35, 5:35] = 0.6
    ringed[8:32, 8:32] = 0.1
    (reading_ring,) = settled(lighting.read(ocio_config, ringed)).to_list()
    assert reading_ring.backlit


def test_palette_merges_near_colors_and_separates_distinct_chromatic_halves(ocio_config: PyOpenColorIO.Config) -> None:
    """Near-identical colors collapse into one entry; distinct red/blue halves produce chromatic gels."""
    lighting = Lighting(subject=Rectangle())

    near = numpy.full((24, 24, 3), 0.3, dtype=numpy.float32)
    near[:, 12:] = 0.301
    (merged,) = settled(lighting.read(ocio_config, near)).to_list()
    assert len(merged.palette) == 1
    assert merged.palette[0].share == pytest.approx(1.0)

    bicolor = numpy.zeros((24, 24, 3), dtype=numpy.float32)
    bicolor[:, :9] = (0.8, 0.05, 0.05)
    bicolor[:, 9:] = (0.05, 0.05, 0.9)
    (split,) = settled(lighting.read(ocio_config, bicolor)).to_list()
    blue, red = split.palette
    assert (blue.share, red.share) == pytest.approx((5 / 8, 3 / 8))
    assert blue.position == pytest.approx((11 / 16, 0.5))
    assert red.position == pytest.approx((3 / 16, 0.5))
    numpy.testing.assert_allclose(numpy.stack((blue.color, red.color)), ((0.05, 0.05, 0.9), (0.8, 0.05, 0.05)))
    assert lighting.gels(split).is_some()


@pytest.mark.parametrize(
    "plane",
    [
        pytest.param(numpy.full((16, 16, 4), (0.5, 0.5, 0.5, 0.0), dtype=numpy.float32), id="transparent"),
        pytest.param(numpy.full((16, 16, 3), numpy.nan, dtype=numpy.float32), id="nonfinite"),
        pytest.param(numpy.pad(numpy.full((1, 1, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32), ((0, 31), (0, 31), (0, 0))), id="outside-subject"),
    ],
)
def test_uncovered_or_nonfinite_subject_returns_nothing(ocio_config: PyOpenColorIO.Config, plane: NDArray[numpy.float32]) -> None:
    """Transparent, all-NaN, or border-only planes yield NOTHING."""
    assert settled(Lighting().read(ocio_config, plane)) is NOTHING


@pytest.mark.parametrize("size", [1, 2])
def test_tiny_planes_succeed_when_subject_covers_full_frame(ocio_config: PyOpenColorIO.Config, size: int) -> None:
    """1x1 and 2x2 planes read finite lighting without gradient failures."""
    plane = numpy.full((size, size, 3), 0.18, dtype=numpy.float32)
    (reading,) = settled(Lighting(subject=Rectangle()).read(ocio_config, plane)).to_list()
    assert reading.metered_exposure == pytest.approx(0.0, abs=1e-5)
    assert reading.hardness == 0.0
    aces = WorkingSpace(name="ACEScg", interop_id="lin_ap1_scene")
    red = numpy.full((size, size, 3), (1.0, 0.0, 0.0), dtype=numpy.float32)
    (aces_reading,) = settled(Lighting(subject=Rectangle()).read(ocio_config, red, working=aces)).to_list()
    assert aces_reading.mean_luminance == pytest.approx(0.26767218, abs=5e-4)


# --- [CLASSIFICATION]


@pytest.mark.parametrize(
    "luminance, contrast, split, expected",
    [
        (0.21, 0.99, 0.2, LightingMood.HIGH_KEY),
        (0.21, 0.99, 0.51, LightingMood.HIGH_KEY),
        (0.20, 0.99, 0.2, LightingMood.NEUTRAL),
        (0.21, 1.00, 0.2, LightingMood.NEUTRAL),
        (0.09, 2.00, 0.2, LightingMood.LOW_KEY),
        (0.15, 3.01, 0.2, LightingMood.LOW_KEY),
        (0.15, 2.0, 0.51, LightingMood.LOW_KEY),
        (0.10, 3.0, 0.5, LightingMood.NEUTRAL),
    ],
)
def test_mood_partitions_each_luminance_contrast_and_split_threshold(luminance: float, contrast: float, split: float, expected: LightingMood) -> None:
    """Each configured threshold acts independently, with strict boundaries and priority for high key."""
    lighting = Lighting(high_key_luminance=0.2, low_key_luminance=0.1, high_key_contrast=1.0, low_key_split=0.5)
    assert lighting.mood(_reading(mean_luminance=luminance, contrast=contrast, split=split)) is expected


def test_gels_orders_chromatic_pair_along_direction_and_refuses_achromatic() -> None:
    """Two chromatic entries order by dot product with light direction; achromatic entries yield NOTHING."""
    lighting = Lighting()
    red = PaletteEntry(color=numpy.array([0.8, 0.1, 0.1]), position=(0.2, 0.5), share=0.6)
    blue = PaletteEntry(color=numpy.array([0.1, 0.1, 0.9]), position=(0.8, 0.5), share=0.4)
    gray = PaletteEntry(color=numpy.array([0.5, 0.5, 0.5]), position=(0.8, 0.5), share=0.4)
    dark = PaletteEntry(color=numpy.array([0.0, 0.0, 0.0]), position=(0.5, 0.5), share=0.4)
    assert (dark.chroma, gray.chroma, red.chroma) == pytest.approx((0.0, 0.0, 0.875))

    assert lighting.gels(_reading(direction=(-1.0, 0.0), palette=(red, blue))) == Some((red, blue))
    assert lighting.gels(_reading(direction=(1.0, 0.0), palette=(red, blue))) == Some((blue, red))
    assert lighting.gels(_reading(direction=(1.0, 0.0), palette=(red, gray))) is NOTHING
    assert lighting.gels(_reading(direction=(1.0, 0.0), palette=(red,))) is NOTHING
