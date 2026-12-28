"""One machine's part in a run: tasks taken from the saved queue, rendered in a worker of its own and recorded, with sleep held off until the end."""

from collections import Counter
from collections.abc import Callable, Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from datetime import timedelta
from functools import partial
import math
from pathlib import Path, PurePath
from queue import Queue, SimpleQueue
import shlex
import subprocess
import sys
import threading
import time
from typing import Annotated, Final

from expression import Error, Ok, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from opentelemetry import trace
from wakepy import keep

from rasm.records.faults import combined, Fault, Faults, Outcome, Reason
from rasm.records.files import make_folder, Update
from rasm.records.locks import with_lock
from rasm.records.structs import Case
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.files import QueueFile, QueueFiles
from rasm.render_jobs.queues.inventory import RenderQueue, Task
from rasm.render_jobs.queues.progress import Ending, Heartbeats, Progress, Refusal, Rendered
from rasm.render_jobs.queues.traces import current_trace, link_to, span_id, under_trace
from rasm.render_jobs.workers.batches import Batch, FinishedTask
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import last_words
from rasm.telemetry.spans import record_result

# --- [VALUES] ---------------------------------------------------------------------------

TRACER: Final = trace.get_tracer(__name__)

# --- [TYPES] ----------------------------------------------------------------------------


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action supplied by the caller for a run that succeeded, taken after a delay in which anyone can call it off."""

    delay: timedelta
    perform: Callable[[], Outcome[None]]


class RunSettings(msgspec.Struct, frozen=True, kw_only=True):
    """How the machines of a run share its work.

    Attributes:
        lead_frames: Frames of each job rendered before the rest of any, so every job shows a result and a measured time early.
        retries: Restarts of a crashed worker before a machine gives up the task it crashed on, and the job after a second one in a row.
        task_limit: Longest time a task may take, opening the file included, before its worker counts as crashed.
        interval: Time between looks at the queue, each of which shows that a machine is alive.
        silence: Time without a look after which the tasks of a machine go to others.
        absence: Time a machine waits for a drive that is away before it leaves the run, long enough for a server to be serviced.
    """

    lead_frames: Annotated[int, msgspec.Meta(ge=0)] = 2
    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    task_limit: timedelta | None = None
    interval: timedelta = timedelta(seconds=3)
    silence: timedelta = timedelta(seconds=30)
    absence: timedelta = timedelta(hours=4)


class Run(Case, frozen=True, kw_only=True):
    """Path of a saved queue and the settings its machines share, decoded by the `supervise` command."""

    queue: str
    settings: RunSettings = RunSettings()

    @property
    def file(self) -> QueueFile:
        """Queue every machine of the run reads."""
        return QueueFile(path=Path(self.queue))


class _Supervisor:
    """What this machine knows between two looks at the queue. Its worker's output arrives on a thread of its own, under `signal`."""

    def __init__(self, run: Run, host: HostCommands, changed: Callable[[RenderQueue, Update[Progress]], None]) -> None:
        self.settings, self.file, self.host, self.changed = run.settings, run.file, host, changed
        self.signal = threading.Condition()
        self.finished = dict[Task, Rendered]()
        self.handed = dict[Task, None]()
        self.started = 0.0
        self.pace: timedelta | None = None
        self.crashes = Counter[Task]()
        self.failing = set[str]()
        self.refusals: tuple[Refusal, ...] = ()
        self.heartbeats = Heartbeats()
        self.joined = self.away = self.interrupted = self.productive = False
        self.reached = 0.0
        self.queue: RenderQueue | None = None
        self.progress = Progress()

    @property
    def tasks(self) -> tuple[Task, ...]:
        """Tasks the last record gives this machine."""
        return self.progress.machines.get(self.host.machine, ())

    @property
    def present(self) -> bool:
        """Whether this machine is in the run, as far as it could read."""
        return self.away or self.host.machine in self.progress.machines

    # --- [QUEUE]

    def look(self, *, takes: bool) -> Outcome[None]:
        """Shows that this machine is alive, reads the queue, and records what is finished here with the tasks it takes next.

        While the drive is away the worker goes on with what it has, and everything finished is recorded once the drive is back.

        Returns:
            Ok, also for a drive that is away, or the fault of one away for too long, a record nobody can read, a removed queue, or a run this machine could not join.
        """
        now = time.monotonic()
        with self.signal:
            rendered, running = dict(self.finished), tuple(self.handed)
        room = 0 if not takes else 1 if self.pace is None else max(1, math.ceil(self.settings.interval / max(self.pace, timedelta(milliseconds=1))))

        def advanced(queue: RenderQueue, seen: Progress, beats: Mapping[str, bytes]) -> Outcome[None]:
            self.heartbeats = self.heartbeats.heard(beats, now)
            silent = self.heartbeats.silent(self.settings.silence, now)

            def change(held: Progress) -> Progress:
                return held.advanced(queue, self.host.machine, rendered=rendered, refusals=self.refusals, running=running, room=room, silent=silent, lead_frames=self.settings.lead_frames)

            def recorded(update: Update[Progress]) -> None:
                with self.signal:
                    self.finished = {task: mark for task, mark in self.finished.items() if task not in rendered}
                self.pace = next((mark.elapsed for mark in reversed(rendered.values())), self.pace)
                self.queue, self.progress, self.refusals = queue, update.after, ()
                if update.after != update.before:
                    self.changed(queue, update)

            return (Ok(Update(before=seen, after=seen)) if change(seen) == seen else self.file.progress.update(lambda held: Ok(change(held)), timeout=self.settings.interval)).map(recorded)

        def read(state: tuple[RenderQueue, Progress]) -> Outcome[None]:
            queue, seen = state
            return self.file.beats(seen.machines.keys() - {self.host.machine}).bind(partial(advanced, queue, seen))

        match self.file.beat(self.host.machine).bind(lambda _: self.file.read()).bind(read):
            case Error(faults) if all(fault.reason is Reason.LOCKED or (self.joined and fault.reason in {Reason.UNREADABLE, Reason.UNWRITABLE}) for fault in faults):
                if self.file.cleared:
                    return Error(Fault.of(JobReason.CANCELLED, self.file.path))
                self.away = True
                if any(fault.reason is not Reason.LOCKED for fault in faults):
                    self.interrupted, self.heartbeats = True, Heartbeats()
                return Error(faults) if now - self.reached > self.settings.absence.total_seconds() and self.joined else Ok(None)
            case answer:
                self.away, self.joined, self.reached = False, True, now
                return answer

    def wait(self, limit: timedelta, ready: Callable[[], bool] = lambda: False) -> None:
        """Waits for the next look, or until `ready` holds after a word from the worker."""
        with self.signal:
            self.signal.wait_for(ready, limit.total_seconds())

    # --- [WORKER]

    def traced(self, queue: RenderQueue, task: Task, elapsed: timedelta, answer: Outcome[None], /) -> str | None:
        """Writes the span of a task that has just ended, linked to those it waited for, and returns its id."""
        job, end = queue.keyed[task.job], time.time_ns()
        attributes = {"render.job": job.title, "render.frame": task.frame, "render.machine": self.host.machine, **({} if task.tile is None else {"render.tile": task.tile})}
        with under_trace(self.progress.trace):
            links = (link for need in self.progress.awaited(queue, task) for link in link_to(current_trace(), need.span))
            span = TRACER.start_span("render", links=tuple(links), attributes=attributes, start_time=end - elapsed // timedelta(microseconds=1) * 1000)
        record_result(span, answer)
        span.end(end)
        return span_id(span)

    def reports(self, queue: RenderQueue, lines: Iterable[bytes], /) -> Iterator[bytes]:
        """Takes the reports out of what a worker prints."""
        for line in lines:
            match FinishedTask.read(line):
                case Some(FinishedTask(task=task, elapsed=elapsed, files=files)):
                    root = queue.keyed[task.job].output_root
                    beneath = tuple(str(PurePath(file).relative_to(root)) if PurePath(file).is_relative_to(root) else file for file in files)
                    mark = Rendered(frame=task.frame, tile=task.tile, elapsed=elapsed, machine=self.host.machine, files=beneath, span=self.traced(queue, task, elapsed, Ok(None)))
                    with self.signal:
                        self.handed.pop(task, None)
                        self.finished[task] = mark
                        self.started, self.productive = time.monotonic(), True
                        self.signal.notify_all()
                case _:
                    yield line

    def render(self, queue: RenderQueue, key: str, /) -> Outcome[None]:
        """Renders tasks of a job in one worker for as long as this machine has some, then looks at the queue and judges how the worker ended."""
        job = queue.keyed[key]
        batch = Batch(job=job, producer=None if job.raw_source is None else queue.jobs[job.raw_source])
        self.handed, self.started = dict.fromkeys(self.tasks), time.monotonic()
        self.pace, self.interrupted, self.productive = None, False, False
        answer = self.host.run(self.file.log(self.host.machine), self.host.argv(RunCommand.WORK, file=job.file), partial(self.feed, key, batch), owned=True, lines=partial(self.reports, queue))

        def judged(_: None) -> None:
            lost = tuple(self.handed)
            self.handed.clear()
            if self.productive:
                self.failing.discard(key)
            faults = answer.swap().default_with(lambda _: Fault.of(Reason.UNMET, job.title, member="a report of every task its worker was given"))
            reason, cause = faults[0].reason, faults[0].cause
            crashed = reason is JobReason.EXPIRED or (isinstance(cause, subprocess.CalledProcessError) and cause.returncode != 1)
            if lost:
                self.traced(queue, lost[0], timedelta(seconds=time.monotonic() - self.started), Error(faults))
            match lost:
                case (task, *_) if reason is not JobReason.CANCELLED and not self.interrupted:
                    self.crashes[task] += crashed
                    if not crashed or self.crashes[task] > self.settings.retries:
                        self.give_up(queue, task, faults)
                case _:
                    return

        return self.look(takes=False).map(judged)

    def give_up(self, queue: RenderQueue, task: Task, faults: Faults, /) -> None:
        """Leaves a task to other machines. After a second one in a row, with nothing finished between, the whole job, and where only joining tiles fails, every join of it."""
        joins, whole = task.tile is None and bool(queue.keyed[task.job].tiles), task.job in self.failing
        self.failing.add(task.job)
        self.refusals = (*self.refusals, Refusal(job=task.job, machine=self.host.machine, reason=last_words(faults), task=None if joins or whole else task, tiles=whole or not joins))

    def feed(self, key: str, batch: Batch, child: subprocess.Popen[bytes]) -> Outcome[None]:
        """Hands a worker its tasks and looks at the queue while it renders them.

        Returns:
            Ok once the worker has exited, or the fault that ends it early: a task no longer this machine's, tiles of another size, a stop, a task past its time, or a queue that cannot be read.
        """
        lines = SimpleQueue[bytes | None]()

        def written() -> None:
            """Writes on a thread of its own, as a worker reads nothing while its file opens, until the worker or this call has closed the stream."""
            try:
                for line in iter(lines.get, None):
                    if child.stdin is not None:
                        child.stdin.write(line)
            except (OSError, ValueError):
                return

        def exited() -> None:
            child.wait()
            with self.signal:
                self.signal.notify_all()

        def send(record: Batch | Task | None) -> None:
            lines.put(msgspec.json.encode(record) + b"\n")

        def awaited() -> bool:
            return child.returncode is not None or (not self.away and bool(self.finished) and len(self.finished) >= len(self.handed))

        def ended() -> Outcome[None]:
            """Reads from the last look whether the worker may go on."""
            with self.signal:
                running, overdue = tuple(self.handed), time.monotonic() - self.started
            progress, limit = self.progress, self.settings.task_limit
            regridded = self.queue is not None and key in self.queue.keyed and self.queue.keyed[key].tile != batch.job.tile
            if regridded or progress.ending is not None or progress.stopping or self.host.machine in progress.leaving or not frozenset(running) <= frozenset(self.tasks):
                return Error(Fault.of(JobReason.CANCELLED, batch.job.title))
            return Error(Fault.of(JobReason.EXPIRED, batch.job.title, member=str(limit))) if running and limit is not None and overdue > limit.total_seconds() else Ok(None)

        def given() -> bool:
            """Sends the tasks taken since, and answers whether more can come."""
            with self.signal:
                known = {*self.handed, *self.finished}
                fresh = tuple(task for task in self.tasks if task.job == key and task not in known)
                self.started = time.monotonic() if fresh and not self.handed else self.started
                self.handed.update(dict.fromkeys(fresh))
            seq.iter(send)(fresh)
            return bool(known or fresh)

        with ExitStack() as scope:
            scope.callback(lines.put, None)
            for work in (written, exited):
                threading.Thread(target=work, daemon=True).start()
            seq.iter(send)((batch, *self.handed))
            quitting: float | None = None
            while child.returncode is None:
                self.wait(self.settings.interval, awaited)
                match self.look(takes=quitting is None).map_error(lambda _: Fault.of(JobReason.CANCELLED, batch.job.title)).bind(lambda _: ended()):
                    case Error() as fault:
                        return fault
                    case _ if quitting is None and not self.away and not given():
                        send(None)
                        quitting = time.monotonic()
                    case _ if quitting is not None and time.monotonic() - quitting > self.settings.silence.total_seconds():
                        return Error(Fault.of(JobReason.CANCELLED, batch.job.title))
                    case _:
                        continue
            return Ok(None)

    # --- [RUN]

    def supervise(self) -> Outcome[Progress]:
        """Takes part in the run until it has ended or this machine was asked to leave."""
        machine, records = self.host.machine, self.file.progress

        def started(held: Progress) -> Outcome[Progress]:
            """Makes the record where there is none, and answers an earlier request to leave, as someone started this machine since."""
            return Ok(msgspec.structs.replace(held, leaving=held.leaving - {machine}))

        def left() -> None:
            if machine in self.progress.machines:
                records.update(lambda held: Ok(held.left(machine)), timeout=self.settings.interval)

        with ExitStack() as scope:
            scope.callback(left)
            outcome = (
                make_folder(self.file.log(machine).parent)
                .bind(lambda _: records.found())
                .bind(lambda held: records.update(started, initial=Progress(trace=current_trace())) if held.filter(lambda progress: machine not in progress.leaving).is_none() else Ok(None))
                .bind(lambda _: self.look(takes=True))
            )
            while outcome.is_ok() and self.present:
                if self.away or not self.tasks or self.queue is None:
                    self.wait(self.settings.interval)
                else:
                    outcome = self.render(self.queue, self.tasks[0].job)
                outcome = outcome.bind(lambda _: self.look(takes=True) if self.present else Ok(None))
        return outcome.map(lambda _: self.progress)


# --- [OPERATIONS] -----------------------------------------------------------------------


def supervise(run: Run, host: HostCommands, /, *, changed: Callable[[RenderQueue, Update[Progress]], None] = lambda _queue, _update: None, power_off: PowerOff | None = None) -> Outcome[Progress]:
    """Renders a saved queue on this machine beside any other that does, until the run has ended.

    Machines share nothing but the folder of the queue, and none is in charge. Each takes a task at a time, so one that sleeps, crashes or loses power costs what it was rendering.
    Another machine takes that over after `RunSettings.silence`. While the drive is away each goes on with what it holds, and leaves the run after `RunSettings.absence`.

    Args:
        run: Saved queue and the settings its machines share.
        host: How this machine starts a worker, and the name it takes part under.
        changed: Called with the queue and the record before and after each change this machine wrote, so one machine of the run tells of each. It runs on a thread of its own, in order, and delays no rendering. What it raises is raised here once the run has ended.
        power_off: Action taken once every task of the run is finished, unless someone calls it off.

    Returns:
        The state of the run once it has ended, one that failed with the reasons in its refusals, or once this machine has left it.
        `UNREADABLE` where this machine does not see the queue, `LOCKED` while it already takes part, and any other fault for a run it could not go on with.
    """
    with _in_order(changed) as (tell, told):
        supervisor = _Supervisor(run, host, tell)

        def ended(progress: Progress) -> Outcome[Progress]:
            if progress.ending is not Ending.SUCCEEDED or supervisor.queue is None:
                return Ok(progress)
            return QueueFiles(folder=run.file.path.parent).release(run.file.key, supervisor.queue.raw_paths).bind(lambda _: shut_down(progress))

        def shut_down(progress: Progress) -> Outcome[Progress]:
            if power_off is None:
                return Ok(progress)
            deadline = time.monotonic() + power_off.delay.total_seconds()
            while (left := deadline - time.monotonic()) > 0:
                supervisor.wait(min(run.settings.interval, timedelta(seconds=left)))
                progress = run.file.progress.read().default_value(progress)
                if progress.stays_on or progress.ending is not Ending.SUCCEEDED:
                    return Ok(progress)
            told()
            return power_off.perform().map(lambda _: progress)

        return run.file.inventory.read().bind(lambda _: with_lock(run.file.lease(host.machine), lambda: supervisor.supervise().bind(ended), timeout=timedelta()))


@contextmanager
def _in_order[*Ts](operation: Callable[[*Ts], None], /) -> Generator[tuple[Callable[[*Ts], None], Callable[[], None]]]:
    """Runs calls on a thread of their own. Yields what takes a call and what waits for those taken so far, and raises the first error of a call on the way out."""
    calls = Queue[tuple[*Ts] | None]()
    raised = list[BaseException]()

    def called() -> None:
        for call in iter(calls.get, None):
            try:
                operation(*call)
            except BaseException as error:  # ruff: ignore[catch-exception-or-base-exception]
                raised.append(error)
            finally:
                calls.task_done()

    def taken(*call: *Ts) -> None:
        calls.put(call)

    def waited() -> None:
        calls.join()

    worker = threading.Thread(target=called)
    worker.start()
    try:
        yield taken, waited
    finally:
        calls.put(None)
        worker.join()
    if raised:
        raise raised[0]


def awake[T](operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
    """Runs operation while wakepy's `keep.running` mode holds off system sleep, the display free to sleep, a mode failing to activate running nothing."""
    with ExitStack() as stack:
        mode = stack.enter_context(keep.running(on_fail="pass"))
        unheld = partial(Fault.of, Reason.FAILED, mode.result.mode_name if mode.result.method is None else mode.result.method.name)
        answer = operation() if mode.active else Error(unheld(mode.result.get_failure_text(style="inline")))
        release = stack.pop_all().close
    return combined(answer, catch(release, exception=RuntimeError)().map_error(unheld)).map(lambda first, _: first)


def shutdown() -> Outcome[None]:
    """Requests machine shutdown after the supervisor's cancellation window closes."""
    argv = ("shutdown", "/s", "/t", "0") if sys.platform == "win32" else ("osascript", "-e", 'tell application "System Events" to shut down') if sys.platform == "darwin" else ("shutdown", "-h", "now")
    try:
        subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        return Error(Fault.of(Reason.FAILED, shlex.join(argv), error))
    return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PowerOff", "Run", "RunSettings", "awake", "shutdown", "supervise"]
