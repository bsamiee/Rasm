"""Sparse temporal delivery across cancellation, receipt repair, and offline resume."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from pathlib import Path
import subprocess
from typing import TypedDict

import anyio
import bpy
from expression.extra.result import catch
import msgspec
import numpy
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import attach_exr_compositor_sink
from rasm.blender_host.pixels import assert_pixels_close, pixel_at, read_exr
from rasm.blender_host.plugin import Installed
from rasm.render_jobs.queues.control import Request
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.supervision import LocalMachine, Run
from rasm.render_sessions.queues.plans import RenderScope
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class _CaptureRecord(TypedDict):
    body: str
    attributes: dict[str, object]


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.blender_replay
@pytest.mark.timeout(180)
def test_sparse_temporal_queue_prepares_cancels_repairs_corrupted_receipts_and_delivers(
    installed: Installed,
    identity: Identity,
    camera_scene: bpy.types.Scene,
    motion_scene: tuple[bpy.types.Object, Mapping[int, tuple[int, int, float]]],
    blender_artifacts: Path,
    prepare_queue: Callable[[Path, RenderScope, LocalMachine], tuple[RenderQueue, Run, HostCommands]],
) -> None:
    """Dispatches a sparse temporal queue, cancels after job 0, corrupts two raw receipts, resumes with auto-repair, and verifies witness pixels."""
    layer = bpy.context.view_layer
    assert layer is not None
    ending = installed(Progress.__module__).Ending
    scope = RenderScope.LAYER
    request = installed.symbol(Request).STOP
    command_kind = RunCommand.RENDER
    machine = installed.symbol(LocalMachine)(retries=0)

    _, samples = motion_scene
    frames = range(min(samples), max(samples) + 1, 2)
    delivery = tuple(frames)
    expected_marks = tuple((0, frame) for frame in delivery)
    camera_scene.frame_start, camera_scene.frame_end, camera_scene.frame_step = (frames.start, max(samples), frames.step)
    configure_cycles_cpu(camera_scene)
    camera_scene.view_layers.new("Unused").use = False
    layer.use_pass_vector = False
    attach_exr_compositor_sink(camera_scene, directory=blender_artifacts / "composite", exposure=1.0)
    camera_scene.frame_set(3, subframe=0.25)

    source = blender_artifacts / "Motion_001.blend"
    prior = blender_artifacts / source.stem / "v003" / layer.name / "Image" / "0003.exr"
    prior.parent.mkdir(parents=True)
    prior.write_bytes(b"prior delivery")

    log = identity.telemetry.logs / f"{identity.identifier(command_kind)}.log"
    prior_log_size = catch(log.read_bytes, exception=FileNotFoundError)().map(len).default_value(0)

    queue, run, host = prepare_queue(source, scope, machine)
    command, progress = host.argv(installed.symbol(RunCommand).SUPERVISE, run), run.progress(queue, host)
    assert "--offline-mode" in command
    assert (camera_scene.frame_current, camera_scene.frame_subframe, layer.use_pass_vector, camera_scene.view_layers["Unused"].use) == (3, 0.25, False, False)

    base, temporal = queue.jobs
    assert temporal.prerequisites == (0,)
    assert (tuple(base.frames.numbers), tuple(temporal.frames.numbers)) == (delivery, delivery)
    assert base.raw_frames == (1, 2, 3, 4, 5, 6, 7, 9, 10)
    assert temporal.raw_source == 0

    interrupted = blender_artifacts / "interrupted.stdout"
    with interrupted.open("wb") as output, subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT) as supervisor, ExitStack() as cleanup:
        cleanup.callback(terminate_child, supervisor, owned=False)

        async def stop_after_base_job() -> None:
            with anyio.fail_after(60.0):
                while supervisor.poll() is None:
                    current = settled(progress.found()).to_optional()
                    match current:
                        case candidate if candidate is not None and tuple((mark.job, mark.frame) for mark in candidate.marks) == expected_marks:
                            settled(candidate.requested(request))
                            return
                        case _:
                            await anyio.sleep(0.01)
            pytest.fail(f"Supervisor exited before cancellation at {progress.path}: {progress.found()}\n{interrupted.read_text(encoding='utf-8')}")

        anyio.run(stop_after_base_job)
        assert supervisor.wait(timeout=15) == 0

    cancelled = settled(progress.read())
    assert cancelled.ending is ending.CANCELLED
    assert tuple((mark.job, mark.frame) for mark in cancelled.marks) == expected_marks

    receipts = base.raw_path
    saved = {int(path.stem.rpartition("-")[0]): path for path in receipts.glob("*/*.exr")}
    assert tuple(sorted(saved)) == delivery
    saved[3].write_bytes(saved[1].read_bytes())
    saved[5].write_bytes(b"interrupted native receipt")

    with (blender_artifacts / "resumed.stdout").open("wb") as output:
        resumed = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=120)
    assert resumed.returncode == 0, (blender_artifacts / "resumed.stdout").read_text(encoding="utf-8")

    done = settled(progress.read())
    assert done.ending is ending.SUCCEEDED
    assert done.marks[: len(cancelled.marks)] == cancelled.marks
    assert tuple((mark.job, mark.frame) for mark in done.marks) == tuple((part, frame) for part in range(2) for frame in delivery)
    assert not receipts.exists()

    native_frames = sorted(
        frame
        for record in msgspec.json.Decoder(_CaptureRecord).decode_lines(log.read_bytes()[prior_log_size:])
        if record["body"] == "Temporal source captured" and isinstance(frame := record["attributes"].get("frame"), int)
    )
    assert native_frames == [1, 2, 3, 3, 4, 5, 5, 6, 7, 9, 10]
    assert prior.read_bytes() == b"prior delivery"

    temporal_path = Path(temporal.file)
    composite_dir = blender_artifacts / "composite"
    assert {path.name for path in composite_dir.iterdir() if path.is_dir()} == {temporal_path.stem}
    expected_sets = ((composite_dir, 4, tuple(samples[frame][2] for frame in delivery)), (composite_dir / temporal_path.stem, 5, (0.261875, 0.491875, 0.422975, 0.2456, 0.631875)))
    for folder, version, values in expected_sets:
        outputs = sorted(folder.glob("*.exr"))
        assert len(outputs) == len(delivery), outputs
        assert (blender_artifacts / source.stem / f"v{version:03}").is_dir()
        for path, frame, expected in zip(outputs, delivery, values, strict=True):
            x, y, _ = samples[frame]
            assert f"{frame:04}" in path.stem, (path, frame)
            output = read_exr(path)
            actual = numpy.asarray(pixel_at(output, x, y), dtype=numpy.float32)
            wanted = numpy.asarray((2.0 * expected, 2.0 * expected, 2.0 * expected, 1.0), dtype=numpy.float32)
            assert_pixels_close(actual, wanted, atol=0.004, artifacts=blender_artifacts, label=f"v{version}-frame-{frame}")
            numpy.testing.assert_allclose(pixel_at(output, 2, 2), (0.0, 0.0, 0.0, 0.0), atol=1e-5, err_msg=str(path))
