"""Receipt ownership and removal across shared and nested inventories."""

from pathlib import Path

from expression import Ok
from expression.collections import seq
import msgspec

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
    path = host.files.path(changed.stem, RunFile.QUEUE)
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
    settled(host.files.progress(other.stem).written(Progress(queue=other.key, ending=Ending.SUCCEEDED)))

    assert host.files.completed(local_queue) == Ok(None)
    assert not producer.raw_path.exists()
    settled(host.files.completed(local_queue))
    assert snapshot.is_file()


def test_cleared_deletes_only_the_named_runs_files(local_queue: RenderQueue, host: HostCommands) -> None:
    """Clearing a finished stem deletes its queue, progress, and log files while keeping sibling runs intact."""
    stem = local_queue.stem
    scene = host.files.folder / f"{stem}.blend"
    scene.write_bytes(b"artist scene")
    notes = host.files.folder / f"{stem}.log.notes"
    notes.write_text("artist notes", encoding="utf-8")
    rotations = tuple(host.files.folder / f"{stem}.log.{suffix}" for suffix in ("1", "2026-12-01_12-30-00.2.gz", "rotate.12345678"))
    annotations = tuple(host.files.folder / f"{stem}.log.{suffix}" for suffix in ("2026-12-01", "2026-02-31_12-30-00", "rotate.notes"))
    seq.iter(Path.touch)((*rotations, *annotations))
    other_stem = "a" * 32
    kept = host.files.path(other_stem, RunFile.LOG)
    kept.write_text("kept", encoding="utf-8")
    host.files.path(stem, RunFile.LOG).write_text("gone", encoding="utf-8")
    host.files.path(stem, RunFile.PROGRESS).write_text("{}", encoding="utf-8")

    assert host.files.clear(stem) == Ok(None)
    assert not host.files.path(stem, RunFile.QUEUE).exists()
    assert not host.files.path(stem, RunFile.PROGRESS).exists()
    assert not host.files.path(stem, RunFile.LOG).exists()
    assert scene.read_bytes() == b"artist scene"
    assert notes.read_text(encoding="utf-8") == "artist notes"
    assert not any(map(Path.exists, rotations))
    assert all(map(Path.exists, annotations))
    assert kept.read_text(encoding="utf-8") == "kept"
