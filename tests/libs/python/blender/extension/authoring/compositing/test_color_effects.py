"""Colors effects make of known light, against OpenColorIO, standards and what the authors of a curve publish."""

from collections.abc import Iterable
from itertools import starmap
from math import log2
from pathlib import Path
from typing import Literal

import bpy
from msgspec.structs import replace
import numpy
from numpy.typing import ArrayLike, NDArray
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPreview
from rasm.blender_host.pixels import assert_pixels_close
from rasm.compositing.color.transforms import from_ycc, st2084, ycc
from rasm.compositing.effects.color.cdl import CDL
from rasm.compositing.effects.color.colorspace import CompressionLimits, ConvertColorspace, GamutCompression, LUT
from rasm.compositing.effects.color.curves import Curves, HueCurves
from rasm.compositing.effects.color.display import HDRPeakMapping, ViewTransform
from rasm.compositing.effects.color.exposure import Exposure, gain, LATER, LocalExposure
from rasm.compositing.effects.color.primary import ChannelMixer, Contrast, Gain, LiftGammaGain, Linear, Log, PrimaryGrade, Saturation, Shift, Strength, Style, TonalZones, Zone
from rasm.compositing.effects.color.tone import Curve, Drago, Hable, KhronosPBRNeutral, Photoreceptor, Reinhard, Sigmoid, ToneCurve, Tony
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.film.stocks import FilmStock, STOCKS
from rasm.compositing.effects.filters.detail import Sharpen
from rasm.compositing.operations.blending import Blend
from rasm.datablocks.animation import sample
from rasm.image_data.color import display_view
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.geometry.fields import named_attribute
from rasm.nodes.settings.curves import CurvePoints
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.film import Film
from rasm.render.compositor_effects import Enabled
from rasm.testing.arrays import synthetic_hdr_grid
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

LINEAR, TIMING, REC709 = PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_COLOR_TIMING, "lin_rec709_scene"
LUMA = (0.2126, 0.7152, 0.0722)
BRIGHTNESS = 1023.0 / 6.25
GRAY = (0.18, 0.18, 0.18)
LIGHT = (GRAY, (0.05, 0.18, 0.6), (0.8, 0.2, 0.05), (0.5, 0.2, 0.08), (0.04, 0.25, 0.7), (0.9, 0.3, 0.1), (1.5, 0.8, 0.4), (1.4, -0.15, 0.3), (-0.001, 0.0, 0.002), (2.0, -0.3, -0.2))

GAMUT_COMPRESSION = PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13, [1.147, 1.264, 1.312, 0.815, 0.803, 0.880, 1.2])

# --- [OPERATIONS] -----------------------------------------------------------------------


def _gray(tone: float, /) -> tuple[float, float, float]:
    return tone, tone, tone


def _swatches(*colors: Iterable[float]) -> NDArray[numpy.float32]:
    """One pixel of each color across, opaque where the color states no alpha, in four equal rows, as Blender renders nothing lower."""
    return numpy.tile(numpy.asarray([(*color, 1.0)[:4] for color in colors], dtype=numpy.float32), (4, 1, 1))


def _processed(config: PyOpenColorIO.Config, operation: PyOpenColorIO.Transform, colors: ArrayLike, /) -> NDArray[numpy.float32]:
    rgb = numpy.array(colors, dtype=numpy.float32)
    config.getProcessor(operation).getDefaultCPUProcessor().applyRGB(rgb)
    return rgb


def _within(space: str, operation: PyOpenColorIO.Transform, /) -> PyOpenColorIO.GroupTransform:
    return PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=LINEAR, dst=space), operation, PyOpenColorIO.ColorSpaceTransform(src=space, dst=LINEAR)])


def _primary(style: PyOpenColorIO.GradingStyle, /, **members: tuple[float, float, float, float] | float) -> PyOpenColorIO.GradingPrimaryTransform:
    grade = PyOpenColorIO.GradingPrimary(style)
    for name, amount in members.items():
        setattr(grade, name, PyOpenColorIO.GradingRGBM(*amount) if isinstance(amount, tuple) else amount)
    return PyOpenColorIO.GradingPrimaryTransform(grade, style)


def _corrected(space: str, slope: tuple[float, float, float], offset: tuple[float, float, float], power: tuple[float, float, float], saturation: float, /) -> tuple[CDL, PyOpenColorIO.GroupTransform]:
    """One color decision in a space, in our record and in OpenColorIO's."""
    record = CDL(slope=slope, offset=offset, power=power, saturation=saturation, space=space)
    return record, _within(space, PyOpenColorIO.CDLTransform(slope=list(slope), offset=list(offset), power=list(power), sat=saturation))


def _zoned(contrast: float, /, **zones: tuple[float, float, float, float, float, float]) -> tuple[TonalZones, PyOpenColorIO.GradingToneTransform]:
    """The red, green, blue and master adjustment of each zone with its start and width in stops, in our record and in OpenColorIO's, which gives shadows and highlights an end."""
    tone = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    tone.scontrast = contrast
    record = TonalZones(contrast=contrast)
    for name, (*color, master, start, width) in zones.items():
        extent = {"shadows": start - width, "highlights": start + width}.get(name, width)
        setattr(tone, name, PyOpenColorIO.GradingRGBMSW(*color, master, start, extent))
        red, green, blue = ((amount - 1.0) / Zone.reach + 1.0 for amount in color)
        record = replace(record, **{name: Zone(color=(red, green, blue), master=master, start=start, width=width)})
    return record, PyOpenColorIO.GradingToneTransform(tone, PyOpenColorIO.GRADING_LIN)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [LIGHT]


@pytest.mark.parametrize("stops", [-2.0, 0.0, 1.5, 3.0])
def test_exposure_multiplies_light_and_leaves_coverage(shown: EffectPreview, stops: float) -> None:
    """A stop doubles the light of dim, bright, translucent and empty pixels alike."""
    plane = _swatches((0.18, 0.36, 0.09), (2.5, 0.5, 4.0), (0.2, 0.1, 0.4, 0.5), (0.0, 0.0, 0.0, 0.0))
    exposed = shown(plane, Exposure(stops=stops))
    assert_pixels_close(exposed[..., :3], plane[..., :3] * 2.0**stops, rtol=1e-4, atol=1e-5)
    assert_pixels_close(exposed[..., 3], plane[..., 3], atol=1e-6, label="alpha")


def test_exposures_add_up_by_opacity_and_reach_the_sharpening_before_them(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """One stop, then two at half opacity, give 2 x (1 + 0.5 x 3) times the light. Sharpen is keyed to that on every frame, and an effect that renders leave out counts for nothing."""
    effects = shown.offering(Sharpen, Exposure)
    camera_scene.frame_start, camera_scene.frame_end = 1, 3
    for entry in (Entry(Exposure(stops=1.0)), Entry(Exposure(stops=2.0), blend=Blend(opacity=0.5)), Entry(Exposure(stops=4.0), enables=frozenset({Enabled.PREVIEW}))):
        settled(effects.place(entry))
    assert settled(gain(shown.sampler.addon, camera_scene)) == pytest.approx(log2(5.0), abs=1e-5)
    later = settled(settled(effects.place(Entry(Sharpen()))).input(LATER.key))
    assert settled(sample(later, "value", (1.0, 2.0, 3.0))).tolist() == pytest.approx([5.0] * 3, abs=1e-5)


def test_local_exposure_raises_detail_and_keeps_an_even_picture(shown: EffectPreview) -> None:
    """Middle gray everywhere comes back as it was, and more clarity widens a step in light."""
    even, step = (numpy.full((16, 16, 4), (tone, tone, tone, 1.0), dtype=numpy.float32) for tone in (0.18, 0.12))
    step[:, 8:, :3] = 0.30
    assert_pixels_close(shown(even, LocalExposure()), even, atol=2e-3, label="even")
    clear = shown(step, LocalExposure(clarity=1.8, smoothing=0.5))
    assert float(clear[8, 9, 0] - clear[8, 6, 0]) > 0.30 - 0.12
    assert_pixels_close(clear[..., 3], step[..., 3], atol=1e-5, label="alpha")


# --- [GRADE]


@pytest.mark.parametrize(
    "record, operation, rtol, atol",
    [
        pytest.param(
            PrimaryGrade(
                linear=Linear(
                    offset=Shift(color=(1.02, 0.99, 1.01), master=0.01),
                    gain=Gain(color=(2.0**0.4, 2.0**-0.2, 2.0**0.1), stops=0.25),
                    contrast=Contrast(color=(1.2, 1.0, 0.85), master=1.1, pivot=0.25),
                    saturation=1.1,
                )
            ),
            _primary(PyOpenColorIO.GRADING_LIN, offset=(0.02, -0.01, 0.01, 0.01), exposure=(0.4, -0.2, 0.1, 0.25), contrast=(1.2, 1.0, 0.85, 1.1), pivot=0.25, saturation=1.1),
            0.0,
            2e-4,
            id="linear",
        ),
        pytest.param(
            PrimaryGrade(
                style=Style.LOG,
                log=Log(
                    brightness=Shift(color=(1.01, 0.995, 1.005), master=0.01),
                    contrast=Contrast(color=(1.05, 0.95, 1.02), master=1.1),
                    gamma=Strength(color=(1.05, 0.95, 1.02), master=1.02),
                    saturation=1.1,
                ),
            ),
            _within(
                TIMING,
                _primary(
                    PyOpenColorIO.GRADING_LOG,
                    brightness=(0.01 * BRIGHTNESS, -0.005 * BRIGHTNESS, 0.005 * BRIGHTNESS, 0.01 * BRIGHTNESS),
                    contrast=(1.05, 0.95, 1.02, 1.1),
                    gamma=(1.05, 0.95, 1.02, 1.02),
                    saturation=1.1,
                ),
            ),
            3e-3,
            4e-3,
            id="log",
        ),
        pytest.param(
            PrimaryGrade(
                style=Style.LIFT_GAMMA_GAIN,
                lift_gamma_gain=LiftGammaGain(
                    lift=Shift(color=(1.01, 0.99, 1.005), master=0.01),
                    gamma=Strength(color=(1.05, 0.95, 1.02), master=1.02),
                    gain=Strength(color=(1.05, 0.97, 1.02), master=1.02),
                    offset=Shift(color=(1.005, 1.01, 0.99), master=0.005),
                    saturation=0.9,
                ),
            ),
            _within(
                TIMING,
                _primary(
                    PyOpenColorIO.GRADING_VIDEO, lift=(0.01, -0.01, 0.005, 0.01), gamma=(1.05, 0.95, 1.02, 1.02), gain=(1.05, 0.97, 1.02, 1.02), offset=(0.005, 0.01, -0.01, 0.005), saturation=0.9
                ),
            ),
            3e-3,
            4e-3,
            id="lift-gamma-gain",
        ),
        pytest.param(*_corrected(LINEAR, (1.2, 0.9, 1.05), (0.03, -0.02, 0.01), (1.1, 0.95, 1.02), 1.15), 0.0, 1e-4, id="cdl-on-light"),
        pytest.param(*_corrected(TIMING, (1.15, 0.95, 1.05), (0.02, -0.01, 0.03), (1.1, 0.9, 1.0), 0.85), 2e-3, 3e-3, id="cdl-on-codes"),
        pytest.param(
            *_zoned(
                1.15,
                blacks=(1.05, 0.98, 1.0, 1.04, 0.0, 4.0),
                shadows=(0.95, 1.0, 1.08, 1.05, 2.0, 7.0),
                midtones=(1.1, 0.96, 1.02, 1.08, 0.0, 4.0),
                highlights=(0.92, 1.04, 1.0, 0.94, -2.0, 9.0),
                whites=(1.0, 1.05, 0.95, 0.96, 0.0, 8.0),
            ),
            0.0,
            3e-3,
            id="tonal-zones",
        ),
        pytest.param(Saturation(saturation=0.4), PyOpenColorIO.MatrixTransform.Sat(0.4, LUMA), 0.0, 2e-4, id="saturation"),
        pytest.param(
            ChannelMixer(red=(1.1, 0.1, -0.05), green=(-0.05, 0.95, 0.1), blue=(0.02, -0.08, 1.08), offset=(0.02, -0.01, 0.03)),
            PyOpenColorIO.MatrixTransform([1.1, 0.1, -0.05, 0.0, -0.05, 0.95, 0.1, 0.0, 0.02, -0.08, 1.08, 0.0, 0.0, 0.0, 0.0, 1.0], [0.02, -0.01, 0.03, 0.0]),
            0.0,
            1e-5,
            id="channel-mixer",
        ),
        pytest.param(GamutCompression(), _within("ACEScg", GAMUT_COMPRESSION), 1e-3, 2e-3, id="gamut-reference"),
        pytest.param(GamutCompression(mode=CompressionLimits.CUSTOM), GAMUT_COMPRESSION, 0.0, 2e-4, id="gamut-custom"),
    ],
)
def test_a_grade_gives_what_it_gives_in_another_program(
    shown: EffectPreview, ocio_config: PyOpenColorIO.Config, record: CompositorRecord, operation: PyOpenColorIO.Transform, rtol: float, atol: float
) -> None:
    """OpenColorIO makes the same of dim, bright and saturated light, outside the gamut and below black included."""
    assert_pixels_close(shown(_swatches(*LIGHT), record)[0, :, :3], _processed(ocio_config, operation, LIGHT), rtol=rtol, atol=atol)


def test_a_grade_works_on_the_color_under_the_coverage_and_lights_nothing_without_it(shown: EffectPreview) -> None:
    """A tenth taken away and one stop down is (color - 0.1 x alpha) / 2, for half a pixel and for light that covers none."""
    plane = _swatches(_gray(0.1), (0.6, 0.3, 1.1), (0.25, 0.25, 0.25, 0.5), (0.2, 0.1, 0.4, 0.0), (0.0, 0.0, 0.0, 0.0))
    graded = shown(plane, PrimaryGrade(linear=Linear(offset=Shift(master=-0.1), gain=Gain(stops=-1.0))))
    assert_pixels_close(graded[..., :3], (plane[..., :3] - 0.1 * plane[..., 3:]) * 0.5, atol=2e-4)
    assert_pixels_close(graded[..., 3], plane[..., 3], atol=1e-6, label="alpha")


def test_a_view_a_tone_map_and_a_conversion_work_on_the_color_under_the_coverage(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """Half a pixel holds half the color a whole one gets, and an empty one stays empty, where a log space writes black as a value above zero."""
    plane = _swatches((0.6, 0.3, 0.1), (0.3, 0.15, 0.05, 0.5), (0.0, 0.0, 0.0, 0.0))
    for record in (ViewTransform(display_view=display_view(camera_scene)), Photoreceptor(), ConvertColorspace(source=LINEAR, target=TIMING)):
        whole, half, empty = shown(plane, record)[0]
        assert_pixels_close(half[:3], whole[:3] * 0.5, atol=2e-3, label=type(record).__name__)
        assert not empty.any(), type(record).__name__


def test_vibrance_strengthens_muted_colors_more_than_vivid_ones(shown: EffectPreview) -> None:
    """The spread between the channels of each color, against the one it had."""
    plane = _swatches((0.22, 0.20, 0.19), (0.60, 0.05, 0.05))
    before, after = (held[0, :, 0] - held[0, :, 2] for held in (plane, shown(plane, Saturation(vibrance=0.8))))
    muted, vivid = after / before
    assert muted > max(1.0, vivid)


@pytest.mark.parametrize("form, rows", [("LUT_3D_SIZE 2", 8), ("LUT_1D_SIZE 33", 33)])
def test_a_table_is_read_between_its_own_spaces(shown: EffectPreview, ocio_config: PyOpenColorIO.Config, tmp_path: Path, form: str, rows: int) -> None:
    """A cube no plane fits is interpolated in tetrahedra, as grading programs do, and a curve per channel along straight lines, over the colors the file covers."""
    table = numpy.random.default_rng(3).uniform(size=(rows, 3)).round(4)
    path = tmp_path / "show.cube"
    path.write_text("\n".join((form, *(" ".join(map(str, row)) for row in (table if rows == 8 else numpy.sort(table, axis=0)).tolist()), "")), encoding="ascii")
    file = PyOpenColorIO.FileTransform(src=str(path), interpolation=PyOpenColorIO.INTERP_BEST)
    expected = _processed(ocio_config, PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=LINEAR, dst=TIMING), file]), LIGHT)
    assert_pixels_close(shown(_swatches(*LIGHT), LUT(file=str(path), input_space=TIMING, output_space=LINEAR))[0, :, :3], expected, rtol=1e-3, atol=2e-3)


def test_curves_bend_the_values_of_the_grading_space(shown: EffectPreview, ocio_config: PyOpenColorIO.Config) -> None:
    """The master curve acts on every channel, and the red curve on red alone, after it."""
    straight, lifted, lowered = ((0.0, 0.0), (1.0, 1.0)), ((0.0, 0.0), (0.4, 0.5), (1.0, 1.0)), ((0.0, 0.0), (0.5, 0.4), (1.0, 1.0))
    record = Curves(curves=CurvePoints(maps=(lowered, straight, straight, lifted), clip=(0.0, 0.0, 1.0, 1.0), tone="STANDARD"))
    colors = (GRAY, (0.5, 0.2, 0.08), (0.04, 0.3, 0.6))
    codes = numpy.interp(_processed(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=LINEAR, dst=TIMING), colors), *numpy.transpose(lifted))
    codes[:, 0] = numpy.interp(codes[:, 0], *numpy.transpose(lowered))
    expected = _processed(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=TIMING, dst=LINEAR), codes)
    assert_pixels_close(shown(_swatches(*colors), record)[0, :, :3], expected, rtol=1e-2, atol=5e-3)


def test_hue_curves_change_the_hue_they_name_and_close_at_red(shown: EffectPreview, ocio_config: PyOpenColorIO.Config) -> None:
    """Untouched curves keep the picture. An even height of 0.7 is OpenColorIO's saturation of 1.4 at every hue. No saturation at green grays green alone, and ends at different heights leave no step across red."""

    def drawn(*heights: float) -> CurvePoints:
        return CurvePoints(maps=(tuple((index / 6.0, height) for index, height in enumerate(heights)),), clip=(0.0, 0.0, 1.0, 1.0), clipped=True, extend="HORIZONTAL")

    plane = _swatches((0.05, 0.18, 0.5), (0.4, 0.2, 0.08, 0.5), GRAY, (0.3, 0.12, 0.06, 0.0), (0.9, 0.3, 0.1), (-0.001, 0.0, 0.002), (1.5, 0.8, 0.4), (0.12, 0.24, 0.36, 0.0))
    untouched = shown(plane, HueCurves())
    assert_pixels_close(untouched[..., :3], plane[..., :3], atol=3e-3, label="untouched")
    assert_pixels_close(untouched[..., 3], plane[..., 3], atol=1e-5, label="alpha")

    vivid = PyOpenColorIO.GradingHueCurve(PyOpenColorIO.GRADING_LIN)
    vivid.hue_sat = PyOpenColorIO.GradingBSplineCurve([0.0, 1.4, 0.5, 1.4, 1.0, 1.4], PyOpenColorIO.HUE_SAT)
    colors = (GRAY, (0.5, 0.2, 0.08), (0.04, 0.3, 0.6))
    expected = _processed(ocio_config, PyOpenColorIO.GradingHueCurveTransform(values=vivid, style=PyOpenColorIO.GRADING_LIN), colors)
    assert_pixels_close(shown(_swatches(*colors), HueCurves(hue_vs_saturation=drawn(*(0.7,) * 7)))[0, :, :3], expected, rtol=2e-2, atol=8e-3, label="every hue")

    primaries = _swatches(GRAY, (0.5, 0.1, 0.1), (0.1, 0.5, 0.1), (0.1, 0.1, 0.5))
    grayed = shown(primaries, HueCurves(hue_vs_saturation=drawn(0.5, 0.5, 0.0, 0.5, 0.5, 0.5, 0.5)))
    assert float(numpy.ptp(grayed[0, 2, :3])) < 0.02
    assert_pixels_close(grayed[:, (0, 1, 3), :3], primaries[:, (0, 1, 3), :3], atol=5e-3, label="other hues")
    first, second = shown(_swatches((0.5, 0.1005, 0.1), (0.5, 0.1, 0.1005)), HueCurves(hue_vs_luminance=drawn(0.9, 0.5, 0.5, 0.5, 0.5, 0.5, 0.2)))[0, :, 0]
    assert float(first) == pytest.approx(float(second), rel=0.02)


# --- [DISPLAY]


def test_color_codes_follow_their_standards(addon: Addon) -> None:
    """SMPTE ST 2084 both ways as Colour computes it, and the luma and color differences of BT.709."""
    light = numpy.array([[0.01, 0.1, 0.5], [0.001, 0.18, 1.0], [0.25, 0.75, 0.95], [0.0, 0.0, 0.0]], dtype=numpy.float32)
    codes = numpy.asarray(colour.models.eotf_inverse_ST2084(light * 10000.0), dtype=numpy.float32)
    color = numpy.array([[0.18, 0.42, 0.75], [0.9, 0.1, 0.3], [0.05, 0.85, 0.2], [0.5, 0.5, 0.5]], dtype=numpy.float32)
    held, encoded, mixed = (named_attribute(name, bpy.types.NodeSocketVector) for name in ("light", "codes", "color"))
    parts = ycc(mixed, LUMA)
    fields = st2084(held, PyOpenColorIO.TRANSFORM_DIR_FORWARD), st2084(encoded, PyOpenColorIO.TRANSFORM_DIR_INVERSE), *parts, from_ycc(*parts, LUMA)
    forward, inverse, luma, blue, red, joined = settled(evaluate_fields(addon.manifest.id, {"light": light, "codes": codes, "color": color}, *fields))
    numpy.testing.assert_allclose(forward, codes, atol=1e-4)
    numpy.testing.assert_allclose(inverse, light, atol=2e-4)
    brightness = color @ numpy.asarray(LUMA)
    numpy.testing.assert_allclose((luma, blue, red), (brightness, (color[:, 2] - brightness) / 1.8556, (color[:, 0] - brightness) / 1.5748), atol=1e-6)
    numpy.testing.assert_allclose(joined, color, atol=1e-5)


def test_khronos_neutral_follows_its_published_formula(shown: EffectPreview, ocio_config: PyOpenColorIO.Config) -> None:
    """Khronos PBR Neutral in linear Rec.709, from black to a hundred times white."""
    colors = (_gray(0.0), (0.02, 0.05, 0.08), GRAY, (0.6, 0.25, 0.1), (2.5, 0.8, 0.2), (12.0, 3.0, 0.5), _gray(100.0))
    entering, leaving = (PyOpenColorIO.ColorSpaceTransform(src=source, dst=target) for source, target in ((LINEAR, REC709), (REC709, LINEAR)))
    start, desaturation = 0.8 - 0.04, 0.15
    light = numpy.maximum(_processed(ocio_config, entering, colors), 0.0)
    low = light.min(axis=-1, keepdims=True)
    color = light - numpy.where(low < 0.08, low - 6.25 * low**2, 0.04)
    peak = color.max(axis=-1, keepdims=True)
    compressed = 1.0 - (1.0 - start) ** 2 / (peak + 1.0 - 2.0 * start)
    pale = 1.0 - 1.0 / (desaturation * (peak - compressed) + 1.0)
    formed = numpy.where(peak < start, color, color * compressed / numpy.where(peak > 0.0, peak, 1.0) * (1.0 - pale) + compressed * pale)
    assert_pixels_close(shown(_swatches(*colors), KhronosPBRNeutral())[0, :, :3], _processed(ocio_config, leaving, formed), rtol=1e-3, atol=1e-3)


def test_tony_reads_the_published_table_at_its_own_nodes(shown: EffectPreview, ocio_config: PyOpenColorIO.Config) -> None:
    """Nodes (16, 4, 40) and (24, 24, 24) of Tony McMapface, spaced by x / (x + 1), hold the values its author publishes. Brighter gray never gets darker, or past white."""
    entering, leaving = (PyOpenColorIO.ColorSpaceTransform(src=source, dst=target) for source, target in ((REC709, LINEAR), (LINEAR, REC709)))
    nodes = numpy.array([[16.0, 4.0, 40.0], [24.0, 24.0, 24.0]], dtype=numpy.float32)
    plane = _swatches(*_processed(ocio_config, entering, nodes / (47.0 - nodes)), *map(_gray, (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)))
    formed = _processed(ocio_config, leaving, shown(plane, Tony())[0, :, :3])
    published = numpy.array([[0.3076745, 0.35129821, 0.97265989], [0.56936544, 0.56936777, 0.56936604]], dtype=numpy.float32)
    assert_pixels_close(formed[:2], published, atol=2e-3)
    assert numpy.all(numpy.diff(formed[2:, 0]) >= -1e-4)
    assert float(formed[-1, 0]) <= 1.01


@pytest.mark.parametrize("stock", STOCKS.values(), ids=STOCKS)
def test_film_stock_develops_as_the_film_other_programs_get(shown: EffectPreview, ocio_config: PyOpenColorIO.Config, stock: Film) -> None:
    """The controls a stock starts with give the picture its table holds, black and bright light included."""
    entering, leaving = (PyOpenColorIO.ColorSpaceTransform(src=source, dst=target) for source, target in ((LINEAR, REC709), (REC709, LINEAR)))
    colors = (*map(_gray, (0.0, 0.04, 0.18, 1.0, 4.0, 16.0)), (1.0, 0.4, 0.1), (0.1, 0.5, 4.0))
    expected = _processed(ocio_config, leaving, settled(stock.developed(_processed(ocio_config, entering, colors))))
    assert_pixels_close(shown(_swatches(*colors), settled(FilmStock.of(stock)))[0, :, :3], expected, rtol=2e-3, atol=2e-3)


@pytest.mark.parametrize(
    "record, level, expected",
    [
        pytest.param(ToneCurve(sigmoid=Sigmoid(contrast=1.0)), 0.18, 0.18, id="sigmoid"),
        pytest.param(ToneCurve(sigmoid=Sigmoid(contrast=2.5)), 0.18, 0.18, id="steep-sigmoid"),
        pytest.param(ToneCurve(curve=Curve.PIECEWISE_POWER), 4.054409, 1.0, id="piecewise-power"),
        pytest.param(ToneCurve(curve=Curve.LOGARITHMIC, logarithmic=Drago(white=4.0)), 16.0, 1.0, id="logarithmic"),
        pytest.param(ToneCurve(curve=Curve.REINHARD, reinhard=Reinhard(white=3.0)), 8.0, 1.0, id="reinhard"),
        pytest.param(ToneCurve(curve=Curve.HABLE, hable=Hable(white=2.0)), 4.0, 1.0, id="hable"),
    ],
)
def test_tone_curves_keep_their_fixed_point_the_order_of_tones_and_the_hue(shown: EffectPreview, record: ToneCurve, level: float, expected: float) -> None:
    """A sigmoid holds middle gray and the other curves take scene white to display white. The middle channel of a color keeps its place between the others."""
    tones, colors = sorted({0.0, 0.04, 0.18, 1.0, 4.0, 16.0, level}), numpy.array([[0.18, 0.42, 0.75], [0.9, 0.1, 0.3], [0.05, 0.85, 0.2]])
    formed = shown(_swatches(*map(_gray, tones), *colors.tolist()), record)[0, :, :3]
    grays, hues = formed[: len(tones), 0], formed[len(tones) :]
    assert numpy.all(numpy.diff(grays) >= -1e-4)
    assert float(grays[tones.index(level)]) == pytest.approx(expected, abs=3e-3)
    numpy.testing.assert_array_equal(numpy.argsort(hues), numpy.argsort(colors))
    places = tuple((middle - low) / (high - low) for low, middle, high in (numpy.moveaxis(numpy.sort(held), -1, 0) for held in (hues, colors)))
    numpy.testing.assert_allclose(places[0], places[1], atol=1e-4)


def test_a_tone_curve_takes_light_below_black_toward_the_gray_of_its_color(shown: EffectPreview) -> None:
    """The mean of the channels stays, and a color darker than black is black."""
    outside, inside = starmap(_swatches, (((0.6, -0.2, 0.2), (-0.1, -0.2, -0.3)), ((0.4, 0.0, 0.2), _gray(0.0))))
    assert_pixels_close(shown(outside, ToneCurve()), shown(inside, ToneCurve()), atol=1e-5)


def test_peak_mapping_keeps_the_picture_below_the_knee_and_reaches_the_peak(shown: EffectPreview) -> None:
    """BT.2390 leaves a picture mastered at 4,000 nits as it is up to 499 on a display of 1,000, which the effect starts with."""
    nits = numpy.array([0.0, 10.0, 100.0, 400.0, 600.0, 2000.0, 4000.0])
    codes = shown(_swatches(*map(_gray, colour.models.eotf_inverse_ST2084(nits).tolist())), HDRPeakMapping(source_peak=4000.0))[0, :, 0]
    mapped = numpy.asarray(colour.models.eotf_ST2084(codes))
    numpy.testing.assert_allclose(mapped[:4], nits[:4], atol=0.1)
    assert float(mapped[-1]) == pytest.approx(1000.0, abs=0.5)
    assert 400.0 < mapped[4] < 600.0
    assert mapped[4] < mapped[5] < 1000.0


# --- [DEVICES]


@pytest.mark.usefixtures("gpu_backend")
def test_the_gpu_composites_what_the_processor_does(shown: EffectPreview, camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """An exposed plate, and one exposed, tone-mapped and formed, agree between the two devices a scene can choose."""
    plate = synthetic_hdr_grid(48, 80, seed=1187)

    def composited(device: Literal["CPU", "GPU"], *records: CompositorRecord) -> NDArray[numpy.float32]:
        camera_scene.render.compositor_device = device
        picture = shown(plate, *records)
        (preview,) = (scene for scene in bpy.data.scenes if scene.is_runtime_data)
        assert preview.render.compositor_device == device
        return picture

    exposed = composited("GPU", Exposure(stops=0.75))
    assert_pixels_close(exposed[..., :3], plate[..., :3] * 2.0**0.75, rtol=1e-4, atol=1e-5, artifacts=tmp_path, label="exposed")
    formed = Exposure(stops=-0.5), KhronosPBRNeutral(), ViewTransform(display_view=display_view(camera_scene))
    assert_pixels_close(composited("GPU", *formed), composited("CPU", *formed), rtol=1e-3, atol=1e-4, artifacts=tmp_path, label="formed")
