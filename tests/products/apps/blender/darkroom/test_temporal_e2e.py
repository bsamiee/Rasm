"""End-to-end sparse temporal queue preparation, mid-run cancellation, corrupted-receipt auto-repair, and resumed scene-linear delivery."""

from collections.abc import Mapping
from contextlib import ExitStack
from itertools import repeat, takewhile
from pathlib import Path
import subprocess
from types import SimpleNamespace

import anyio
import bpy
from expression import Option, Some
from expression.extra.result import catch
import msgspec
import pytest

from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink
from rasm.blender_host.plugin import CallOp
from rasm.records.stores import RecordFile
from rasm.rendering.batch.processes import terminate_child
from rasm.rendering.batch.queue import Progress
from rasm.testing.outcomes import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _CaptureRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Queue render log entry with the capture frame when present."""

    body: str
    attributes: Mapping[str, object]


# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.timeout(180)
def test_sparse_temporal_queue_prepares_cancels_repairs_corrupted_receipts_and_delivers(
    darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, scene_proof: SimpleNamespace, blender_artifacts: Path, call_op: CallOp
) -> None:
    """Dispatches a sparse temporal queue, cancels after job 0, corrupts two raw receipts, resumes with auto-repair, and verifies witness pixels."""
    layer = bpy.context.view_layer
    assert layer is not None

    camera_scene.frame_start, camera_scene.frame_end, camera_scene.frame_step = 1, 10, 2
    configure_cycles_cpu(camera_scene)
    camera_scene.view_layers.new("Unused").use = False
    layer.use_pass_vector = False
    scene_proof.animate()
    attach_exr_compositor_sink(camera_scene, directory=blender_artifacts / "composite", exposure=1.0)
    camera_scene.frame_set(3, subframe=0.25)

    settings = settled(darkroom.temporal.temporal_denoise.settings.bound(darkroom.identity)).struct(camera_scene)
    settings.enabled = True
    settings.value = 1.0
    settings.max_weight = 0.25
    settings.tolerance = 0.125

    host, receipt, dispatch = darkroom.configure_queue(blender_artifacts, render_output=blender_artifacts)
    source = blender_artifacts / "Motion_001.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}

    prior = blender_artifacts / source.stem / "v003" / layer.name / "Image" / "0003.exr"
    prior.parent.mkdir(parents=True)
    prior.write_bytes(b"prior delivery")

    log = darkroom.identity.telemetry.logs / f"{darkroom.identity.identifier(darkroom.run_host.RunCommand.RENDER)}.log"
    prior_log_size = catch(log.read_bytes, exception=FileNotFoundError)().map(len).default_value(0)

    assert settled(call_op(darkroom.identity, dispatch, {"scope": "LAYER"})) == {"FINISHED"}
    assert (camera_scene.frame_current, camera_scene.frame_subframe, layer.use_pass_vector, camera_scene.view_layers["Unused"].use) == (3, 0.25, False, False)

    pending = receipt.dispatched
    assert isinstance(pending, Some), pending
    sent = darkroom.wait_for_sent(host, pending.value)
    base, temporal = sent.queue.jobs
    assert temporal.prerequisites == (0,)
    assert tuple(base.frames.numbers) == tuple(temporal.frames.numbers) == scene_proof.delivery
    assert base.raw_frames == (1, 2, 3, 4, 5, 6, 7, 9, 10)
    assert temporal.raw_source == 0

    job = darkroom.supervision.Run(queue=sent.issued[0], target=darkroom.supervision.LocalMachine(retries=0))
    run_key = job.key_for(sent.queue, host).hex()
    progress: RecordFile[Progress] = darkroom.stores.RecordFile(path=host.path(run_key, darkroom.run_host.RunFile.PROGRESS), decoder=darkroom.queue.PROGRESS_DECODER)
    binary, *arguments = host.argv(darkroom.run_host.RunCommand.SUPERVISE, job)
    command = (binary, "--offline-mode", *arguments)

    interrupted = blender_artifacts / "interrupted.stdout"
    with interrupted.open("wb") as output, subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT) as supervisor, ExitStack() as cleanup:
        cleanup.callback(terminate_child, supervisor, owned=False)

        async def _stop_after_base_job() -> None:
            expected_marks = tuple((0, frame) for frame in scene_proof.delivery)

            async def observed() -> Option[Progress]:
                current = settled(progress.found())
                await anyio.sleep(0.01)
                return current

            with anyio.fail_after(60.0):
                ready = (
                    snapshot.value
                    for _ in takewhile(lambda _: supervisor.poll() is None, repeat(None))
                    if isinstance(snapshot := await observed(), Some) and tuple((mark.job, mark.frame) for mark in snapshot.value.marks) == expected_marks
                )
                current = await anext(ready, None)
            assert current is not None, (progress.found(), interrupted.read_text(encoding="utf-8"))
            settled(darkroom.supervision.stop(current))

        anyio.run(_stop_after_base_job)
        assert supervisor.wait(timeout=15) == 0

    cancelled = settled(progress.read())
    assert cancelled.ending is darkroom.queue.Ending.CANCELLED
    assert tuple((mark.job, mark.frame) for mark in cancelled.marks) == tuple((0, frame) for frame in scene_proof.delivery)

    receipts = base.raw_path
    saved = {int(path.stem.rpartition("-")[0]): path for path in receipts.glob("*/*.exr")}
    assert tuple(sorted(saved)) == scene_proof.delivery
    saved[3].write_bytes(saved[1].read_bytes())
    saved[5].write_bytes(b"interrupted native receipt")

    with (blender_artifacts / "resumed.stdout").open("wb") as output:
        resumed = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=120)
    assert resumed.returncode == 0, (blender_artifacts / "resumed.stdout").read_text(encoding="utf-8")

    done = settled(progress.read())
    assert done.ending is darkroom.queue.Ending.SUCCEEDED
    assert done.marks[: len(cancelled.marks)] == cancelled.marks
    assert tuple((mark.job, mark.frame) for mark in done.marks) == tuple((part, frame) for part in range(2) for frame in scene_proof.delivery)
    assert not receipts.exists()

    native_frames = tuple(
        frame
        for record in msgspec.json.Decoder(_CaptureRecord).decode_lines(log.read_bytes()[prior_log_size:])
        if record.body == "Temporal source captured" and isinstance(frame := record.attributes.get("frame"), int)
    )
    assert tuple(sorted(native_frames)) == (1, 2, 3, 3, 4, 5, 5, 6, 7, 9, 10), native_frames
    assert prior.read_bytes() == b"prior delivery"

    scene_proof.verify_delivery(source, Path(temporal.file))
