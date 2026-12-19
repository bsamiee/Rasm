"""Fixtures for installed effects, render queues, and temporal scenes."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from pathlib import Path

import bpy
from expression import Some
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.snapshots import Snapshot
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.compositor.effects import Stage
from rasm.blender.render.sessions.planning import RenderScope, Sent
from rasm.blender_host.bench.scenes import emission_plane
from rasm.blender_host.plugin import CallOp, Installed
from rasm.blender_host.sampling import effect_placement, EffectPlacement
from rasm.imaging.sampling.integration import Precision
from rasm.rendering.batch.host import HostCommands
from rasm.testing.outcomes import settled

# --- [FIXTURES] ---------------------------------------------------------------------------


@pytest.fixture(scope="session")
def offered(installed: Installed) -> OfferedEffects:
    """Returns the installed chain's catalog and placement service."""
    rows: OfferedEffects = installed("catalog").effect_chain.rows
    return rows


@pytest.fixture(scope="session")
def place_effect(installed: Installed, identity: Identity, offered: OfferedEffects) -> EffectPlacement:
    """Places installed effects on the live scene supplied by the case."""
    return effect_placement(installed, identity, offered)


@pytest.fixture(scope="session")
def build_stage(installed: Installed, identity: Identity, ocio_config: PyOpenColorIO.Config) -> Callable[[bpy.types.Scene, NDArray[numpy.float32], Mapping[Key, Value], Precision | None], Stage]:
    """Binds installed constructors once and allocates mutable stage inputs per call."""
    located = installed("rasm.imaging.files.buffers").located
    frames = installed("rasm.imaging.geometry.frames")
    stage: type[Stage] = installed("rasm.blender.render.compositor.effects").Stage
    default_precision = installed("rasm.imaging.sampling.integration").Precision()

    def built(scene: bpy.types.Scene, plane: NDArray[numpy.float32], values: Mapping[Key, Value], precision: Precision | None, /) -> Stage:
        height, width, channels = plane.shape
        image = settled(located(plane, OpenImageIO.ImageBuf(OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT))))
        raster = frames.Raster(bounds=frames.Region(), shape=plane.shape[:2])
        return stage(identity=identity, values=values, config=ocio_config, image=image, rasters=(raster, raster), scene=scene, precision=default_precision if precision is None else precision)

    return built


@pytest.fixture
def prepare_queue(installed: Installed, identity: Identity, blender_artifacts: Path, call_op: CallOp) -> Iterator[Callable[[Path, RenderScope], tuple[HostCommands, Sent]]]:
    """Owns the preference mutations and preparation subprocess for one case."""
    queue_kind = installed("rasm.blender.render.sessions.dispatch").QueueRun
    row = next(row for row in installed("render.workflow").rows if isinstance(row, queue_kind))
    dispatcher = settled(row.bound(identity))
    plans = installed("rasm.blender.render.sessions.planning")
    files = installed("rasm.rendering.batch.host").RunFile
    target = installed("rasm.rendering.batch.targets").JobFile
    record_file = installed("rasm.records.stores").RecordFile
    preferences, manager = bpy.context.preferences, bpy.context.window_manager
    assert preferences is not None
    assert manager is not None
    options = settled(row.preference.read(identity))
    prior = settled(Snapshot.capture(options, owned=lambda _: True))
    filepath = preferences.filepaths.render_output_directory
    token = dispatcher.queued.struct(manager)
    host = dispatcher.host
    state = dispatcher.state

    def prepared(render_output: Path, scope: RenderScope, /) -> tuple[HostCommands, Sent]:
        preferences.filepaths.render_output_directory = str(render_output)
        assert bpy.ops.wm.save_userpref() == {"FINISHED"}
        assert settled(call_op(identity, row.dispatching.key, {"scope": scope.name})) == {"FINISHED"}
        pending = token.dispatched
        assert isinstance(pending, Some), pending
        plan, process = state.preparing.value
        assert plan == pending.value
        code = process.wait(timeout=60)
        state.exited()
        refused = settled(record_file(path=host.path(plan, files.REFUSED), decoder=plans.REFUSED_DECODER).found())
        assert code == 0, refused
        assert refused.is_none(), refused
        sent: Sent = settled(record_file(path=host.path(plan, files.SENT), decoder=plans.SENT_DECODER).read())
        return host, sent

    with ExitStack() as cleanup:
        cleanup.callback(bpy.ops.wm.save_userpref)
        cleanup.callback(setattr, preferences.filepaths, "render_output_directory", filepath)
        cleanup.callback(lambda: settled(prior.apply(options).outcome))
        cleanup.callback(state.unwatched)
        cleanup.callback(state.terminate_preparing)
        options.kind, options.folder, options.command, options.awake, options.shutdown, options.topic = target.__name__, str(blender_artifacts), "", False, False, ""
        yield prepared


@pytest.fixture
def motion_scene(camera_scene: bpy.types.Scene) -> tuple[bpy.types.Object, tuple[tuple[int, int, float], ...]]:
    """Animates an orthographic emission target with camera cuts."""
    samples = ((30, 30, 0.25), (29, 31, 0.30), (32, 30, 0.50), (34, 34, 0.65), (31, 34, 0.35), (31, 31, 0.44), (34, 29, 0.20), (32, 32, 0.30), (30, 33, 0.60), (33, 32, 0.75))
    camera = camera_scene.camera
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    camera.location = (0.0, 0.0, 16.0)
    camera.rotation_euler = (0.0, 0.0, 0.0)
    optics.type = "ORTHO"
    frame_size = 64.0
    optics.ortho_scale = frame_size

    offset = (frame_size - 1.0) / 2.0

    def shot(frame: int, label: str, held: bpy.types.Object) -> None:
        camera_scene.timeline_markers.new(f"{label} {frame}", frame=frame).camera = held

    def cut() -> bpy.types.Object:
        held = camera.copy()
        assert held is not None
        camera_scene.collection.objects.link(held)
        return held

    seq.iter(lambda frame: shot(frame, "First shot", camera))((2, 4))
    seq.iter(lambda frame: shot(frame, "Shot", cut()))((8, 9))

    quad, color = emission_plane(camera_scene, size=5.0, name="Temporal test emission")

    def keyframe(sample: tuple[int, tuple[int, int, float]]) -> None:
        frame, (x, y, value) = sample
        quad.location = (x - offset, y - offset, 0.0)
        quad.keyframe_insert(data_path="location", frame=frame)
        color.default_value = (value, value, value, 1.0)
        color.keyframe_insert(data_path="default_value", frame=frame)

    seq.iter(keyframe)(enumerate(samples, start=1))
    return quad, samples


@pytest.fixture
def temporal_delivery(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene) -> bpy.types.Scene:
    """Enables the same scene-linear reconstruction for both delivery contracts."""
    settings = settled(installed("render.temporal").temporal_denoise.settings.bound(identity)).struct(camera_scene)
    settings.enabled, settings.value, settings.max_weight, settings.tolerance = True, 1.0, 0.25, 0.125
    return camera_scene
