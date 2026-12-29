"""Overscan, borders and fitted cameras, output paths and formats, and what a preflight refuses."""

from contextlib import ExitStack
from copy import replace
from fractions import Fraction
from pathlib import Path
from typing import Literal

import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import NOTHING, Ok, Option, Some
import gpu
from mathutils import Vector
import numpy
import pytest

from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Finished
from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import BlendFile
from rasm.blender_host.scenes import add_file_output
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.writes import write
from rasm.rasters.frames import Rectangle
from rasm.records.faults import Reason
from rasm.render.cameras import framed
from rasm.render.errors import RenderReason
from rasm.render.execution.preflight import file_audit, measure_view_layer, preflight
from rasm.render.formats import FORMATS, OutputFormat
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.resolution.framing import add_overscan, base_framing, Framing, remove_overscan
from rasm.render_jobs.outputs import Output
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FRAMING]


@pytest.mark.parametrize(
    "sensor_fit, size, aspect, expected",
    [
        ("AUTO", (200, 101), 1.0, Some(Fraction(240, 200))),
        ("AUTO", (101, 200), 1.0, Some(Fraction(240, 200))),
        ("HORIZONTAL", (101, 200), 1.0, Some(Fraction(121, 101))),
        ("VERTICAL", (200, 101), 2.0, Some(Fraction(121, 101))),
        ("AUTO", (10, 15), 2.0, Some(Fraction(12, 10))),
        ("AUTO", (0, 0), 1.0, NOTHING),
    ],
)
def test_framing_growth_exact_fractions_across_sensor_fits_and_pixel_aspect(
    sensor_fit: Literal["AUTO", "HORIZONTAL", "VERTICAL"], size: tuple[int, int], aspect: float, expected: Option[Fraction]
) -> None:
    """Derive exact overscan growth across camera fits and pixel aspects, and none for an empty frame."""
    camera = bpy.data.cameras.new("GrowthCam")
    camera.sensor_fit = sensor_fit
    framing = Framing(resolution_x=size[0], resolution_y=size[1], resolution_percentage=100, pixel_aspect_x=aspect, pixel_aspect_y=1.0, density=1.0, overscan=0.1)
    assert framing.growth(camera) == expected


@pytest.mark.parametrize(
    "kind, share, size, grown, lens, widened",
    [
        ("PERSP", 0.1, (100, 50), (120, 60), {"sensor_width": 36.0, "shift_x": 0.2, "shift_y": -0.15}, {"sensor_width": 43.2, "shift_x": 1.0 / 6.0, "shift_y": -0.125}),
        ("ORTHO", 0.25, (100, 60), (150, 90), {"ortho_scale": 5.0}, {"ortho_scale": 7.5}),
        ("PANO", 0.1, (100, 50), (120, 60), {"sensor_width": 36.0, "shift_x": 0.2}, {"sensor_width": 36.0, "shift_x": 0.2}),
    ],
)
def test_overscan_widens_a_camera_around_its_center_and_is_taken_back(
    camera_scene: bpy.types.Scene, kind: str, share: float, size: tuple[int, int], grown: tuple[int, int], lens: dict[str, float], widened: dict[str, float]
) -> None:
    """Scale the camera with its frame, a panorama apart, and restore native framing."""
    camera, frame = camera_scene.camera, camera_scene.render
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    settled(write(optics, {"type": kind, **lens}))
    frame.resolution_x, frame.resolution_y, frame.resolution_percentage = *size, 100

    bigger = settled(add_overscan(camera_scene, share, "studio"))
    assert bigger.picture_size == bigger.size == (frame.resolution_x, frame.resolution_y) == grown
    assert {name: getattr(optics, name) for name in lens} == pytest.approx(widened, rel=1e-4)
    original = settled(base_framing(camera_scene, "studio"))
    assert original is not None
    assert (original.size, original.overscan) == (size, share)

    assert settled(remove_overscan(camera_scene, "studio"))
    assert (frame.resolution_x, frame.resolution_y) == size
    assert {name: getattr(optics, name) for name in lens} == pytest.approx(lens, rel=1e-4)
    assert settled(base_framing(camera_scene, "studio")) is None


def test_framing_bounds_a_border_and_refuses_sizes_blender_cannot_render() -> None:
    """Count the pixels inside a border, and refuse a frame without pixels or past the largest resolution."""
    frame = Framing(resolution_x=200, resolution_y=100, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0)
    bordered = replace(frame, border=Rectangle(left=0.25, bottom=0.1, right=0.75, top=0.9), crop=True)
    canvas, roi = bordered.bounds
    assert canvas == (200, 100)
    assert (roi.xbegin, roi.xend, roi.ybegin, roi.yend) == (50, 150, 10, 90)
    assert bordered.pixels() == (100, 80)

    refused(replace(frame, resolution_x=4, resolution_y=4, resolution_percentage=10).rendered(), Reason.OUTSIDE)
    refused(replace(frame, resolution_x=65536, resolution_y=65536, overscan=0.5).rendered(), Reason.OUTSIDE)


def test_a_framed_camera_holds_every_point_between_its_clip_planes(camera_scene: bpy.types.Scene) -> None:
    """Fit an off-axis camera to world points, and refuse one point alone and one that is no number."""
    camera = camera_scene.camera
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    optics.sensor_width, optics.shift_x, optics.shift_y = 72.0, 0.1, -0.05
    depsgraph = bpy.context.evaluated_depsgraph_get()
    points = numpy.array([[-1.0, 0.0, -1.0], [1.0, 0.0, 1.0], [0.0, 2.0, 0.0]], dtype=numpy.float32)

    settled(framed(camera, points, depsgraph))

    evaluated = camera.evaluated_get(depsgraph)
    depths = tuple(world_to_camera_view(camera_scene, evaluated, Vector(point)).z for point in points.tolist())
    assert optics.clip_start <= min(depths) < max(depths) <= optics.clip_end
    assert (optics.clip_start, optics.clip_end) == pytest.approx((min(depths), max(depths)), abs=1e-5)
    refused(framed(camera, points[:1], depsgraph), Reason.OUTSIDE)
    refused(framed(camera, numpy.array([[numpy.nan, 0.0, 0.0], [1.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)


# --- [OUTPUTS]


def test_output_path_composition_versioning_and_file_output_paths(scene: bpy.types.Scene, render_output_directory: Path, blend_file: BlendFile) -> None:
    """Compose literal paths, advance the latest existing take, and refuse a file nobody saved."""
    template, source = "{project}/{shot}/v{version:3}/{layer}/{pass}/{frame:4}", blend_file.path.with_name("ACME_sh010.blend")
    path = settled(OutputPath.of(scene, template, folder=render_output_directory, version=2, file=source))
    literal_path = settled(path.file("ViewLayer", Output.BEAUTY, 12, item="Image", suffix=".exr"))
    assert literal_path == render_output_directory / "ACME" / "sh010" / "v002" / "ViewLayer" / "Image" / "0012.exr"

    assert settled(path.file("ViewLayer", Output.BEAUTY, 12, item="Color {camera}", suffix=".exr")) == literal_path.parent.parent / "Color {camera}" / literal_path.name
    old = literal_path.parents[3] / "v009" / "ViewLayer" / "Diffuse" / literal_path.name
    for taken in (literal_path, old):
        taken.parent.mkdir(parents=True)
        taken.touch()
    assert path.next_version(scene) == 10

    assert path.root == render_output_directory.as_posix()
    assert settled(path.template("ViewLayer", Output.BEAUTY)) == "ACME/sh010/v002/ViewLayer/beauty/####"
    assert settled(path.template("ViewLayer", Output.DATA, "Depth")) == "ACME/sh010/v002/ViewLayer/Depth/####"

    refused(OutputPath.of(scene, template, folder=render_output_directory, version=2), BlenderReason.REQUIRED)


@pytest.mark.parametrize(
    "output, layered, file_format, depth, codec",
    [(Output.BEAUTY, True, "OPEN_EXR_MULTILAYER", "16", "DWAB"), (Output.DATA, False, "OPEN_EXR", "32", "ZIP"), (Output.MATTE, True, "OPEN_EXR_MULTILAYER", "32", "ZIP")],
)
def test_output_format_exr_policy(output: Output, file_format: str, depth: str, codec: str, *, layered: bool) -> None:
    """Apply depth, codec, and multipart policy per output class."""
    fmt = settled(OutputFormat.exr(output, layered=layered))
    assert (fmt.file_format, fmt.values["color_depth"], fmt.values["exr_codec"], fmt.layered) == (file_format, depth, codec, layered)
    assert fmt.values.get("use_exr_interleave") is (False if layered else None)


def test_output_format_refuses_preview_and_a_preset_returns_the_encoder_of_a_movie(registered: Registered, scene: bpy.types.Scene) -> None:
    """Refuse preview EXR and read back native FFmpeg settings."""
    refused(OutputFormat.exr(Output.PREVIEW, layered=False), Reason.OUTSIDE)
    addon, ffmpeg = registered(()), scene.render.ffmpeg
    settled(write(scene.render, {"image_settings.media_type": "VIDEO", "ffmpeg.format": "MPEG4", "ffmpeg.codec": "H264", "ffmpeg.gopsize": 7, "ffmpeg.encoder": "SOFTWARE"}))
    stored = settled(FORMATS.current(addon, bpy.context))
    settled(write(ffmpeg, {"format": "MKV", "codec": "H265", "gopsize": 12}))

    settled(FORMATS.apply(addon, bpy.context, stored))

    assert (ffmpeg.format, ffmpeg.codec, ffmpeg.gopsize, ffmpeg.encoder) == ("MPEG4", "H264", 7, "SOFTWARE")


def test_output_format_held_restoration(scene: bpy.types.Scene) -> None:
    """State how an 8-bit and a float format round, and restore the first once the scope that wrote the other closes."""
    settings = scene.render.image_settings
    settled(write(settings, {"file_format": "PNG", "color_mode": "RGBA", "color_depth": "8"}))
    png = OutputFormat.stored(settings)
    assert png.code_step == pytest.approx(1.0 / 255.0)
    assert png.rounds_straight

    with ExitStack() as scope:
        settled(write(settings, settled(OutputFormat.exr(Output.DATA, layered=False)).values, scope=scope))
        exr = OutputFormat.stored(settings)
        assert (settings.file_format, exr.code_step, exr.rounds_straight) == ("OPEN_EXR", 0.0, False)
    assert (settings.file_format, settings.color_depth) == ("PNG", "8")


# --- [PREFLIGHT]


@pytest.mark.parametrize("device", ["GPU", "CPU"])
def test_compositor_capacity_enforces_device_limit(camera_scene: bpy.types.Scene, device: Literal["GPU", "CPU"], tmp_path: Path) -> None:
    """Compare compositor limits with a native cropped GPU render."""
    render = camera_scene.render
    render.compositor_device, render.resolution_y, render.resolution_percentage = device, 32, 100
    plain, region = Framing.of(render), Rectangle(right=0.5)
    add_file_output(camera_scene, tmp_path)

    def compare_limits(device_limit: int, final_limit: int) -> None:
        settled(preflight(camera_scene, framing=replace(plain, resolution_x=device_limit)))
        refused(preflight(camera_scene, framing=replace(plain, resolution_x=device_limit + 1)), Reason.OUTSIDE)
        settled(preflight(camera_scene, framing=replace(plain, resolution_x=final_limit), interactive=True))
        cropped = replace(plain, resolution_x=final_limit + 1, border=region, crop=True)
        settled(preflight(camera_scene, framing=cropped))
        refused(preflight(camera_scene, framing=cropped, interactive=True), Reason.OUTSIDE)

    match device:
        case "GPU":
            gpu.init()
            device_limit = gpu.capabilities.max_texture_size_get()
            native_gpu_final_limit = 8192
            compare_limits(device_limit, min(device_limit, native_gpu_final_limit))
            render.resolution_x = native_gpu_final_limit + 1
            render.use_border = render.use_crop_to_border = True
            render.border_max_x = region.right
            assert bpy.ops.render.render() == {"FINISHED"}
            (image,) = tmp_path.glob("*.exr")
            assert read_exr(image).shape == (32, native_gpu_final_limit // 2, 4)
        case "CPU":
            compare_limits(32768, 32768)


@pytest.mark.parametrize(
    "display, codec, depth, faults",
    [
        ("sRGB", "H264", "8", ()),
        ("Rec.2100-PQ", "H264", "8", ((RenderReason.UNSUPPORTED_FORMAT, "H264"), (RenderReason.UNSUPPORTED_FORMAT, "8"))),
        ("Rec.2100-PQ", "H264", "10", ((RenderReason.UNSUPPORTED_FORMAT, "H264"),)),
        ("Rec.2100-PQ", "H265", "8", ((RenderReason.UNSUPPORTED_FORMAT, "8"),)),
        ("Rec.2100-PQ", "H265", "10", ()),
    ],
)
def test_an_hdr_movie_takes_a_codec_and_a_depth_that_keep_its_range(scene: bpy.types.Scene, display: str, codec: str, depth: str, faults: tuple[tuple[RenderReason, str], ...]) -> None:
    """Refuse a movie for an HDR display in 8 bits or in a codec without HDR, which one for an ordinary display takes."""
    settled(write(scene.render, {"image_settings.media_type": "VIDEO", "image_settings.color_depth": depth, "ffmpeg.format": "MPEG4", "ffmpeg.encoder": "SOFTWARE", "ffmpeg.codec": codec}))
    settled(write(scene, {"display_settings.display_device": display}))
    assert tuple((fault.reason, fault.subject) for fault in preflight(scene).swap().default_value(())) == faults


def test_preflight_audits_missing_files_empty_slots_nodes_and_measures_geometry(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Report exact missing references and evaluated mesh counts."""
    settled(file_audit())
    mesh = bpy.data.meshes.new("AuditMesh")
    mesh.from_pydata([(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], [], [(0, 1, 2, 3)])
    mesh.materials.append(None)
    scene.collection.objects.link(bpy.data.objects.new("AuditObj", mesh))
    tree = bpy.data.materials.new("BrokenMat").node_tree
    assert tree is not None
    for kind in (bpy.types.ShaderNodeTexImage, bpy.types.ShaderNodeGroup):
        tree.nodes.new(kind.__name__)
    image = bpy.data.images.new("GhostTex", width=2, height=2)
    image.source, image.filepath = "FILE", str(tmp_path / "missing.png")

    faults = refused(file_audit(), Reason.ABSENT)
    assert {(fault.reason, fault.member) for fault in faults} == {(Reason.ABSENT, member) for member in ("0", "image", "node_tree", str(tmp_path / "missing.png"))}

    addon = registered((ScenePaths.attachment,))
    properties: bpy.types.PropertyGroup = settled(ScenePaths.attachment.read(addon, scene))
    answer = measure_view_layer.run(Call(addon=addon, context=bpy.context, properties=properties))
    assert isinstance(answer, Ok)
    measured = answer.ok
    assert isinstance(measured, Finished)
    assert measured.reports[:4] == (("INFO", "Objects 1"), ("INFO", "Vertices 4"), ("INFO", "Faces 1"), ("INFO", "Triangles 2"))
