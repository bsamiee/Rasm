"""Render overscan, output paths, format settings, and proxy pixels."""

from copy import replace
import datetime
from fractions import Fraction
from pathlib import Path
from typing import Literal

import bpy
from expression import Error, NOTHING, Ok, Some
import gpu
import msgspec
import numpy
import PyOpenColorIO
import pytest
from rasm.image_data.sources.proxies import LongestSide, proxied, restored, Scaled

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import BlendFile
from rasm.blender_host.scenes import add_file_output
from rasm.datablocks.errors import BlenderReason
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.rasters.geometry.frames import Rectangle
from rasm.records.faults import Reason
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.errors import OutputReason
from rasm.render_outputs.formats.images import code_step, OutputFormat, rounds_straight
from rasm.render_outputs.formats.video import validate_hdr_video, VideoFormat
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.framing.regions import capacity, Framing, RenderRegion, Whole
from rasm.render_outputs.paths.templates import OutputPath, ScenePaths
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


def test_framing_bounds_overscan_grown_and_recovery(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """Scale camera shifts with overscan and restore native framing."""
    frame_size = FrameSize()
    active = registered((frame_size,))
    framed = settled(frame_size.bound(active))

    scene = camera_scene
    assert scene.camera is not None
    cam_data = scene.camera.data
    assert isinstance(cam_data, bpy.types.Camera)
    cam_data.sensor_width = 36.0
    cam_data.shift_x, cam_data.shift_y = 0.2, -0.15

    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 100, 50, 100
    framed.attached.struct(scene).overscan = 0.1

    bigger, covered = settled(framed.grown(scene))
    assert covered == bigger.size == (scene.render.resolution_x, scene.render.resolution_y) == (120, 60)
    assert (cam_data.sensor_width, cam_data.shift_x, cam_data.shift_y) == pytest.approx((43.2, 1.0 / 6.0, -0.125), rel=1e-4)
    assert settled(framed.base(scene)).is_some()

    assert settled(framed.recovery.reverted(scene)) is True
    assert (scene.render.resolution_x, scene.render.resolution_y) == (100, 50)
    assert (cam_data.sensor_width, cam_data.shift_x, cam_data.shift_y) == pytest.approx((36.0, 0.2, -0.15), rel=1e-4)
    assert settled(framed.base(scene)) == NOTHING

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


@pytest.mark.parametrize("device", ["GPU", "CPU"])
def test_compositor_capacity_enforces_device_limit(camera_scene: bpy.types.Scene, device: Literal["GPU", "CPU"], tmp_path: Path) -> None:
    """Compare compositor limits with a native cropped GPU render."""
    camera_scene.render.compositor_device = device
    region = Rectangle(right=0.5)

    def compare_limits(device_limit: int, final_limit: int) -> None:
        settled(capacity(camera_scene, (device_limit, 32)))
        refused(capacity(camera_scene, (device_limit + 1, 32)), Reason.OUTSIDE)
        settled(capacity(camera_scene, (final_limit, 32), interactive=True))
        cropped = Framing(resolution_x=final_limit + 1, resolution_y=32, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0, extent=RenderRegion(region=region, crop=True))
        settled(capacity(camera_scene, cropped.pixels()))
        refused(capacity(camera_scene, cropped.bounds[0], interactive=True), Reason.OUTSIDE)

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


def test_output_path_composition_versioning_and_node_paths(registered: Registered, scene: bpy.types.Scene, render_output_directory: Path, blend_file: BlendFile) -> None:
    """Compose literal paths and advance the latest existing take."""
    paths_ext = ScenePaths()
    active = registered((paths_ext,))
    pathed = settled(paths_ext.bound(active))
    source = replace(blend_file, path=blend_file.path.with_name("ACME_sh010.blend"))
    source.save()
    outputs = pathed.attached.struct(scene)
    outputs.stem = "{project}_{shot}"
    outputs.template = "{project}/{shot}/v{version:3}/{layer}/{pass}/{frame:4}"
    outputs.version = 2

    day = datetime.date(2026, 5, 1)

    path = settled(OutputPath.of(outputs, scene, (render_output_directory.as_posix(), render_output_directory), Some(source.path), day))
    literal_path = settled(path.literal("ViewLayer", Output.BEAUTY, Some("Image"), 12, suffix=Some(".exr")))
    assert literal_path == render_output_directory / "ACME" / "sh010" / "v002" / "ViewLayer" / "Image" / "0012.exr"

    assert settled(path.literal("ViewLayer", Output.BEAUTY, Some("Color {camera}"), 12, suffix=Some(".exr"))) == literal_path.parent.parent / "Color {camera}" / literal_path.name
    old = literal_path.parent.parent.parent.parent / "v009" / "ViewLayer" / "Diffuse" / literal_path.name
    for taken in (literal_path, old):
        taken.parent.mkdir(parents=True)
        taken.touch()
    assert path.next_version(scene) == 10

    layered = settled(pathed.node(path, "ViewLayer", Output.BEAUTY, ("Image", "Diffuse"), layered=True))
    assert layered.items == ("Image", "Diffuse")
    assert layered.members[pathed.directory] == render_output_directory.as_posix()
    assert layered.members[pathed.file_name] == "ACME/sh010/v002/ViewLayer/beauty/####"

    split = settled(pathed.node(path, "ViewLayer", Output.DATA, ("Depth", "Normal"), layered=False))
    assert not split.members[pathed.file_name]
    assert split.items == ("ACME/sh010/v002/ViewLayer/Depth/####", "ACME/sh010/v002/ViewLayer/Normal/####")

    refused(OutputPath.of(outputs, scene, (render_output_directory.as_posix(), render_output_directory), NOTHING, day), BlenderReason.REQUIRED)


@pytest.mark.parametrize(
    "output, layered, file_format, depth, codec",
    [(Output.BEAUTY, True, "OPEN_EXR_MULTILAYER", "16", "DWAB"), (Output.DATA, False, "OPEN_EXR", "32", "ZIP"), (Output.MATTE, True, "OPEN_EXR_MULTILAYER", "32", "ZIP")],
)
def test_output_format_exr_policy(output: Output, file_format: str, depth: str, codec: str, *, layered: bool) -> None:
    """Apply depth, codec, and multipart policy per output class."""
    fmt = settled(OutputFormat.exr(output, layered=layered))
    assert (fmt.file_format, fmt.color_depth, fmt.exr_codec, fmt.layered) == (file_format, depth, codec, layered)
    assert fmt.use_exr_interleave is (False if layered else msgspec.UNSET)


def test_output_format_refuses_preview_and_validates_hdr_video(scene: bpy.types.Scene) -> None:
    """Refuse preview EXR and read back native FFmpeg settings."""
    refused(OutputFormat.exr(Output.PREVIEW, layered=False), Reason.OUTSIDE)
    scene.render.image_settings.media_type = "VIDEO"
    scene.render.image_settings.color_depth = "8"
    ffmpeg = scene.render.ffmpeg
    settled(VideoFormat(format="MPEG4", codec="H264", gopsize=7, encoder="SOFTWARE").applied(ffmpeg))
    stored = VideoFormat.stored(ffmpeg)
    assert (stored.format, stored.codec, stored.gopsize, stored.encoder) == ("MPEG4", "H264", 7, "SOFTWARE")
    expected = Error(OutputReason.UNSUPPORTED_FORMAT) if scene.view_settings.is_hdr else Ok(None)
    assert validate_hdr_video(scene).map_error(lambda faults: faults[0].reason) == expected


def test_output_format_held_restoration_and_proxies(identity: Identity, scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Restore scoped output settings and reload both proxy dimensions."""
    data = settled(OutputFormat.exr(Output.DATA, layered=False))
    settings = scene.render.image_settings
    settings.file_format = "PNG"
    settings.color_mode = "RGBA"
    settings.color_depth = "8"
    assert code_step(settings) == pytest.approx(1.0 / 255.0)
    assert rounds_straight(settings)

    with data.held(settings) as applied:
        settled(applied)
        assert scene.render.image_settings.file_format == "OPEN_EXR"
        assert code_step(settings) == 0.0
        assert not rounds_straight(settings)
    assert (scene.render.image_settings.file_format, scene.render.image_settings.color_depth) == ("PNG", "8")

    assert Scaled().fitted(10, 5) == Some((5, 3))
    assert LongestSide(pixels=4).fitted(8, 4) == Some((4, 2))
    assert LongestSide(pixels=16).fitted(8, 4) == NOTHING

    src = tmp_path / "plate.png"
    pixels = numpy.full((8, 12, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    settled(ImageFile(pixels=pixels, colorspace="sRGB").written(src, Storage(depth=Depth.UINT8), {}, ocio_config))

    img = bpy.data.images.load(str(src))
    proxy_path = settled(proxied(img, identity.manifest.id, LongestSide(pixels=6), ocio_config))
    assert proxy_path.is_some()
    assert Path(img.filepath) == Path(proxy_path.value)
    assert tuple(img.size) == (6, 4)

    settled(restored(img, identity.manifest.id))
    assert Path(img.filepath) == src
    assert tuple(img.size) == (12, 8)
