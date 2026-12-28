"""Machines that share a saved queue, each a supervisor with a worker process of its own."""

from collections import Counter
from collections.abc import Callable, Iterator
from datetime import timedelta
from functools import partial
import os
from pathlib import Path
import sys
from textwrap import indent
from threading import Event
from typing import Final

from anyio import to_thread
from anyio.from_thread import start_blocking_portal
from expression import Ok
from expression.extra.result import catch
import msgspec
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
from opentelemetry.trace import StatusCode
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.records.files import Update
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.files import QueueFile
from rasm.render_jobs.queues.inventory import Frames, RenderQueue
from rasm.render_jobs.queues.progress import Ending, Liveness, Progress, Refusal
from rasm.render_jobs.workers import supervision
from rasm.render_jobs.workers.commands import HostCommands
from rasm.render_jobs.workers.supervision import PowerOff, Run, RunSettings, supervise
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------

type Join = Callable[..., Callable[[], Outcome[Progress]]]
type Saved = Callable[..., QueueFile]

# --- [VALUES] ---------------------------------------------------------------------------

WORKER: Final = """
import os
from pathlib import Path
import sys
import time

from expression import Ok

from rasm.render_jobs.workers.batches import receive_batch

def opened(batch):
    def render(task):
        files = ()
        with open("tried", "a") as tried:
            print(batch.job.scene, task.frame, task.tile, file=tried)
BODY
        return Ok(files)
    return Ok(render)

receive_batch(opened)
"""

# --- [OPERATIONS] -----------------------------------------------------------------------


def _until(file: QueueFile, holds: Callable[[Progress], bool]) -> Progress:
    """Reads the run until it holds, past the moments the drive is away."""
    for _ in range(2500):
        if (found := file.progress.read().to_option().filter(holds)).is_some():
            return found.value
        Event().wait(0.01)
    pytest.fail(f"The run stands at {file.progress.read()}")


def _renders(progress: Progress) -> bool:
    return any(progress.machines.values())


def _finished(file: QueueFile, progress: Progress) -> dict[str, tuple[int, ...]]:
    """Reads the finished frames of each job by scene."""
    return {job.scene: tuple(mark.frame for mark in progress.finished.get(key, ())) for key, job in settled(file.inventory.read()).keyed.items()}


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def saved(host: HostCommands, make_queue: Callable[..., RenderQueue]) -> Saved:
    """Saves a queue of the jobs given and opens its run."""
    return lambda *changes: settled(host.files.record(make_queue(*changes)))


@pytest.fixture
def join(host: HostCommands) -> Iterator[Join]:
    """Has a machine take part in a run beside the case, looking often, and returns what waits for its answer. `body` is what its worker does for a `task` of its `batch`, `files` naming what it wrote."""
    with start_blocking_portal() as portal:

        def joined(
            file: QueueFile,
            body: str = "pass",
            /,
            *,
            machine: str = "A",
            changed: Callable[[RenderQueue, Update[Progress]], None] = lambda _queue, _update: None,
            power_off: PowerOff | None = None,
            **settings: object,
        ) -> Callable[[], Outcome[Progress]]:
            run = Run(queue=str(file.path), settings=msgspec.convert({"interval": timedelta(seconds=0.1), "silence": timedelta(seconds=1), "retries": 0, **settings}, RunSettings))
            there = msgspec.structs.replace(host, machine=machine, arguments=("-u", "-c", WORKER.replace("BODY", indent(body, " " * 8))))
            return partial(portal.start_task_soon(partial(to_thread.run_sync, partial(supervise, run, there, changed=changed, power_off=power_off))).result, timeout=30)

        yield joined


@pytest.fixture
def tried(tmp_path: Path) -> Callable[[], list[str]]:
    """Reads the tasks every worker was handed, in the order they began."""
    return lambda: (tmp_path / "tried").read_text(encoding="utf-8").splitlines()


# --- [TESTS] ----------------------------------------------------------------------------

# --- [SHARING]


def test_two_machines_share_a_queue_and_each_change_is_told_once(saved: Saved, join: Join, tried: Callable[[], list[str]]) -> None:
    """Every task renders once, one machine alone tells of the end, and files are named from the folder of the job where they lie in it."""
    file, told = saved({"scene": "Wide", "pixels": (300, 100), "tile": 100, "output_root": "/show"}, {"scene": "Movie", "whole_output": True}), list[Update[Progress]]()
    body = 'time.sleep(0.02)\nfiles = (f"/show/{task.frame}.exr", "/elsewhere/log") if task.tile is None else ()'
    first, second = (settled(answer()) for answer in [join(file, body, machine=name, changed=lambda _queue, update: told.append(update)) for name in "AB"])
    queue = settled(file.inventory.read())

    assert (first.ending, second.ending) == (Ending.SUCCEEDED, Ending.SUCCEEDED)
    assert sorted(tried()) == sorted(f"{queue.keyed[task.job].scene} {task.frame} {task.tile}" for task in queue.tasks())
    assert [update.before.ending for update in told if update.after.ending is Ending.SUCCEEDED] == [None]
    assert {mark.files for mark in first.finished[queue.keys[0]]} == {(f"{frame}.exr", "/elsewhere/log") for frame in (1, 2, 3)}


def test_a_machine_that_falls_silent_loses_its_tasks_to_another(saved: Saved, join: Join) -> None:
    """A machine without power leaves its record as it stood, and its frame is rendered by one that is on."""
    file = saved()
    queue = settled(file.inventory.read())
    assert settled(file.progress.update(lambda held: Ok(held.advanced(queue, "gone", room=1)))).after.machines == {"gone": queue.tasks()[:1]}
    run = settled(join(file)())
    assert (run.ending, [mark.machine for mark in run.finished[queue.keys[0]]]) == (Ending.SUCCEEDED, ["A"] * 3)


def test_a_drive_that_drops_costs_no_frame_and_leaves_nothing_in_its_place(tmp_path: Path, saved: Saved, join: Join) -> None:
    """A worker that cannot write while the drive is away states a fault, which counts for nothing once the drive is back."""
    file = saved({"frames": Frames(start=1, end=6, step=1)})
    share, away = file.path.parent, tmp_path / "away"
    answer = join(file, 'time.sleep(0.05)\nPath("runs", f"{task.frame}.exr").write_bytes(b"picture")')
    _until(file, lambda held: bool(held.finished))

    share.rename(away)
    Event().wait(0.6)
    assert not share.exists()
    away.rename(share)

    run = settled(answer())
    assert (run.ending, run.refusals) == (Ending.SUCCEEDED, ())
    assert len(tuple(share.glob("*.exr"))) == 6


def test_a_machine_taken_off_the_network_leaves_the_run(tmp_path: Path, saved: Saved, join: Join) -> None:
    """It waits as long as it was told to, ends its worker and says what it could not reach."""
    file = saved()
    answer = join(file, "time.sleep(60)", absence=timedelta(seconds=0.5))
    _until(file, _renders)
    file.path.parent.rename(tmp_path / "away")
    refused(answer(), Reason.UNWRITABLE, cause=FileNotFoundError)
    assert not file.path.parent.exists()


def test_a_reader_finds_its_source_frames_finished_and_knows_where_they_are(tmp_path: Path, host: HostCommands, snapshot_queue: RenderQueue, join: Join) -> None:
    """A worker reading another job's raw frames starts once they are finished, and the frames go once the run has succeeded."""
    (producer,) = snapshot_queue.jobs
    queue = msgspec.structs.replace(snapshot_queue, jobs=(producer, msgspec.structs.replace(producer, scene="Reader", prerequisites=(0,), raw_source=0, raw_frames=())))
    answer = join(settled(host.files.record(queue)), 'with open("producers", "a") as seen:\n    print(batch.producer and batch.producer.raw_path, file=seen)')
    assert settled(answer()).ending is Ending.SUCCEEDED
    assert (tmp_path / "producers").read_text(encoding="utf-8").splitlines() == ["None"] * 2 + [str(producer.raw_path)] * 2
    assert not producer.raw_path.exists()


# --- [TRACING]


def test_every_task_is_a_span_of_the_submitting_trace_linked_to_what_it_waited_for(saved: Saved, join: Join, monkeypatch: pytest.MonkeyPatch) -> None:
    """A frame waits for its last tile and a job for the last frame of the one it reads, also in the trace. A task that failed is a span too."""
    exporter, provider = InMemorySpanExporter(), TracerProvider(shutdown_on_exit=False)
    provider.add_span_processor(SimpleSpanProcessor(exporter))
    tracer = provider.get_tracer("suite")
    monkeypatch.setattr(supervision, "TRACER", tracer)
    one = Frames(start=1, end=1, step=1)
    with tracer.start_as_current_span("submit") as submitted:
        file = saved({"scene": "Wide", "pixels": (200, 100), "tile": 100, "frames": one}, {"scene": "After", "prerequisites": (0,), "frames": one}, {"scene": "Broken", "frames": one})

    settled(join(file, 'if batch.job.scene == "Broken": sys.exit(print("no camera") or 1)')())

    spans = {span.context.span_id: span for span in exporter.get_finished_spans() if span.context is not None}
    names = {key: (span.attributes["render.job"], span.attributes.get("render.tile")) for key, span in spans.items() if span.attributes and "render.job" in span.attributes}
    waited = {name: [names[link.context.span_id] for link in spans[key].links] for key, name in names.items()}
    wide, after, broken = "Wide 1-1", "After 1-1", "Broken 1-1"
    assert waited == {(wide, 0): [], (wide, 1): [], (wide, None): [(wide, 1)], (after, None): [(wide, None)], (broken, None): []}
    assert {span.parent.span_id for key in names for span in (spans[key],) if span.parent is not None} == {submitted.get_span_context().span_id}
    assert {name[0] for key, name in names.items() if spans[key].status.status_code is StatusCode.ERROR} == {broken}


# --- [DIRECTING]


def test_a_queue_is_stopped_edited_and_resumed_from_its_folder_alone(saved: Saved, join: Join, tried: Callable[[], list[str]]) -> None:
    """The worker that renders ends at once, what is finished stays, and the resumed run renders the rest in its new order."""
    file = saved({"scene": "Long", "frames": Frames(start=1, end=4, step=1)}, {"scene": "Cut"}, {"scene": "Urgent"})
    answer = join(file, "time.sleep(60 * (task.frame == 3))", lead_frames=0)
    _until(file, lambda held: _finished(file, held)["Long"] == (1, 2))
    assert settled(file.watch()).phase(timedelta(seconds=5)) is Liveness.ACTIVE

    settled(file.stop())
    stopped = settled(answer())
    assert (stopped.ending, stopped.machines, _finished(file, stopped)) == (Ending.CANCELLED, {}, {"Long": (1, 2), "Cut": (), "Urgent": ()})

    settled(file.edit(lambda held: held.arranged((2, 0))))
    settled(file.resume())
    before = len(tried())
    run = settled(join(file)())
    assert (run.ending, _finished(file, run)) == (Ending.SUCCEEDED, {"Urgent": (1, 2, 3), "Long": (1, 2, 3, 4)})
    assert [line.split()[0] for line in tried()[before:]] == ["Urgent"] * 3 + ["Long"] * 2


def test_an_edit_reaches_a_machine_that_renders(saved: Saved, join: Join) -> None:
    """The frame it renders is no longer asked for, so its worker ends and the machine goes on with what is."""
    file = saved({"scene": "Dropped"}, {"scene": "Kept"})
    answer = join(file, 'time.sleep(60 * (batch.job.scene == "Dropped"))')
    _until(file, _renders)
    settled(file.edit(lambda held: held.arranged((1,))))
    assert _finished(file, settled(answer())) == {"Kept": (1, 2, 3)}


def test_smaller_tiles_keep_finished_frames_and_start_the_open_one_over(saved: Saved, join: Join, tried: Callable[[], list[str]]) -> None:
    """What someone does when a tile is too large for the memory of a machine, while it renders."""
    file = saved({"scene": "Wide", "pixels": (200, 100), "tile": 100, "frames": Frames(start=1, end=2, step=1)})
    answer = join(file, "time.sleep(60 * (task.frame == 2 and task.tile == 1 and batch.job.tile == 100))")
    _until(file, lambda held: any(mark.tile == 0 and mark.frame == 2 for marks in held.finished.values() for mark in marks) and _renders(held))
    settled(file.edit(lambda held: Ok(msgspec.structs.replace(held, jobs=tuple(msgspec.structs.replace(job, tile=50) for job in held.jobs)))))
    assert settled(answer()).ending is Ending.SUCCEEDED
    assert tried() == [f"Wide {frame} {tile}" for frame, tile in ((1, 0), (1, 1), (1, None), (2, 0), (2, 1), *((2, tile) for tile in range(8)), (2, None))]


def test_one_machine_leaves_while_the_other_finishes(saved: Saved, join: Join) -> None:
    """The one that leaves answers a run that goes on, and can join it again."""
    file, body = saved({"frames": Frames(start=1, end=40, step=1)}), "time.sleep(0.05)"
    leaves, stays = join(file, body), join(file, body, machine="B")
    _until(file, lambda held: len(held.machines) == 2)
    settled(file.stop(("A",)))
    left = settled(leaves())
    assert (left.ending, "A" in left.machines) == (None, False)
    assert [settled(answer()).ending for answer in (stays, join(file, body))] == [Ending.SUCCEEDED] * 2


def test_a_machine_takes_part_once(host: HostCommands, saved: Saved, join: Join) -> None:
    """A second start on the same machine is refused, and clearing leaves a queue a machine renders."""
    file = saved()
    answer = join(file, "time.sleep(60)")
    _until(file, _renders)
    refused(join(file)(), Reason.LOCKED)
    assert host.files.clear(file.key) == Ok(None)
    settled(file.stop())
    assert settled(answer()).ending is Ending.CANCELLED


def test_a_machine_that_does_not_see_the_queue_says_so_and_creates_nothing(tmp_path: Path, join: Join) -> None:
    """A folder made where a drive is mounted would hide the drive or be hidden by it."""
    refused(join(QueueFile(path=tmp_path / "share/runs/queue.json"))(), Reason.UNREADABLE)
    assert not (tmp_path / "share").exists()


# --- [FAILING]


@pytest.mark.parametrize(
    "body, settings, attempts, reason",
    [
        ("if task.frame == 2: os._exit(139)", {"retries": 1}, 2, "exit status 139"),
        ('if task.frame == 2: sys.exit(print("camera missing") or 1)', {"retries": 3}, 1, "camera missing · exit status 1"),
        ("time.sleep(60 * (task.frame == 2))", {"task_limit": timedelta(seconds=8)}, 1, "Main 1-3 took longer than 0:00:08"),
        ("if task.frame == 2: os._exit(0)", {}, 1, "Main 1-3 misses a report of every task its worker was given"),
    ],
    ids=["crash", "stated", "hang", "unreported"],
)
def test_a_frame_that_cannot_be_rendered_sinks_no_other(saved: Saved, join: Join, tried: Callable[[], list[str]], body: str, settings: dict[str, object], attempts: int, reason: str) -> None:
    """A crash and a hang are tried again as often as asked, a fault the worker states is not, and the run fails with the rest delivered."""
    file = saved()
    queue, run = settled(file.inventory.read()), settled(join(file, body, **settings)())
    assert (run.ending, _finished(file, run)) == (Ending.FAILED, {"Main": (1, 3)})
    assert run.refusals == (Refusal(job=queue.keys[0], machine="A", reason=reason, task=queue.tasks()[1]),)
    assert Counter(tried())["Main 2 None"] == attempts


def test_a_job_that_renders_nothing_is_given_up_after_two_frames(saved: Saved, join: Join, tried: Callable[[], list[str]]) -> None:
    """A broken scene costs two starts of the renderer in place of one per frame, and the next job renders."""
    file = saved({"scene": "Broken", "frames": Frames(start=1, end=500, step=1)}, {"scene": "Sound"})
    run = settled(join(file, 'if batch.job.scene == "Broken": sys.exit(1)')())
    assert (run.ending, _finished(file, run)) == (Ending.FAILED, {"Broken": (), "Sound": (1, 2, 3)})
    assert Counter(line.split()[0] for line in tried()) == {"Broken": 2, "Sound": 3}


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX process groups via setsid/killpg")
def test_a_stop_ends_what_the_worker_started(tmp_path: Path, saved: Saved, join: Join) -> None:
    """A renderer's own children go with it, so none keeps a GPU nobody asked to use."""
    file, pid = saved(), tmp_path / "child"
    answer = join(file, 'import subprocess\nchild = subprocess.Popen(("sleep", "60"))\nPath("child").write_text(str(child.pid))\ntime.sleep(60)')
    _until(file, lambda _: pid.exists() and bool(pid.read_text(encoding="utf-8")))
    settled(file.stop())
    settled(answer())
    assert any(catch(os.kill, exception=ProcessLookupError)(int(pid.read_text(encoding="utf-8")), 0).is_error() or Event().wait(0.01) for _ in range(500))


# --- [ENDING]


def test_a_callback_that_raises_does_so_once_the_run_has_ended(saved: Saved, join: Join) -> None:
    """A notice that fails costs no frame."""
    file = saved()

    def failing(_queue: RenderQueue, _update: Update[Progress]) -> None:
        raise RuntimeError("no network")

    with pytest.raises(RuntimeError, match="no network"):
        join(file, changed=failing)()
    assert settled(file.progress.read()).ending is Ending.SUCCEEDED


@pytest.mark.parametrize("kept_on", [False, True])
def test_a_machine_shuts_down_after_its_last_notice_unless_someone_calls_it_off(saved: Saved, join: Join, *, kept_on: bool) -> None:
    """Any machine that reaches the queue can call it off until the delay is over."""
    file, events = saved(), list[str]()

    def told(_queue: RenderQueue, update: Update[Progress]) -> None:
        if update.after.ending is Ending.SUCCEEDED:
            if kept_on:
                settled(file.keep_on())
            Event().wait(0.2)
            events.append("told")

    def performed() -> Outcome[None]:
        events.append("off")
        return Ok(None)

    settled(join(file, changed=told, power_off=PowerOff(delay=timedelta(seconds=0.1 if not kept_on else 5), perform=performed))())
    assert events == (["told"] if kept_on else ["told", "off"])


def test_a_removed_queue_ends_the_machine_that_rendered_it(saved: Saved, join: Join) -> None:
    """Someone who deletes its files by hand leaves no machine waiting for a drive that never went away."""
    file = saved()
    answer = join(file, "time.sleep(60)")
    _until(file, _renders)
    file.path.unlink()
    file.folder.rename(file.folder.with_name("bin"))
    refused(answer(), JobReason.CANCELLED)
