"""Measures an installed Darkroom queue that captures, composites, and reconstructs frames."""

from collections.abc import Callable, Mapping
from contextlib import AbstractContextManager, closing
from functools import partial
from hashlib import file_digest
from importlib import import_module
from itertools import chain
import math
import os
from pathlib import Path
import platform
from shutil import move
from statistics import median, pstdev
import subprocess
from time import perf_counter
from types import MappingProxyType, ModuleType
from typing import TYPE_CHECKING

import bpy
from expression import Ok, Result, Some
from expression.extra.result import catch
import msgspec
import numpy as np
import OpenImageIO

if TYPE_CHECKING:
    from rasm_extension.data import Identity
    from rasm_extension.render import QueueRun
    from rasm_extension.settings import LogPreferences
    from rasm_rendering import Job, Progress, Run

# --- [CONSTANTS] ------------------------------------------------------------------------

_SIZE = 32
_THREADS = 2
_SAMPLES = 1
_EMISSION = tuple(value / 16 for value in (2, 4, 3, 7, 5, 10, 8, 11))
_FRAMES = range(1, len(_EMISSION) + 1)
_EXPOSURE = 1

# --- [MODELS] ---------------------------------------------------------------------------


class _CaptureFields(msgspec.Struct, frozen=True):
    """Duration recorded after publishing a native capture."""

    frame: int
    seconds: float
    engine: str


class _Log(msgspec.Struct, frozen=True):
    """Fields that identify a production log entry."""

    body: str
    severity_number: int
    attributes: Mapping[str, object] = MappingProxyType({})


class _Trial(msgspec.Struct, frozen=True):
    """Individual wall-clock and production frame timings in seconds."""

    dispatch: float
    supervision: float
    capture: tuple[float, ...]
    producer: tuple[float, ...]
    temporal: tuple[float, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DELIVERY]


def _ok[T](answer: Result[T, object]) -> T:
    assert isinstance(answer, Ok), answer
    return answer.ok


def _verified(job: "Job", folder: Path, expected: tuple[float, ...]) -> None:
    directory = folder / Path(job.file).stem
    pattern = "result_{:04d}Image.exr"
    assert {path.name for path in directory.glob("*.exr")} == {pattern.format(frame) for frame in _FRAMES}, directory
    for frame, value in zip(_FRAMES, expected, strict=True):
        path = directory / pattern.format(frame)
        handle: OpenImageIO.ImageInput | None = OpenImageIO.ImageInput.open(str(path))
        assert handle is not None, path
        with closing(handle) as image:
            pixels = image.read_image(format=OpenImageIO.FLOAT)
        assert pixels is not None, path
        assert pixels.shape == (_SIZE, _SIZE, 4), path
        center = pixels[_SIZE // 2, _SIZE // 2]
        np.testing.assert_allclose(center, (value, value, value, 1), rtol=0, atol=0.004, err_msg=str(path))
        np.testing.assert_allclose(pixels[0, 0], (0, 0, 0, 0), rtol=0, atol=0.004, err_msg=str(path))

    load: Callable[[str], object] = partial(bpy.data.libraries.load, link=True)
    snapshot_file = load(job.file)
    assert isinstance(snapshot_file, AbstractContextManager), job.file
    with snapshot_file as (_, loaded):
        loaded.scenes = [job.scene]
    (snapshot,) = loaded.scenes
    assert isinstance(snapshot, bpy.types.Scene), job.file
    library = snapshot.library
    assert library is not None, job.file
    try:
        assert snapshot.path_resolve("cycles.device") == "CPU", job.file
        assert snapshot.render.compositor_device == "CPU", job.file
        assert (snapshot.render.threads_mode, snapshot.render.threads) == ("FIXED", _THREADS), job.file
    finally:
        bpy.data.libraries.remove(library)


def _trial(queue: "QueueRun[msgspec.Struct]", identity: "Identity", sink: bpy.types.CompositorNodeOutputFile, folder: Path) -> _Trial:
    rendering = import_module(f"{identity.package}.rasm_rendering")
    records = import_module(f"{identity.package}.rasm_records")
    folder.mkdir()
    preferences = bpy.context.preferences
    assert preferences is not None
    preferences.filepaths.render_output_directory = str(folder)
    assert bpy.ops.wm.save_userpref() == {"FINISHED"}
    composite = folder / "composite"
    sink.directory = str(Path(os.fsdecode(bpy.path.template_escape(str(composite)))) / "{blend_name}")
    assert bpy.ops.wm.save_as_mainfile(filepath=str(folder / "Benchmark.blend")) == {"FINISHED"}
    dispatcher = _ok(queue.bound(identity))
    domain, operator = identity.name(bpy.types.Operator, queue.dispatching.key).split(".", 1)

    started = perf_counter()
    assert getattr(getattr(bpy.ops, domain), operator)(scope="LAYER") == {"FINISHED"}
    preparing = dispatcher.state.preparing
    assert isinstance(preparing, Some)
    _, process = preparing.value
    try:
        assert process.wait(timeout=30) == 0, identity.reports.logs
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    preparation = perf_counter() - started

    observed = _ok(dispatcher.observation(bpy.context))
    assert isinstance(observed, Some), observed
    assert not observed.value.refused, observed
    sent = observed.value.sent
    assert isinstance(sent, Some), sent
    result = sent.value
    producer, temporal = result.queue.jobs
    assert producer.raw_frames == tuple(_FRAMES), result.queue
    assert (temporal.raw_source, temporal.prerequisites) == (0, (0,)), result.queue
    assert all((job.engine, job.pixels, job.samples, job.frames.numbers) == ("CYCLES", (_SIZE, _SIZE), _SAMPLES, _FRAMES) for job in result.queue.jobs), result.queue
    assert all(Path(job.output_root).resolve() == folder.resolve() for job in result.queue.jobs), result.queue

    host = dispatcher.host
    render_log = identity.reports.logs / f"{host.commands[rendering.RunCommand.RENDER]}.log"
    run: Run = rendering.Run(queue=result.issued[0], target=rendering.LocalMachine(retries=0, sampled=False))
    binary, *args = host.argv(rendering.RunCommand.SUPERVISE, run)
    record = records.RecordFile(path=host.path(run.key_for(result.queue, host).hex(), rendering.RunFile.PROGRESS), decoder=rendering.PROGRESS_DECODER)
    log = folder / "supervisor.stdout"
    started = perf_counter()
    with log.open("wb") as output, subprocess.Popen((binary, "--offline-mode", *args), stdout=output, stderr=subprocess.STDOUT) as command:
        try:
            status = command.wait(timeout=45)
        except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
            for current in record.found().to_option().bind(lambda found: found).to_list():
                error.add_note(f"Worker stop request: {rendering.supervision.stop(current)}")
            if catch(command.wait, exception=subprocess.TimeoutExpired)(timeout=10).is_error():
                command.kill()
            raise
        supervision = perf_counter() - started
    assert status == 0, log.read_text(encoding="utf-8")
    progress: Progress = _ok(record.read())
    assert progress.ending is rendering.Ending.SUCCEEDED, progress
    assert not progress.pending, progress
    assert tuple((mark.job, mark.frame) for mark in progress.marks) == result.queue.steps, progress
    assert not producer.raw_path.exists(), producer.raw_path

    entries = msgspec.json.Decoder(_Log).decode_lines(render_log.read_bytes())
    assert all(entry.severity_number < 17 for entry in entries), render_log
    captures = tuple(msgspec.convert(entry.attributes, _CaptureFields) for entry in entries if entry.body == "Temporal source captured")
    assert tuple((held.frame, held.engine) for held in captures) == tuple((frame, producer.engine) for frame in _FRAMES), captures
    produced, followed = (tuple(mark.elapsed.total_seconds() for mark in progress.marks if mark.job == index) for index in range(len(result.queue.jobs)))
    captured = tuple(held.seconds for held in captures)
    assert all(0 < sample < math.inf for sample in chain(captured, produced, followed)), progress

    _verified(producer, composite, tuple(2**_EXPOSURE * value for value in _EMISSION))
    _verified(temporal, composite, tuple(value / 512 for value in (156, 213, 255, 372, 403, 557, 579, 665)))
    move(render_log, folder / "workers.log")
    _ok(host.pruned(lambda _: ()))
    return _Trial(preparation, supervision, captured, produced, followed)


# --- [REPORTING]


def _summary(samples: tuple[float, ...]) -> dict[str, int | float]:
    return {"count": len(samples), "median": median(samples), "population_stddev": pstdev(samples)}


# --- [COMPOSITION] ----------------------------------------------------------------------


def run(addon: ModuleType, artifacts: Path) -> None:
    """Records CPU timings only after both deliveries pass independent pixel checks."""
    assert bpy.app.background
    assert not bpy.app.online_access
    for key in tuple(os.environ):
        if key.startswith(("LOG_", "OTEL_")):
            del os.environ[key]
    os.environ["OTEL_SDK_DISABLED"] = "true"
    addon.unregister()
    with addon.register.__self__.opened() as registered:
        identity: Identity = _ok(registered)
        data = import_module(f"{addon.__name__}.rasm_extension.data")
        render = import_module(f"{addon.__name__}.rasm_extension.render")
        renders = import_module(f"{addon.__name__}.render.renders")
        ui = import_module(f"{addon.__name__}.rasm_extension.ui")
        scene = bpy.context.scene
        assert scene is not None
        scene.frame_start, scene.frame_end, scene.frame_step = _FRAMES[0], _FRAMES[-1], 1
        _ok(
            data.assigned(
                scene, {("render", "engine"): "CYCLES", ("cycles", "device"): "CPU", ("cycles", "samples"): _SAMPLES, ("cycles", "use_adaptive_sampling"): False, ("cycles", "use_denoising"): False}
            )
        )
        scene.render.compositor_device = "CPU"
        scene.render.threads_mode = "FIXED"
        scene.render.threads = _THREADS
        scene.render.resolution_x = scene.render.resolution_y = _SIZE
        scene.render.resolution_percentage = 100
        scene.render.film_transparent = True
        scene.render.use_motion_blur = False
        camera = scene.camera
        assert camera is not None
        assert isinstance(camera.data, bpy.types.Camera)
        bpy.data.batch_remove(ids=tuple(item for item in scene.objects if item != camera))
        camera.location = (0, 0, 16)
        camera.rotation_euler = (0, 0, 0)
        camera.data.type = "ORTHO"
        camera.data.ortho_scale = 16

        assert bpy.ops.mesh.primitive_plane_add(size=6) == {"FINISHED"}
        plane = bpy.context.object
        assert plane is not None
        assert isinstance(plane.data, bpy.types.Mesh)
        material = bpy.data.materials.new("Benchmark Emission")
        material.use_nodes = True
        tree = material.node_tree
        assert tree is not None
        tree.nodes.clear()
        emission = tree.nodes.new(bpy.types.ShaderNodeEmission.__name__)
        surface = tree.nodes.new(bpy.types.ShaderNodeOutputMaterial.__name__)
        tree.links.new(emission.outputs[0], surface.inputs["Surface"])
        plane.data.materials.append(material)
        color = emission.inputs["Color"]
        assert isinstance(color, bpy.types.NodeSocketColor)
        for frame, value in zip(_FRAMES, _EMISSION, strict=True):
            color.default_value = (value, value, value, 1)
            assert color.keyframe_insert(data_path="default_value", frame=frame)
        scene.frame_set(scene.frame_start)

        nodes = import_module(f"{identity.package}.rasm_extension.nodes")
        entry_group = nodes.NodeGroup(
            key="benchmark_exposure",
            name="Benchmark Exposure",
            graph=nodes.Graph(kind=bpy.types.CompositorNodeTree),
            interface=nodes.Interface(
                inputs=(nodes.Socket(key="image_input", name="Image", kind=bpy.types.NodeSocketColor),), outputs=(nodes.Socket(key="image_output", name="Image", kind=bpy.types.NodeSocketColor),)
            ),
        )
        tree = _ok(nodes.made(entry_group, identity))
        source = tree.nodes.new(bpy.types.NodeGroupInput.__name__)
        exposure = tree.nodes.new(bpy.types.CompositorNodeExposure.__name__)
        amount = exposure.inputs["Exposure"]
        assert isinstance(amount, bpy.types.NodeSocketFloat)
        amount.default_value = _EXPOSURE
        sink = tree.nodes.new(bpy.types.CompositorNodeOutputFile.__name__)
        assert isinstance(sink, bpy.types.CompositorNodeOutputFile)
        sink.file_name = "result_####"
        format_ = sink.format
        assert format_ is not None
        format_.media_type = "IMAGE"
        format_.file_format = "OPEN_EXR"
        format_.color_depth = "32"
        format_.color_mode = "RGBA"
        sink.file_output_items.clear()
        sink.file_output_items.new("RGBA", "Image")
        end = tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
        inputs = sink.inputs
        assert inputs is not None
        tree.links.new(source.outputs["Image"], exposure.inputs["Image"])
        tree.links.new(exposure.outputs["Image"], inputs[0])
        tree.links.new(exposure.outputs["Image"], end.inputs["Image"])
        entry = scene.compositor_effects.new(tree.name)
        entry.node_group = tree
        entry.enable_for_render = True
        settings = _ok(renders.temporal_denoise.settings.bound(identity)).struct(scene)
        settings.enabled = True
        settings.value = 1
        settings.max_weight = 0.25
        (log_preference,) = ui.PreferencesPage().prerequisites
        logs: LogPreferences = _ok(log_preference.read(identity))
        logs.level = "info"
        logs.size = 8
        logs.use_export = False
        queue: QueueRun[msgspec.Struct] = next(row for row in renders.rows if isinstance(row, render.QueueRun))
        preferences = _ok(queue.preference.read(identity))
        preferences.kind = "JobFile"
        preferences.folder = str(artifacts)
        preferences.command = preferences.topic = ""
        preferences.awake = preferences.shutdown = False
        directories = (artifacts / f"trial-{index}" for index in range(1, 4))
        trials = tuple(map(partial(_trial, queue, identity, sink), directories))

        system = platform.system()
        peak = None
        if system in {"Darwin", "Linux"}:
            resource = import_module("resource")
            assert hasattr(resource, "getrusage")
            assert hasattr(resource, "RUSAGE_CHILDREN")
            usage = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
            assert isinstance(usage, int)
            assert usage > 0
            peak = usage * 1024 if system == "Linux" else usage
        cpu = platform.processor() or platform.machine()
        if system == "Darwin":
            cpu = subprocess.check_output(("/usr/sbin/sysctl", "-n", "machdep.cpu.brand_string"), text=True, timeout=5).strip()
        elif system == "Linux":
            models = dict(line.split(": ", 1) for line in Path("/proc/cpuinfo").read_text(encoding="utf-8").splitlines() if ": " in line)
            cpu = next((value for key, value in models.items() if key.strip() in {"model name", "Hardware"}), cpu)
        with Path(bpy.app.binary_path).open("rb") as stream:
            digest = file_digest(stream, "sha256").hexdigest()
        report = {
            "blender_version": bpy.app.version_string,
            "blender_build_hash": bpy.app.build_hash.decode("ascii"),
            "blender_binary_sha256": digest,
            "extension_version": identity.manifest.version,
            "cpu": cpu,
            "architecture": platform.machine(),
            "system": platform.platform(),
            "workload": {
                "engine": scene.render.engine,
                "device": scene.path_resolve("cycles.device"),
                "compositor_device": scene.render.compositor_device,
                "resolution": (scene.render.resolution_x, scene.render.resolution_y),
                "threads": scene.render.threads,
                "samples": scene.path_resolve("cycles.samples"),
                "frames": tuple(_FRAMES),
                "repetitions": len(trials),
                "emission": _EMISSION,
                "exposure_stops": _EXPOSURE,
                "temporal_value_threshold": settings.value,
                "temporal_max_weight": settings.max_weight,
            },
            "timing_scope": {
                "dispatch": "Job File dispatch through prepare process exit, including snapshot writes.",
                "supervision": "Supervisor launch through exit, including both workers, receipt cleanup and control-server teardown.",
                "capture": "Native render, lossless EXR validation and receipt publication, excluding receipt lookup and capture cleanup.",
                "producer": "Capture and composited producer delivery, as recorded by the queue.",
                "temporal": "Receipt reads, CPU reconstruction, compositor replay and output, as recorded by the queue.",
                "first": "First measured frame in a fresh worker. Operating system caches remain in their ordinary state.",
                "subsequent": "Later frames in the same worker. Temporal first and last frames use one neighbor and middle frames use two.",
            },
            "seconds": {
                "dispatch": _summary(tuple(trial.dispatch for trial in trials)),
                "supervision": _summary(tuple(trial.supervision for trial in trials)),
                "capture_first": _summary(tuple(trial.capture[0] for trial in trials)),
                "capture_subsequent": _summary(tuple(chain.from_iterable(trial.capture[1:] for trial in trials))),
                "producer_first": _summary(tuple(trial.producer[0] for trial in trials)),
                "producer_subsequent": _summary(tuple(chain.from_iterable(trial.producer[1:] for trial in trials))),
                "temporal_first": _summary(tuple(trial.temporal[0] for trial in trials)),
                "temporal_subsequent_two_neighbors": _summary(tuple(chain.from_iterable(trial.temporal[1:-1] for trial in trials))),
                "temporal_subsequent_one_neighbor": _summary(tuple(trial.temporal[-1] for trial in trials)),
            },
            "samples_seconds": trials,
            "peak_subprocess_rss_bytes": peak,
            "rss_scope": "Largest process among waited descendants of the benchmark host." if peak is not None else "Unavailable on this platform.",
        }
        (artifacts / "benchmark.json").write_bytes(msgspec.json.format(msgspec.json.encode(report), indent=2) + b"\n")
