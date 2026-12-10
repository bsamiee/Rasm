"""Host-free lighting estimation, mood classification, gels, backlight, and palette clustering."""

from expression import NOTHING, Some
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import Lighting, LightingMood, LightingReading, PaletteEntry, Region
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _reading(
    *,
    mean_luminance: float = 0.12,
    contrast: float = 2.5,
    split: float = 0.2,
    direction: tuple[float, float] = (1.0, 0.0),
    palette: tuple[PaletteEntry, ...] = (),
) -> LightingReading:
    unit = np.full(3, mean_luminance, dtype=np.float64)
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


# --- [SYMMETRY]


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


# --- [MOOD_AND_GELS]


@pytest.mark.parametrize(
    "luminance_delta, contrast_delta, split_delta, expected",
    [
        (1e-3, -1e-3, 0.0, LightingMood.HIGH_KEY),
        (1e-3, -1e-3, 0.3, LightingMood.HIGH_KEY),
        (0.0, -1e-3, 0.0, LightingMood.NEUTRAL),
        (1e-3, 0.0, 0.0, LightingMood.NEUTRAL),
        (-1e-3, 0.0, 0.0, LightingMood.LOW_KEY),
        (0.0, 1e-3, 0.0, LightingMood.LOW_KEY),
        (0.0, 0.0, 1e-3, LightingMood.LOW_KEY),
        (0.0, 0.0, 0.0, LightingMood.NEUTRAL),
    ],
)
def test_mood_partitions_each_luminance_contrast_and_split_threshold(luminance_delta: float, contrast_delta: float, split_delta: float, expected: LightingMood) -> None:
    """Each mood threshold acts independently at its exact boundary."""
    lighting = Lighting()
    luminance = (
        lighting.high_key_luminance + luminance_delta
        if luminance_delta > 0.0
        else lighting.low_key_luminance + luminance_delta
        if luminance_delta < 0.0
        else 0.5 * (lighting.high_key_luminance + lighting.low_key_luminance)
    )
    contrast = (
        lighting.high_key_contrast + contrast_delta
        if contrast_delta < 0.0
        else lighting.low_key_contrast + contrast_delta
        if contrast_delta > 0.0
        else 0.5 * (lighting.high_key_contrast + lighting.low_key_contrast)
    )
    split = lighting.low_key_split + split_delta if split_delta > 0.0 else lighting.low_key_split * 0.5
    if luminance_delta == 0.0 and contrast_delta < 0.0:
        luminance = lighting.high_key_luminance
    if luminance_delta > 0.0 and contrast_delta == 0.0:
        contrast = lighting.high_key_contrast
    reading = _reading(mean_luminance=luminance, contrast=contrast, split=split)
    assert lighting.mood(reading) is expected


def test_gels_orders_chromatic_pair_along_direction_and_refuses_achromatic() -> None:
    """Two chromatic entries order by dot product with light direction; achromatic entries yield NOTHING."""
    lighting = Lighting()
    red = PaletteEntry(color=np.array([0.8, 0.1, 0.1]), position=(0.2, 0.5), share=0.6)
    blue = PaletteEntry(color=np.array([0.1, 0.1, 0.9]), position=(0.8, 0.5), share=0.4)
    gray = PaletteEntry(color=np.array([0.5, 0.5, 0.5]), position=(0.8, 0.5), share=0.4)
    dark = PaletteEntry(color=np.array([0.0, 0.0, 0.0]), position=(0.5, 0.5), share=0.4)
    assert dark.chroma == 0.0
    assert gray.chroma == 0.0
    assert red.chroma == pytest.approx(0.875)

    assert lighting.gels(_reading(direction=(-1.0, 0.0), palette=(red, blue))) == Some((red, blue))
    assert lighting.gels(_reading(direction=(1.0, 0.0), palette=(red, blue))) == Some((blue, red))
    assert lighting.gels(_reading(direction=(1.0, 0.0), palette=(red, gray))) is NOTHING
    assert lighting.gels(_reading(direction=(1.0, 0.0), palette=(red,))) is NOTHING


# --- [SCENES_AND_BOUNDARIES]


def test_backlight_triggers_on_bright_border_and_bright_subject_ring() -> None:
    """Bright outer border or bright subject ring around a dark core both flag backlit."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    lighting = Lighting()

    uniform = np.full((32, 32, 3), 0.25, dtype=np.float32)
    (flat,) = settled(lighting.read(config, uniform)).to_list()
    assert not flat.backlit
    assert flat.backlight == Some(pytest.approx(0.0, abs=1e-12))
    assert flat.contrast == pytest.approx(0.0, abs=1e-12)
    assert flat.dynamic_range == pytest.approx(0.0, abs=1e-12)
    assert flat.hardness == 0.0

    bordered = np.full((32, 32, 3), 1.0, dtype=np.float32)
    bordered[8:24, 8:24] = 0.2
    (reading_border,) = settled(lighting.read(config, bordered)).to_list()
    assert reading_border.backlit
    (ratio_stops,) = reading_border.backlight.to_list()
    assert ratio_stops > 1.0

    ringed = np.full((40, 40, 3), 0.2, dtype=np.float32)
    ringed[5:35, 5:35] = 0.6
    ringed[8:32, 8:32] = 0.1
    (reading_ring,) = settled(lighting.read(config, ringed)).to_list()
    assert reading_ring.backlit


def test_palette_merges_near_colors_and_separates_distinct_chromatic_halves() -> None:
    """Near-identical colors collapse into one entry; distinct red/blue halves produce chromatic gels."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    lighting = Lighting()

    near = np.full((24, 24, 3), 0.3, dtype=np.float32)
    near[:, 12:] = 0.301
    (merged,) = settled(lighting.read(config, near)).to_list()
    assert len(merged.palette) == 1
    assert merged.palette[0].share == pytest.approx(1.0)

    bicolor = np.zeros((24, 24, 3), dtype=np.float32)
    bicolor[:, :12] = (0.8, 0.05, 0.05)
    bicolor[:, 12:] = (0.05, 0.05, 0.9)
    (split,) = settled(lighting.read(config, bicolor)).to_list()
    assert len(split.palette) == 2
    assert sum(entry.share for entry in split.palette) == pytest.approx(1.0)
    assert lighting.gels(split).is_some()


@pytest.mark.parametrize("kind", ["transparent", "nan", "outside_subject"])
def test_uncovered_or_nonfinite_subject_returns_nothing(kind: str) -> None:
    """Transparent, all-NaN, or border-only planes yield NOTHING."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    match kind:
        case "transparent":
            plane = np.full((16, 16, 4), (0.5, 0.5, 0.5, 0.0), dtype=np.float32)
        case "nan":
            plane = np.full((16, 16, 3), np.nan, dtype=np.float32)
        case "outside_subject":
            plane = np.zeros((32, 32, 4), dtype=np.float32)
            plane[0, 0] = (0.5, 0.5, 0.5, 1.0)
    assert settled(Lighting().read(config, plane)) is NOTHING


@pytest.mark.parametrize("size", [1, 2])
def test_tiny_planes_succeed_when_subject_covers_full_frame(size: int) -> None:
    """1x1 and 2x2 planes read finite lighting without gradient failures."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.full((size, size, 3), 0.18, dtype=np.float32)
    (reading,) = settled(Lighting(subject=Region()).read(config, plane)).to_list()
    assert reading.metered_exposure == pytest.approx(0.0, abs=1e-5)
    assert reading.hardness == 0.0
