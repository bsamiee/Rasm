"""Render parts of a scene with no extension registered, list what was written, and go on where stored tiles stop."""

from pathlib import Path

import bpy
import numpy
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import add_file_output, emission_plane, passthrough_sockets
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.editing import new_group, new_node
from rasm.nodes.trees.links import new_link
from rasm.records.faults import Outcome
from rasm.render.capture.stored_passes import StoredPasses
from rasm.render.execution.render import render, RenderCall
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


def _reads(scene: bpy.types.Scene, other: bpy.types.Scene, /) -> None:
    tree = settled(new_group(bpy.types.CompositorNodeTree, "Other"))
    passthrough_sockets(tree, "Image", bpy.types.NodeSocketColor)
    layers, output = settled(new_node(tree, bpy.types.CompositorNodeRLayers)), settled(new_node(tree, bpy.types.NodeGroupOutput))
    layers.scene = other
    settled(new_link(tree, layers.outputs["Image"], output.inputs[0]))
    scene.compositor_effects.new(name=tree.name).node_group = tree


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("single", [False, True])
def test_one_layer_holds_the_scene_its_compositor_reads(lit_scene: bpy.types.Scene, *, single: bool) -> None:
    """Show another scene in the picture of one of two layers, chosen by the call or by Render Single Layer."""
    other = lit_scene.copy()
    lit_scene.view_layers.new("Second")
    _reads(lit_scene, other)
    lit_scene.render.use_single_layer = single

    (file,) = settled(render(lit_scene, RenderCall(write=True, layers=None if single else ("Second",)), namespace="probe"))

    assert float(read_exr(Path(file.path))[8, 4, 1]) > 0.1
    assert [layer.use for layer in lit_scene.view_layers] == [True, True]
    assert lit_scene.render.use_single_layer is single


def test_render_lists_every_file_of_a_sequence(lit_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Hear once of each of three separate frames, with the file an artist's own File Output node wrote beside the scene's."""
    node = add_file_output(lit_scene, tmp_path / "passes")
    heard: list[tuple[int, int]] = []

    def finished(frame: int, files: tuple[Written, ...]) -> Outcome[object]:
        heard.append((frame, len(files)))
        return write(lit_scene, {"frame_step": lit_scene.frame_step})

    files = settled(render(lit_scene, RenderCall(frames=(3, 5, 6), write=True), namespace="probe", finished=finished))

    on_disk = set(tmp_path.rglob("*.exr"))
    assert {Path(file.path) for file in files} == on_disk
    assert len(on_disk) == 6
    assert heard == [(3, 2), (5, 2), (6, 2)]
    assert {file.node for file in files} == {None, node.name}


def test_one_camera_leaves_markers_bound(lit_scene: bpy.types.Scene) -> None:
    """Render through a camera while a marker binds another one."""
    own = lit_scene.camera
    away = bpy.data.objects.new("Away", bpy.data.cameras.new("Away"))
    away.location = (100.0, 0.0, 4.0)
    lit_scene.collection.objects.link(away)
    marker = lit_scene.timeline_markers.new("Shot", frame=1)
    marker.camera = own

    (file,) = settled(render(lit_scene, RenderCall(write=True, camera=away.name), namespace="probe"))

    assert float(read_exr(Path(file.path)).max()) == 0.0
    assert (lit_scene.camera, marker.camera) == (own, own)


def test_stored_tiles_go_on_where_they_stopped(lit_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Join a frame of two scenes, one set to another size, after one tile went missing and another was cut short."""
    other = lit_scene.copy()
    other.render.resolution_x, other.render.resolution_y = 7, 5
    _reads(lit_scene, other)
    (whole,) = settled(render(lit_scene, RenderCall(write=True), namespace="probe"))
    expected = read_exr(Path(whole.path))
    passes = StoredPasses(folder=tmp_path / "tiles", tile=9)
    for tile in range(6):
        settled(passes.store(lit_scene, lit_scene.frame_current, tile))
    folders = tuple((tmp_path / "tiles").iterdir())
    missing, short, *kept = sorted(folders[0].glob("*.exr"))
    times = {path: path.stat().st_mtime_ns for path in kept}
    missing.unlink()
    short.write_bytes(short.read_bytes()[:100])

    (joined,) = settled(render(lit_scene, RenderCall(write=True, passes=passes.read), namespace="probe"))

    numpy.testing.assert_allclose(read_exr(Path(joined.path)), expected, atol=1e-6)
    assert float(expected[8, 4, 1]) > 0.1
    assert [len(tuple(folder.glob("*.exr"))) for folder in folders] == [6, 6]
    assert {path: path.stat().st_mtime_ns for path in kept} == times
    assert (other.render.resolution_x, other.render.resolution_y, lit_scene.render.engine) == (7, 5, "BLENDER_WORKBENCH")
