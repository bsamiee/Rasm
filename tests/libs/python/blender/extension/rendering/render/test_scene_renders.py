"""Render parts of a scene and go on from stored tiles, with no extension registered."""

from pathlib import Path

import bpy
from expression import Ok
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import add_file_output, emission_plane, show_scene
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Outcome
from rasm.render.capture.stored_passes import capture_passes, StoredPasses
from rasm.render.execution.render import render, RenderCall, run_render_steps
from rasm.render.files.written import Written
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def lit_scene(camera_scene: bpy.types.Scene, tmp_path: Path) -> bpy.types.Scene:
    """Return a scene whose camera sees a plane in the left half of its frame, written as 32-bit EXR."""
    scene, camera = camera_scene, camera_scene.camera
    assert camera is not None
    settled(write(scene.render, {"engine": "BLENDER_WORKBENCH", "resolution_x": 24, "resolution_y": 16, "resolution_percentage": 100, "film_transparent": True, "filepath": str(tmp_path / "frame_")}))
    settled(write(scene.render.image_settings, {"file_format": "OPEN_EXR", "color_mode": "RGBA", "color_depth": "32"}))
    settled(write(scene.display, {"shading.light": "FLAT", "shading.color_type": "MATERIAL", "render_aa": "OFF"}))
    camera.location.z = 4.0
    panel, _ = emission_plane(scene, size=4.0, name="Panel")
    panel.location.x = -2.0
    material = panel.active_material
    assert material is not None
    material.diffuse_color = (0.2, 0.4, 0.3, 1.0)
    return scene


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RENDERS]


def test_one_layer_holds_the_scene_its_compositor_reads(lit_scene: bpy.types.Scene) -> None:
    """Show another scene, through the camera its marker binds, in the picture of one of two layers, and leave both scenes as they were. Render Single Layer alone leaves other scenes out."""
    other, resting = lit_scene.copy(), bpy.data.objects.new("Resting", bpy.data.cameras.new("Resting"))
    assert other is not None
    other.collection.objects.link(resting)
    other.timeline_markers.new("Shot", frame=1).camera = lit_scene.camera
    other.frame_set(9, subframe=0.5)
    other.camera = resting
    lit_scene.view_layers.new("Second")
    show_scene(lit_scene, other)
    lit_scene.render.use_single_layer = True

    (file,) = settled(render(lit_scene, RenderCall(write=True, layers=("Second",)), namespace="probe"))

    assert float(read_exr(Path(file.path))[8, 4, 1]) > 0.1
    assert [layer.use for layer in lit_scene.view_layers] == [True, True]
    assert lit_scene.render.use_single_layer
    assert (other.frame_current, other.frame_subframe, other.camera) == (9, 0.5, resting)


def test_one_camera_leaves_markers_bound(lit_scene: bpy.types.Scene) -> None:
    """Render through a camera while a marker binds another one, which Blender would take and leave in the scene."""
    own = lit_scene.camera
    assert own is not None
    marked, away = (bpy.data.objects.new(name, own.data) for name in ("Marked", "Away"))
    marked.location, away.location = own.location, (100.0, 0.0, 4.0)
    for camera in (marked, away):
        lit_scene.collection.objects.link(camera)
    marker = lit_scene.timeline_markers.new("Shot", frame=1)
    marker.camera = marked
    lit_scene.camera = own

    (file,) = settled(render(lit_scene, RenderCall(write=True, camera=away.name), namespace="probe"))

    assert float(read_exr(Path(file.path)).max()) == 0.0
    assert (lit_scene.camera, marker.camera) == (own, marked)


@pytest.mark.parametrize("frames", [None, (3, 5, 6)], ids=("still", "sequence"))
def test_render_lists_every_file_blender_writes(lit_scene: bpy.types.Scene, tmp_path: Path, frames: tuple[int, ...] | None) -> None:
    """Fill in templates as Blender does, for the scene's own picture and for a File Output node an artist placed, and hear once of each frame."""
    lit_scene.name = "Shot: 7/A"
    lit_scene.render.filepath = str(tmp_path / "{scene_name}_{fps:##.#}_")
    node = add_file_output(lit_scene, tmp_path / "passes", file_name="{{beta}}_{node_name}_###_")
    heard: list[tuple[int, tuple[Written, ...]]] = []

    def finished(frame: int, files: tuple[Written, ...]) -> Outcome[object]:
        heard.append((frame, files))
        return Ok(None)

    files = settled(render(lit_scene, RenderCall(frames=frames, write=True), namespace="probe", finished=finished))

    assert sorted(Path(file.path) for file in files) == sorted(tmp_path.rglob("*.exr"))
    assert tuple(frame for frame, _ in heard) == (frames or (lit_scene.frame_current,))
    assert tuple(file for _, outputs in heard for file in outputs) == files
    for _, (first, second) in heard:
        assert {first.node, second.node} == {None, node.name}


# --- [PASSES]


def test_a_capture_keeps_the_last_picture_of_a_scene_that_keeps_no_previous_ones(lit_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Save the same picture from the viewed slot after a capture rendered the scene in another color."""
    material = lit_scene.objects["Panel"].active_material
    assert material is not None
    lit_scene.render_keep_previous = 0
    settled(render(lit_scene, namespace="probe"))
    image = lit_scene.render_image
    assert image is not None

    def shown(name: str) -> NDArray[numpy.float32]:
        image.save_render(str(tmp_path / name), scene=lit_scene)
        return read_exr(tmp_path / name)

    picture, slots = shown("before.exr"), (len(image.render_slots), image.render_slots.active_index)
    material.diffuse_color = (0.8, 0.1, 0.6, 1.0)

    settled(run_render_steps(capture_passes(lit_scene, SceneFrame.of(lit_scene), tmp_path / "private.exr", ocio_config)))

    assert float(picture[8, 4, 1]) > 0.1
    numpy.testing.assert_array_equal(shown("after.exr"), picture)
    assert (len(image.render_slots), image.render_slots.active_index) == slots


def test_stored_tiles_meet_where_blender_puts_a_border(lit_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Join a frame of two scenes, one set to another size, after one tile went missing and another was cut short, and find the picture Blender renders whole."""
    other = lit_scene.copy()
    assert other is not None
    other.render.resolution_x, other.render.resolution_y = 7, 5
    show_scene(lit_scene, other)
    (whole,) = settled(render(lit_scene, RenderCall(write=True), namespace="probe"))
    expected = read_exr(Path(whole.path))
    captured: list[int] = []
    passes = StoredPasses(folder=tmp_path / "tiles", tile=9, captured=lambda _scene, _sample, index: captured.append(index))
    for tile in range(6):
        settled(passes.store(lit_scene, lit_scene.frame_current, tile))
    captured.clear()
    folders = sorted(passes.folder.iterdir())
    missing, short, *kept = sorted(folders[0].glob("*.exr"))
    times = {path: path.stat().st_mtime_ns for path in kept}
    missing.unlink()
    short.write_bytes(short.read_bytes()[:100])

    (joined,) = settled(render(lit_scene, RenderCall(write=True, passes=passes.read), namespace="probe"))

    numpy.testing.assert_allclose(read_exr(Path(joined.path)), expected, atol=1e-6)
    assert len(set(captured)) == len(captured) == 2
    assert (other.render.resolution_x, other.render.resolution_y) == (7, 5)
    assert float(expected[8, 4, 1]) > 0.1
    assert [len(tuple(folder.glob("*.exr"))) for folder in folders] == [6, 6]
    assert {path: path.stat().st_mtime_ns for path in kept} == times
