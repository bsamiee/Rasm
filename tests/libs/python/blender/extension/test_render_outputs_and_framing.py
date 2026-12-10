"""Render framing (`Framing`, `Overscan`, `Framed`, `capacity`), output paths (`OutputPath`, `Pathed`, `ScenePaths`), formats (`OutputFormat`, `code_step`, `rounds_straight`), and proxy downscaling."""

import datetime
from fractions import Fraction
from pathlib import Path

import bpy
from expression import NOTHING, Some
import numpy as np
import PyOpenColorIO
import pytest
from rasm_blender_testing.plugin import Registered

from rasm_extension.data import Identity, Refusal
from rasm_extension.render import (
    capacity,
    code_step,
    format_member,
    FrameSize,
    Framing,
    image_formats,
    LongestSide,
    OutputFormat,
    OutputPath,
    proxied,
    RenderRegion,
    restored,
    rounds_straight,
    Scaled,
    ScenePaths,
    Whole,
)
from rasm_imaging import Depth, ImageFile, Region, Storage
from rasm_records import Reason
from rasm_rendering import Output
from rasm_testing import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "sensor_fit, res_x, res_y, aspect_x, aspect_y, overscan, expected",
    [
        ("AUTO", 200, 100, 1.0, 1.0, 0.1, Fraction(240, 200)),
        ("AUTO", 100, 200, 1.0, 1.0, 0.1, Fraction(240, 200)),
        ("HORIZONTAL", 100, 200, 1.0, 1.0, 0.1, Fraction(120, 100)),
        ("VERTICAL", 200, 100, 2.0, 1.0, 0.1, Fraction(120, 100)),
        ("AUTO", 10, 15, 2.0, 1.0, 0.1, Fraction(12, 10)),
        ("AUTO", 100, 150, 2.0, 1.0, 0.1, Fraction(120, 100)),
    ],
)
def test_framing_growth_exact_fractions_across_sensor_fits_and_pixel_aspect(sensor_fit: str, res_x: int, res_y: int, aspect_x: float, aspect_y: float, overscan: float, expected: Fraction) -> None:
    """`Framing.growth` matches exact rational view-factor growth across `AUTO`, `HORIZONTAL`, `VERTICAL`, and non-square pixels."""
    camera = bpy.data.cameras.new("GrowthCam")
    camera.sensor_fit = sensor_fit  # type: ignore[assignment]
    framing = Framing(resolution_x=res_x, resolution_y=res_y, resolution_percentage=100, pixel_aspect_x=aspect_x, pixel_aspect_y=aspect_y, density=1.0, extent=Whole(overscan=overscan))
    assert framing.growth(camera) == Some(expected)

    zero_axis = Framing(resolution_x=0, resolution_y=0, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0, extent=Whole(overscan=0.1))
    assert zero_axis.growth(camera) == NOTHING


def test_framing_bounds_overscan_grown_recovery_and_compositor_capacity(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Framing.bounds` matches float32 border arithmetic, `Framed.grown` widens camera and restores via `Recovery`, and `capacity` enforces 8192 GPU / 32768 CPU bounds."""
    frame_size = FrameSize()
    active = registered((frame_size,))
    framed = settled(frame_size.bound(active))

    cam_data = bpy.data.cameras.new("MainCam")
    cam_data.sensor_width = 36.0
    cam_obj = bpy.data.objects.new("MainCam", cam_data)
    scene.collection.objects.link(cam_obj)
    scene.camera = cam_obj

    scene.render.resolution_x = 100
    scene.render.resolution_y = 50
    scene.render.resolution_percentage = 100
    framed.attached.struct(scene).overscan = 0.1

    bigger, covered = settled(framed.grown(scene))
    assert covered == (120, 60)
    assert bigger.size == (120, 60)
    assert scene.render.resolution_x == 120
    assert scene.render.resolution_y == 60
    assert cam_data.sensor_width == pytest.approx(36.0 * 1.2, rel=1e-4)
    assert settled(framed.base(scene)).is_some()

    assert settled(framed.recovery.reverted(scene)) is True
    assert scene.render.resolution_x == 100
    assert scene.render.resolution_y == 50
    assert cam_data.sensor_width == pytest.approx(36.0, rel=1e-4)
    assert settled(framed.base(scene)) == NOTHING

    bordered = Framing(
        resolution_x=200,
        resolution_y=100,
        resolution_percentage=100,
        pixel_aspect_x=1.0,
        pixel_aspect_y=1.0,
        density=1.0,
        extent=RenderRegion(region=Region(left=0.25, bottom=0.1, right=0.75, top=0.9), crop=True),
    )
    canvas, roi = bordered.bounds
    assert canvas == (200, 100)
    assert (roi.xbegin, roi.xend, roi.ybegin, roi.yend) == (50, 150, 10, 90)
    assert bordered.pixels() == (100, 80)

    too_small = Framing(resolution_x=4, resolution_y=4, resolution_percentage=10, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0)
    refused(too_small.rendered(), Reason.OUTSIDE)
    too_large = Framing(resolution_x=65536, resolution_y=65536, resolution_percentage=100, pixel_aspect_x=1.0, pixel_aspect_y=1.0, density=1.0, extent=Whole(overscan=0.5))
    refused(too_large.rendered(), Reason.OUTSIDE)

    scene.render.compositor_device = "GPU"
    settled(capacity(scene, (8192, 8192)))
    refused(capacity(scene, (8193, 100)), Reason.OUTSIDE)
    scene.render.compositor_device = "CPU"
    settled(capacity(scene, (32768, 100)))
    refused(capacity(scene, (32769, 100)), Reason.OUTSIDE)


def test_output_path_composition_versioning_and_node_paths(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`OutputPath` resolves blend-file stem tokens, escapes templates, increments `next_version`, and builds layered vs per-pass `NodePaths`."""
    paths_ext = ScenePaths()
    active = registered((paths_ext,))
    pathed = settled(paths_ext.bound(active))
    out_dir = tmp_path / "renders"
    out_dir.mkdir()
    assert bpy.context.preferences is not None
    prior_out = bpy.context.preferences.filepaths.render_output_directory
    bpy.context.preferences.filepaths.render_output_directory = str(out_dir)
    try:
        blend = tmp_path / "ACME_sh010.blend"
        assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
        outputs = pathed.attached.struct(scene)
        outputs.stem = "{project}_{shot}"
        outputs.template = "{project}/{shot}/v{version:3}/{layer}/{pass}/{frame:4}"
        outputs.version = 2

        day = datetime.date(2026, 5, 1)

        path = settled(OutputPath.of(outputs, scene, (out_dir.as_posix(), out_dir), Some(blend), day))
        literal_path = settled(path.literal("ViewLayer", Output.BEAUTY, Some("Image"), 12, suffix=Some(".exr")))
        assert literal_path == out_dir / "ACME" / "sh010" / "v002" / "ViewLayer" / "Image" / "0012.exr"

        literal_path.parent.mkdir(parents=True, exist_ok=True)
        literal_path.write_bytes(b"frame")
        assert path.next_version(scene) == 3

        layered = settled(pathed.node(path, "ViewLayer", Output.BEAUTY, ("Image", "Diffuse"), layered=True))
        assert layered.items == ("Image", "Diffuse")
        assert layered.members[pathed.directory] == out_dir.as_posix()
        assert "####" in layered.members[pathed.file_name]

        split = settled(pathed.node(path, "ViewLayer", Output.DATA, ("Depth", "Normal"), layered=False))
        assert not split.members[pathed.file_name]
        assert len(split.items) == 2
        assert "Depth" in split.items[0]
        assert "Normal" in split.items[1]

        refused(OutputPath.of(outputs, scene, (out_dir.as_posix(), out_dir), NOTHING, day), Refusal.REQUIRED)
    finally:
        bpy.context.preferences.filepaths.render_output_directory = prior_out


def test_output_format_exr_policies_held_restoration_and_proxies(identity: Identity, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`OutputFormat.exr` selects DWAB 16-bit for beauty and ZIP 32-bit for data/matte while refusing preview; `held` restores prior settings; `proxied`/`restored` round-trip."""
    beauty = settled(OutputFormat.exr(Output.BEAUTY, layered=True))
    assert (beauty.file_format, beauty.color_depth, beauty.exr_codec, beauty.layered) == ("OPEN_EXR_MULTILAYER", "16", "DWAB", True)
    data = settled(OutputFormat.exr(Output.DATA, layered=False))
    assert (data.file_format, data.color_depth, data.exr_codec, data.layered) == ("OPEN_EXR", "32", "ZIP", False)
    matte = settled(OutputFormat.exr(Output.MATTE, layered=True))
    assert (matte.file_format, matte.color_depth, matte.exr_codec) == ("OPEN_EXR_MULTILAYER", "32", "ZIP")
    refused(OutputFormat.exr(Output.PREVIEW, layered=False), Reason.OUTSIDE)

    settings = scene.render.image_settings
    settings.file_format = "PNG"
    settings.color_mode = "RGBA"
    settings.color_depth = "8"
    assert code_step(settings) == pytest.approx(1.0 / 255.0)
    assert rounds_straight(settings) is True
    assert format_member(bpy.types.RenderSettings) == Some("image_settings")
    assert settings in image_formats(scene)

    with data.held(settings) as applied:
        settled(applied)
        assert settings.file_format == "OPEN_EXR"
        assert code_step(settings) == 0.0
        assert rounds_straight(settings) is False
    assert settings.file_format == "PNG"
    assert settings.color_depth == "8"

    assert Scaled(factor=0.5).fitted(10, 5) == Some((5, 3))
    assert LongestSide(pixels=4).fitted(8, 4) == Some((4, 2))
    assert LongestSide(pixels=16).fitted(8, 4) == NOTHING

    config = PyOpenColorIO.GetCurrentConfig()
    src = tmp_path / "plate.png"
    pixels = np.full((8, 12, 4), 0.5, dtype=np.float32)
    pixels[..., 3] = 1.0
    settled(ImageFile(pixels=pixels, colorspace="sRGB").written(src, Storage(depth=Depth.UINT8), {}, config))

    img = bpy.data.images.load(str(src))
    proxy_path = settled(proxied(img, identity, LongestSide(pixels=6), config))
    assert proxy_path.is_some()
    assert Path(proxy_path.value).exists()
    assert Path(img.filepath) == Path(proxy_path.value)

    settled(restored(img, identity))
    assert Path(img.filepath) == src
