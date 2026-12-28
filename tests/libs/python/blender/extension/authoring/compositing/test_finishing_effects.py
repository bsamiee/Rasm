"""Print, film and video wear, drawn marks and instruments over known pictures."""

from pathlib import Path

import bpy
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.blender_host.compositing import EffectPreview
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.scenes import assign
from rasm.compositing.effects.color.dither import diffuse, Dither, DitherMethod
from rasm.compositing.effects.color.posterize import OrderedDither, Posterize
from rasm.compositing.effects.declaration import Entry, Prepared, Stage, StagedEffect
from rasm.compositing.effects.film.damage import FilmDamage
from rasm.compositing.effects.filters.outline import IdSource, Outline, WidthMeasure
from rasm.compositing.effects.halftone import Halftone
from rasm.compositing.effects.painting.mosaics import Pixelate
from rasm.compositing.effects.particles import Particles
from rasm.compositing.effects.video import JPEGDamage
from rasm.compositing.operations.emission import SpectrumKind
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, Population, Precision
from rasm.render.compositor_effects import Enabled
from rasm.render.files.written import Written
from rasm.review.instruments import AutoGain, Difference, ExposureContours, Hatch, MatteView, Zebra
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

LINEAR = PyOpenColorIO.ROLE_SCENE_LINEAR

# --- [OPERATIONS] -----------------------------------------------------------------------


def _even(side: int, *color: float) -> NDArray[numpy.float32]:
    """A square picture of one color, opaque where the color states no alpha."""
    return numpy.full((side, side, 4), (*color, 1.0)[:4], dtype=numpy.float32)


def _step(side: int, low: float, high: float, /) -> NDArray[numpy.float32]:
    """An opaque square picture whose right half is brighter than its left one."""
    plane = _even(side, low, low, low)
    plane[:, side // 2 :, :3] = high
    return plane


def _prepared(record: StagedEffect, plane: NDArray[numpy.float32], scene: bpy.types.Scene, /) -> Prepared | None:
    """What an effect works out for a whole frame before Blender composites it."""
    raster = Raster(bounds=Rectangle(), shape=(plane.shape[0], plane.shape[1]))
    image, config = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane)), PyOpenColorIO.GetCurrentConfig()
    stage = Stage(namespace="studio", name="Probe", config=config, image=image, rasters=(raster, raster), scene=scene, precision=Precision(power=2, replicates=2))
    return settled(record.prepare(stage)).to_optional()


def _estimated(record: StagedEffect, plane: NDArray[numpy.float32], scene: bpy.types.Scene, /) -> tuple[NDArray[numpy.float32], float]:
    """The picture an effect averages from random points, and its largest standard error."""
    found = _prepared(record, plane, scene)
    assert isinstance(found, Estimate)
    assert isinstance(found.value, OpenImageIO.ImageBuf)
    return numpy.asarray(found.value.get_pixels(OpenImageIO.FLOAT)), float(found.standard_error.max())


def _written(path: Path, plane: NDArray[numpy.float32], config: PyOpenColorIO.Config, /) -> Path:
    settled(ImageFile(pixels=plane, colorspace=LINEAR).written(path, Storage(), {}, config))
    return path


# --- [TESTS] ----------------------------------------------------------------------------

# --- [PRINT]


def test_blocks_hold_the_mean_of_what_they_cover(shown: EffectPreview) -> None:
    """A checker of single pixels is even gray in blocks of four."""
    checker = _even(16, 0.0, 0.0, 0.0)
    checker[numpy.indices((16, 16)).sum(axis=0) % 2 == 0, :3] = 1.0
    assert_pixels_close(shown(checker, Pixelate(width=0.25))[..., :3], _even(16, 0.5, 0.5, 0.5)[..., :3], atol=3e-2)


def test_posterized_colors_land_on_their_levels(shown: EffectPreview) -> None:
    """Three levels are 0, 0.5 and 1. A dithered quarter is half black and half middle gray, and a color keeps the hue rounding would turn."""
    ramp = _even(16, 0.0, 0.0, 0.0)
    ramp[..., :3] = numpy.linspace(0.0, 1.0, 16)[None, :, None]
    numpy.testing.assert_allclose(shown(ramp, Posterize(levels=3))[0, :, 0], numpy.repeat((0.0, 0.5, 1.0), (4, 8, 4)), atol=2e-3)
    dithered = shown(_even(16, 0.25, 0.25, 0.25), Posterize(levels=3, dither=OrderedDither(use=True)))[..., 0]
    numpy.testing.assert_allclose(numpy.sort(dithered, axis=None), numpy.repeat((0.0, 0.5), 128), atol=2e-3)

    color = _even(8, 0.85, 0.35, 0.15)
    hues = numpy.array([picture[4, 4, :3] for picture in (color, *(shown(color, Posterize(levels=3, keep_hue=share)) for share in (0.0, 1.0)))], dtype=numpy.float32)
    PyOpenColorIO.Config.CreateRaw().getProcessor(PyOpenColorIO.FixedFunctionTransform(PyOpenColorIO.FIXED_FUNCTION_RGB_TO_HSY_LIN)).getDefaultCPUProcessor().applyRGB(hues)
    rounded, kept = numpy.abs((hues[1:, 0] - hues[0, 0] + 0.5) % 1.0 - 0.5)
    assert rounded > 0.01
    assert kept < 2e-3


def test_a_halftone_covers_as_much_paper_as_the_tone_asks_for(shown: EffectPreview) -> None:
    """White is bare paper and black full ink, on white paper and on newsprint whose ink lifts to 15 percent of it."""
    screen, paper = Halftone(ruling=25.4, print_width=8.0), (0.92, 0.86, 0.74)
    for tone, tolerance in ((0.0, 2e-3), (0.25, 4e-2), (0.5, 4e-2), (0.75, 4e-2), (1.0, 2e-3)):
        printed = shown(_even(64, tone, tone, tone), screen)[..., :3]
        numpy.testing.assert_allclose(printed.mean(axis=(0, 1)), tone, atol=tolerance)
    newsprint = replace(screen, paper=(*paper, 1.0), ink_lift=0.15)
    for tone, share in ((1.0, 1.0), (0.0, 0.15)):
        assert_pixels_close(shown(_even(16, tone, tone, tone), newsprint)[..., :3], _even(16, *(channel * share for channel in paper))[..., :3], atol=2e-3, label=f"newsprint under {tone}")


# --- [OUTLINES]


def test_an_outline_asks_for_the_passes_that_tell_surfaces_apart(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """Depth and normals always, and the identities of objects and materials where lines follow them. A scene with an outline composites at full precision."""
    bare, indexed = (Outline(source=source).requested for source in (IdSource.NONE, IdSource.INDEX))
    assert bare.passes == {"use_pass_z", "use_pass_normal"}
    assert bare.passes < indexed.passes
    settled(shown.offering(Outline).place(Entry(Outline())))
    assert camera_scene.render.compositor_precision == "FULL"


def test_a_tone_line_lies_where_the_picture_changes_over_paper_that_shows_its_shapes(shown: EffectPreview) -> None:
    """Even pictures get no line, geometry lines around nothing included. Paper with an underlay of 0.3 shows 0.7 of its color and 0.3 of the softened lightness."""
    even, black, white, step, base = _even(16, 0.5, 0.5, 0.5), _even(16, 0.0, 0.0, 0.0), _even(16, 1.0, 1.0, 1.0), _step(16, 0.0, 1.0), Outline()
    inner = replace(base.inner, crease_angle=replace(base.inner.crease_angle, use=False), contrast=replace(base.inner.contrast, use=True, step=0.1), frame_width=0.15)
    toned = Outline(outer=replace(base.outer, use=False), inner=inner, paper=replace(base.paper, use=True))
    assert_pixels_close(shown(even, toned)[..., :3], white[..., :3], atol=2e-3, label="even")
    lined = shown(step, toned)[8, :, 0]
    assert lined[8] < 0.5
    assert lined[0] > 0.9

    blue = numpy.array((0.02, 0.08, 0.22), dtype=numpy.float32)
    paper = replace(toned.paper, color=(0.02, 0.08, 0.22, 1.0))
    cyanotype = replace(toned, inner=replace(inner, color=(0.85, 0.95, 1.0, 1.0)), paper=replace(paper, underlay=0.3, blur=0.1))
    assert_pixels_close(shown(black, cyanotype)[8, 8, :3], blue * 0.7, atol=3e-3, label="dark")
    assert_pixels_close(shown(white, cyanotype)[8, 8, :3], blue * 0.7 + 0.3, atol=3e-3, label="bright")
    lined = shown(step, cyanotype)[8, :, 0]
    assert lined[8] > 0.75
    assert lined[14] > lined[1] + 0.15

    outer, creased = replace(base.outer, measure=WidthMeasure.PIXELS, pixel_width=2.0), replace(base.inner, measure=WidthMeasure.PIXELS, pixel_width=2.0)
    surfaces = Outline(source=IdSource.NONE, outer=outer, inner=creased, paper=paper)
    assert_pixels_close(shown(even, surfaces)[..., :3], _even(16, 0.02, 0.08, 0.22)[..., :3], atol=3e-3, label="no surface")


# --- [WEAR]


def test_film_without_wear_is_the_picture_and_a_gate_passes_one_share_of_any(camera_scene: bpy.types.Scene) -> None:
    """A gate closed past its middle lets no light through, and one a quarter in keeps the middle and hides the corners. Scratches never leave more light than white film or less than none."""
    worn, first, second = FilmDamage(), _even(12, 0.6, 0.5, 0.4), _even(12, 0.2, 0.3, 0.4)
    clean = FilmDamage(
        dust=replace(worn.dust, use=False), scratches=replace(worn.scratches, use=False), hairs=replace(worn.hairs, use=False), weave=replace(worn.weave, use=False), gate=replace(worn.gate, use=False)
    )
    untouched, error = _estimated(clean, first, camera_scene)
    assert_pixels_close(untouched, first, atol=1e-6, label="without wear")
    assert error == 0.0

    gate = replace(worn.gate, use=True, radius=0.0, feather=0.0, roughness=0.0)
    closed, _ = _estimated(replace(clean, gate=replace(worn.gate, use=True, inset=0.6)), first, camera_scene)
    assert not closed[..., :3].any()
    framed, other = (_estimated(replace(clean, gate=replace(gate, inset=0.25)), plane, camera_scene)[0] for plane in (first, second))
    assert framed[0, 0, 0] < 0.05
    assert_pixels_close(framed[6, 6], first[6, 6], label="middle")
    assert_pixels_close(other[..., :3] * first[..., :3], framed[..., :3] * second[..., :3], atol=1e-6, label="any picture")

    for width in (0.0, 0.05):
        scratched = replace(clean, scratches=replace(worn.scratches, use=True, count=5.0, width=width, white=0.5))
        dark, bright = (_estimated(scratched, _even(12, *(tone,) * 3), camera_scene)[0][..., :3] for tone in (0.0, 1.0))
        assert dark.min() >= 0.0
        assert bright.max() <= 1.0 + 1e-6
        assert (dark.any() or bright.min() < 1.0) == (width > 0.0)


def test_a_saved_picture_loses_less_at_higher_quality_and_keeps_its_coverage(camera_scene: bpy.types.Scene) -> None:
    """Two crossing gradients under rising coverage, saved twice, and a white figure whose soft edge stays white."""
    picture = _even(32, 0.0, 0.0, 0.0)
    picture[..., 0], picture[..., 1] = numpy.linspace(0.05, 0.95, 32)[None, :], numpy.linspace(0.95, 0.05, 32)[:, None]
    picture[..., 2], picture[..., 3] = (picture[..., 0] + picture[..., 1]) / 2.0, numpy.linspace(0.4, 1.0, 32)[:, None]
    picture[..., :3] *= picture[..., 3:]

    def saved(quality: int, plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
        image = _prepared(JPEGDamage(quality=quality, generations=2, coded_width=0), plane, camera_scene)
        assert isinstance(image, OpenImageIO.ImageBuf)
        return numpy.asarray(image.get_pixels(OpenImageIO.FLOAT))

    poor, fine = saved(15, picture), saved(95, picture)
    assert_pixels_close(poor[..., 3], picture[..., 3], atol=1e-6, label="alpha")
    assert numpy.linalg.norm(poor - picture) > numpy.linalg.norm(fine - picture)
    white = numpy.repeat(numpy.clip((10.0 - numpy.hypot(*(numpy.indices((32, 32)) - 15.5))) / 6.0, 0.0, 1.0)[..., None], 4, axis=-1).astype(numpy.float32)
    assert_pixels_close(saved(15, white), white, atol=1.0 / 128.0, label="white figure")


def test_particles_light_a_picture_in_their_color_and_none_leaves_it(camera_scene: bpy.types.Scene) -> None:
    """Without a particle, behind a closed iris, or with nothing to show, no picture is made. The light they add is in the ratio of their tint, and coverage stays."""
    plain, plane = Particles(), _even(16, 0.1, 0.1, 0.1)
    plane[2:8, 4:11, 3] = 0.4
    bare = replace(plain.cover, use=False)
    absent = Particles(population=Population(density=0.0)), Particles(iris=replace(plain.iris, obstruction=1.0)), Particles(cover=bare)
    assert [_prepared(record, plane, camera_scene) for record in absent] == [None] * 3

    tint, population = replace(plain.emission.tint, start=(1.0, 0.5, 0.25, 1.0), end=(1.0, 0.5, 0.25, 1.0)), Population(spacing=0.25, density=1.0, size=0.5, spread=0.0)
    glowing = replace(plain.emission, use=True, kind=SpectrumKind.TINT, tint=tint, intensity=1.0)
    lit, _ = _estimated(Particles(population=population, cover=bare, emission=glowing, layers=1, depth=1.0, motion_blur=False, seed=7), plane, camera_scene)
    red, green, blue = numpy.moveaxis(lit[..., :3] - plane[..., :3], -1, 0)
    assert red.sum() > 0.0
    assert_pixels_close(green, red * 0.5, atol=1e-6, label="green")
    assert_pixels_close(blue, red * 0.25, atol=1e-6, label="blue")
    assert_pixels_close(lit[..., 3], plane[..., 3], atol=1e-6, label="alpha")


# --- [DITHER]


def test_dither_stays_within_a_code_of_the_picture(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """Blue noise moves middle gray by up to one code of an 8-bit file, and black and white by nothing."""
    camera_scene.render.image_settings.file_format, camera_scene.render.image_settings.color_depth = "PNG", "8"
    plane = numpy.ones((16, 16, 4), dtype=numpy.float32)
    plane[:, :4, :3], plane[:, 4:12, :3] = 0.0, 0.5
    moved = shown(plane, Dither())[..., :3] - plane[..., :3]
    assert numpy.abs(moved).max() <= 1.0 / 255.0 + 1e-5
    assert numpy.abs(moved[:, 4:12]).max() > 1e-3
    numpy.testing.assert_allclose(moved[:, (0, 3, 12, 15)], 0.0, atol=1e-4)


def test_diffused_dither_writes_an_eight_bit_copy_beside_a_float_frame(shown: EffectPreview, camera_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """The copy holds the display color of the frame in the two codes around it, and appears once the effect asks for it."""
    addon, color = shown.sampler.addon, (0.18, 0.36, 0.54)
    assign(camera_scene.view_settings, view_transform="Standard")
    frame = _written(tmp_path / "render.exr", _even(16, *color), ocio_config)
    (written,) = Written.scene(camera_scene, ((frame, None),))
    placed = settled(shown.offering(Dither).place(Entry(Dither())))
    settled(diffuse.run(camera_scene, written, addon))
    assert not list(tmp_path.glob("*.png"))
    settled(placed.write(Entry(Dither(method=DitherMethod.DIFFUSED))))
    settled(diffuse.run(camera_scene, written, addon))
    copy = OpenImageIO.ImageBuf(str(frame.with_suffix(".png")))
    assert copy.spec().format == OpenImageIO.UINT8, copy.geterror()
    codes = numpy.asarray(copy.get_pixels(OpenImageIO.UINT8))[..., :3]
    standard = ocio_config.getProcessor(PyOpenColorIO.DisplayViewTransform(src=LINEAR, display="sRGB", view="Standard")).getDefaultCPUProcessor().applyRGB(list(color))
    assert codes.shape == (16, 16, 3)
    numpy.testing.assert_allclose(codes.mean(axis=(0, 1)), numpy.asarray(standard) * 255.0, atol=1.0)
    assert numpy.unique(codes[..., 0]).size == 2


# --- [INSTRUMENTS]


def test_exposure_contours_lie_where_light_crosses_a_stop(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """0.10 beside 0.25 crosses middle gray, and 0.20 beside 0.30 no stop. Stripes cover what is brighter than white, and none of it is in a final render."""
    contours = ExposureContours(width=0.125, color=(0.0, 1.0, 1.0, 1.0), zebra=Zebra(color=(1.0, 0.0, 0.0, 1.0), spacing=0.25, duty=0.5, opacity=1.0))
    for within in (_even(16, 0.5, 0.5, 0.5), _step(16, 0.20, 0.30)):
        assert_pixels_close(shown(within, contours), within, atol=2e-3, label="within a stop")
    marked = shown(_step(16, 0.10, 0.25), contours)[8]
    assert marked[7, 2] - marked[7, 0] > 0.5
    assert abs(marked[2, 2] - marked[2, 0]) < 2e-2
    red, _, blue, _ = numpy.moveaxis(shown(_even(16, 1.5, 1.5, 1.5), contours), -1, 0)
    assert (red - blue).max() > 0.5
    assert blue.min() < 0.2
    assert blue.max() > 1.0
    assert settled(settled(shown.offering(ExposureContours).place(Entry(contours))).enabled()) == {Enabled.PREVIEW}
    assert not camera_scene.compositor_effects[0].enable_for_render


def test_a_matte_view_keeps_the_selection_and_hatches_the_rest(shown: EffectPreview) -> None:
    """A picture that covers its left half, outlined in yellow, with stripes over what is dimmed beside it."""
    masked = _even(16, 0.6, 0.4, 0.2)
    masked[:, 8:, 3] = 0.0
    hatch = Hatch(color=(0.8, 0.8, 0.8, 1.0), spacing=0.25, opacity=0.5)
    viewed = shown(masked, MatteView(dim=0.75, outline_width=0.1875, outline_color=(1.0, 1.0, 0.0, 1.0), hatch=hatch))
    assert_pixels_close(viewed[8, 2, :3], masked[8, 2, :3], atol=3e-3, label="inside")
    assert viewed[8, 7, :2].min() > 0.85
    assert viewed[8, 7, 2] < 0.2
    outside = viewed[4:12, 12:16, 0]
    assert outside.min() < 0.25
    assert numpy.ptp(outside) > 0.15


def test_difference_fills_the_range_without_a_few_extreme_pixels(shown: EffectPreview, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """The same picture is even gray, a stated gain multiplies a change of 0.05, and the measured one takes that change to white and black."""
    before, after = _even(16, 0.4, 0.4, 0.4), _even(16, 0.45, 0.35, 0.4)
    reference = str(_written(tmp_path / "before.exr", before, ocio_config))
    stated = Difference(reference=reference, gain=4.0, auto_gain=AutoGain(use=False))
    for plane, expected in ((before, (0.5, 0.5, 0.5)), (after, (0.7, 0.3, 0.5))):
        assert_pixels_close(shown(plane, stated)[..., :3], _even(16, *expected)[..., :3], atol=3e-3, label=f"{expected}")
    after[0, :4, :3] = 5.0
    assert_pixels_close(shown(after, Difference(reference=reference))[8, 8, :3], numpy.array((1.0, 0.0, 0.5), dtype=numpy.float32), atol=2e-2, label="measured")
