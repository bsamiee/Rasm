"""Queue scenes from a script, and render their jobs in a Blender where no extension is registered."""

import datetime
from pathlib import Path

import bpy
import numpy
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Outcome
from rasm.render.execution.render import render, RenderCall
from rasm.render.files.written import Written
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.jobs import render_queue
from rasm.render.queues.plans import JobScope, Plan
from rasm.render.queues.versions import reserved
from rasm.render.queues.worker import open_batch, Publish
from rasm.render_jobs.queues.inventory import Frames, Task
from rasm.render_jobs.workers.batches import Batch
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _rendered(scene: bpy.types.Scene, call: RenderCall, /, *, alone: bool, publish: Publish | None) -> Outcome[tuple[Written, ...]]:
    assert alone
    assert publish is not None
    return render(scene, call, namespace="probe", finished=lambda _frame, files: publish(files))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_script_queues_tiles_and_a_stopped_job_goes_on(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Render a job's tiles in two sittings, then its frame, which appears in one piece with nothing left beside it."""
    scene, camera = camera_scene, camera_scene.camera
    assert camera is not None
    camera.location.z = 4.0
    settled(write(scene.render, {"engine": "BLENDER_WORKBENCH", "resolution_x": 24, "resolution_y": 16, "resolution_percentage": 100, "filepath": str(tmp_path / "out" / "frame_")}))
    settled(write(scene.render.image_settings, {"file_format": "OPEN_EXR", "color_depth": "32"}))
    settled(write(scene.display, {"shading.light": "FLAT", "shading.color_type": "MATERIAL", "render_aa": "OFF"}))
    panel, _ = emission_plane(scene, size=2.0, name="Panel")
    material = panel.active_material
    assert material is not None
    material.diffuse_color = (0.2, 0.4, 0.3, 1.0)
    (whole,) = settled(render(scene, RenderCall(frames=(7,), write=True), namespace="probe"))
    expected = read_exr(Path(whole.path))
    Path(whole.path).unlink()
    ranged = scene.frame_start, scene.frame_end, scene.render.use_persistent_data

    queue = settled(render_queue((JobScope.of(scene, frames=Frames(start=7, end=7, step=1), tile=9),), tmp_path, namespace="probe"))

    assert (scene.frame_start, scene.frame_end, scene.render.use_persistent_data) == ranged
    (job,) = queue.jobs
    assert Path(job.file).is_file()
    *tiles, frame = queue.tasks()
    assert (len(tiles), frame) == (6, Task(job=queue.keys[0], frame=7))

    for sitting in (tiles[:2], [*tiles, frame]):
        bpy.ops.wm.open_mainfile(filepath=job.file)
        one = settled(open_batch("probe", _rendered, Batch(job=job)))
        *_, files = [settled(one(task)) for task in sitting]

    assert files == (whole.path,)
    numpy.testing.assert_allclose(read_exr(Path(whole.path)), expected, atol=1e-6)
    assert list((tmp_path / "out").iterdir()) == [Path(whole.path)]
    assert not list(job.raw_path.rglob("*.exr"))


@pytest.mark.parametrize("template, versions", [("{camera}/v{version:3}", (3, 3, 3)), ("v{version:3}/{frame:4}", (3, 4, 5))])
def test_jobs_of_one_plan_share_a_version(registered: Registered, camera_scene: bpy.types.Scene, tmp_path: Path, template: str, versions: tuple[int, ...]) -> None:
    """Give every camera the number that one of them needs, and count on where their paths would be the same."""
    paths = ScenePaths()
    addon = registered((paths,))
    pathed = settled(paths.bound(addon))
    settled(write(pathed.attached.struct(camera_scene), {"template": template, "use_variable": False}))
    preferences = bpy.context.preferences
    assert preferences is not None
    settled(write(preferences.filepaths, {"render_output_directory": str(tmp_path)}))
    for name in ("North", "East", "Yard"):
        camera_scene.collection.objects.link(bpy.data.objects.new(name, bpy.data.cameras.new(name)))
    taken = tmp_path / ("East/v002.png" if "camera" in template else "v002/0001.png")
    taken.parent.mkdir(parents=True)
    taken.touch()
    still = Frames(start=1, end=1, step=1)
    scopes = tuple(JobScope.of(camera_scene, camera=name, frames=still) for name in ("North", "East", "Yard"))

    planned = settled(reserved(Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=scopes), pathed))

    assert tuple(scope.version for scope in planned.scopes) == versions
