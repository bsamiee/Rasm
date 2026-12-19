"""Prepare a saved Darkroom queue and supervise its delivery through fresh Blender workers."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from os import fsdecode
from pathlib import Path
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
from time import perf_counter_ns, time_ns
from types import ModuleType

import bpy
from expression.collections import seq
import numpy
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.sessions.dispatch import QueueRun
from rasm.blender.render.sessions.members import Category
from rasm.blender.render.sessions.planning import RenderScope
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink, emission_plane
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import CallOp
from rasm.blender_host.sampling import EffectPlacement
from rasm.rendering.batch.targets import JobFile
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled


@pytest.mark.enable_socket
@pytest.mark.parametrize("width,height", [pytest.param(320, 180, id="size=320x180"), pytest.param(1920, 1080, id="size=1920x1080")])
def test_queue_pipeline(
    benchmark: BenchmarkFixture,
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
    """Measure dispatch and supervision of the same temporal sequence at both resolutions."""
    configure_cycles_cpu(camera_scene, threads=4, resolution=(width, height))
    camera_scene.render.compositor_device = "CPU"
    camera_scene.frame_end = 8
    frames = range(camera_scene.frame_start, camera_scene.frame_end + 1)
    ramp = tuple((index + 2) / (len(frames) + 6) for index in range(len(frames)))
    exposure_stops = 1.0
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location.z = 16.0
    camera.data.type, camera.data.ortho_scale = "ORTHO", camera.location.z
    _, color = emission_plane(camera_scene, size=camera.data.ortho_scale / 2, name="Queue Ramp")

    def animate(sample: tuple[int, float]) -> None:
        frame, level = sample
        color.default_value = (level, level, level, 1.0)
        color.keyframe_insert(data_path="default_value", frame=frame)

    seq.iter(animate)(zip(frames, ramp, strict=True))
    exposure = installed("effects.grade.exposure")
    place(camera_scene, exposure.exposure, values={exposure.STOPS.key: exposure_stops})
    temporal = installed("render.temporal").temporal_denoise
    settings = settled(temporal.settings.bound(identity)).struct(camera_scene)
    settings.enabled, settings.value = True, 1.0

    sink = attach_exr_compositor_sink(camera_scene)
    queue_type = installed("rasm.blender.render.sessions.dispatch").QueueRun
    queue: QueueRun[Category] = next(row for row in installed("render.workflow").rows if isinstance(row, queue_type))
    preferences = settled(queue.preference.read(identity))
    for name, value in {"kind": JobFile.__name__, "folder": str(tmp_path), "command": "", "topic": "", "awake": False, "shutdown": False}.items():
        monkeypatch.setattr(preferences, name, value)
    dispatcher = settled(queue.bound(identity))
    host = dispatcher.state.host
    supervision, jobs, run_host = map(installed, ("rasm.rendering.batch.supervision", "rasm.rendering.batch.queue", "rasm.rendering.batch.host"))
    supervised = partial(supervision.Run, target=supervision.LocalMachine(retries=0, sampled=False))
    blender = bpy.context.preferences
    assert blender is not None
    monkeypatch.setattr(blender.filepaths, "save_version", 0)
    monkeypatch.setattr(blender.filepaths, "render_output_directory", str(tmp_path))
    layout = blender.filepaths
    observations: list[dict[str, int | str | tuple[int, ...]]] = []
    rounds = 3

    def released() -> None:
        settled(dispatcher.state.close())
        settled(host.pruned(lambda _: ()))

    with ExitStack() as round_files:

        def setup() -> tuple[tuple[Path, dict[str, int]], dict[str, object]]:
            folder = Path(round_files.enter_context(TemporaryDirectory(dir=tmp_path)))
            round_files.callback(released)
            sink.directory = str(Path(fsdecode(bpy.path.template_escape(str(folder / "composite")))) / "{blend_name}")
            layout.render_output_directory = str(folder)
            preferences.folder = str(folder)
            assert bpy.ops.wm.save_userpref() == {"FINISHED"}
            assert bpy.ops.wm.save_as_mainfile(filepath=str(folder / "BenchQueue.blend")) == {"FINISHED"}
            return (folder, {}), {}

        def pipeline(folder: Path, clock: dict[str, int], /) -> tuple[Path, dict[str, int]]:
            clock["epoch"] = time_ns()
            started = perf_counter_ns()
            assert settled(call_op(identity, queue.dispatching.key, {"scope": RenderScope.LAYER.name})) == {"FINISHED"}
            assert dispatcher.state.preparing is not None
            _, process = dispatcher.state.preparing
            assert process.wait(timeout=60) == 0
            (observed,) = settled(dispatcher.observation(bpy.context)).to_list()
            (sent,) = observed.sent.to_list()
            binary, *args = host.argv(run_host.RunCommand.SUPERVISE, supervised(queue=sent.issued[0]))
            dispatched = perf_counter_ns()
            with (folder / "supervisor.log").open("w+b") as stream:
                completed = subprocess.run((binary, "--offline-mode", *args), stdout=stream, stderr=subprocess.STDOUT, timeout=600)
                match completed.returncode:
                    case 0:
                        pass
                    case code:
                        stream.seek(0)
                        pytest.fail(f"Supervisor exited {code}: {stream.read().decode(errors='replace')}", pytrace=False)
            clock.update(queue_dispatch_ns=dispatched - started, queue_supervision_ns=perf_counter_ns() - dispatched)
            return folder, clock

        def collect(folder: Path, clock: dict[str, int], /) -> None:
            (observed,) = settled(dispatcher.observation(bpy.context)).to_list()
            (sent,) = observed.sent.to_list()
            base, denoised = sent.queue.jobs
            assert tuple(base.frames.numbers) == base.raw_frames == tuple(frames) == tuple(denoised.frames.numbers)
            assert (denoised.raw_source, denoised.prerequisites) == (0, (0,))
            ((progress, _),) = observed.progress.to_list()
            assert progress.ending is jobs.Ending.SUCCEEDED
            assert tuple((mark.job, mark.frame) for mark in progress.marks) == sent.queue.steps
            paths = sorted((folder / "composite" / Path(denoised.file).stem).glob("*.exr"))
            published = tuple(path.stat().st_mtime_ns - clock["epoch"] for path in paths)

            def inspect_frame(path: Path, /) -> tuple[str, tuple[float, ...]]:
                plane = read_exr(path)
                assert plane.shape == (height, width, 4)
                return digest_array(plane), tuple(map(float, plane[height // 2, width // 2]))

            fingerprints, center = zip(*map(inspect_frame, paths), strict=True)
            assert len(center) == len(frames)
            levels = numpy.asarray(ramp[1:-1], dtype=numpy.float32) * 2**exposure_stops
            numpy.testing.assert_allclose(center[1:-1], numpy.column_stack((levels, levels, levels, numpy.ones_like(levels))), rtol=0.0, atol=0.004)
            observations.append({
                **{name: clock[name] for name in ("queue_dispatch_ns", "queue_supervision_ns")},
                "queue_first_exr_write_ns": min(published),
                "queue_worker_render_ns": round(progress.elapsed.total_seconds() * 1e9),
                "exr_write_ns_by_frame": published,
                "worker_ns_by_step": tuple(round(mark.elapsed.total_seconds() * 1e9) for mark in progress.marks),
                "digest": digest_bytes("".join(fingerprints).encode()),
            })
            round_files.close()

        last = benchmark.pedantic(pipeline, setup=setup, teardown=collect, rounds=rounds, warmup_rounds=1)
        match observations:
            case []:
                collect(*last)
            case _:
                pass
    measured = observations[-rounds:]
    benchmark.extra_info.update(
        {name: median(sample for row in measured if isinstance(sample := row[name], int)) for name, value in measured[0].items() if isinstance(value, int)}
        | {"digest": measured[-1]["digest"], "queue_observations": measured}
    )
