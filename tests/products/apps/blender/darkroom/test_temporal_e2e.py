"""End-to-end sparse temporal queue preparation, mid-run cancellation, corrupted-receipt auto-repair, and resumed scene-linear delivery."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from itertools import repeat, takewhile
from pathlib import Path
import subprocess

import anyio
import bpy
from expression import Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.sessions.planning import RenderScope, Sent
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink
from rasm.blender_host.pixels import assert_pixels_close, pixel_at, read_exr
from rasm.records.stores import RecordFile
from rasm.rendering.batch.control import Request
from rasm.rendering.batch.host import HostCommands, RunCommand, RunFile
from rasm.rendering.batch.processes import terminate_child
from rasm.rendering.batch.queue import Ending, Progress, PROGRESS_DECODER
from rasm.rendering.batch.supervision import LocalMachine, Run
from rasm.testing.outcomes import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _CaptureRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Queue render log entry with the capture frame when present."""

    body: str
    attributes: Mapping[str, object]


# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.blender_replay
@pytest.mark.timeout(180)
def test_sparse_temporal_queue_prepares_cancels_repairs_corrupted_receipts_and_delivers(
    identity: Identity,
    temporal_delivery: bpy.types.Scene,
    motion_scene: tuple[bpy.types.Object, tuple[tuple[int, int, float], ...]],
    blender_artifacts: Path,
    prepare_queue: Callable[[Path, RenderScope], tuple[HostCommands, Sent]],
) -> None:
    """Dispatches a sparse temporal queue, cancels after job 0, corrupts two raw receipts, resumes with auto-repair, and verifies witness pixels."""
    layer = bpy.context.view_layer
    assert layer is not None

    _, samples = motion_scene
    delivery = tuple(range(1, len(samples) + 1, 2))
    temporal_delivery.frame_start, temporal_delivery.frame_end, temporal_delivery.frame_step = delivery[0], len(samples), delivery[1] - delivery[0]
    configure_cycles_cpu(temporal_delivery)
    temporal_delivery.view_layers.new("Unused").use = False
    layer.use_pass_vector = False
    attach_exr_compositor_sink(temporal_delivery, directory=blender_artifacts / "composite", exposure=1.0)
    temporal_delivery.frame_set(3, subframe=0.25)

    source = blender_artifacts / "Motion_001.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(source)) == {"FINISHED"}

    prior = blender_artifacts / source.stem / "v003" / layer.name / "Image" / "0003.exr"
    prior.parent.mkdir(parents=True)
    prior.write_bytes(b"prior delivery")

    log = identity.telemetry.logs / f"{identity.identifier(RunCommand.RENDER)}.log"
    prior_log_size = catch(log.read_bytes, exception=FileNotFoundError)().map(len).default_value(0)

    host, sent = prepare_queue(blender_artifacts, RenderScope.LAYER)
    assert (temporal_delivery.frame_current, temporal_delivery.frame_subframe, layer.use_pass_vector, temporal_delivery.view_layers["Unused"].use) == (3, 0.25, False, False)

    base, temporal = sent.queue.jobs
    assert temporal.prerequisites == (0,)
    assert tuple(base.frames.numbers) == tuple(temporal.frames.numbers) == delivery
    assert base.raw_frames == (1, 2, 3, 4, 5, 6, 7, 9, 10)
    assert temporal.raw_source == 0

    job = Run(queue=sent.issued[0], target=LocalMachine(retries=0))
    run_key = job.key_for(sent.queue, host).hex()
    progress: RecordFile[Progress] = RecordFile(path=host.path(run_key, RunFile.PROGRESS), decoder=PROGRESS_DECODER)
    binary, *arguments = host.argv(RunCommand.SUPERVISE, job)
    command = (binary, "--offline-mode", *arguments)

    interrupted = blender_artifacts / "interrupted.stdout"
    with interrupted.open("wb") as output, subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT) as supervisor, ExitStack() as cleanup:
        cleanup.callback(terminate_child, supervisor, owned=False)

        async def _stop_after_base_job() -> None:
            expected_marks = tuple((0, frame) for frame in delivery)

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
            settled(current.requested(Request.STOP))

        anyio.run(_stop_after_base_job)
        assert supervisor.wait(timeout=15) == 0

    cancelled = settled(progress.read())
    assert cancelled.ending is Ending.CANCELLED
    assert tuple((mark.job, mark.frame) for mark in cancelled.marks) == tuple((0, frame) for frame in delivery)

    receipts = base.raw_path
    saved = {int(path.stem.rpartition("-")[0]): path for path in receipts.glob("*/*.exr")}
    assert tuple(sorted(saved)) == delivery
    saved[3].write_bytes(saved[1].read_bytes())
    saved[5].write_bytes(b"interrupted native receipt")

    with (blender_artifacts / "resumed.stdout").open("wb") as output:
        resumed = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=120)
    assert resumed.returncode == 0, (blender_artifacts / "resumed.stdout").read_text(encoding="utf-8")

    done = settled(progress.read())
    assert done.ending is Ending.SUCCEEDED
    assert done.marks[: len(cancelled.marks)] == cancelled.marks
    assert tuple((mark.job, mark.frame) for mark in done.marks) == tuple((part, frame) for part in range(2) for frame in delivery)
    assert not receipts.exists()

    native_frames = tuple(
        frame
        for record in msgspec.json.Decoder(_CaptureRecord).decode_lines(log.read_bytes()[prior_log_size:])
        if record.body == "Temporal source captured" and isinstance(frame := record.attributes.get("frame"), int)
    )
    assert tuple(sorted(native_frames)) == (1, 2, 3, 3, 4, 5, 5, 6, 7, 9, 10), native_frames
    assert prior.read_bytes() == b"prior delivery"

    temporal_path = Path(temporal.file)
    composite_dir = blender_artifacts / "composite"
    assert {path.name for path in composite_dir.iterdir() if path.is_dir()} == {temporal_path.stem}
    expected_sets = ((composite_dir, 4, tuple(samples[frame - 1][2] for frame in delivery)), (composite_dir / temporal_path.stem, 5, (0.261875, 0.491875, 0.422975, 0.2456, 0.631875)))
    deliveries = tuple((version, tuple(sorted(folder.glob("*.exr"))), values) for folder, version, values in expected_sets)
    assert all(len(outputs) == len(delivery) for _, outputs, _ in deliveries), deliveries
    assert all((blender_artifacts / source.stem / f"v{version:03}").is_dir() for version, _, _ in deliveries)

    def verify_frame(proof: tuple[int, Path, int, float]) -> None:
        version, path, frame, expected = proof
        x, y, _ = samples[frame - 1]
        actual = numpy.asarray(pixel_at(read_exr(path), x, y), dtype=numpy.float32)
        wanted = numpy.asarray((2.0 * expected, 2.0 * expected, 2.0 * expected, 1.0), dtype=numpy.float32)
        assert_pixels_close(actual, wanted, rtol=0.0, atol=0.004, artifacts=blender_artifacts, label=f"v{version}-frame-{frame}")

    seq.iter(verify_frame)((version, path, frame, value) for version, outputs, values in deliveries for path, frame, value in zip(outputs, delivery, values, strict=True))
