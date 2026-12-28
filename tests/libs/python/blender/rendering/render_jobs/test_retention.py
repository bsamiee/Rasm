"""Receipt ownership and removal across shared and nested inventories."""

from datetime import timedelta
import os
from pathlib import Path

from expression import Ok
from expression.collections import seq
import msgspec

from rasm.records.locks import with_lock
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.progress import Ending, Progress
from rasm.render_jobs.workers.commands import HostCommands
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_expired_queue_removes_only_its_snapshot_receipts(local_queue: RenderQueue, host: HostCommands, tmp_path: Path) -> None:
    """Pruning one expired run leaves other snapshots and unrelated output intact."""
    producer = local_queue.jobs[0]
    snapshot = Path(producer.file)
    unrelated = tmp_path / "outside" / "1_unrelated.blend"

    def output(path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()
        path.with_suffix(".raw").mkdir()

    seq.iter(output)((snapshot, unrelated))
    changed = msgspec.structs.replace(local_queue, jobs=(producer, msgspec.structs.replace(producer, file=str(unrelated))))
    path = host.files.inventory(changed.stem).path
    settled(host.files.recorded(changed))

    assert host.files.pruned(lambda keys: tuple(key for key in keys if key != changed.stem)) == Ok(None)
    assert not path.exists()
    assert snapshot.with_suffix(".raw").is_dir()
    assert host.files.pruned(lambda keys: tuple(key for key in keys if key != local_queue.stem)) == Ok(None)
    assert not snapshot.with_suffix(".raw").exists()
    assert snapshot.is_file()
    assert unrelated.with_suffix(".raw").is_dir()


def test_expiry_preserves_a_nested_retained_queue(local_queue: RenderQueue, host: HostCommands, snapshot: Path) -> None:
    """A receipt directory cannot be removed if another queue's receipts are inside it."""
    producer = local_queue.jobs[0]
    nested = producer.raw_path / "snapshots" / ("2" * 32) / snapshot.name
    nested.parent.mkdir(parents=True)
    nested.touch()
    receipt = nested.with_suffix(".raw") / "7.exr"
    receipt.parent.mkdir()
    receipt.write_bytes(b"other queue")
    held = msgspec.structs.replace(local_queue, jobs=(msgspec.structs.replace(producer, file=str(nested), output_root=str(producer.raw_path)),))
    settled(host.files.recorded(held))

    assert host.files.pruned(lambda _keys: (held.stem,)) == Ok(None)
    assert receipt.read_bytes() == b"other queue"


def test_completed_queue_does_not_retain_another_completed_queues_receipts(local_queue: RenderQueue, host: HostCommands, snapshot: Path) -> None:
    """The last successful queue retires shared receipts without waiting for expiry."""
    producer = local_queue.jobs[0]
    snapshot.with_suffix(".raw").mkdir()
    other = msgspec.structs.replace(local_queue, extension="other")
    settled(host.files.recorded(other))
    settled(host.files.progress(other.stem).write(Progress(queue=other.key, ending=Ending.SUCCEEDED)))

    assert host.files.completed(local_queue) == Ok(None)
    assert not producer.raw_path.exists()
    settled(host.files.completed(local_queue))
    assert snapshot.is_file()


def test_clear_deletes_a_runs_inventory_and_folder_alone(local_queue: RenderQueue, host: HostCommands) -> None:
    """Clearing a finished run takes its rotated logs with it and leaves other runs and files standing."""
    stem = local_queue.stem
    scene = host.files.folder / f"{stem}.blend"
    scene.write_bytes(b"artist scene")
    log, kept = (host.files.path(key, RunFile.LOG) for key in (stem, "a" * 32))
    for path in (log, log.with_name("render.log.2026-12-01_12-30-00.2.gz"), kept):
        path.parent.mkdir(exist_ok=True)
        path.touch()

    assert host.files.clear(stem) == Ok(None)
    assert not host.files.inventory(stem).path.exists()
    assert not log.parent.exists()
    assert scene.read_bytes() == b"artist scene"
    assert kept.is_file()


def test_pruning_offers_the_last_written_run_first_and_leaves_a_held_one(local_queue: RenderQueue, host: HostCommands) -> None:
    """A caller keeping the newest runs reads them in order, and a run whose supervisor lives stays whatever it keeps."""
    held, stale = local_queue.stem, "b" * 32
    host.files.path(stale, RunFile.LOG).parent.mkdir()
    os.utime(host.files.path(stale, RunFile.LOG).parent, (0, 0))
    offered: list[tuple[str, ...]] = []

    def none(keys: tuple[str, ...]) -> tuple[str, ...]:
        offered.append(keys)
        return ()

    assert with_lock(host.files.lease(held), lambda: host.files.pruned(none), timeout=timedelta()) == Ok(None)
    assert offered == [(held, stale)]
    assert host.files.inventory(held).path.is_file()
    assert not host.files.path(stale, RunFile.LOG).parent.exists()
