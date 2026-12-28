"""Pictures effects make of known colors, against OpenColorIO, published figures and the laws of optics and print."""

from collections.abc import Callable
from contextlib import ExitStack
from math import log2
from pathlib import Path
from typing import Literal

import bpy
from colour.models import eotf_inverse_ST2084, eotf_ST2084
from expression import NOTHING
from msgspec.structs import replace
import numpy
from numpy.typing import ArrayLike, NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.addons import Registered
from rasm.blender_host.compositing import PreviewSampler
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.scenes import assign
from rasm.compositing.color.grading import Contrast, Gain, LiftGammaGain, Linear, Log, Shift, Strength, Zone
from rasm.compositing.color.tone_curves import Hable, Logarithmic, Reinhard, Sigmoid
from rasm.compositing.color.transforms import from_ycc, st2084, ycc
from rasm.compositing.effects.camera.flares import lens_flare, LensFlare, LightSource, SourceKind
from rasm.compositing.effects.camera.glare import Streaks, streaks
from rasm.compositing.effects.camera.lens import Defocus, defocus, DistortionDirection, FocusMode, lens_distortion, LensDistortion, Vignette, vignette
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.color.cdl import CDL, cdl
from rasm.compositing.effects.color.colorspace import CompressionLimits, gamut_compression, GamutCompression, LUT, lut
from rasm.compositing.effects.color.curves import Curves, curves, hue_curves, HueCurves
from rasm.compositing.effects.color.display import HDRPeakMapping, peak_mapping, view_transform, ViewTransform
from rasm.compositing.effects.color.dither import diffuse, Dither, dither, DitherMethod
from rasm.compositing.effects.color.exposure import Exposure, exposure, gain, LATER
from rasm.compositing.effects.color.posterize import OrderedDither, Posterize, posterize
from rasm.compositing.effects.color.primary import primary_grade, PrimaryGrade, Saturation, saturation, Style, tonal_zones, TonalZones
from rasm.compositing.effects.color.tone import Curve, KhronosPBRNeutral, neutral, tone_curve, ToneCurve, Tony, tony
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.film.grain import film_grain, FilmGrain
from rasm.compositing.effects.film.stocks import film_stock, FilmStock, STOCKS
from rasm.compositing.effects.filters.detail import Sharpen, sharpen
from rasm.compositing.effects.fog import Fog, fog
from rasm.compositing.effects.halftone import Halftone, halftone
from rasm.compositing.effects.warping.transform import CornerPin, Perspective, Transform, transform
from rasm.compositing.operations.blending import Blend
from rasm.compositing.operations.halftones import Dot
from rasm.compositing.operations.optics import Iris
from rasm.datablocks.animation.curves import sample
from rasm.datablocks.ids.references import IdName
from rasm.image_data.color import display_view
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.settings.curves import CurvePoints
from rasm.rasters.color.film import Film
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Reason
from rasm.render.compositor_effects import Enabled
from rasm.render.files.written import Written
from rasm.render.previews.scene import PreviewScene
from rasm.render.previews.studio import CameraPose
from rasm.review.instruments import AutoGain, Difference, difference, exposure_contours, ExposureContours
from rasm.testing.arrays import synthetic_hdr_grid
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

LINEAR, TIMING = PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_COLOR_TIMING
REC709 = (0.2126, 0.7152, 0.0722)
BRIGHTNESS = 1023.0 / 6.25
LIGHT = ((0.18, 0.18, 0.18), (0.5, 0.2, 0.08), (0.04, 0.25, 0.7), (1.4, 0.8, 0.3), (2.0, -0.3, -0.2))
CATALOG = EffectCatalog(
    phases=(
        Phase(key="scene", members=(fog, defocus, lens_flare, transform, lens_distortion, sharpen, streaks, vignette)),
        Phase(key="grade", members=(gamut_compression, exposure, primary_grade, cdl, tonal_zones, curves, saturation, hue_curves, lut, film_grain)),
        Phase(key="display", members=(tone_curve, tony, neutral, film_stock, view_transform, peak_mapping, posterize, halftone, dither, exposure_contours, difference)),
    )
)

# --- [TYPES] ----------------------------------------------------------------------------

type Shown = Callable[..., NDArray[numpy.float32]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _gray(tone: float, /) -> tuple[float, float, float]:
    return tone, tone, tone


def _swatches(*colors: tuple[float, float, float]) -> NDArray[numpy.float32]:
    """One opaque pixel of each color across, in four equal rows, as Blender renders nothing lower."""
    return numpy.tile(numpy.asarray([(*color, 1.0) for color in colors], dtype=numpy.float32), (4, 1, 1))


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


def _zoned(contrast: float, /, **zones: tuple[float, float, float, float]) -> tuple[TonalZones, PyOpenColorIO.GradingToneTransform]:
    """The red, green, blue and master adjustment of each zone, in our record and in OpenColorIO's, both where OpenColorIO places the zone."""
    record, tone = TonalZones(contrast=contrast), PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)
    tone.scontrast = contrast
    for name, adjustments in zones.items():
        placed = getattr(tone, name)
        setattr(tone, name, PyOpenColorIO.GradingRGBMSW(*adjustments, placed.start, placed.width))
    adjusted = {name: replace(getattr(record, name), color=tuple((value - 1.0) / Zone.reach + 1.0 for value in color), master=master) for name, (*color, master) in zones.items()}
    return replace(record, **adjusted), PyOpenColorIO.GradingToneTransform(tone, PyOpenColorIO.GRADING_LIN)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def shown(registered: Registered, camera_scene: bpy.types.Scene) -> Shown:
    """Give the pixels effects make of a plane one after another, in a scene that has them for as long."""
    preview = PreviewScene()
    sampler = PreviewSampler(registered((preview,)), camera_scene, preview)
    effects = SceneEffects(camera_scene, CATALOG, sampler.addon.manifest.id)

    def pictured(plane: NDArray[numpy.float32], *records: CompositorRecord, viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP) -> NDArray[numpy.float32]:
        camera_scene.render.resolution_y, camera_scene.render.resolution_x = plane.shape[:2]
        with ExitStack() as scope:
            for record in records:
                settled(effects.place(Entry(record), scope=scope))
            return sampler(tuple(camera_scene.compositor_effects), plane, viewpoint=viewpoint)

    return pictured


# --- [TESTS] ----------------------------------------------------------------------------

# --- [GRADE]


@pytest.mark.parametrize(
    "record, operation",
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
            id="lift-gamma-gain",
        ),
        pytest.param(
            CDL(slope=(1.05, 0.98, 1.02), offset=(0.01, -0.01, 0.005), power=(1.05, 0.95, 1.0), saturation=0.85),
            _within(TIMING, PyOpenColorIO.CDLTransform(slope=[1.05, 0.98, 1.02], offset=[0.01, -0.01, 0.005], power=[1.05, 0.95, 1.0], sat=0.85)),
            id="cdl",
        ),
        pytest.param(
            *_zoned(1.15, blacks=(1.05, 0.98, 1.0, 1.04), shadows=(0.95, 1.0, 1.08, 1.05), midtones=(1.1, 0.96, 1.02, 1.08), highlights=(0.92, 1.04, 1.0, 0.94), whites=(1.0, 1.05, 0.95, 0.96)),
            id="tonal-zones",
        ),
        pytest.param(Saturation(saturation=0.4), PyOpenColorIO.MatrixTransform.Sat(0.4, REC709), id="saturation"),
        *(
            pytest.param(record, _within("ACEScg", PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13, [1.147, 1.264, 1.312, 0.815, 0.803, 0.880, 1.2])), id=name)
            for name, record in (("gamut-reference", GamutCompression()), ("gamut-custom", GamutCompression(mode=CompressionLimits.CUSTOM, space="ACEScg")))
        ),
        pytest.param(
            KhronosPBRNeutral(),
            PyOpenColorIO.GroupTransform([PyOpenColorIO.DisplayViewTransform(src=LINEAR, display="sRGB", view="Khronos PBR Neutral"), PyOpenColorIO.ColorSpaceTransform(src="sRGB", dst=LINEAR)]),
            id="khronos-neutral",
        ),
    ],
)
def test_color_effects_match_opencolorio(shown: Shown, ocio_config: PyOpenColorIO.Config, record: CompositorRecord, operation: PyOpenColorIO.Transform) -> None:
    """A grade gives what the same grade does in another program, saturated light outside the gamut included, and Khronos PBR Neutral what Blender's own view does."""
    assert_pixels_close(shown(_swatches(*LIGHT), record)[0, :, :3], _processed(ocio_config, operation, LIGHT), rtol=3e-3, atol=4e-3)


def test_lut_file_is_read_between_its_own_spaces(shown: Shown, ocio_config: PyOpenColorIO.Config, tmp_path: Path) -> None:
    """A cube no plane fits is interpolated in tetrahedra, as grading programs do, over the colors its space holds."""
    corners = numpy.random.default_rng(3).uniform(size=(8, 3)).round(4)
    path = tmp_path / "show.cube"
    path.write_text("\n".join(("LUT_3D_SIZE 2", *(" ".join(map(str, row)) for row in corners.tolist()), "")), encoding="ascii")
    table = PyOpenColorIO.FileTransform(src=str(path), interpolation=PyOpenColorIO.INTERP_TETRAHEDRAL)
    expected = _processed(ocio_config, PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=LINEAR, dst=TIMING), table]), LIGHT)
    assert_pixels_close(shown(_swatches(*LIGHT), LUT(file=str(path), input_space=TIMING, output_space=LINEAR))[0, :, :3], expected, atol=2e-3)


def test_curves_bend_the_values_of_the_grading_space(shown: Shown, ocio_config: PyOpenColorIO.Config) -> None:
    """The master curve acts on every channel, and the red curve on red alone, after it."""
    straight, lifted, lowered = ((0.0, 0.0), (1.0, 1.0)), ((0.0, 0.0), (0.4, 0.5), (1.0, 1.0)), ((0.0, 0.0), (0.5, 0.4), (1.0, 1.0))
    record = Curves(curves=CurvePoints(maps=(lowered, straight, straight, lifted), clip=(0.0, 0.0, 1.0, 1.0), tone="STANDARD"))
    codes = numpy.interp(_processed(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=LINEAR, dst=TIMING), LIGHT[:3]), *numpy.transpose(lifted))
    codes[:, 0] = numpy.interp(codes[:, 0], *numpy.transpose(lowered))
    expected = _processed(ocio_config, PyOpenColorIO.ColorSpaceTransform(src=TIMING, dst=LINEAR), codes)
    assert_pixels_close(shown(_swatches(*LIGHT[:3]), record)[0, :, :3], expected, rtol=2e-2, atol=5e-3)


def test_hue_curves_change_the_hue_they_name_and_close_at_red(shown: Shown) -> None:
    """Untouched curves keep the picture. Lowering saturation at green grays green alone. Ends at different heights leave no step across red."""

    def drawn(*heights: float) -> CurvePoints:
        return CurvePoints(maps=(tuple((index / 6.0, height) for index, height in enumerate(heights)),), clip=(0.0, 0.0, 1.0, 1.0), clipped=True, extend="HORIZONTAL")

    plane = _swatches(_gray(0.18), (0.5, 0.1, 0.1), (0.1, 0.5, 0.1), (0.1, 0.1, 0.5))
    assert_pixels_close(shown(plane, HueCurves())[..., :3], plane[..., :3], atol=5e-3, label="neutral")
    grayed = shown(plane, HueCurves(hue_vs_saturation=drawn(0.5, 0.5, 0.0, 0.5, 0.5, 0.5, 0.5)))
    assert float(numpy.ptp(grayed[0, 2, :3])) < 0.02
    assert_pixels_close(grayed[:, (0, 1, 3), :3], plane[:, (0, 1, 3), :3], atol=5e-3, label="other hues")
    first, second = shown(_swatches((0.5, 0.1005, 0.1), (0.5, 0.1, 0.1005)), HueCurves(hue_vs_luminance=drawn(0.9, 0.5, 0.5, 0.5, 0.5, 0.5, 0.2)))[0, :, 0]
    assert float(first) == pytest.approx(float(second), rel=0.02)


def test_exposures_add_up_by_opacity_and_reach_the_sharpening_before_them(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """One stop, then two at half opacity, give 2 x (1 + 0.5 x 3) times the light. Sharpen is keyed to that on every frame, and an effect that renders leave out counts for nothing."""
    addon = registered(())
    effects = SceneEffects(camera_scene, CATALOG, addon.manifest.id)
    camera_scene.frame_start, camera_scene.frame_end = 1, 3
    for entry in (Entry(Exposure(stops=1.0)), Entry(Exposure(stops=2.0), blend=Blend(opacity=0.5)), Entry(Exposure(stops=4.0), enables=frozenset({Enabled.PREVIEW}))):
        settled(effects.place(entry))
    assert settled(gain(addon, camera_scene)) == pytest.approx(log2(5.0), abs=1e-5)
    later = settled(settled(effects.place(Entry(Sharpen()))).input(LATER.key))
    assert settled(sample(later, "value", (1.0, 3.0))).tolist() == pytest.approx([5.0, 5.0], abs=1e-5)


# --- [DISPLAY]


def test_color_codes_follow_their_standards(addon: Addon) -> None:
    """SMPTE ST 2084 both ways as Colour computes it, and BT.709 luma with the differences of blue and red at each primary."""
    light = numpy.array([[0.0, 1e-4, 1e-3], [0.01, 0.1, 0.18], [0.4, 0.75, 1.0]], dtype=numpy.float32)
    codes = numpy.asarray(eotf_inverse_ST2084(light * 10000.0), dtype=numpy.float32)
    held, encoded, color = (named_attribute(name, bpy.types.NodeSocketVector) for name in ("light", "codes", "color"))
    parts = ycc(color, REC709)
    fields = st2084(held, PyOpenColorIO.TRANSFORM_DIR_FORWARD), st2084(encoded, PyOpenColorIO.TRANSFORM_DIR_INVERSE), *parts, from_ycc(*parts, REC709)
    forward, inverse, luma, blue, red, joined = settled(evaluate_fields(addon.manifest.id, {"light": light, "codes": codes, "color": numpy.eye(3)}, *fields))
    numpy.testing.assert_allclose(forward, codes, atol=1e-4)
    numpy.testing.assert_allclose(inverse, light, atol=2e-4)
    numpy.testing.assert_allclose((luma, blue, red), (REC709, (-0.1146, -0.3854, 0.5), (0.5, -0.4542, -0.0458)), atol=1e-4)
    numpy.testing.assert_allclose(joined, numpy.eye(3), atol=1e-5)


def test_tony_reads_the_published_table_at_its_own_nodes(shown: Shown) -> None:
    """Nodes (16, 4, 40) and (24, 24, 24) of Tony McMapface, spaced by x / (x + 1), hold the values its author publishes."""
    red, gray = ((first / (47.0 - first), second / (47.0 - second), third / (47.0 - third)) for first, second, third in ((16, 4, 40), (24, 24, 24)))
    published = numpy.array([[0.3076745, 0.35129821, 0.97265989], [0.56936544, 0.56936777, 0.56936604]], dtype=numpy.float32)
    assert_pixels_close(shown(_swatches(red, gray), Tony())[0, :, :3], published, atol=2e-3)


@pytest.mark.parametrize("stock", STOCKS.values(), ids=STOCKS)
def test_film_stock_develops_as_the_film_other_programs_get(shown: Shown, stock: Film) -> None:
    """The controls a stock starts with give the picture its table holds, black and bright light included."""
    colors = (_gray(0.0), _gray(0.18), (1.0, 0.4, 0.1), (0.1, 0.5, 4.0), _gray(16.0))
    expected = settled(stock.developed(numpy.array(colors, dtype=numpy.float32)))
    assert_pixels_close(shown(_swatches(*colors), settled(FilmStock.of(stock)))[0, :, :3], expected, rtol=2e-3, atol=2e-3)


def test_a_scanned_grain_varies_the_light_and_keeps_its_mean(shown: Shown, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Grain of a density deviation of 0.1 scales light by a lognormal factor of mean 1, whatever the values of the scan are spread like."""
    path, plane = tmp_path / "grain.exr", numpy.full((64, 64, 4), (0.18, 0.18, 0.18, 1.0), dtype=numpy.float32)
    scan = numpy.random.default_rng(7).uniform(size=(64, 64, 3)).astype(numpy.float32)
    settled(ImageFile(pixels=scan, colorspace=LINEAR).written(path, Storage(), {}, ocio_config))
    grained = shown(plane, FilmGrain(scan=str(path), strength=0.1))[..., :3]
    assert float(grained.mean()) == pytest.approx(0.18, rel=1e-2)
    assert 0.04 < float(numpy.log(grained / 0.18).std()) < 0.12


@pytest.mark.parametrize(
    "record, level, expected",
    [
        pytest.param(ToneCurve(curve=Curve.SIGMOID, sigmoid=Sigmoid(contrast=2.5)), 0.18, 0.18, id="sigmoid"),
        pytest.param(ToneCurve(curve=Curve.PIECEWISE_POWER), 4.054409, 1.0, id="piecewise-power"),
        pytest.param(ToneCurve(curve=Curve.LOGARITHMIC, logarithmic=Logarithmic(white=4.0)), 16.0, 1.0, id="logarithmic"),
        pytest.param(ToneCurve(curve=Curve.REINHARD, reinhard=Reinhard(white=4.0)), 16.0, 1.0, id="reinhard"),
        pytest.param(ToneCurve(curve=Curve.HABLE, hable=Hable(white=2.0)), 4.0, 1.0, id="hable"),
    ],
)
def test_tone_curves_keep_their_fixed_point_the_order_of_tones_and_the_hue(shown: Shown, record: ToneCurve, level: float, expected: float) -> None:
    """A sigmoid holds middle gray and the other curves take scene white to display white. The middle channel of a color keeps its place between the others."""
    tones = sorted({0.0, 0.04, 0.18, 1.0, 4.0, 16.0, level})
    *grays, orange = shown(_swatches(*map(_gray, tones), (0.5, 0.2, 0.08)), record)[0, :, :3].tolist()
    formed = numpy.array(grays)[:, 0]
    assert numpy.all(numpy.diff(formed) >= -1e-4)
    assert float(formed[tones.index(level)]) == pytest.approx(expected, abs=3e-3)
    high, middle, low = orange
    assert (middle - low) / (high - low) == pytest.approx((0.2 - 0.08) / (0.5 - 0.08), abs=5e-3)


def test_peak_mapping_keeps_the_picture_below_the_knee_and_reaches_the_peak(shown: Shown) -> None:
    """BT.2390 leaves a picture mastered at 4,000 nits as it is up to 499 on a display of 1,000."""
    nits = numpy.array([1.0, 100.0, 400.0, 600.0, 2000.0, 4000.0])
    codes = shown(_swatches(*map(_gray, eotf_inverse_ST2084(nits).tolist())), HDRPeakMapping(source_peak=4000.0, target_peak=1000.0))[0, :, 0]
    mapped = numpy.asarray(eotf_ST2084(codes))
    numpy.testing.assert_allclose(mapped[[0, 1, 2, 5]], (1.0, 100.0, 400.0, 1000.0), rtol=2e-3)
    assert 400.0 < mapped[3] < 600.0
    assert mapped[3] < mapped[4] < 1000.0


# --- [OPTICS]


def test_a_blurred_point_keeps_its_light_at_a_radius_between_whole_pixels(shown: Shown) -> None:
    """The middle of a point blurred by 2.25 pixels lies between those of 2 and 3, where Blender's own node rounds down."""
    point = numpy.full((32, 32, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    point[16, 16, :3] = 10.0
    blurred = tuple(shown(point, Defocus(focus=FocusMode.UNIFORM, max_blur=radius / 32.0, iris=Iris(blades=6))) for radius in (3.0, 2.25, 2.0))
    numpy.testing.assert_allclose([picture[..., :3].sum(axis=(0, 1)) for picture in blurred], numpy.full((3, 3), 10.0), rtol=1e-2)
    wide, between, narrow = (float(picture[16, 16, 0]) for picture in blurred)
    assert wide < between < narrow


def test_a_streak_reaches_the_same_share_of_a_preview_and_a_larger_frame(shown: Shown) -> None:
    """Arms of a quarter of the frame light the same share of it at two sizes."""

    def reach(side: int) -> float:
        plate = numpy.full((side, side, 4), (0.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
        plate[side // 2, side // 2, :3] = 500.0
        (lit,) = numpy.nonzero(shown(plate, Streaks(length=0.25, color=(1.0, 1.0, 1.0, 1.0)))[side // 2, :, 0] > 0.01)
        return float(lit.max() - lit.min()) / side

    small = reach(64)
    assert small > 0.25
    assert reach(128) == pytest.approx(small, abs=0.06)


def test_natural_vignette_follows_the_fourth_power_of_the_cosine(shown: Shown, camera_scene: bpy.types.Scene) -> None:
    """Light falls off by the angle at which it enters the scene camera, whose lens and sensor give the angle of each pixel."""
    camera = camera_scene.camera
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    optics.lens = 24.0
    plane = numpy.full((12, 12, 4), (0.35, 0.25, 0.15, 1.0), dtype=numpy.float32)
    across = (numpy.arange(12) + 0.5 - 6.0) / 12.0 * optics.sensor_width
    squared = optics.lens**2 / (optics.lens**2 + across**2 + across[:, None] ** 2)
    assert_pixels_close(shown(plane, Vignette(), viewpoint=camera)[..., :3], plane[..., :3] * (squared**2)[..., None], atol=2e-3)


def test_a_plate_distorted_and_straightened_again_is_the_plate(shown: Shown) -> None:
    """A barrel moves the picture, and taking it out again gives the picture back away from its edges."""
    place = (numpy.arange(32, dtype=numpy.float32) + 0.5) / 32.0 - 0.5
    plate = numpy.ones((32, 32, 4), dtype=numpy.float32)
    plate[..., 0], plate[..., 1], plate[..., 2] = 0.5 + 0.8 * place, 0.5 + 0.8 * place[:, None], 0.3
    bent = LensDistortion(distortion=0.1)
    assert float(numpy.abs(shown(plate, bent) - plate)[4:-4, 4:-4].max()) > 0.01
    assert_pixels_close(shown(plate, bent, replace(bent, direction=DistortionDirection.UNDISTORT))[4:-4, 4:-4], plate[4:-4, 4:-4], atol=3e-3)


# --- [PRINT]


@pytest.mark.parametrize(
    "record", [*(pytest.param(Halftone(dot=dot, ruling=25.4, print_width=8.0), id=dot.name) for dot in Dot), pytest.param(Posterize(levels=3, dither=OrderedDither(use=True)), id="ordered-dither")]
)
def test_dots_and_dithers_cover_as_much_paper_as_the_tone_asks_for(shown: Shown, record: CompositorRecord) -> None:
    """Every dot shape and the ordered dither keep the mean of an even picture."""
    for tone in (0.25, 0.5, 0.75):
        printed = shown(numpy.full((64, 64, 4), (tone, tone, tone, 1.0), dtype=numpy.float32), record)[..., :3]
        assert float(printed.mean()) == pytest.approx(tone, abs=4e-2), tone


def test_dither_stays_within_a_code_of_the_picture(shown: Shown, camera_scene: bpy.types.Scene) -> None:
    """Blue noise moves middle gray by up to one code of an 8-bit file, and black and white by nothing."""
    camera_scene.render.image_settings.file_format, camera_scene.render.image_settings.color_depth = "PNG", "8"
    plane = numpy.ones((16, 16, 4), dtype=numpy.float32)
    plane[:, :4, :3], plane[:, 4:12, :3] = 0.0, 0.5
    moved = shown(plane, Dither())[..., :3] - plane[..., :3]
    assert 1e-3 < float(numpy.abs(moved[:, 4:12]).max()) <= 1.0 / 255.0 + 1e-5
    numpy.testing.assert_allclose(moved[:, (0, 3, 12, 15)], 0.0, atol=1e-4)


def test_diffused_dither_writes_an_eight_bit_copy_beside_a_float_frame(registered: Registered, camera_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """The copy holds the display color of the frame in the two codes around it, and appears once the effect asks for it."""
    addon, color, frame = registered(()), (0.18, 0.36, 0.54), tmp_path / "render.exr"
    assign(camera_scene.view_settings, view_transform="Standard")
    plane = numpy.full((16, 16, 4), (*color, 1.0), dtype=numpy.float32)
    settled(ImageFile(pixels=plane, colorspace=LINEAR).written(frame, Storage(), {}, ocio_config))
    (written,) = Written.scene(camera_scene, ((frame, NOTHING),))
    placed = settled(SceneEffects(camera_scene, CATALOG, addon.manifest.id).place(Entry(Dither())))
    settled(diffuse.run(camera_scene, written, addon))
    assert list(tmp_path.glob("*.png")) == []
    settled(placed.write(Entry(Dither(method=DitherMethod.DIFFUSED))))
    settled(diffuse.run(camera_scene, written, addon))
    copy = OpenImageIO.ImageBuf(str(frame.with_suffix(".png")))
    assert copy.spec().format == OpenImageIO.UINT8, copy.geterror()
    codes = numpy.asarray(copy.get_pixels(OpenImageIO.UINT8))[..., :3]
    standard = _processed(ocio_config, PyOpenColorIO.DisplayViewTransform(src=LINEAR, display="sRGB", view="Standard"), [color])
    numpy.testing.assert_allclose(codes.mean(axis=(0, 1)), standard[0] * 255.0, atol=1.0)
    assert numpy.unique(codes[..., 0]).size == 2


# --- [INSTRUMENTS]


def test_exposure_contours_lie_where_light_crosses_a_stop(shown: Shown, camera_scene: bpy.types.Scene) -> None:
    """0.10 beside 0.25 crosses middle gray and 0.20 beside 0.30 no stop. The lines stay out of a final render."""
    contours = ExposureContours(width=0.125, color=(0.0, 1.0, 1.0, 1.0))
    crossing, level = (_swatches(*(_gray(low),) * 8, *(_gray(high),) * 8) for low, high in ((0.10, 0.25), (0.20, 0.30)))
    marked = shown(crossing, contours)[1]
    assert float(marked[7, 2] - marked[7, 0]) > 0.5
    assert_pixels_close(marked[(1, 14), :3], crossing[1, (1, 14), :3], atol=2e-2, label="away from the stop")
    assert_pixels_close(shown(level, contours), level, atol=2e-3, label="within a stop")
    assert settled(settled(SceneEffects(camera_scene, CATALOG, "probe").place(Entry(contours))).enabled()) == {Enabled.PREVIEW}


def test_difference_fills_the_range_without_a_few_extreme_pixels(shown: Shown, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """The same picture is even gray, a stated gain multiplies a change of 0.05, and the measured one takes that change to white and black."""
    before = numpy.full((16, 16, 4), (0.4, 0.4, 0.4, 1.0), dtype=numpy.float32)
    after = numpy.full((16, 16, 4), (0.45, 0.35, 0.4, 1.0), dtype=numpy.float32)
    after[0, :4, :3] = 5.0
    path = tmp_path / "before.exr"
    settled(ImageFile(pixels=before, colorspace=LINEAR).written(path, Storage(), {}, ocio_config))
    stated, measured = Difference(reference=str(path), gain=4.0, auto_gain=AutoGain(use=False)), Difference(reference=str(path))
    assert_pixels_close(shown(before, stated)[..., :3], numpy.full((16, 16, 3), 0.5, dtype=numpy.float32), atol=3e-3, label="same")
    for record, expected in ((stated, (0.7, 0.3, 0.5)), (measured, (1.0, 0.0, 0.5))):
        assert_pixels_close(shown(after, record)[8, 8, :3], numpy.array(expected, dtype=numpy.float32), atol=2e-2, label="changed")


# --- [SCENE]


@pytest.mark.parametrize(
    "record, camera_type, reason",
    [
        pytest.param(Transform(corner_pin=CornerPin(use=True, top_right=(1.0, 0.0), bottom_right=(1.0, 1.0))), "PERSP", Reason.OUTSIDE, id="crossed-corners"),
        pytest.param(Transform(perspective=Perspective(heading=0.25)), "ORTHO", Reason.UNMET, id="tilt-without-perspective"),
        pytest.param(LensFlare(source=LightSource(kind=SourceKind.OBJECT)), "PERSP", Reason.ABSENT, id="flare-of-no-object"),
        pytest.param(LensFlare(source=LightSource(kind=SourceKind.SUN, object=IdName(name="Camera"))), "ORTHO", Reason.UNMET, id="sun-without-perspective"),
        pytest.param(Fog(), "PANO", Reason.UNMET, id="fog-through-a-panorama"),
    ],
)
def test_an_effect_refuses_a_scene_it_cannot_draw_and_leaves_it_as_it_was(
    camera_scene: bpy.types.Scene, record: CompositorRecord, camera_type: Literal["PERSP", "ORTHO", "PANO"], reason: Reason
) -> None:
    """A place in a scene that cannot show the effect is a fault, with nothing left in the stack."""
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.data.type = camera_type
    refused(SceneEffects(camera_scene, CATALOG, "probe").place(Entry(record)), reason)
    assert not camera_scene.compositor_effects


@pytest.mark.usefixtures("gpu_backend")
def test_the_gpu_composites_what_the_processor_does(shown: Shown, camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """An exposed, tone-mapped and formed plate agrees between the two devices a scene can choose."""
    plate, records = synthetic_hdr_grid(48, 80, seed=1187), (Exposure(stops=-0.5), KhronosPBRNeutral(), ViewTransform(display_view=display_view(camera_scene)))

    def composited(device: Literal["CPU", "GPU"]) -> NDArray[numpy.float32]:
        camera_scene.render.compositor_device = device
        picture = shown(plate, *records)
        (preview,) = (scene for scene in bpy.data.scenes if scene.is_runtime_data)
        assert preview.render.compositor_device == device
        return picture

    assert_pixels_close(composited("GPU"), composited("CPU"), rtol=1e-3, atol=1e-4, artifacts=tmp_path, label="gpu-against-cpu")
