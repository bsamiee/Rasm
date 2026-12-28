"""Render overscan, camera framing, output paths, format settings, and proxy pixels."""

from fractions import Fraction
from pathlib import Path
from typing import Literal

import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import Error, NOTHING, Ok, Some
import gpu
from mathutils import Vector
import numpy
import PyOpenColorIO
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import BlendFile
from rasm.blender_host.scenes import add_file_output
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import use_original, use_proxy
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import Reason
from rasm.render.cameras.framing import framed, widened
from rasm.render.errors import RenderReason
from rasm.render.execution.preflight import preflight
from rasm.render.files.passes import node_paths
from rasm.render.formats import OutputFormat
from rasm.render.paths.templates import OutputPath
from rasm.render.resolution.overscan import add_overscan, base_framing, remove_overscan
from rasm.render.resolution.regions import Framing, RenderRegion, Whole
from rasm.render_jobs.outputs import Output
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FRAMING]


@pytest.mark.parametrize(
    "sensor_fit, res_x, res_y, aspect_x, aspect_y, overscan, expected",
    [
        ("AUTO", 200, 100, 1.0, 1.0, 0.1, Fraction(240, 200)),
        ("AUTO", 100, 200, 1.0, 1.0, 0.1, Fraction(240, 200)),
        ("HORIZONTAL", 100, 200, 1.0, 1.0, 0.1, Fraction(120, 100)),
        ("VERTICAL", 200, 100, 2.0, 1.0, 0.1, Fraction(120, 100)),
        ("AUTO", 10, 15, 2.0, 1.0, 0.1, Fraction(12, 10)),
    ],
)
def test_framing_growth_exact_fractions_across_sensor_fits_and_pixel_aspect(
    sensor_fit: Literal["AUTO", "HORIZONTAL", "VERTICAL"], res_x: int, res_y: int, aspect_x: float, aspect_y: float, overscan: float, expected: Fraction
) -> None:
    """Derive exact overscan growth across camera fits and pixel aspects."""
    camera = bpy.data.cameras.new("GrowthCam")
    camera.sensor_fit = sensor_fit
    framing = Framing(resolution_x=res_x, resolution_y=res_y, resolution_percentage=100, pixel_aspect_x=aspect_x, pixel_aspect_y=aspect_y, density=1.0, extent=Whole(overscan=overscan))
    assert framing.growth(camera) == Some(expected)


def test_framing_zero_axis_has_no_growth() -> None:
    """Leave growth absent for an empty frame."""
    camera = bpy.data.cameras.new("ZeroCam")
    zero_axis = Framing(resolution_x=0, resolution_y=0, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0, extent=Whole(overscan=0.1))
    assert zero_axis.growth(camera) == NOTHING


def test_framing_bounds_overscan_grown_and_recovery(camera_scene: bpy.types.Scene) -> None:
    """Scale camera shifts with overscan and restore native framing."""
    namespace = "studio"
    scene = camera_scene
    assert scene.camera is not None
    cam_data = scene.camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.sensor_width = 36.0
    cam_data.shift_x, cam_data.shift_y = 0.2, -0.15

    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 100, 50, 100

    bigger = settled(add_overscan(scene, 0.1, namespace))
    assert bigger.picture_size == bigger.size == (scene.render.resolution_x, scene.render.resolution_y) == (120, 60)
    assert (cam_data.sensor_width, cam_data.shift_x, cam_data.shift_y) == pytest.approx((43.2, 1.0 / 6.0, -0.125), rel=1e-4)
    assert settled(base_framing(scene, namespace)) is not None

    assert settled(remove_overscan(scene, namespace))
    assert (scene.render.resolution_x, scene.render.resolution_y) == (100, 50)
    assert (cam_data.sensor_width, cam_data.shift_x, cam_data.shift_y) == pytest.approx((36.0, 0.2, -0.15), rel=1e-4)
    assert settled(base_framing(scene, namespace)) is None

    bordered = Framing(
        resolution_x=200,
        resolution_y=100,
        resolution_percentage=100,
        pixel_aspect_x=1.0,
        pixel_aspect_y=1.0,
        density=1.0,
        extent=RenderRegion(region=Rectangle(left=0.25, bottom=0.1, right=0.75, top=0.9), crop=True),
    )
    canvas, roi = bordered.bounds
    assert canvas == (200, 100)
    assert (roi.xbegin, roi.xend, roi.ybegin, roi.yend) == (50, 150, 10, 90)
    assert bordered.pixels() == (100, 80)

    too_small = Framing(resolution_x=4, resolution_y=4, resolution_percentage=10, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0)
    refused(too_small.rendered(), Reason.OUTSIDE)
    too_large = Framing(resolution_x=65536, resolution_y=65536, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0, extent=Whole(overscan=0.5))
    refused(too_large.rendered(), Reason.OUTSIDE)


def test_cameras_widened_and_framed(scene: bpy.types.Scene) -> None:
    """`widened` preserves center on PERSP/ORTHO and returns `NOTHING` on PANO; `framed` fits clip planes."""
    persp = bpy.data.cameras.new("PerspCam")
    persp.sensor_width = 36.0
    persp.shift_x = 0.2
    persp.shift_y = -0.1
    snap_p = widened(persp, 2.0)
    assert snap_p.is_some()
    settled(snap_p.value.apply(persp).outcome)
    assert persp.sensor_width == pytest.approx(72.0)
    assert persp.shift_x == pytest.approx(0.1)
    assert persp.shift_y == pytest.approx(-0.05)

    ortho = bpy.data.cameras.new("OrthoCam")
    ortho.type = "ORTHO"
    ortho.ortho_scale = 5.0
    snap_o = widened(ortho, 1.5)
    assert snap_o.is_some()
    settled(snap_o.value.apply(ortho).outcome)
    assert ortho.ortho_scale == pytest.approx(7.5)

    pano = bpy.data.cameras.new("PanoCam")
    pano.type = "PANO"
    assert widened(pano, 1.2) == NOTHING

    cam_obj = bpy.data.objects.new("FitCam", persp)
    scene.collection.objects.link(cam_obj)
    scene.camera = cam_obj

    depsgraph = bpy.context.evaluated_depsgraph_get()
    pts = numpy.array([[-1.0, 0.0, -1.0], [1.0, 0.0, 1.0], [0.0, 2.0, 0.0]], dtype=numpy.float32)
    settled(framed(cam_obj, pts, depsgraph))
    evaluated = cam_obj.evaluated_get(depsgraph)
    depths = tuple(world_to_camera_view(scene, evaluated, Vector(point.tolist())).z for point in pts)
    assert persp.clip_start <= min(depths) < max(depths) <= persp.clip_end
    assert (persp.clip_start, persp.clip_end) == pytest.approx((min(depths), max(depths)), abs=1e-5)
    refused(framed(cam_obj, numpy.array([[0.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)
    refused(framed(cam_obj, numpy.array([[numpy.nan, 0.0, 0.0], [1.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)


@pytest.mark.parametrize("device", ["GPU", "CPU"])
def test_compositor_capacity_enforces_device_limit(camera_scene: bpy.types.Scene, device: Literal["GPU", "CPU"], tmp_path: Path) -> None:
    """Compare compositor limits with a native cropped GPU render."""
    camera_scene.render.compositor_device = device
    region = Rectangle(right=0.5)

    def compare_limits(device_limit: int, final_limit: int) -> None:
        def framed(width: int, extent: RenderRegion | None = None) -> Framing:
            return Framing(resolution_x=width, resolution_y=32, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0, extent=extent or Whole())

        settled(preflight(camera_scene, framing=framed(device_limit)))
        refused(preflight(camera_scene, framing=framed(device_limit + 1)), Reason.OUTSIDE)
        settled(preflight(camera_scene, framing=framed(final_limit), interactive=True))
        cropped = framed(final_limit + 1, RenderRegion(region=region, crop=True))
        settled(preflight(camera_scene, framing=cropped))
        refused(preflight(camera_scene, framing=cropped, interactive=True), Reason.OUTSIDE)

    match device:
        case "GPU":
            gpu.init()
            device_limit = gpu.capabilities.max_texture_size_get()
            native_gpu_final_limit = 8192
            compare_limits(device_limit, min(device_limit, native_gpu_final_limit))
            add_file_output(camera_scene, tmp_path)
            camera_scene.render.resolution_x, camera_scene.render.resolution_y = native_gpu_final_limit + 1, 32
            camera_scene.render.resolution_percentage = 100
            camera_scene.render.use_border = camera_scene.render.use_crop_to_border = True
            camera_scene.render.border_max_x = region.right
            assert bpy.ops.render.render() == {"FINISHED"}
            (image,) = tmp_path.glob("*.exr")
            assert read_exr(image).shape == (32, native_gpu_final_limit // 2, 4)
        case "CPU":
            compare_limits(32768, 32768)


# --- [OUTPUTS]


def test_output_path_composition_versioning_and_node_paths(scene: bpy.types.Scene, render_output_directory: Path, blend_file: BlendFile) -> None:
    """Compose literal paths and advance the latest existing take."""
    source = blend_file.path.with_name("ACME_sh010.blend")
    template = "{project}/{shot}/v{version:3}/{layer}/{pass}/{frame:4}"
    path = settled(OutputPath.of(scene, template, folder=render_output_directory, version=2, file=source))
    literal_path = settled(path.file("ViewLayer", Output.BEAUTY, 12, item="Image", suffix=".exr"))
    assert literal_path == render_output_directory / "ACME" / "sh010" / "v002" / "ViewLayer" / "Image" / "0012.exr"

    assert settled(path.file("ViewLayer", Output.BEAUTY, 12, item="Color {camera}", suffix=".exr")) == literal_path.parent.parent / "Color {camera}" / literal_path.name
    old = literal_path.parent.parent.parent.parent / "v009" / "ViewLayer" / "Diffuse" / literal_path.name
    for taken in (literal_path, old):
        taken.parent.mkdir(parents=True)
        taken.touch()
    assert path.next_version(scene) == 10

    assert path.root == render_output_directory.as_posix()
    assert settled(node_paths(path, "ViewLayer", Output.BEAUTY, ("Image", "Diffuse"), layered=True)) == ("ACME/sh010/v002/ViewLayer/beauty/####", ("Image", "Diffuse"))
    split = settled(node_paths(path, "ViewLayer", Output.DATA, ("Depth", "Normal"), layered=False))
    assert split == ("", ("ACME/sh010/v002/ViewLayer/Depth/####", "ACME/sh010/v002/ViewLayer/Normal/####"))

    refused(OutputPath.of(scene, template, folder=render_output_directory, file=source.with_name("untitled.blend")), Reason.OUTSIDE)


@pytest.mark.parametrize(
    "output, layered, file_format, depth, codec",
    [(Output.BEAUTY, True, "OPEN_EXR_MULTILAYER", "16", "DWAB"), (Output.DATA, False, "OPEN_EXR", "32", "ZIP"), (Output.MATTE, True, "OPEN_EXR_MULTILAYER", "32", "ZIP")],
)
def test_output_format_exr_policy(output: Output, file_format: str, depth: str, codec: str, *, layered: bool) -> None:
    """Apply depth, codec, and multipart policy per output class."""
    fmt = settled(OutputFormat.exr(output, layered=layered))
    assert (fmt.file_format, fmt.values["color_depth"], fmt.values["exr_codec"], fmt.layered) == (file_format, depth, codec, layered)
    assert fmt.values.get("use_exr_interleave") is (False if layered else None)


def test_output_format_refuses_preview_and_validates_hdr_video(scene: bpy.types.Scene) -> None:
    """Refuse preview EXR, and an HDR movie in a codec that cannot hold it."""
    refused(OutputFormat.exr(Output.PREVIEW, layered=False), Reason.OUTSIDE)
    scene.render.image_settings.media_type = "VIDEO"
    scene.render.image_settings.color_depth = "8"
    settled(write(scene.render.ffmpeg, {"format": "MPEG4", "codec": "H264", "encoder": "SOFTWARE"}))
    expected = Error(RenderReason.UNSUPPORTED_FORMAT) if scene.view_settings.is_hdr else Ok(None)
    assert preflight(scene).map_error(lambda faults: faults[0].reason) == expected


def test_output_format_held_restoration_and_proxies(scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Restore scoped output settings and reload both proxy dimensions."""
    data = settled(OutputFormat.exr(Output.DATA, layered=False))
    settings = scene.render.image_settings
    settings.file_format = "PNG"
    settings.color_mode = "RGBA"
    settings.color_depth = "8"
    assert OutputFormat.stored(settings).code_step == pytest.approx(1.0 / 255.0)
    assert OutputFormat.stored(settings).rounds_straight

    with data.held(settings) as applied:
        settled(applied)
        assert scene.render.image_settings.file_format == "OPEN_EXR"
        assert OutputFormat.stored(settings).code_step == 0.0
        assert not OutputFormat.stored(settings).rounds_straight
    assert (scene.render.image_settings.file_format, scene.render.image_settings.color_depth) == ("PNG", "8")

    src = tmp_path / "plate.png"
    pixels = numpy.full((8, 12, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    settled(ImageFile(pixels=pixels, colorspace="sRGB").written(src, Storage(depth=Depth.UINT8), {}, ocio_config))

    img = bpy.data.images.load(str(src))
    proxy_path = settled(use_proxy(img, 6, ocio_config))
    assert proxy_path is not None
    assert Path(img.filepath) == proxy_path
    assert tuple(img.size) == (6, 4)

    settled(use_original(img))
    assert Path(img.filepath) == src
    assert tuple(img.size) == (12, 8)
