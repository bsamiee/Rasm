"""Darkroom render queue from dispatch to written frames: the dispatch job preparing a ramped plane's queue, then the supervisor rendering every frame and delivering its temporal denoise companion, each round already a set of fresh Blender processes."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
import os
from pathlib import Path
import shutil
from statistics import median
import subprocess
from tempfile import mkdtemp
from time import perf_counter_ns, time_ns
from types import ModuleType

import bpy
from expression import NOTHING, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.sessions.dispatch import QueueRun
from rasm.blender.render.sessions.members import Category
from rasm.blender.render.sessions.planning import Dispatcher, RenderScope, Sent
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink, emission_plane
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import CallOp
from rasm.blender_host.sampling import EffectPlacement
from rasm.rendering.batch.targets import JobFile
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_EXPOSURE = 1.0
_QUEUES = (pytest.param(320, 180, id="size=320x180"), pytest.param(1920, 1080, id="size=1920x1080"))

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


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.parametrize("width,height", _QUEUES)
def test_queue_pipeline(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    installed: Callable[[str], ModuleType],
    identity: Identity,
    camera_scene: bpy.types.Scene,
    place: EffectPlacement,
    call_op: CallOp,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    width: int,
    height: int,
) -> None:
    """Measures dispatch and supervision for the same eight-frame sequence at preview and delivery resolutions."""
    configure_cycles_cpu(camera_scene, threads=4, resolution=(width, height))
    camera_scene.render.compositor_device = "CPU"
    camera_scene.frame_end = 8
    expected = tuple(range(camera_scene.frame_start, camera_scene.frame_end + 1))
    ramp = tuple((index + 2) / (len(expected) + 6) for index in range(len(expected)))
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location = (0.0, 0.0, 16.0)
    camera.data.type, camera.data.ortho_scale = "ORTHO", 16.0
    _, color = emission_plane(camera_scene, size=8.0, name="Queue Ramp")

    def keyframed(sample: tuple[int, float]) -> None:
        frame, value = sample
        color.default_value = (value, value, value, 1.0)
        assert color.keyframe_insert(data_path="default_value", frame=frame)

    seq.iter(keyframed)(zip(expected, ramp, strict=True))
    exposure = installed("effects.grade.exposure")
    place(camera_scene, exposure.exposure, values={exposure.STOPS.key: _EXPOSURE})
    settings = settled(installed("render.temporal").temporal_denoise.settings.bound(identity)).struct(camera_scene)
    settings.enabled, settings.value = True, 1.0
    sink = attach_exr_compositor_sink(camera_scene)
    queue_type = installed("rasm.blender.render.sessions.dispatch").QueueRun
    queue: QueueRun[Category] = next(row for row in installed("render.workflow").rows if isinstance(row, queue_type))
    preferences = settled(queue.preference.read(identity))
    preferences.kind, preferences.folder = JobFile.__name__, str(tmp_path)
    preferences.command = preferences.topic = ""
    preferences.awake = preferences.shutdown = False
    dispatcher = settled(queue.bound(identity))
    host = dispatcher.host
    supervision, jobs, run_host, processes, stores = map(
        installed, ("rasm.rendering.batch.supervision", "rasm.rendering.batch.queue", "rasm.rendering.batch.host", "rasm.rendering.batch.processes", "rasm.records.stores")
    )
    render_log = identity.telemetry.logs / f"{host.commands[run_host.RunCommand.RENDER]}.log"
    logged = catch(lambda: render_log.stat().st_size, exception=OSError)().default_value(0)
    levels = numpy.asarray(ramp[1:-1], dtype=numpy.float32) * 2**_EXPOSURE
    interior = numpy.stack((levels, levels, levels, numpy.ones_like(levels)), axis=-1)
    digests: list[str] = []
    starts: dict[Path, tuple[int, int, int]] = {}
    observations: list[dict[str, int | tuple[int, ...]]] = []
    rounds = 3

    supervised = partial(supervision.Run, target=supervision.LocalMachine(retries=0, sampled=False))

    def released() -> None:
        dispatcher.state.unwatched()
        dispatcher.state.preparing = NOTHING
        settled(host.pruned(lambda _: ()))

    blender = bpy.context.preferences
    assert blender is not None
    monkeypatch.setattr(blender.filepaths, "save_version", 0)
    monkeypatch.setattr(blender.filepaths, "render_output_directory", str(tmp_path))

    def setup() -> tuple[tuple[Path], dict[str, object]]:
        folder = Path(mkdtemp(prefix="round-", dir=tmp_path))
        sink.directory = str(Path(os.fsdecode(bpy.path.template_escape(str(folder / "composite")))) / "{blend_name}")
        blender.filepaths.render_output_directory = str(folder)
        assert bpy.ops.wm.save_userpref() == {"FINISHED"}
        assert bpy.ops.wm.save_as_mainfile(filepath=str(folder / "BenchQueue.blend")) == {"FINISHED"}
        return (folder,), {}

    def pipeline(folder: Path, /) -> Path:
        publication_epoch, start = time_ns(), perf_counter_ns()
        assert settled(call_op(identity, queue.dispatching.key, {"scope": RenderScope.LAYER.name})) == {"FINISHED"}
        preparing = dispatcher.state.preparing
        assert isinstance(preparing, Some)
        _, process = preparing.value
        with ExitStack() as cleanup:
            cleanup.callback(processes.terminate_child, process, owned=False)
            assert process.wait(timeout=60) == 0
        binary, *args = host.argv(run_host.RunCommand.SUPERVISE, supervised(queue=_sent(dispatcher).issued[0]))
        dispatched = perf_counter_ns()
        with (folder / "supervisor.log").open("wb") as stream:
            subprocess.run((binary, "--offline-mode", *args), stdout=stream, stderr=subprocess.STDOUT, timeout=600, check=True)
        starts[folder] = publication_epoch, dispatched - start, perf_counter_ns() - dispatched
        return folder

    def evidence(path: Path, /) -> tuple[str, NDArray[numpy.float32], NDArray[numpy.float32]]:
        plane = read_exr(path)
        assert plane.shape == (height, width, 4)
        return digest_array(plane), plane[0, 0].copy(), plane[height // 2, width // 2].copy()

    def audited(folder: Path, /) -> None:
        with ExitStack() as cleanup:
            cleanup.callback(shutil.rmtree, folder)
            cleanup.callback(released)
            sent = _sent(dispatcher)
            base, temporal = sent.queue.jobs
            assert (temporal.raw_source, temporal.prerequisites) == (0, (0,))
            assert tuple(base.frames.numbers) == tuple(temporal.frames.numbers) == base.raw_frames == expected
            stem = supervised(queue=sent.issued[0]).key_for(sent.queue, host).hex()
            progress = settled(stores.RecordFile(path=host.path(stem, run_host.RunFile.PROGRESS), decoder=jobs.PROGRESS_DECODER).read())
            assert progress.ending is jobs.Ending.SUCCEEDED, (folder / "supervisor.log").read_text(encoding="utf-8", errors="replace")
            assert not progress.pending
            assert tuple((mark.job, mark.frame) for mark in progress.marks) == sent.queue.steps
            paths = sorted((folder / "composite" / Path(temporal.file).stem).glob("*.exr"))
            assert len(paths) == len(expected)
            epoch, dispatch, supervisor = starts.pop(folder)
            published = tuple(path.stat().st_mtime_ns - epoch for path in paths)
            observations.append({
                "queue_dispatch_ns": dispatch,
                "queue_supervision_ns": supervisor,
                "queue_first_exr_write_ns": min(published),
                "queue_worker_render_ns": round(progress.elapsed.total_seconds() * 1e9),
                "exr_write_ns_by_frame": published,
                "worker_ns_by_step": tuple(round(mark.elapsed.total_seconds() * 1e9) for mark in progress.marks),
            })
            fingerprints, outside, inside = zip(*map(evidence, paths), strict=True)
            numpy.testing.assert_allclose(outside, 0.0, rtol=0.0, atol=0.004)
            numpy.testing.assert_allclose(inside[1:-1], interior, rtol=0.0, atol=0.004)
            digests.append(digest_bytes("".join(fingerprints).encode()))

    with ExitStack() as cleanup:
        cleanup.callback(released)
        last = benchmark.pedantic(pipeline, setup=setup, teardown=audited, rounds=rounds, warmup_rounds=1)
        match request.config.getoption("benchmark_disable"):
            case True:
                audited(last)
            case _:
                pass
    with render_log.open("rb") as stream:
        stream.seek(logged)
        assert all(entry.severity_number < 17 for entry in msgspec.json.Decoder(_LogEntry).decode_lines(stream.read()))
    assert len(set(digests)) == 1
    measured = observations[-rounds:]
    benchmark.extra_info |= {"digest": digests[0], "queue_observations": measured}
    benchmark.extra_info.update({name: median(held for held in (row[name] for row in measured) if isinstance(held, int)) for name, value in measured[0].items() if isinstance(value, int)})
