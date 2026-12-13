"""Darkroom render queue from dispatch to written frames: the dispatch job preparing a ramped plane's queue, then the supervisor rendering every frame and delivering its temporal denoise companion, each round already a set of fresh Blender processes."""

from collections import deque
from contextlib import ExitStack
from functools import partial
from importlib import import_module
from itertools import starmap
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import mkdtemp
from types import ModuleType, SimpleNamespace

import bpy
from expression import NOTHING, Some
from expression.extra.result import catch
import msgspec
import numpy
import pytest

from rasm.blender.render import Dispatcher, Sent
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink
from rasm.blender_host.pixels import read_exr
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_EXPOSURE = 1.0
_WARNING = 17
_QUEUES = (pytest.param(4, 64, 64, id="frames=4-size=64x64"), pytest.param(8, 1920, 1080, id="frames=8-size=1920x1080"))

# --- [MODELS] ---------------------------------------------------------------------------


class _LogEntry(msgspec.Struct, frozen=True, kw_only=True):
    """Severity of one structured worker log entry."""

    severity_number: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def _sent(dispatcher: Dispatcher, /) -> Sent:
    """Reads the prepared queue, failing a refused or unpublished one."""
    observed = settled(dispatcher.observation(bpy.context))
    assert isinstance(observed, Some)
    assert not observed.value.refused
    sent = observed.value.sent
    assert isinstance(sent, Some)
    return sent.value


def _plane(scene: bpy.types.Scene, ramp: tuple[float, ...], /) -> None:
    """Frames an emissive plane under an orthographic camera, its emission keyed to the ramp value of each frame."""
    camera = scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location = (0.0, 0.0, 16.0)
    camera.data.type, camera.data.ortho_scale = "ORTHO", 16.0
    mesh = bpy.data.meshes.new("BenchQueuePlane")
    mesh.from_pydata(((-4.0, -4.0, 0.0), (4.0, -4.0, 0.0), (4.0, 4.0, 0.0), (-4.0, 4.0, 0.0)), (), ((0, 1, 2, 3),))
    scene.collection.objects.link(bpy.data.objects.new("BenchQueuePlane", mesh))
    material = bpy.data.materials.new("BenchQueueEmission")
    tree = material.node_tree
    assert tree is not None
    tree.nodes.clear()
    emission = tree.nodes.new(bpy.types.ShaderNodeEmission.__name__)
    tree.links.new(emission.outputs["Emission"], tree.nodes.new(bpy.types.ShaderNodeOutputMaterial.__name__).inputs["Surface"])
    mesh.materials.append(material)
    color = emission.inputs["Color"]
    assert isinstance(color, bpy.types.NodeSocketColor)

    def keyframed(frame: int, value: float) -> None:
        color.default_value = (value, value, value, 1.0)
        assert color.keyframe_insert(data_path="default_value", frame=frame)

    deque(starmap(keyframed, enumerate(ramp, start=1)), maxlen=0)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.parametrize("frames,width,height", _QUEUES)
def test_queue_pipeline(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    addon: ModuleType,
    darkroom: SimpleNamespace,
    camera_scene: bpy.types.Scene,
    blender_artifacts: Path,
    frames: int,
    width: int,
    height: int,
) -> None:
    """Measures one queue per round from dispatch to the supervisor's exit, every round's plan, progress, and interior temporal frames audited outside the timing and every round writing the same frames."""
    configure_cycles_cpu(camera_scene, threads=4, resolution=(width, height))
    camera_scene.render.compositor_device = "CPU"
    camera_scene.compositor_effects.clear()
    camera_scene.frame_end = frames
    ramp = tuple((index + 2) / (frames + 6) for index in range(frames))
    _plane(camera_scene, ramp)
    darkroom.place(camera_scene, darkroom.catalog.exposure, values={darkroom.catalog.STOPS.key: _EXPOSURE})
    settings = settled(darkroom.temporal.temporal_denoise.settings.bound(darkroom.identity)).struct(camera_scene)
    settings.enabled, settings.value = True, 1.0
    sink = attach_exr_compositor_sink(camera_scene)
    queue = next(row for row in darkroom.renders.rows if isinstance(row, darkroom.render.QueueRun))
    preferences = settled(queue.preference.read(darkroom.identity))
    preferences.kind, preferences.folder = "JobFile", str(blender_artifacts)
    preferences.command = preferences.topic = ""
    preferences.awake = preferences.shutdown = False
    dispatcher = settled(queue.bound(darkroom.identity))
    host = dispatcher.host
    load = partial(import_module, package=addon.__name__)
    supervision, jobs, records = (load(path) for path in (".rasm.rendering.batch.supervision", ".rasm.rendering.batch.queue", ".rasm.records"))
    domain, operator = darkroom.identity.name(bpy.types.Operator, queue.dispatching.key).split(".", 1)
    dispatch = getattr(getattr(bpy.ops, domain), operator)
    render_log = darkroom.identity.reports.logs / f"{host.commands[supervision.RunCommand.RENDER]}.log"
    logged = catch(lambda: render_log.stat().st_size, exception=OSError)().default_value(0)
    expected = tuple(range(1, frames + 1))
    levels = numpy.asarray(ramp[1:-1], dtype=numpy.float32) * 2**_EXPOSURE
    interior = numpy.stack((levels, levels, levels, numpy.ones_like(levels)), axis=-1)
    digests: list[str] = []

    supervised = partial(supervision.Run, target=supervision.LocalMachine(retries=0, sampled=False))

    def released() -> None:
        dispatcher.state.unwatched()
        dispatcher.state.preparing = NOTHING
        settled(host.pruned(lambda _: ()))

    def setup() -> tuple[tuple[Path], dict[str, object]]:
        folder = Path(mkdtemp(prefix="round-", dir=blender_artifacts))
        sink.directory = str(Path(os.fsdecode(bpy.path.template_escape(str(folder / "composite")))) / "{blend_name}")
        blender = bpy.context.preferences
        assert blender is not None
        blender.filepaths.render_output_directory = str(folder)
        assert bpy.ops.wm.save_userpref() == {"FINISHED"}
        assert bpy.ops.wm.save_as_mainfile(filepath=str(folder / "BenchQueue.blend")) == {"FINISHED"}
        return (folder,), {}

    def pipeline(folder: Path, /) -> Path:
        assert dispatch(scope="LAYER") == {"FINISHED"}
        preparing = dispatcher.state.preparing
        assert isinstance(preparing, Some)
        _, process = preparing.value
        with ExitStack() as cleanup:
            cleanup.callback(process.wait)
            cleanup.callback(process.kill)
            assert process.wait(timeout=60) == 0
        binary, *args = host.argv(supervision.RunCommand.SUPERVISE, supervised(queue=_sent(dispatcher).issued[0]))
        with (folder / "supervisor.log").open("wb") as stream:
            subprocess.run((binary, "--offline-mode", *args), stdout=stream, stderr=subprocess.STDOUT, timeout=600, check=True)
        return folder

    def audited(folder: Path, /) -> None:
        with ExitStack() as cleanup:
            cleanup.callback(released)
            sent = _sent(dispatcher)
            base, temporal = sent.queue.jobs
            assert (temporal.raw_source, temporal.prerequisites) == (0, (0,))
            assert tuple(base.frames.numbers) == tuple(temporal.frames.numbers) == base.raw_frames == expected
            stem = supervised(queue=sent.issued[0]).key_for(sent.queue, host).hex()
            progress = settled(records.RecordFile(path=host.path(stem, supervision.RunFile.PROGRESS), decoder=jobs.PROGRESS_DECODER).read())
            assert progress.ending is jobs.Ending.SUCCEEDED, (folder / "supervisor.log").read_text(encoding="utf-8", errors="replace")
            assert not progress.pending
            assert tuple((mark.job, mark.frame) for mark in progress.marks) == sent.queue.steps
            written = numpy.stack(tuple(map(read_exr, sorted((folder / "composite" / Path(temporal.file).stem).glob("*.exr")))))
            assert written.shape == (frames, height, width, 4)
            numpy.testing.assert_allclose(written[:, 0, 0], numpy.zeros((frames, 4)), rtol=0.0, atol=0.004)
            numpy.testing.assert_allclose(written[1:-1, height // 2, width // 2], interior, rtol=0.0, atol=0.004)
            digests.append(digest_array(written))
        shutil.rmtree(folder)

    with ExitStack() as cleanup:
        cleanup.callback(released)
        last = benchmark.pedantic(pipeline, setup=setup, teardown=audited, rounds=3, warmup_rounds=1)
        match request.config.getoption("benchmark_disable"):
            case True:
                audited(last)
            case _:
                pass
    with render_log.open("rb") as stream:
        stream.seek(logged)
        assert all(entry.severity_number < _WARNING for entry in msgspec.json.Decoder(_LogEntry).decode_lines(stream.read()))
    assert len(set(digests)) == 1
    benchmark.extra_info["digest"] = digests[0]
