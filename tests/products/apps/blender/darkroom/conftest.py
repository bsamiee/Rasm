"""Fixtures for installed effects, render queues, and temporal scenes."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from pathlib import Path

import bpy
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.bench.scenes import emission_plane
from rasm.blender_host.plugin import CallOp, Installed
from rasm.blender_host.sampling import effect_placement, EffectPlacement
from rasm.compositing.effects.records import Stage
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.integration import Precision
from rasm.records.stores import RecordFile
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import RunCommand
from rasm.render_jobs.workers.supervision import LocalMachine, Run
from rasm.render_jobs.workers.targets import JobFile
from rasm.render_sessions.queues.dispatch import QueueRun
from rasm.render_sessions.queues.plans import RenderScope
from rasm.testing.outcomes import settled

# --- [FIXTURES] ---------------------------------------------------------------------------


@pytest.fixture(scope="session")
def offered(installed: Installed) -> SceneEffects:
    """Returns the installed effect catalog."""
    catalog: SceneEffects = installed("catalog").effect_chain.rows
    return catalog


@pytest.fixture(scope="session")
def place_effect(installed: Installed, identity: Identity, offered: SceneEffects) -> EffectPlacement:
    """Places installed effects on the live scene supplied by the case."""
    return effect_placement(installed, identity, offered)


@pytest.fixture
def build_stage(
    installed: Installed, identity: Identity, ocio_config: PyOpenColorIO.Config, camera_scene: bpy.types.Scene
) -> Callable[[NDArray[numpy.float32], Mapping[Key, Value], Precision | None], Stage]:
    """Creates a CPU preparation stage for the test's scene and raster."""
    frames = installed(Raster.__module__)
    stage: type[Stage] = installed.symbol(Stage)
    default_precision = installed.symbol(Precision)()

    def built(plane: NDArray[numpy.float32], values: Mapping[Key, Value], precision: Precision | None, /) -> Stage:
        raster = frames.Raster(bounds=frames.Region(), shape=plane.shape[:2])
        return stage(identity=identity, values=values, config=ocio_config, image=OpenImageIO.ImageBuf(plane), rasters=(raster, raster), scene=camera_scene, precision=precision or default_precision)

    return built


@pytest.fixture
def prepare_queue(
    installed: Installed, identity: Identity, blender_artifacts: Path, call_op: CallOp
) -> Iterator[Callable[[Path, RenderScope, LocalMachine], tuple[RenderQueue, tuple[str, ...], RecordFile[Progress]]]]:
    """Owns the preference mutations and preparation subprocess for one case."""
    queue_kind = installed.symbol(QueueRun)
    row = next(row for row in installed("render.workflow").rows if isinstance(row, queue_kind))
    dispatcher = settled(row.bound(identity))
    run_type: type[Run] = installed.symbol(Run)
    command_kind: type[RunCommand] = installed.symbol(RunCommand)
    preferences = bpy.context.preferences
    assert preferences is not None
    paths = preferences.filepaths
    options = settled(row.preference.read(identity))
    state = dispatcher.state
    host = state.host

    with ExitStack() as cleanup:
        cleanup.callback(bpy.ops.wm.save_userpref)
        cleanup.callback(setattr, paths, "render_output_directory", paths.render_output_directory)
        for key, value in {"kind": JobFile.__name__, "folder": str(blender_artifacts), "command": "", "awake": False, "shutdown": False, "topic": ""}.items():
            if options.is_property_set(key, ghost=False):
                cleanup.callback(setattr, options, key, getattr(options, key))
            else:
                cleanup.callback(options.property_unset, key)
            setattr(options, key, value)
        cleanup.callback(state.close)

        def prepared(source: Path, scope: RenderScope, machine: LocalMachine, /) -> tuple[RenderQueue, tuple[str, ...], RecordFile[Progress]]:
            assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}
            paths.render_output_directory = str(source.parent)
            assert bpy.ops.wm.save_userpref() == {"FINISHED"}
            assert settled(call_op(identity, row.dispatching.key, {"scope": scope.name})) == {"FINISHED"}
            preparing = state.preparing
            assert preparing is not None
            _, process = preparing
            code = process.wait(timeout=60)
            settled(dispatcher.ticked())
            (observed,) = state.observed.to_list()
            assert code == 0, observed
            assert not observed.refused, observed
            (sent,) = observed.sent.to_list()
            (file,) = sent.issued
            run = run_type(queue=file, target=machine)
            return sent.queue, host.argv(command_kind.SUPERVISE, run), run.progress(sent.queue, host)

        yield prepared


@pytest.fixture
def motion_scene(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene) -> tuple[bpy.types.Object, Mapping[int, tuple[int, int, float]]]:
    """Animates an orthographic emission target with camera cuts and enables temporal delivery."""
    settings = settled(installed("render.temporal").temporal_denoise.settings.read(identity, camera_scene))
    settings.enabled, settings.value, settings.max_weight, settings.tolerance = (True, 1.0, 0.25, 0.125)
    samples = dict(enumerate(((30, 30, 0.25), (29, 31, 0.30), (32, 30, 0.50), (34, 34, 0.65), (31, 34, 0.35), (31, 31, 0.44), (34, 29, 0.20), (32, 32, 0.30), (30, 33, 0.60), (33, 32, 0.75)), start=1))
    camera = camera_scene.camera
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    camera.location.z = 16.0
    optics.type = "ORTHO"
    optics.ortho_scale = 64.0
    offset = (optics.ortho_scale - 1.0) / 2.0

    def mark(frame: int, shot: bpy.types.Object) -> None:
        camera_scene.timeline_markers.new(f"Shot {frame}", frame=frame).camera = shot

    for frame in (2, 4):
        mark(frame, camera)
    for frame in (8, 9):
        shot = camera.copy()
        assert shot is not None
        camera_scene.collection.objects.link(shot)
        mark(frame, shot)

    quad, color = emission_plane(camera_scene, size=5.0, name="Temporal test emission")

    for frame, (x, y, value) in samples.items():
        quad.location = (x - offset, y - offset, 0.0)
        quad.keyframe_insert(data_path="location", frame=frame)
        color.default_value = (value, value, value, 1.0)
        color.keyframe_insert(data_path="default_value", frame=frame)

    return quad, samples
