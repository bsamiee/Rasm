"""Sparse temporal delivery across cancellation, receipt repair, and offline resume."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from datetime import timedelta
from pathlib import Path
import subprocess
from typing import TypedDict

import anyio
import bpy
from expression.extra.result import catch
import msgspec
import numpy
import pytest
from rasm.render_jobs.queues.inventory import RenderQueue

from rasm.addons.addon import Addon
from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.plugin import Extension
from rasm.blender_host.scenes import add_file_output, use_cycles
from rasm.render.queues.plans import RenderScope
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.supervision import Run, RunSettings
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class _CaptureRecord(TypedDict):
    body: str
    attributes: dict[str, object]


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.enable_socket
@pytest.mark.timeout(180)
def test_sparse_temporal_queue_prepares_cancels_repairs_corrupted_receipts_and_delivers(
    extension: Extension,
    addon: Addon,
    camera_scene: bpy.types.Scene,
    motion_scene: tuple[bpy.types.Object, Mapping[int, tuple[int, int, float]]],
    tmp_path: Path,
    prepare_queue: Callable[[Path, RenderScope, RunSettings], tuple[RenderQueue, Run, HostCommands]],
) -> None:
    """Every other frame is queued, stopped after the first job, two of its stored passes are damaged, and resuming renders those alone.

    Each delivered frame takes a quarter of its difference to the frames beside it in its shot, less the larger that difference is.
    """
    layer = bpy.context.view_layer
    assert layer is not None
    ending = extension.module(Progress.__module__).Ending
    scope = RenderScope.LAYER
    command_kind = RunCommand.WORK
    settings = extension.vendored(RunSettings)(retries=0, interval=timedelta(seconds=0.2))

    _, samples = motion_scene
    frames = range(min(samples), max(samples) + 1, 2)
    delivery = tuple(frames)
    camera_scene.frame_start, camera_scene.frame_end, camera_scene.frame_step = (frames.start, max(samples), frames.step)
    use_cycles(camera_scene)
    camera_scene.view_layers.new("Unused").use = False
    layer.use_pass_vector = False
    add_file_output(camera_scene, tmp_path / "composite", exposure=1.0)
    camera_scene.frame_set(3, subframe=0.25)

    source = tmp_path / "Motion_001.blend"
    prior = tmp_path / source.stem / "v003" / layer.name / "Image" / "0003.exr"
    prior.parent.mkdir(parents=True)
    prior.write_bytes(b"prior delivery")

    log = addon.log.folder / f"{addon.identifier(command_kind)}.log"
    prior_log_size = catch(log.read_bytes, exception=FileNotFoundError)().map(len).default_value(0)

    queue, run, host = prepare_queue(source, scope, settings)
    command, progress = host.argv(extension.vendored(RunCommand).SUPERVISE, run), run.file.progress
    assert "--offline-mode" in command
    assert (camera_scene.frame_current, camera_scene.frame_subframe, layer.use_pass_vector, camera_scene.view_layers["Unused"].use) == (3, 0.25, False, False)

    base, temporal = queue.jobs
    assert temporal.prerequisites == (0,)
    assert (tuple(base.frames.numbers), tuple(temporal.frames.numbers)) == (delivery, delivery)
    assert base.raw_frames == (1, 2, 3, 4, 5, 6, 7, 9, 10)
    assert temporal.raw_source == 0

    def rendered(state: Progress) -> tuple[tuple[int, ...], ...]:
        return tuple(tuple(mark.frame for mark in state.finished.get(key, ())) for key in queue.keys)

    interrupted = tmp_path / "interrupted.stdout"
    with interrupted.open("wb") as output, subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT) as supervisor, ExitStack() as cleanup:
        cleanup.callback(terminate_child, supervisor, owned=False)

        async def stop_after_base_job() -> None:
            with anyio.fail_after(60.0):
                while supervisor.poll() is None:
                    if settled(progress.found()).filter(lambda state: rendered(state) == (delivery, ())).is_some():
                        settled(run.file.stop())
                        return
                    await anyio.sleep(0.01)
            pytest.fail(f"Supervisor exited before cancellation at {progress.path}: {progress.found()}\n{interrupted.read_text(encoding='utf-8')}")

        anyio.run(stop_after_base_job)
        assert supervisor.wait(timeout=15) == 0

    cancelled = settled(progress.read())
    assert cancelled.ending is ending.CANCELLED
    assert rendered(cancelled) == (delivery, ())

    receipts = base.raw_path
    saved = {int(path.stem.rpartition("-")[0]): path for path in receipts.glob("*/*.exr")}
    assert tuple(sorted(saved)) == delivery
    saved[3].write_bytes(saved[1].read_bytes())
    saved[5].write_bytes(b"interrupted native receipt")

    settled(run.file.resume())
    with (tmp_path / "resumed.stdout").open("wb") as output:
        resumed = subprocess.run(command, stdout=output, stderr=subprocess.STDOUT, timeout=120)
    assert resumed.returncode == 0, (tmp_path / "resumed.stdout").read_text(encoding="utf-8")

    done = settled(progress.read())
    assert done.ending is ending.SUCCEEDED
    assert done.finished[queue.keys[0]] == cancelled.finished[queue.keys[0]]
    assert rendered(done) == (delivery, delivery)
    assert not receipts.exists()

    native_frames = sorted(
        frame
        for record in msgspec.json.Decoder(_CaptureRecord).decode_lines(log.read_bytes()[prior_log_size:])
        if record["body"] == "Temporal source captured" and isinstance(frame := record["attributes"].get("frame"), int)
    )
    assert native_frames == [1, 2, 3, 3, 4, 5, 5, 6, 7, 9, 10]
    assert prior.read_bytes() == b"prior delivery"

    temporal_path = Path(temporal.file)
    composite_dir = tmp_path / "composite"
    assert {path.name for path in composite_dir.iterdir() if path.is_dir()} == {temporal_path.stem}
    beside = {1: (2,), 3: (2, 4), 5: (4, 6), 7: (6,), 9: (10,)}

    def blended(frame: int) -> float:
        light = samples[frame][2]
        steps = (samples[other][2] - light for other in beside[frame])
        return light + sum(0.25 * (1.0 - abs(step)) * step for step in steps)

    expected_sets = ((composite_dir, 4, tuple(samples[frame][2] for frame in delivery)), (composite_dir / temporal_path.stem, 5, tuple(map(blended, delivery))))
    for folder, version, values in expected_sets:
        outputs = sorted(folder.glob("*.exr"))
        assert len(outputs) == len(delivery), outputs
        assert (tmp_path / source.stem / f"v{version:03}").is_dir()
        for path, frame, expected in zip(outputs, delivery, values, strict=True):
            x, y, _ = samples[frame]
            assert f"{frame:04}" in path.stem, (path, frame)
            output = read_exr(path)[::-1]
            actual = output[y, x]
            wanted = numpy.asarray((2.0 * expected, 2.0 * expected, 2.0 * expected, 1.0), dtype=numpy.float32)
            assert_pixels_close(actual, wanted, atol=0.004, artifacts=tmp_path, label=f"v{version}-frame-{frame}")
            numpy.testing.assert_allclose(output[2, 2], (0.0, 0.0, 0.0, 0.0), atol=1e-5, err_msg=str(path))
