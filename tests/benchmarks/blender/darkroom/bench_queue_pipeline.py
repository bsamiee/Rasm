"""Benchmarks for Darkroom render-queue dispatch, supervision, EXR capture, and 2-neighbor temporal reconstruction (replaces toy 32x32 `bench_queue.py`)."""

from collections.abc import Mapping
import os
from pathlib import Path
import subprocess
from time import perf_counter
from types import MappingProxyType, SimpleNamespace

import bpy
from expression import Some
from expression.extra.result import catch
import msgspec
import numpy as np
import pytest
from rasm_bench_blender_support import assert_non_black, BenchmarkFixture, digest_array, write_extra_metrics
from rasm_blender_testing.pixels import read_exr
from rasm_testing import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_EXPOSURE = 1.0

# --- [MODELS] ---------------------------------------------------------------------------


class _LogEntry(msgspec.Struct, frozen=True):
    """Structured production worker log entry."""

    body: str
    severity_number: int
    attributes: Mapping[str, object] = MappingProxyType({})


class _StageTimings(msgspec.Struct, frozen=True, kw_only=True):
    """Decomposed queue dispatch, supervision, capture, and temporal durations in seconds."""

    dispatch_s: float
    supervision_s: float
    frame_count: int
    pixel_digest: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def _prepare_queue_scene(
    darkroom: SimpleNamespace, scene: bpy.types.Scene, *, width: int, height: int, samples: int, frame_count: int, composite_dir: Path
) -> tuple[bpy.types.CompositorNodeOutputFile, tuple[float, ...]]:
    emission_ramp = tuple((index + 2) / (frame_count + 6) for index in range(frame_count))
    scene.frame_start, scene.frame_end, scene.frame_step = 1, frame_count, 1
    settled(
        darkroom.data.assigned(
            scene, {("render", "engine"): "CYCLES", ("cycles", "device"): "CPU", ("cycles", "samples"): samples, ("cycles", "use_adaptive_sampling"): False, ("cycles", "use_denoising"): False}
        )
    )
    scene.render.compositor_device = "CPU"
    scene.render.threads_mode = "FIXED"
    scene.render.threads = 4
    scene.render.resolution_x = width
    scene.render.resolution_y = height
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = True
    scene.render.use_motion_blur = False

    camera = scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    bpy.data.batch_remove(ids=tuple(item for item in scene.objects if item != camera))
    camera.location = (0.0, 0.0, 16.0)
    camera.rotation_euler = (0.0, 0.0, 0.0)
    camera.data.type = "ORTHO"
    camera.data.ortho_scale = 16.0

    assert bpy.ops.mesh.primitive_plane_add(size=8.0) == {"FINISHED"}
    plane = bpy.context.object
    assert plane is not None
    assert isinstance(plane.data, bpy.types.Mesh)
    material = bpy.data.materials.new("BenchQueueEmission")
    material.use_nodes = True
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
    scene.frame_set(1)

    nodes = darkroom.nodes
    entry_group = nodes.NodeGroup(
        key="bench_queue_exposure",
        name="Bench Queue Exposure",
        graph=nodes.Graph(kind=bpy.types.CompositorNodeTree),
        interface=nodes.Interface(
            inputs=(nodes.Socket(key="image_input", name="Image", kind=bpy.types.NodeSocketColor),), outputs=(nodes.Socket(key="image_output", name="Image", kind=bpy.types.NodeSocketColor),)
        ),
    )
    tree = settled(nodes.made(entry_group, darkroom.identity))
    source = tree.nodes.new(bpy.types.NodeGroupInput.__name__)
    exposure = tree.nodes.new(bpy.types.CompositorNodeExposure.__name__)
    amount = exposure.inputs["Exposure"]
    assert isinstance(amount, bpy.types.NodeSocketFloat)
    amount.default_value = _EXPOSURE
    sink = tree.nodes.new(bpy.types.CompositorNodeOutputFile.__name__)
    assert isinstance(sink, bpy.types.CompositorNodeOutputFile)
    sink.file_name = "result_####"
    fmt = sink.format
    assert fmt is not None
    fmt.media_type = "IMAGE"
    fmt.file_format = "OPEN_EXR"
    fmt.color_depth = "32"
    fmt.color_mode = "RGBA"
    sink.file_output_items.clear()
    sink.file_output_items.new("RGBA", "Image")
    sink.directory = str(Path(os.fsdecode(bpy.path.template_escape(str(composite_dir)))) / "{blend_name}")
    end = tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
    inputs = sink.inputs
    assert inputs is not None
    tree.links.new(source.outputs["Image"], exposure.inputs["Image"])
    tree.links.new(exposure.outputs["Image"], inputs[0])
    tree.links.new(exposure.outputs["Image"], end.inputs["Image"])
    entry = scene.compositor_effects.new(tree.name)
    entry.node_group = tree
    entry.enable_for_render = True

    settings = settled(darkroom.renders.temporal_denoise.settings.bound(darkroom.identity)).struct(scene)
    settings.enabled = True
    settings.value = 1.0
    settings.max_weight = 0.25
    return sink, emission_ramp


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("width,height,samples,frame_count", [pytest.param(64, 64, 1, 4, id="smoke-64x64-1spp-4f"), pytest.param(1920, 1080, 16, 6, id="canonical-1920x1080-16spp-6f")])
def test_bench_darkroom_queue_pipeline(
    benchmark: BenchmarkFixture, darkroom: SimpleNamespace, scene: bpy.types.Scene, blender_artifacts: Path, width: int, height: int, samples: int, frame_count: int
) -> None:
    """Measures Darkroom dispatch, supervision, multi-frame EXR capture, and 2-neighbor temporal replay across protocol smoke and 1080p canonical regimes."""
    queue = next(row for row in darkroom.renders.rows if isinstance(row, darkroom.render.QueueRun))
    prefs = settled(queue.preference.read(darkroom.identity))
    prefs.kind = "JobFile"
    prefs.folder = str(blender_artifacts)
    prefs.command = prefs.topic = ""
    prefs.awake = prefs.shutdown = False
    trial_index = 0

    def run() -> _StageTimings:
        nonlocal trial_index
        trial_index += 1
        trial_dir = blender_artifacts / f"trial-{width}x{height}-{trial_index}"
        trial_dir.mkdir(parents=True, exist_ok=True)
        composite = trial_dir / "composite"
        _prepare_queue_scene(darkroom, scene, width=width, height=height, samples=samples, frame_count=frame_count, composite_dir=composite)
        blender_prefs = bpy.context.preferences
        assert blender_prefs is not None
        blender_prefs.filepaths.render_output_directory = str(trial_dir)
        assert bpy.ops.wm.save_userpref() == {"FINISHED"}
        assert bpy.ops.wm.save_as_mainfile(filepath=str(trial_dir / "BenchQueue.blend")) == {"FINISHED"}

        dispatcher = settled(queue.bound(darkroom.identity))
        domain, operator = darkroom.identity.name(bpy.types.Operator, queue.dispatching.key).split(".", 1)
        t0 = perf_counter()
        assert getattr(getattr(bpy.ops, domain), operator)(scope="LAYER") == {"FINISHED"}
        preparing = dispatcher.state.preparing
        assert isinstance(preparing, Some)
        _, proc = preparing.value
        try:
            assert proc.wait(timeout=60) == 0
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        dispatch_s = perf_counter() - t0

        observed = settled(dispatcher.observation(bpy.context))
        assert isinstance(observed, Some)
        assert not observed.value.refused
        sent = observed.value.sent
        assert isinstance(sent, Some)
        result = sent.value
        _, temporal = result.queue.jobs

        host = dispatcher.host
        rendering = darkroom.rendering
        records = darkroom.records
        run_spec = rendering.Run(queue=result.issued[0], target=rendering.LocalMachine(retries=0, sampled=False))
        binary, *args = host.argv(rendering.RunCommand.SUPERVISE, run_spec)
        progress_record = records.RecordFile(path=host.path(run_spec.key_for(result.queue, host).hex(), rendering.RunFile.PROGRESS), decoder=rendering.PROGRESS_DECODER)
        sup_log = trial_dir / "supervisor.stdout"
        t1 = perf_counter()
        with sup_log.open("wb") as stream, subprocess.Popen((binary, "--offline-mode", *args), stdout=stream, stderr=subprocess.STDOUT) as command:
            try:
                status = command.wait(timeout=180)
            except (subprocess.TimeoutExpired, KeyboardInterrupt):
                if catch(command.wait, exception=subprocess.TimeoutExpired)(timeout=5).is_error():
                    command.kill()
                raise
            supervision_s = perf_counter() - t1
        assert status == 0, sup_log.read_text(encoding="utf-8", errors="replace")
        progress = settled(progress_record.read())
        assert progress.ending is rendering.Ending.SUCCEEDED
        assert not progress.pending

        render_log = darkroom.identity.reports.logs / f"{host.commands[rendering.RunCommand.RENDER]}.log"
        for raw_log in catch(render_log.read_bytes, exception=OSError)().to_option().to_list():
            entries = msgspec.json.Decoder(_LogEntry).decode_lines(raw_log)
            assert all(entry.severity_number < 17 for entry in entries)

        temporal_dir = composite / Path(temporal.file).stem
        exr_files = tuple(sorted(temporal_dir.glob("*.exr")))
        assert len(exr_files) == frame_count
        mid_pixels = read_exr(exr_files[len(exr_files) // 2])
        assert mid_pixels.shape == (height, width, 4)
        assert_non_black(mid_pixels, label=f"queue-{width}x{height}")
        np.testing.assert_allclose(mid_pixels[0, 0], (0.0, 0.0, 0.0, 0.0), rtol=0.0, atol=0.004)
        settled(host.pruned(lambda _: ()))
        return _StageTimings(dispatch_s=dispatch_s, supervision_s=supervision_s, frame_count=frame_count, pixel_digest=digest_array(mid_pixels))

    timings = benchmark(run)
    assert timings.frame_count == frame_count
    assert len(timings.pixel_digest) == 16
    write_extra_metrics(blender_artifacts.parent, f"queue_{width}x{height}_{samples}spp", {"dispatch_s": timings.dispatch_s, "supervision_s": timings.supervision_s, "digest": timings.pixel_digest})
