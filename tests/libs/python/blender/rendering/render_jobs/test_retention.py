"""Stored frames and records of saved queues, and what of theirs goes when."""

from datetime import timedelta
from pathlib import Path

from expression import Ok
import msgspec
import pytest

from rasm.render_jobs.queues.jobs import RenderQueue
from rasm.render_jobs.queues.progress import Progress, Rendered, Status
from rasm.render_jobs.workers.supervision import HostCommands
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("ending, kept", [(None, True), (Status.FAILED, True), (Status.CANCELLED, True), (Status.SUCCEEDED, False)])
def test_recording_a_queue_again_preserves_an_unfinished_run_and_resets_a_succeeded_one(snapshot_queue: RenderQueue, host: HostCommands, ending: Status | None, *, kept: bool) -> None:
    """Unfinished progress for the same queue resumes its marks, and a succeeded run starts fresh."""
    file = settled(host.files.record(snapshot_queue))
    finished = {snapshot_queue.keys[0]: (Rendered(frame=7, tile=None, elapsed=timedelta(seconds=2), machine="A"),)}
    settled(file.progress.write(Progress(finished=finished, ending=ending)))
    assert settled(host.files.record(snapshot_queue)) == file
    resumed = settled(file.progress.read())
    assert (resumed.ending, resumed.finished) == (None, finished if kept else {})


def test_expired_queue_removes_only_its_stored_frames(snapshot_queue: RenderQueue, host: HostCommands, tmp_path: Path) -> None:
    """Clearing one run leaves other snapshots and unrelated output intact, and pruning leaves an unfinished one until told otherwise."""
    (producer,) = snapshot_queue.jobs
    unrelated = tmp_path / "outside" / "1_unrelated.blend"
    unrelated.with_suffix(".raw").mkdir(parents=True)
    changed = msgspec.structs.replace(snapshot_queue, jobs=(producer, msgspec.structs.replace(producer, file=str(unrelated))))
    local, expired = settled(host.files.record(snapshot_queue)), settled(host.files.record(changed))

    assert host.files.clear(expired.key) == Ok(None)
    assert not expired.path.exists()
    assert producer.raw_path.is_dir()
    assert host.files.prune(0) == Ok(None)
    assert local.path.exists()
    assert host.files.prune(0, unfinished=True) == Ok(None)
    assert not producer.raw_path.exists()
    assert Path(producer.file).is_file()
    assert unrelated.with_suffix(".raw").is_dir()


def test_expiry_preserves_a_nested_retained_queue(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """A folder of stored frames cannot be removed if another queue's are inside it."""
    (producer,) = snapshot_queue.jobs
    nested = producer.raw_path / "snapshots" / ("2" * 32) / "0_Scene.blend"
    frame = nested.with_suffix(".raw") / "7.exr"
    frame.parent.mkdir(parents=True)
    frame.write_bytes(b"other queue")
    settled(host.files.record(msgspec.structs.replace(snapshot_queue, jobs=(msgspec.structs.replace(producer, file=str(nested)),))))

    assert host.files.clear(settled(host.files.record(snapshot_queue)).key) == Ok(None)
    assert frame.read_bytes() == b"other queue"


def test_completed_queue_does_not_retain_another_completed_queues_stored_frames(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """The last successful queue retires shared frames without waiting for expiry."""
    (producer,) = snapshot_queue.jobs
    local, other = (settled(host.files.record(queue)) for queue in (snapshot_queue, msgspec.structs.replace(snapshot_queue, extension="other")))
    settled(other.progress.write(Progress(ending=Status.SUCCEEDED)))

    assert host.files.release(local.key, snapshot_queue.raw_paths) == Ok(None)
    assert not producer.raw_path.exists()
    assert host.files.release(local.key, snapshot_queue.raw_paths) == Ok(None)
    assert Path(producer.file).is_file()


def test_cleared_deletes_only_the_named_runs_files(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """Clearing a finished run deletes its queue, progress, and log files while keeping sibling runs and files intact."""
    file = settled(host.files.record(snapshot_queue))
    beside = file.path.with_suffix(".blend"), host.files.queue("a" * 32).log("A")
    for path in (*beside, file.log("A"), file.log("B")):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(path.name, encoding="utf-8")

    assert host.files.clear(file.key) == Ok(None)
    assert not file.path.exists()
    assert not file.folder.exists()
    assert [path.read_text(encoding="utf-8") for path in beside] == [path.name for path in beside]
