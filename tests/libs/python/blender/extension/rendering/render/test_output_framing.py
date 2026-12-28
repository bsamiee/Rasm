"""Grow and fit what a camera frames, and check a render before it starts."""

from pathlib import Path
from typing import Literal

import bpy
from bpy_extras.object_utils import world_to_camera_view
from mathutils import Vector
import numpy
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import add_file_output
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Reason
from rasm.render.cameras.framing import framed
from rasm.render.errors import RenderReason
from rasm.render.execution.preflight import file_audit, preflight
from rasm.render.resolution.overscan import add_overscan, remove_overscan
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FRAMING]


@pytest.mark.parametrize("kind", ["PERSP", "ORTHO"])
@pytest.mark.parametrize(
    "fit, size, aspect, grown",
    [
        ("AUTO", (200, 100), 1.0, (240, 120)),
        ("AUTO", (100, 200), 1.0, (120, 240)),
        ("HORIZONTAL", (100, 200), 1.0, (120, 240)),
        ("VERTICAL", (200, 100), 2.0, (240, 120)),
        ("AUTO", (10, 15), 2.0, (12, 19)),
    ],
)
def test_overscan_keeps_every_point_on_its_pixel(
    camera_scene: bpy.types.Scene, kind: Literal["PERSP", "ORTHO"], fit: Literal["AUTO", "HORIZONTAL", "VERTICAL"], size: tuple[int, int], aspect: float, grown: tuple[int, int]
) -> None:
    """Grow a frame by a tenth on every side, for each way a shifted camera fits its sensor, and take it back."""
    camera, frame = camera_scene.camera, camera_scene.render
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.data.type, camera.data.sensor_fit, camera.data.shift_x, camera.data.shift_y = kind, fit, 0.2, -0.15
    (frame.resolution_x, frame.resolution_y), frame.resolution_percentage, frame.pixel_aspect_x = size, 100, aspect

    def pixel() -> tuple[float, float]:
        x, y, _ = world_to_camera_view(camera_scene, camera, Vector((0.3, -0.2, -5.0)))
        return x * frame.resolution_x, y * frame.resolution_y

    x, y = pixel()
    settled(add_overscan(camera_scene, 0.1, "studio"))
    assert (frame.resolution_x, frame.resolution_y) == grown
    assert pixel() == pytest.approx((x + (grown[0] - size[0]) / 2, y + (grown[1] - size[1]) / 2), abs=1e-2)

    settled(remove_overscan(camera_scene, "studio"))
    assert (frame.resolution_x, frame.resolution_y) == size
    assert pixel() == pytest.approx((x, y), abs=1e-2)


@pytest.mark.parametrize("kind", ["PERSP", "ORTHO"])
def test_a_camera_fits_points_between_its_edges_and_clip_planes(camera_scene: bpy.types.Scene, kind: Literal["PERSP", "ORTHO"]) -> None:
    """Back a camera away from points around it until it sees them all, and refuse to frame a single one."""
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.data.type = kind
    points = numpy.array([[-1.0, 0.0, -1.0], [1.0, 0.0, 1.0], [0.0, 2.0, 0.0]], dtype=numpy.float32)

    settled(framed(camera, points, bpy.context.evaluated_depsgraph_get()))

    placed = camera.evaluated_get(bpy.context.evaluated_depsgraph_get())
    seen = numpy.array([world_to_camera_view(camera_scene, placed, Vector(point)) for point in points.tolist()])
    assert numpy.abs(seen[:, :2] - 0.5).max() < 0.5 + 1e-4
    assert (camera.data.clip_start, camera.data.clip_end) == pytest.approx((seen[:, 2].min(), seen[:, 2].max()), abs=1e-5)
    refused(framed(camera, points[:1], bpy.context.evaluated_depsgraph_get()), Reason.OUTSIDE)


# --- [PREFLIGHT]


def test_a_frame_too_wide_for_the_interface_renders_once_it_is_cropped(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Blender's interface sends the compositor on a GPU 8192 pixels a side at most, and a final render the cropped picture alone."""
    frame = camera_scene.render
    frame.compositor_device = "GPU"
    frame.resolution_x, frame.resolution_y, frame.resolution_percentage = 8193, 32, 100
    frame.use_border, frame.use_crop_to_border, frame.border_max_x = True, True, 0.5
    add_file_output(camera_scene, tmp_path)

    refused(preflight(camera_scene, interactive=True), Reason.OUTSIDE)
    settled(preflight(camera_scene))
    assert bpy.ops.render.render() == {"FINISHED"}
    (image,) = tmp_path.glob("*.exr")
    assert read_exr(image).shape == (32, 4096, 4)


@pytest.mark.parametrize("codec, depth, faults", [("H264", "10", {RenderReason.UNSUPPORTED_FORMAT}), ("H265", "8", {RenderReason.UNSUPPORTED_FORMAT}), ("H265", "10", set[RenderReason]())])
def test_an_hdr_movie_takes_a_codec_and_a_depth_that_keep_its_range(scene: bpy.types.Scene, codec: str, depth: str, faults: set[RenderReason]) -> None:
    """Refuse a movie for a PQ display that Blender would write in 8 bits or in a codec without HDR."""
    movie = {"media_type": "VIDEO", "color_depth": depth}
    settled(write(scene, {"display_settings.display_device": "Rec.2100-PQ", "render.image_settings": movie, "render.ffmpeg": {"format": "MPEG4", "encoder": "SOFTWARE", "codec": codec}}))
    assert scene.view_settings.is_hdr
    assert {fault.reason for fault in preflight(scene).swap().default_value(())} == faults


def test_what_a_file_misses_is_named_at_once(scene: bpy.types.Scene, tmp_path: Path) -> None:
    """A material slot, a group and a texture left empty and an image moved away each leave a render without them, unseen until it is done."""
    settled(file_audit())
    mesh, missing = bpy.data.meshes.new("Wall"), tmp_path / "moved.png"
    mesh.materials.append(None)
    scene.collection.objects.link(bpy.data.objects.new("Wall", mesh))
    tree = bpy.data.materials.new("Plaster").node_tree
    assert tree is not None
    for kind in (bpy.types.ShaderNodeTexImage, bpy.types.ShaderNodeGroup):
        tree.nodes.new(kind.__name__)
    image = bpy.data.images.new("Plaster", width=2, height=2)
    image.source, image.filepath = "FILE", str(missing)
    assert {fault.member for fault in refused(file_audit(), Reason.ABSENT)} == {"0", "node_tree", "image", str(missing)}
