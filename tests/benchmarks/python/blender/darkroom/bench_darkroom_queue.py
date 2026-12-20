"""Prepare a saved Darkroom queue and supervise its delivery through fresh Blender workers."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from os import fsdecode
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter_ns, time_ns

import bpy
from expression import Ok
import numpy
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink, emission_plane
from rasm.blender_host.pixels import pixel_at, read_exr
from rasm.blender_host.plugin import CallOp, Installed
from rasm.render_jobs.workers.targets import JobFile
from rasm.render_sessions.queues.dispatch import QueueRun
from rasm.render_sessions.queues.plans import ranged, RenderScope
from rasm.render_sessions.queues.progress import Observed
from rasm.render_sessions.setups.members import Category
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled


@pytest.mark.enable_socket
@pytest.mark.parametrize("width,height", [pytest.param(320, 180, id="size=320x180"), pytest.param(1920, 1080, id="size=1920x1080")])
def test_queue_pipeline(
    benchmark: BenchmarkFixture,
    installed: Installed,
    identity: Identity,
    camera_scene: bpy.types.Scene,
    exposed: Callable[[bpy.types.Scene, float], bpy.types.SceneCompositorEffect],
    call_op: CallOp,
    tmp_path: Path,
    width: int,
    height: int,
) -> None:
    """Measure dispatch and supervision of the same temporal sequence at both resolutions."""
    configure_cycles_cpu(camera_scene, threads=4, resolution=(width, height))
    camera_scene.render.compositor_device = "CPU"
    camera_scene.frame_end = 8
    frames = tuple(ranged(camera_scene).numbers)
    ramp = tuple(index / (len(frames) + 6) for index in range(2, len(frames) + 2))
    exposure_stops = 1.0
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location.z = 16.0
    camera.data.type, camera.data.ortho_scale = "ORTHO", camera.location.z
    _, color = emission_plane(camera_scene, size=camera.data.ortho_scale / 2, name="Queue Ramp")

    for frame, level in zip(frames, ramp, strict=True):
        color.default_value = (level, level, level, 1.0)
        color.keyframe_insert(data_path="default_value", frame=frame)

    exposed(camera_scene, exposure_stops)
    temporal = installed("render.temporal").temporal_denoise
    settings = settled(temporal.settings.read(identity, camera_scene))
    settings.enabled, settings.value = True, 1.0

    sink = attach_exr_compositor_sink(camera_scene)
    queue_type = installed("rasm.render_sessions.queues.dispatch").QueueRun
    queue: QueueRun[Category] = next(row for row in installed("render.workflow").rows if isinstance(row, queue_type))
    preferences = settled(queue.preference.read(identity))
    dispatcher = settled(queue.bound(identity))
    host = dispatcher.state.host
    supervision = installed("rasm.render_jobs.workers.supervision")
    ending = installed("rasm.render_jobs.queues.progress").Ending
    run_command = installed("rasm.render_jobs.workers.commands").RunCommand
    supervised = partial(supervision.Run, target=supervision.LocalMachine(retries=0, sampled=False))
    blender = bpy.context.preferences
    assert blender is not None
    layout = blender.filepaths
    observations: list[tuple[dict[str, int], dict[str, object]]] = []
    elapsed: list[tuple[int, int, int]] = []
    rounds = 3
    levels = numpy.asarray(ramp[1:-1], dtype=numpy.float32) * 2**exposure_stops
    expected = numpy.column_stack((levels, levels, levels, numpy.ones_like(levels)))

    def released() -> None:
        settled(dispatcher.state.close())
        settled(host.files.pruned(lambda _: ()))

    def observation() -> Observed:
        return settled(dispatcher.observation(bpy.context)).value

    def inspect_frame(path: Path, /) -> tuple[str, tuple[float, ...]]:
        plane = read_exr(path)
        assert plane.shape == (height, width, 4)
        return digest_array(plane), pixel_at(plane, width // 2, height // 2)

    with ExitStack() as profile, ExitStack() as round_files:
        profile.callback(bpy.ops.wm.save_userpref)
        profile.callback(setattr, layout, "render_output_directory", layout.render_output_directory)
        profile.callback(setattr, layout, "save_version", layout.save_version)
        layout.save_version = 0
        for key, value in {"kind": JobFile.__name__, "folder": str(tmp_path), "command": "", "topic": "", "awake": False, "shutdown": False}.items():
            if preferences.is_property_set(key, ghost=False):
                profile.callback(setattr, preferences, key, getattr(preferences, key))
            else:
                profile.callback(preferences.property_unset, key)
            setattr(preferences, key, value)

        def setup() -> tuple[tuple[Path], dict[str, object]]:
            folder = Path(round_files.enter_context(TemporaryDirectory(dir=tmp_path)))
            round_files.callback(released)
            sink.directory = str(Path(fsdecode(bpy.path.template_escape(str(folder / "composite")))) / "{blend_name}")
            layout.render_output_directory = str(folder)
            preferences.folder = str(folder)
            assert bpy.ops.wm.save_userpref() == {"FINISHED"}
            assert bpy.ops.wm.save_as_mainfile(filepath=str(folder / "BenchQueue.blend")) == {"FINISHED"}
            return (folder,), {}

        def pipeline(folder: Path, /) -> Path:
            epoch, started = time_ns(), perf_counter_ns()
            assert settled(call_op(identity, queue.dispatching.key, {"scope": RenderScope.LAYER.name})) == {"FINISHED"}
            preparing = dispatcher.state.preparing
            assert preparing is not None
            _, process = preparing
            assert process.wait(timeout=60) == 0
            observed = observation()
            binary, *args = host.argv(run_command.SUPERVISE, supervised(queue=observed.sent.value.issued[0]))
            dispatched = perf_counter_ns()
            settled(host.run(observed.plan, (binary, "--offline-mode", *args), lambda child: Ok(child.wait(timeout=600)), owned=True))
            elapsed.append((epoch, dispatched - started, perf_counter_ns() - dispatched))
            return folder

        def collect(folder: Path, /) -> None:
            epoch, dispatch_ns, supervision_ns = elapsed.pop()
            observed = observation()
            sent = observed.sent.value
            base, denoised = sent.queue.jobs
            assert tuple(base.frames.numbers) == base.raw_frames == frames == tuple(denoised.frames.numbers)
            assert (denoised.raw_source, denoised.prerequisites) == (0, (0,))
            ((progress, _),) = observed.progress.to_list()
            assert progress.ending is ending.SUCCEEDED
            assert tuple((mark.job, mark.frame) for mark in progress.marks) == sent.queue.steps
            paths = sorted((folder / "composite" / Path(denoised.file).stem).glob("*.exr"))
            published = tuple(path.stat().st_mtime_ns - epoch for path in paths)
            fingerprints, center = zip(*map(inspect_frame, paths), strict=True)
            assert len(center) == len(frames)
            numpy.testing.assert_allclose(center[1:-1], expected, rtol=0.0, atol=0.004)
            sample = {
                "queue_dispatch_ns": dispatch_ns,
                "queue_supervision_ns": supervision_ns,
                "queue_first_exr_write_ns": min(published),
                "queue_worker_render_ns": round(progress.elapsed.total_seconds() * 1e9),
            }
            observations.append((
                sample,
                {
                    "exr_write_ns_by_frame": published,
                    "worker_ns_by_step": tuple(round(mark.elapsed.total_seconds() * 1e9) for mark in progress.marks),
                    "digest": digest_bytes("".join(fingerprints).encode()),
                },
            ))
            round_files.close()

        last = benchmark.pedantic(pipeline, setup=setup, teardown=collect, rounds=rounds, warmup_rounds=1)
        if elapsed:
            collect(last)
    measured = observations[-rounds:]
    benchmark.extra_info.update(
        {name: median(sample[name] for sample, _ in measured) for name in measured[0][0]}, digest=measured[-1][1]["digest"], queue_observations=[sample | detail for sample, detail in measured]
    )
