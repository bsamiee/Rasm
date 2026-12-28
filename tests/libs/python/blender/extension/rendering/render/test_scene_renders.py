"""Render parts of a scene, keep its passes, and go on where a queue stopped, with no extension registered."""

import datetime
from pathlib import Path

import bpy
from expression import Ok
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import add_file_output, emission_plane, show_scene
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Outcome, Reason
from rasm.render.capture.stored_passes import capture_passes, StoredPasses
from rasm.render.execution.render import render, RenderCall
from rasm.render.files.passes import FileSplit, PassFiles, write_passes
from rasm.render.files.written import Written
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.queues.jobs import render_queue
from rasm.render.queues.plans import JobScope, Plan, reserved
from rasm.render.queues.worker import open_batch, Publish
from rasm.render.view_layers.passes import CryptomatteKind, Derived
from rasm.render_jobs.outputs import Output
from rasm.render_jobs.queues.inventory import Frames, Task
from rasm.render_jobs.workers.batches import Batch
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def lit_scene(camera_scene: bpy.types.Scene, tmp_path: Path) -> bpy.types.Scene:
    """Return a scene whose camera sees a plane 4 meters away in the left half of its frame, written as 32-bit EXR."""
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


@pytest.mark.parametrize("single", [False, True])
def test_one_layer_holds_the_scene_its_compositor_reads(lit_scene: bpy.types.Scene, *, single: bool) -> None:
    """Show another scene, through the camera its marker binds, in the picture of one of two layers chosen by the call or by Render Single Layer, and leave that scene where it rested."""
    other, resting = lit_scene.copy(), bpy.data.objects.new("Resting", bpy.data.cameras.new("Resting"))
    assert other is not None
    other.collection.objects.link(resting)
    other.timeline_markers.new("Shot", frame=1).camera = lit_scene.camera
    other.frame_set(9, subframe=0.5)
    other.camera = resting
    lit_scene.view_layers.new("Second")
    show_scene(lit_scene, other)
    lit_scene.render.use_single_layer = single

    (file,) = settled(render(lit_scene, RenderCall(write=True, layers=None if single else ("Second",)), namespace="probe"))

    assert float(read_exr(Path(file.path))[8, 4, 1]) > 0.1
    assert [layer.use for layer in lit_scene.view_layers] == [True, True]
    assert lit_scene.render.use_single_layer is single
    assert (other.frame_current, other.frame_subframe, other.camera) == (9, 0.5, resting)


def test_one_camera_leaves_markers_bound(lit_scene: bpy.types.Scene) -> None:
    """Render through a camera while a marker binds another one."""
    own, away = lit_scene.camera, bpy.data.objects.new("Away", bpy.data.cameras.new("Away"))
    away.location = (100.0, 0.0, 4.0)
    lit_scene.collection.objects.link(away)
    marker = lit_scene.timeline_markers.new("Shot", frame=1)
    marker.camera = own

    (file,) = settled(render(lit_scene, RenderCall(write=True, camera=away.name), namespace="probe"))

    assert float(read_exr(Path(file.path)).max()) == 0.0
    assert (lit_scene.camera, marker.camera) == (own, own)


@pytest.mark.parametrize("frames", [None, (3, 5, 6)], ids=("still", "sequence"))
def test_render_lists_every_file_blender_writes(lit_scene: bpy.types.Scene, tmp_path: Path, frames: tuple[int, ...] | None) -> None:
    """Fill in templates as Blender does, for the scene's own picture and for a File Output node an artist placed, and hear once of each frame."""
    lit_scene.name = "Shot: 7/A"
    lit_scene.render.filepath = str(tmp_path / "{scene_name}_{fps:##.#}_")
    node = add_file_output(lit_scene, tmp_path / "passes", file_name="{{beta}}_{node_name}_###_")
    heard: list[tuple[int, int]] = []

    def finished(frame: int, files: tuple[Written, ...]) -> Outcome[object]:
        heard.append((frame, len(files)))
        return Ok(None)

    files = settled(render(lit_scene, RenderCall(frames=frames, write=True), namespace="probe", finished=finished))

    assert {Path(file.path) for file in files} == set(tmp_path.rglob("*.exr"))
    assert heard == [(frame, 2) for frame in frames or (lit_scene.frame_current,)]
    assert {file.node for file in files} == {None, node.name}


# --- [PASSES]


def test_a_layer_writes_each_class_of_its_passes_to_a_file(lit_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Render the picture and the depth of a plane 4 meters away, after a path both files would share and a name the Cryptomatte node would split at its comma were refused."""
    name, files = lit_scene.view_layers[0].name, PassFiles(split=FileSplit.CLASSES, derived=Derived.INVERSE_DEPTH)
    shared, path = (settled(OutputPath.of(lit_scene, template, folder=tmp_path / "passes")) for template in ("{layer}", "{layer}/{pass}"))
    refused(write_passes(lit_scene, {name: files}, shared, namespace="probe"), BlenderReason.REQUIRED)
    settled(write_passes(lit_scene, {name: files}, path, namespace="probe"))
    lit_scene.objects["Panel"].name = "Panel, left"
    refused(write_passes(lit_scene, {name: PassFiles(ids=CryptomatteKind.OBJECT)}, path, namespace="probe"), Reason.INVALID)

    written = {file.output: file for file in settled(render(lit_scene, namespace="probe"))}

    assert {output: sorted(dict(file.passes.items()).values()) for output, file in written.items()} == {Output.BEAUTY: ["Image"], Output.DATA: ["Depth", "Inverse Depth"]}
    assert {Path(file.path) for file in written.values()} == set((tmp_path / "passes").rglob("*.exr"))
    data = settled(Multilayer.read(Path(written[Output.DATA].path)))
    assert {held.name: float(settled(data.plane(held, held.channels))[8, 4, 0]) for held in data.layers} == pytest.approx({"Depth": 4.0, "Inverse Depth": 0.25}, abs=1e-3)


def test_a_capture_leaves_the_scene_and_the_picture_on_screen_as_they_were(lit_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Read the depth of a layer that is off, between two other frames, after the plane changed color since the artist's last render."""
    material, layer = lit_scene.objects["Panel"].active_material, lit_scene.view_layers.new("Selected")
    assert material is not None
    layer.use = layer.use_pass_z = layer.use_pass_combined = False
    lit_scene.frame_set(3, subframe=0.25)
    settled(render(lit_scene, namespace="probe"))
    image = lit_scene.render_image
    assert image is not None

    def shown(name: str) -> NDArray[numpy.float32]:
        image.save_render(str(tmp_path / name), scene=lit_scene)
        return read_exr(tmp_path / name)

    picture, slots, settings = shown("before.exr"), (len(image.render_slots), image.render_slots.active_index), settled(Snapshot.capture(lit_scene))
    material.diffuse_color = (0.8, 0.1, 0.6, 1.0)

    captured = capture_passes(lit_scene, SceneFrame(7, 0.5), tmp_path / "selected_{frame}.exr", ocio_config, layers=(layer.name,), passes=frozenset({"use_pass_z"}))

    file = settled(Multilayer.read(settled(captured)))
    depths = {held.name: held for held in file.layers}
    assert depths.keys() == {"Selected.Combined", "Selected.Depth"}
    depth = depths["Selected.Depth"]
    assert float(settled(file.plane(depth, depth.channels))[8, 4, 0]) == pytest.approx(4.0, abs=1e-3)
    assert int(file.parts[0].get_string_attribute("Frame")) == 7
    assert settled(Snapshot.capture(lit_scene)) == settings
    assert float(picture[8, 4, 1]) > 0.1
    numpy.testing.assert_array_equal(shown("after.exr"), picture)
    assert (len(image.render_slots), image.render_slots.active_index) == slots


def test_stored_tiles_go_on_where_they_stopped(lit_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Join a frame of two scenes, one set to another size and one with a layer whose name opens with that of the other, after one tile went missing and another was cut short."""
    other = lit_scene.copy()
    assert other is not None
    other.render.resolution_x, other.render.resolution_y = 7, 5
    lit_scene.view_layers.new(f"{lit_scene.view_layers[0].name}.Detail")
    show_scene(lit_scene, other)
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


# --- [QUEUES]


def test_a_script_queues_tiles_and_a_stopped_job_goes_on(lit_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Render a job's tiles in two sittings, then its frame, which appears in one piece with nothing left beside it."""
    lit_scene.render.filepath = str(tmp_path / "out" / "frame_")
    (whole,) = settled(render(lit_scene, RenderCall(frames=(7,), write=True), namespace="probe"))
    expected = read_exr(Path(whole.path))
    Path(whole.path).unlink()

    queue = settled(render_queue((JobScope.of(lit_scene, frames=Frames(start=7, end=7, step=1), tile=9),), tmp_path, namespace="probe"))

    (job,) = queue.jobs
    *tiles, frame = queue.tasks()
    assert (len(tiles), frame) == (6, Task(job=queue.keys[0], frame=7))

    def rendered(scene: bpy.types.Scene, call: RenderCall, /, *, alone: bool, publish: Publish | None) -> Outcome[tuple[Written, ...]]:
        assert alone
        assert publish is not None
        return render(scene, call, namespace="probe", finished=lambda _frame, files: publish(files))

    for sitting in (tiles[:2], [*tiles, frame]):
        bpy.ops.wm.open_mainfile(filepath=job.file)
        one = settled(open_batch("probe", rendered, Batch(job=job)))
        *_, files = [settled(one(task)) for task in sitting]

    assert files == (whole.path,)
    numpy.testing.assert_allclose(read_exr(Path(whole.path)), expected, atol=1e-6)
    assert list((tmp_path / "out").iterdir()) == [Path(whole.path)]
    assert not list(job.raw_path.rglob("*.exr"))


@pytest.mark.parametrize("template, taken, versions", [("{camera}/v{version:3}", "East/v002.png", (3, 3, 3)), ("v{version:3}/{frame:4}", "v002/0001.png", (3, 4, 5))])
def test_jobs_of_one_plan_share_a_version(registered: Registered, camera_scene: bpy.types.Scene, render_output_directory: Path, template: str, taken: str, versions: tuple[int, ...]) -> None:
    """Give every camera the number that one of them needs, and count on where their paths would be the same."""
    paths = ScenePaths()
    addon = registered((paths,))
    settled(paths.attachment.read(addon, camera_scene)).template = template
    for name in ("North", "East", "Yard"):
        camera_scene.collection.objects.link(bpy.data.objects.new(name, bpy.data.cameras.new(name)))
    delivered = render_output_directory / taken
    delivered.parent.mkdir(parents=True)
    delivered.touch()
    scopes = tuple(JobScope.of(camera_scene, camera=name, frames=Frames(start=1, end=1, step=1)) for name in ("North", "East", "Yard"))

    planned = settled(reserved(Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=scopes), addon))

    assert tuple(scope.version for scope in planned.scopes) == versions
