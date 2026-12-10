"""Darkroom dispatch and supervision across protocol smoke and production temporal delivery."""

from collections.abc import Mapping
import os
from pathlib import Path
import subprocess
from tempfile import mkdtemp
from time import perf_counter
from types import SimpleNamespace

import bpy
from expression import NOTHING, Some
from expression.extra.result import catch
import msgspec
import numpy as np
import pytest

from rasm.blender_host.bench.devices import available_backends, ComputeBackend, configure_cycles_device, resolve_backend
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink, build_architectural_studio
from rasm.blender_host.pixels import assert_non_black, read_exr
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm_extension.data import assigned
from rasm_extension.render import Dispatcher, Sent
from rasm_rendering import Run

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_EXPOSURE = 1.0

# --- [MODELS] ---------------------------------------------------------------------------


class _LogEntry(msgspec.Struct, frozen=True, kw_only=True):
    """Structured worker evidence."""

    body: str
    severity_number: int
    attributes: Mapping[str, object]


class _Capture(msgspec.Struct, frozen=True, kw_only=True):
    """Typed frame timing inside a raw capture worker record."""

    frame: int
    seconds: float


class _Trial(msgspec.Struct, frozen=True, kw_only=True):
    """Directories and log boundary of one independent queue run."""

    folder: Path
    render_log_offset: int


class _StageTimings(msgspec.Struct, frozen=True, kw_only=True):
    """Durations of production dispatch and supervision, including their own I/O."""

    dispatch_s: float
    supervision_s: float
    returncode: int


# --- [OPERATIONS] -----------------------------------------------------------------------


def _smoke_emission(scene: bpy.types.Scene, emission_ramp: tuple[float, ...], /) -> None:
    camera = scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location = (0.0, 0.0, 16.0)
    camera.rotation_euler = (0.0, 0.0, 0.0)
    camera.data.type = "ORTHO"
    camera.data.ortho_scale = 16.0

    assert bpy.ops.mesh.primitive_plane_add(size=8.0) == {"FINISHED"}
    plane = bpy.context.object
    assert plane is not None
    assert isinstance(plane.data, bpy.types.Mesh)
    material = bpy.data.materials.new("BenchQueueEmission")
    mat_tree = material.node_tree
    assert mat_tree is not None
    mat_tree.nodes.clear()
    emission = mat_tree.nodes.new(bpy.types.ShaderNodeEmission.__name__)
    surface = mat_tree.nodes.new(bpy.types.ShaderNodeOutputMaterial.__name__)
    mat_tree.links.new(emission.outputs[0], surface.inputs["Surface"])
    plane.data.materials.append(material)
    color = emission.inputs["Color"]
    assert isinstance(color, bpy.types.NodeSocketColor)
    for frame, value in enumerate(emission_ramp, start=1):
        color.default_value = (value, value, value, 1.0)
        assert color.keyframe_insert(data_path="default_value", frame=frame)


def _prepare_queue_scene(
    darkroom: SimpleNamespace, scene: bpy.types.Scene, backend: ComputeBackend, *, width: int, height: int, samples: int, frame_count: int, smoke: bool
) -> tuple[bpy.types.CompositorNodeOutputFile, tuple[float, ...]]:
    scene.compositor_effects.clear()
    scene.frame_start, scene.frame_end, scene.frame_step = 1, frame_count, 1
    assert configure_cycles_device(scene, backend)
    settled(assigned(scene, {("cycles", "samples"): samples, ("cycles", "use_adaptive_sampling"): False, ("cycles", "use_denoising"): False}))
    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = width, height, 100
    scene.render.film_transparent = smoke
    scene.render.use_motion_blur = False
    emission_ramp = tuple((index + 2) / (frame_count + 6) for index in range(frame_count))

    match smoke:
        case True:
            _smoke_emission(scene, emission_ramp)
        case False:
            studio = build_architectural_studio(scene, complexity="hard")
            assert studio.triangle_count >= 100_000
            camera = scene.camera
            assert camera is not None
            assert camera.keyframe_insert(data_path="location", frame=1)
            camera.location.x += 0.75
            assert camera.keyframe_insert(data_path="location", frame=frame_count)
            darkroom.place(scene, darkroom.catalog.glare)
            darkroom.place(scene, darkroom.catalog.primary)

    darkroom.place(scene, darkroom.catalog.exposure, values={darkroom.catalog.STOPS.key: _EXPOSURE})
    scene.frame_set(1)
    settings = settled(darkroom.temporal.temporal_denoise.settings.bound(darkroom.identity)).struct(scene)
    settings.enabled = True
    settings.value = 1.0
    settings.max_weight = 0.25
    return attach_exr_compositor_sink(scene), emission_ramp


def _sent(dispatcher: Dispatcher, /) -> Sent:
    """Reads the actual prepared queue or fails on refusal/incomplete publication."""
    observed = settled(dispatcher.observation(bpy.context))
    assert isinstance(observed, Some)
    assert not observed.value.refused
    sent = observed.value.sent
    assert isinstance(sent, Some)
    return sent.value


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.parametrize(
    "width,height,samples,frame_count,smoke", [pytest.param(64, 64, 1, 4, True, id="smoke-64x64-1spp-4f"), pytest.param(1920, 1080, 16, 8, False, id="canonical-1920x1080-16spp-8f")]
)
def test_bench_darkroom_queue_pipeline(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    darkroom: SimpleNamespace,
    camera_scene: bpy.types.Scene,
    blender_artifacts: Path,
    width: int,
    height: int,
    samples: int,
    frame_count: int,
    *,
    smoke: bool,
) -> None:
    """Measures the two production jobs while auditing worker receipts and output outside timing."""
    backend = ComputeBackend.CPU if smoke else resolve_backend(request.config.getoption("--blender-gpu-backend", default=None), available_backends())
    sink, emission_ramp = _prepare_queue_scene(darkroom, camera_scene, backend, width=width, height=height, samples=samples, frame_count=frame_count, smoke=smoke)
    queue = next(row for row in darkroom.renders.rows if isinstance(row, darkroom.render.QueueRun))
    prefs = settled(queue.preference.read(darkroom.identity))
    prefs.kind, prefs.folder = "JobFile", str(blender_artifacts)
    prefs.command = prefs.topic = ""
    prefs.awake = prefs.shutdown = False

    dispatcher = settled(queue.bound(darkroom.identity))
    host = dispatcher.host
    rendering = darkroom.rendering
    records = darkroom.records
    domain, operator = darkroom.identity.name(bpy.types.Operator, queue.dispatching.key).split(".", 1)
    dispatch = getattr(getattr(bpy.ops, domain), operator)
    render_log = darkroom.identity.reports.logs / f"{host.commands[rendering.RunCommand.RENDER]}.log"
    timeout = 180 if smoke else 1800

    active_trial: _Trial | None = None

    def setup() -> tuple[tuple[_Trial], dict[str, object]]:
        nonlocal active_trial
        trial_dir = Path(mkdtemp(prefix="trial-", dir=blender_artifacts))
        composite = trial_dir / "composite"
        sink.directory = str(Path(os.fsdecode(bpy.path.template_escape(str(composite)))) / "{blend_name}")
        camera_scene.frame_set(1)
        blender_prefs = bpy.context.preferences
        assert blender_prefs is not None
        blender_prefs.filepaths.render_output_directory = str(trial_dir)
        assert bpy.ops.wm.save_userpref() == {"FINISHED"}
        assert bpy.ops.wm.save_as_mainfile(filepath=str(trial_dir / "BenchQueue.blend")) == {"FINISHED"}
        active_trial = _Trial(folder=trial_dir, render_log_offset=catch(lambda: render_log.stat().st_size, exception=OSError)().default_value(0))
        return (active_trial,), {}

    def supervisor_command(sent: Sent) -> tuple[Run, tuple[str, ...]]:
        run_spec = rendering.Run(queue=sent.issued[0], target=rendering.LocalMachine(retries=0, sampled=False))
        binary, *args = host.argv(rendering.RunCommand.SUPERVISE, run_spec)
        return run_spec, (binary, "--offline-mode", *args)

    def run(trial: _Trial) -> _StageTimings:
        started = perf_counter()
        assert dispatch(scope="LAYER") == {"FINISHED"}
        preparing = dispatcher.state.preparing
        assert isinstance(preparing, Some)
        _, process = preparing.value
        try:
            assert process.wait(timeout=60) == 0
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
        sent = _sent(dispatcher)
        _, command = supervisor_command(sent)
        dispatch_s = perf_counter() - started

        supervised = perf_counter()
        with (trial.folder / "supervisor.stdout").open("wb") as stream:
            completed = subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT, timeout=timeout, check=False)
        return _StageTimings(dispatch_s=dispatch_s, supervision_s=perf_counter() - supervised, returncode=completed.returncode)

    def release() -> None:
        nonlocal active_trial
        dispatcher.state.unwatched()
        dispatcher.state.preparing = NOTHING
        active_trial = None
        settled(host.pruned(lambda _: ()))

    def teardown(trial: _Trial) -> None:
        try:
            result = _sent(dispatcher)
            base, temporal = result.queue.jobs
            assert temporal.raw_source == 0
            assert temporal.prerequisites == (0,)
            frames_expected = tuple(range(1, frame_count + 1))
            assert tuple(base.frames.numbers) == tuple(temporal.frames.numbers) == base.raw_frames == frames_expected
            run_spec, _ = supervisor_command(result)
            progress = settled(records.RecordFile(path=host.path(run_spec.key_for(result.queue, host).hex(), rendering.RunFile.PROGRESS), decoder=rendering.PROGRESS_DECODER).read())
            assert progress.ending is rendering.Ending.SUCCEEDED, (trial.folder / "supervisor.stdout").read_text(encoding="utf-8", errors="replace")
            assert not progress.pending
            assert tuple((mark.job, mark.frame) for mark in progress.marks) == result.queue.steps

            with render_log.open("rb") as stream:
                stream.seek(trial.render_log_offset)
                log_entries = msgspec.json.Decoder(_LogEntry).decode_lines(stream.read())
            assert all(entry.severity_number < 17 for entry in log_entries)
            captures = tuple(msgspec.convert(entry.attributes, type=_Capture) for entry in log_entries if entry.body == "Temporal source captured")
            assert tuple(sorted(entry.frame for entry in captures)) == frames_expected

            temporal_dir = trial.folder / "composite" / Path(temporal.file).stem
            outputs = tuple(sorted(temporal_dir.glob("*.exr")))
            assert len(outputs) == frame_count
            frames = tuple(map(read_exr, outputs))
            for pixels in frames:
                assert pixels.shape == (height, width, 4)
                assert_non_black(pixels, label=f"queue-{width}x{height}")
            mid_index = len(frames) // 2
            mid_pixels = frames[mid_index]
            match smoke:
                case True:
                    np.testing.assert_allclose(mid_pixels[0, 0], (0.0, 0.0, 0.0, 0.0), rtol=0.0, atol=0.004)
                    expected = emission_ramp[mid_index] * 2**_EXPOSURE
                    np.testing.assert_allclose(mid_pixels[height // 2, width // 2], (expected, expected, expected, 1.0), rtol=0.0, atol=0.004)
                case False:
                    assert float(np.std(mid_pixels[..., :3])) > 1e-3
                    assert not np.allclose(frames[0], frames[-1], atol=1e-3)
            native = tuple(entry.seconds for entry in captures)
            neighbors = tuple(mark.elapsed.total_seconds() for mark in progress.marks if mark.job == 1 and mark.frame not in {1, frame_count})
            benchmark.extra_info.update(
                digest=digest_array(mid_pixels),
                backend=backend.value,
                capture_first_s=native[0],
                capture_subsequent_s=float(np.mean(native[1:])),
                temporal_2neighbor_delivery_s=float(np.mean(neighbors)),
            )
        finally:
            release()

    try:
        timings = benchmark.pedantic(run, setup=setup, teardown=teardown, rounds=3, iterations=1, warmup_rounds=1)
        assert timings.returncode == 0
        if active_trial is not None:
            teardown(active_trial)
    finally:
        if active_trial is not None:
            release()
    benchmark.extra_info.update(dispatch_s=timings.dispatch_s, supervision_s=timings.supervision_s, frame_count=frame_count)
