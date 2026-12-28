"""Light that lenses, cameras and air lay over a picture, against the laws they follow."""

from pathlib import Path
from typing import Literal

import bpy
from msgspec.structs import replace
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.operators.operator import Operator
from rasm.blender_host.addons import Registered
from rasm.blender_host.compositing import EffectPreview
from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.compositing.effects.camera.flares import LensFlare, LightSource, SourceKind
from rasm.compositing.effects.camera.glare import aperture_diffraction, ApertureDiffraction, Bloom, Glare
from rasm.compositing.effects.camera.lens import Defocus, defocus, FocusMode, lens_distortion, LensDistortion, Vignette, VignetteFalloff
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.color.exposure import LATER
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.filters.detail import Denoise, DenoisingGuides, Sharpen
from rasm.compositing.effects.fog import Fog
from rasm.compositing.effects.patterns.fractal_noise import FractalNoise
from rasm.compositing.effects.patterns.shapes import Shape
from rasm.compositing.effects.video import AnalogDamage, DigitalGlitch
from rasm.compositing.effects.warping.transform import CornerPin, Perspective, Transform
from rasm.compositing.operations.masks import MaskShape
from rasm.compositing.operations.optics import Iris
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.preparation.render import StagedRender
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Reason
from rasm.render.execution.render import RenderCall
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _even(side: int, *color: float) -> NDArray[numpy.float32]:
    """An opaque square picture of one color."""
    return numpy.full((side, side, 4), (*color, 1.0), dtype=numpy.float32)


def _camera(scene: bpy.types.Scene, /) -> bpy.types.Camera:
    assert scene.camera is not None
    assert isinstance(scene.camera.data, bpy.types.Camera)
    return scene.camera.data


# --- [TESTS] ----------------------------------------------------------------------------

# --- [DETAIL]


def test_denoising_removes_a_lone_bright_pixel(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """A pixel 250 times brighter than the even picture around it goes, and the picture stays."""
    use_cycles(camera_scene)
    plane = _even(16, 0.2, 0.2, 0.2)
    plane[8, 8, :3] = 50.0
    cleaned = shown(plane, Denoise(frame=replace(Denoise().frame, guides=DenoisingGuides.NONE)))
    assert float(cleaned[8, 8, 0]) < 1.0
    assert_pixels_close(cleaned[2, 2, :3], plane[2, 2, :3], atol=5e-2)


def test_sharpening_raises_an_edge_and_less_of_it_under_more_exposure(shown: EffectPreview) -> None:
    """An even picture stays. The bright side of a step gets brighter, and not as much where four stops come after it."""
    even, step = _even(12, 0.3, 0.3, 0.3), _even(12, 0.1, 0.1, 0.1)
    step[:, 6:, :3] = 0.9
    record = Sharpen(sharpness=1.0, radius=1.0 / 6.0)
    assert_pixels_close(shown(even, record), even, atol=1e-4)
    raised, held = (float(shown(step, record, hidden={LATER.key: later})[6, 6, 0]) - 0.9 for later in (1.0, 16.0))
    assert raised > 0.05
    assert held < raised


# --- [LENS]


def test_aperture_diffraction_spreads_what_is_brighter_than_its_threshold(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """A dim lamp is written as it is without the effect, and a bright one lights pixels it does not reach itself."""
    assert camera_scene.camera is not None
    camera_scene.camera.location.z = 4.0
    _, light = emission_plane(camera_scene, size=0.4, name="Lamp")
    use_cycles(camera_scene, resolution=(32, 32), film_transparent=False)
    render, path, catalog = camera_scene.render, tmp_path / "lamp.exr", EffectCatalog(phases=(Phase(key="lens", members=(aperture_diffraction,)),))
    render.filepath = str(path)
    render.image_settings.file_format, render.image_settings.color_mode, render.image_settings.color_depth = "OPEN_EXR", "RGBA", "32"
    record = ApertureDiffraction(pupil=replace(ApertureDiffraction().pupil, core=0.1))
    owner = settled(SceneEffects(camera_scene, catalog, "studio").place(Entry(record))).owner
    assert isinstance(owner, bpy.types.SceneCompositorEffect)

    def written(gain: float) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
        light.default_value = (0.4 * gain, 0.3 * gain, 0.2 * gain, 1.0)

        def rendered(*, starred: bool) -> NDArray[numpy.float32]:
            owner.enable_for_render = starred
            settled(StagedRender(catalog=catalog).render(camera_scene, RenderCall(write=True), namespace="studio"))
            return read_exr(path)

        return rendered(starred=False), rendered(starred=True)

    plain, dim = written(1.0)
    assert_pixels_close(dim, plain, atol=1e-4)
    plain, bright = written(32.0)
    assert float(bright[plain[..., 0] == 0.0, :3].sum()) > 0.01


def test_a_blurred_point_keeps_its_light_at_a_radius_between_whole_pixels(shown: EffectPreview) -> None:
    """The middle of a point blurred by 2.25 pixels lies between those of 2 and 3, where Blender's own node rounds down. A fringe parts red from blue, and a closed iris blurs nothing."""
    point = _even(32, 0.0, 0.0, 0.0)
    point[16, 16, :3] = 10.0

    def blurred(radius: float, fringe: float = 0.0, obstruction: float = 0.0) -> NDArray[numpy.float32]:
        return shown(point, Defocus(focus=FocusMode.UNIFORM, max_blur=radius / 32.0, fringe=fringe, iris=Iris(blades=6, obstruction=obstruction)))

    wide, between, narrow = map(blurred, (3.0, 2.25, 2.0))
    numpy.testing.assert_allclose([picture[..., :3].sum(axis=(0, 1)) for picture in (wide, between, narrow)], numpy.full((3, 3), 10.0), atol=2e-3)
    assert wide[16, 16, 0] < between[16, 16, 0] < narrow[16, 16, 0] < 10.0
    assert_pixels_close(between[..., 0], between[..., 2], label="without fringe")
    fringed = blurred(4.0, fringe=0.35)
    assert not numpy.allclose(fringed[..., 0], fringed[..., 2], atol=1e-3)
    assert_pixels_close(blurred(4.0, obstruction=1.0), point, label="closed iris")


def test_defocus_takes_the_iris_of_the_camera(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """Depth of field at f/4 through seven blades. A camera at f/0 has no iris to take."""
    commands, focus = EffectCommands(catalog=EffectCatalog(phases=(Phase(key="lens", members=(defocus,)),))), _camera(camera_scene).dof
    addon = registered((commands,))
    focus.aperture_fstop, focus.aperture_blades = 4.0, 7
    placed = settled(commands.on(addon, camera_scene).place(Entry(Defocus())))
    (command,) = defocus.registers
    assert isinstance(command, Operator)
    name, chosen = addon.name(bpy.types.Operator, command.key), {"name": placed.owner.name}
    assert settled(call_operator(name, chosen)) == {"FINISHED"}
    record = settled(placed.read()).record
    assert (record.depth_of_field.f_stop, record.iris.blades) == (4.0, 7)
    focus.aperture_fstop = 0.0
    fault, *_ = refused(call_operator(name, chosen), Reason.FAILED, cause=RuntimeError)
    assert "positive f-numbers" in str(fault.cause)


def test_a_straight_lens_and_even_light_show_no_distortion_and_no_fringe(shown: EffectPreview) -> None:
    """Colors a lens parts come together again where the picture is the same all around, edges included."""
    ramp = _even(16, 0.0, 0.0, 0.3)
    ramp[..., 0], ramp[..., 1] = numpy.linspace(0.1, 0.9, 16)[None, :], numpy.linspace(0.2, 0.8, 16)[:, None]
    assert_pixels_close(shown(ramp, LensDistortion(distortion=0.0))[2:-2, 2:-2], ramp[2:-2, 2:-2], atol=2e-3, label="straight")
    even, (aberration,) = _even(12, 0.35, 0.25, 0.15), lens_distortion.starts
    assert_pixels_close(shown(even, aberration.record), even, atol=2e-3, label=aberration.name)


def test_natural_vignette_follows_the_fourth_power_of_the_cosine(shown: EffectPreview, camera_scene: bpy.types.Scene) -> None:
    """Light falls off by the angle at which it enters the scene camera, whose lens and sensor give the angle of each pixel."""
    optics, plane = _camera(camera_scene), _even(12, 0.35, 0.25, 0.15)
    optics.lens = 24.0
    across = (numpy.arange(12) + 0.5 - 6.0) / 12.0 * optics.sensor_width
    squared = optics.lens**2 / (optics.lens**2 + across**2 + across[:, None] ** 2)
    assert camera_scene.camera is not None
    darkened = shown(plane, Vignette(), viewpoint=camera_scene.camera)
    assert_pixels_close(darkened[..., :3], plane[..., :3] * (squared**2)[..., None], atol=2e-3)
    assert_pixels_close(darkened[..., 3], plane[..., 3], atol=1e-5, label="alpha")


def test_a_drawn_vignette_darkens_the_corners_by_its_amount_and_spares_highlights(shown: EffectPreview) -> None:
    """At no amount the picture stays, and light above one keeps more of itself the more highlights are spared."""
    drawn = Vignette(falloff=VignetteFalloff.SHAPED, shape=MaskShape(size=(0.4, 0.4), feather=0.3))
    even, bright = _even(12, 0.35, 0.25, 0.15), _even(12, 2.0, 2.0, 2.0)
    darkened = shown(even, drawn)
    assert darkened[6, 6, 0] > darkened[0, 0, 0]
    assert_pixels_close(shown(even, replace(drawn, amount=0.0)), even)
    corner, spared = (shown(bright, replace(drawn, amount=0.8, highlights=share))[0, 0, 0] for share in (0.0, 0.7))
    assert spared > corner


# --- [SCENE]


def test_a_picture_is_left_where_it_lies_until_it_is_moved(shown: EffectPreview) -> None:
    """A transform at its first values passes every pixel, a small patch of another color among them."""
    plane = numpy.full((12, 16, 4), (0.2, 0.4, 0.6, 1.0), dtype=numpy.float32)
    plane[4:7, 9:11, :3] = (0.7, 0.1, 0.3)
    assert_pixels_close(shown(plane, Transform()), plane, atol=2e-3)


def test_flares_and_noise_add_light_and_fog_past_its_cutoff_hides_nothing(shown: EffectPreview) -> None:
    """A flare is brightest at its source and takes no light away anywhere."""
    dark, fog = _even(16, 0.05, 0.05, 0.05), Fog(visibility=1.0)
    flared = shown(dark, LensFlare(source=LightSource(position=(0.5, 0.5))))
    assert flared[8, 8, 0] > 0.05
    assert flared[..., :3].min() >= 0.05 - 1e-4
    assert not numpy.allclose(shown(dark, FractalNoise())[..., :3], dark[..., :3], atol=1e-4)
    assert_pixels_close(shown(dark, replace(fog, cutoff=replace(fog.cutoff, use=True, distance=0.0))), dark)


@pytest.mark.parametrize(
    "record, reason",
    [
        pytest.param(Transform(corner_pin=CornerPin(use=True, top_right=(1.0, 0.0), bottom_right=(1.0, 1.0))), Reason.OUTSIDE, id="crossed-corners"),
        pytest.param(LensFlare(source=LightSource(kind=SourceKind.OBJECT)), Reason.ABSENT, id="flare-of-no-object"),
    ],
)
def test_an_effect_refuses_values_no_scene_can_show(shown: EffectPreview, camera_scene: bpy.types.Scene, record: CompositorRecord, reason: Reason) -> None:
    """The fault leaves nothing in the stack."""
    refused(shown.offering(type(record)).place(Entry(record)), reason)
    assert not camera_scene.compositor_effects


@pytest.mark.parametrize(
    "record, camera_type",
    [
        pytest.param(Transform(perspective=Perspective(heading=0.25)), "ORTHO", id="tilt"),
        pytest.param(LensFlare(source=LightSource(kind=SourceKind.SUN, object=IdName(name="Camera"))), "ORTHO", id="sun"),
        pytest.param(Fog(), "PANO", id="fog"),
    ],
)
def test_an_effect_waits_for_a_camera_that_can_show_it(shown: EffectPreview, camera_scene: bpy.types.Scene, record: CompositorRecord, camera_type: Literal["ORTHO", "PANO"]) -> None:
    """A camera without the perspective an effect counts on is refused, and one with it is not."""
    camera, effects = _camera(camera_scene), shown.offering(type(record))
    camera.type = camera_type
    refused(effects.place(Entry(record)), Reason.UNMET)
    assert not camera_scene.compositor_effects
    camera.type = "PERSP"
    settled(effects.place(Entry(record)))


# --- [COVERAGE]


@pytest.mark.parametrize(
    "record",
    [
        pytest.param(Sharpen(sharpness=1.5, radius=0.05), id="sharpen"),
        pytest.param(Bloom(scatter=0.25), id="bloom"),
        pytest.param(Glare(), id="glare"),
        pytest.param(LensDistortion(distortion=0.0, axial=0.05), id="axial-fringe"),
        pytest.param(DigitalGlitch(coverage=0.0, dispersion=0.05), id="parted-colors"),
        pytest.param(AnalogDamage(reception=replace(AnalogDamage().reception, noise=0.0, chroma_noise=0.0, ringing=1.0), tube=replace(AnalogDamage().tube, use=False)), id="signal"),
        pytest.param(
            AnalogDamage(
                reception=replace(AnalogDamage().reception, use=False),
                tube=replace(AnalogDamage().tube, curvature=0.0, scanlines=replace(AnalogDamage().tube.scanlines, use=False), glow=replace(AnalogDamage().tube.glow, use=True, radius=0.05)),
            ),
            id="tube-glow",
        ),
    ],
)
def test_a_soft_white_figure_is_lost_against_white(shown: EffectPreview, record: CompositorRecord) -> None:
    """A white disc that fades out, laid over white after the effect, leaves no rim and no mark beside it. Colors that part keep their mean."""
    covered = numpy.clip((0.3 - numpy.hypot(*(numpy.indices((64, 64)) - 31.5)) / 64.0) * 8.0, 0.0, 1.0)
    lit = shown(numpy.repeat(covered[..., None], 4, axis=-1).astype(numpy.float32), record)
    numpy.testing.assert_allclose(lit[..., :3].mean(axis=-1) + 1.0 - lit[..., 3], 1.0, atol=1e-2)


def test_a_drawn_shape_leaves_the_picture_around_it(shown: EffectPreview) -> None:
    """A white ellipse covers the middle, and the corners show the picture it was drawn on."""
    plane = _even(16, 0.2, 0.4, 0.6)
    drawn = shown(plane, Shape())
    assert_pixels_close(drawn[8, 8], numpy.ones(4, dtype=numpy.float32), atol=2e-3, label="ellipse")
    assert_pixels_close(drawn[0, 0], plane[0, 0], atol=2e-3, label="corner")
