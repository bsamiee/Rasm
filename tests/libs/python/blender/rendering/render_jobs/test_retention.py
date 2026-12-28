"""Saved queues in a folder, and what of theirs goes when."""

from datetime import timedelta
import os
from pathlib import Path

from expression import Ok
import msgspec

from rasm.records.locks import with_lock
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.progress import Ending, Progress, Rendered
from rasm.render_jobs.workers.commands import HostCommands
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_saving_a_queue_again_goes_on_with_an_unfinished_run_and_starts_a_finished_one_over(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """Whoever sends the same queue twice loses no finished frame, and gets the frames again once all were done."""
    file = settled(host.files.record(snapshot_queue))
    first = snapshot_queue.tasks()[:1]
    for ending, kept in ((Ending.CANCELLED, 1), (Ending.SUCCEEDED, 0)):
        settled(file.progress.update(lambda _held, ending=ending: Ok(Progress(finished={first[0].job: ()}, ending=ending))))
        again = settled(host.files.record(snapshot_queue))
        assert (again, len(settled(file.progress.read()).finished), settled(file.progress.read()).ending) == (file, kept, None)


def test_frames_stored_for_two_queues_stay_until_neither_needs_them(snapshot_queue: RenderQueue, host: HostCommands, tmp_path: Path) -> None:
    """Pruning, an edit and a finished run each remove the frames their queue alone read, and nothing beside another file."""
    (producer,) = snapshot_queue.jobs
    unrelated = tmp_path / "outside" / "1_unrelated.blend"
    unrelated.with_suffix(".raw").mkdir(parents=True)
    second = msgspec.structs.replace(snapshot_queue, jobs=(producer, msgspec.structs.replace(producer, file=str(unrelated))))
    first, other = settled(host.files.record(snapshot_queue)), settled(host.files.record(second))

    settled(host.files.release(first.key, snapshot_queue.raw_paths))
    assert producer.raw_path.is_dir()
    settled(other.edit(lambda held: held.arranged((1,))))
    assert producer.raw_path.is_dir()
    settled(first.progress.update(lambda held: Ok(msgspec.structs.replace(held, ending=Ending.SUCCEEDED))))
    settled(other.inventory.write(second))
    settled(other.edit(lambda held: held.arranged((1,))))
    assert not producer.raw_path.exists()
    assert (Path(producer.file).is_file(), unrelated.with_suffix(".raw").is_dir()) == (True, True)


def test_frames_of_a_queue_inside_anothers_folder_outlast_it(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """A folder of stored frames cannot be removed while another queue's are inside it."""
    (producer,) = snapshot_queue.jobs
    nested = producer.raw_path / "snapshots" / ("2" * 32) / "0_Scene.blend"
    frame = nested.with_suffix(".raw") / "7.exr"
    frame.parent.mkdir(parents=True)
    frame.write_bytes(b"other queue")
    settled(host.files.record(snapshot_queue))
    held = settled(host.files.record(msgspec.structs.replace(snapshot_queue, jobs=(msgspec.structs.replace(producer, file=str(nested)),))))

    assert host.files.prune(lambda _keys: (held.key,)) == Ok(None)
    assert frame.read_bytes() == b"other queue"


def test_clear_deletes_a_runs_inventory_and_folder_alone(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """Clearing a run takes every machine's logs with it and leaves other runs and files standing."""
    file = settled(host.files.record(snapshot_queue))
    scene, kept = file.path.with_suffix(".blend"), host.files.queue("a" * 32).log("A")
    scene.write_bytes(b"artist scene")
    for path in (file.log("A"), file.log("B").with_name("render.log.2026-12-01_12-30-00.2.gz"), kept):
        path.parent.mkdir(parents=True)
        path.touch()

    assert host.files.clear(file.key) == Ok(None)
    assert (file.path.exists(), file.folder.exists(), scene.read_bytes(), kept.is_file()) == (False, False, b"artist scene", True)


def test_pruning_offers_the_last_written_run_first_and_leaves_one_a_machine_renders(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """A caller keeping the newest runs reads them in order, and a run stays while any machine takes part in it."""
    held, stale = settled(host.files.record(snapshot_queue)), "b" * 32
    folder = host.files.path(stale, RunFile.SENT).parent
    folder.mkdir()
    os.utime(folder, (0, 0))
    offered: list[tuple[str, ...]] = []

    def none(keys: tuple[str, ...]) -> tuple[str, ...]:
        offered.append(keys)
        return ()

    assert with_lock(held.lease("render-02"), lambda: host.files.prune(none), timeout=timedelta()) == Ok(None)
    assert offered == [(held.key, stale)]
    assert (held.path.is_file(), folder.exists()) == (True, False)


def test_a_finished_queue_with_more_frames_asks_for_those_alone(snapshot_queue: RenderQueue, host: HostCommands) -> None:
    """The run counts as stopped until someone resumes it."""
    file = settled(host.files.record(snapshot_queue))
    tasks = snapshot_queue.tasks()
    settled(
        file.progress.update(lambda held: Ok(held.advanced(snapshot_queue, "A", rendered={task: Rendered(frame=task.frame, tile=None, elapsed=timedelta(seconds=1), machine="A") for task in tasks})))
    )
    longer = settled(file.edit(lambda held: Ok(msgspec.structs.replace(held, jobs=tuple(msgspec.structs.replace(job, frames=msgspec.structs.replace(job.frames, end=11)) for job in held.jobs)))))
    progress = settled(file.progress.read())
    assert (progress.ending, [task.frame for task in progress.remaining(longer)]) == (None, [11])
