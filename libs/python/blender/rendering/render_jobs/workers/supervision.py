"""One machine's part in a run: tasks taken from the saved queue, rendered in a worker of its own and recorded, with sleep held off until the end."""

import base64
from collections import Counter
from collections.abc import Callable, Iterable, Iterator, Mapping
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import closing, ExitStack
from contextvars import copy_context
from datetime import timedelta
from functools import partial
import logging
import math
import os
from pathlib import Path, PurePath
from queue import SimpleQueue
import shlex
import socket
import subprocess
import sys
import threading
import time
from typing import Annotated, Final

from expression import Error, Ok, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from opentelemetry.trace import get_tracer, Link, set_span_in_context, SpanContext
from wakepy import keep

from rasm.records.faults import combined, Fault, Faults, Outcome, Reason
from rasm.records.files import make_folder, remove_file, Update
from rasm.records.locks import with_lock
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.files import LOCKS, QueueFile, QueueFiles
from rasm.render_jobs.queues.jobs import RenderQueue, Task
from rasm.render_jobs.queues.progress import Failure, Heartbeats, Progress, Rendered, Status
from rasm.render_jobs.workers.batches import Batch, FinishedTask
from rasm.render_jobs.workers.processes import attended, last_words, spawn
from rasm.telemetry.logs import relay_output
from rasm.telemetry.spans import record_faults

# --- [VALUES] ---------------------------------------------------------------------------

TRACER: Final = get_tracer(__name__)

# --- [TYPES] ----------------------------------------------------------------------------


class HostCommands(msgspec.Struct, frozen=True, kw_only=True):
    """How this machine starts Blender for a queue.

    Attributes:
        binary: Blender program.
        files: Folder where a queue nobody gave another one is saved. The one a program that calls `supervise` states also keeps the order in which this machine renders for its queues, so all of them state the same.
        supervise: Arguments that start a program calling `supervise` with the `Run` its last argument holds as base64 JSON, `("--command", "<name>")` for a command an extension registers.
        work: Arguments that start one calling `receive_batch`, `("--python-expr", "<code>")` for a script's own.
        logs: Opens a handler writing to a log file.
        blender: Version of the Blender program. A machine takes no part in a queue another release saved, as Blender opens a newer file without a word and renders it differently. `None` takes part in any.
        extension: Version of the extension that renders, held against that of a queue it saved.
        machine: Name this machine goes by in a run, its network name unless given. The runs under one name render one at a time, so a machine with two graphics cards can render two under two names.
        directory: Folder programs start in, this process's own when absent.
        environment: Variables laid over this process's own.
        arguments: Blender arguments ahead of the file and command.
    """

    binary: str
    files: QueueFiles
    supervise: tuple[str, ...]
    work: tuple[str, ...]
    logs: Callable[[Path], logging.Handler]
    blender: str | None = None
    extension: str | None = None
    machine: str = msgspec.field(default_factory=socket.gethostname)
    directory: Path | None = None
    environment: Mapping[str, str] | None = None
    arguments: tuple[str, ...] = ()

    def argv(self, command: tuple[str, ...], /, *records: msgspec.Struct, file: str | None = None) -> tuple[str, ...]:
        """Returns the command line opening `file` and passing each record to the command as base64 JSON."""
        documents = (base64.b64encode(msgspec.json.encode(record)).decode("ascii") for record in records)
        return (self.binary, *self.arguments, *(() if file is None else (file,)), *command, *documents)

    def launch(self, argv: tuple[str, ...], /, *, detached: bool = False, owned: bool = False, output: Path | None = None) -> Outcome[subprocess.Popen[bytes]]:
        """Starts an invocation with this host's directory and environment overrides."""
        return spawn(argv, detached=detached, owned=owned, directory=self.directory, environment=self.environment, output=output)

    def run(
        self,
        log: Path,
        argv: tuple[str, ...],
        /,
        work: Callable[[subprocess.Popen[bytes]], Outcome[None]] = lambda _: Ok(None),
        *,
        owned: bool = False,
        lines: Callable[[Iterable[bytes]], Iterable[bytes]] = lambda lines: lines,
    ) -> Outcome[None]:
        """Runs a program in the current trace, retaining its last twenty lines on failure.

        Args:
            log: File in an existing folder its output is written to.
            argv: Command line.
            work: Work done beside the running program.
            owned: Whether the program ends with this process.
            lines: Selects the output lines the log takes.

        Returns:
            What `work` answers, or the fault of a log, launch or exit status that failed.
        """

        def logged(handler: logging.Handler) -> Outcome[None]:
            with closing(handler):
                return self.launch(argv, owned=owned).bind(lambda child: attended(argv, child, work, lambda output: relay_output(lines(output), handler, Path(argv[0]).stem), owned=owned))

        with TRACER.start_as_current_span(type(self).run.__qualname__) as span:
            return catch(self.logs, exception=OSError)(log).map_error(partial(Fault.of, Reason.UNWRITABLE, log)).bind(logged).map_error(partial(record_faults, span))

    def missing(self, queue: RenderQueue, /) -> str | None:
        """Names what this machine lacks to render a queue as the machine that saved it would, `None` where it lacks nothing."""
        blender = self.blender is not None and self.blender.split(".")[:2] != queue.blender.split(".")[:2]
        extension = self.extension is not None and queue.extension not in {"", self.extension}
        return " and ".join((*((f"Blender {queue.blender}",) if blender else ()), *((f"extension {queue.extension}",) if extension else ()))) or None


class PowerOff(msgspec.Struct, frozen=True, kw_only=True):
    """Action for a run that succeeded, shutting the machine down unless another is given, taken after a delay in which anyone can call it off. It is left to the last run this machine takes part in."""

    delay: timedelta = timedelta(minutes=1)
    perform: Callable[[], Outcome[None]] | None = None


class RunSettings(msgspec.Struct, frozen=True, kw_only=True):
    """How the machines of a run share its work.

    Attributes:
        scout_frames: Frames of each job rendered before the rest of any, so every job shows a result and a measured time early.
        retries: Restarts of a crashed worker before a machine gives up the task it crashed on, and the job after a second one in a row.
        task_timeout: Longest time a task may take, opening the file included, before its worker counts as crashed.
        interval: Time between looks at the queue, each of which shows that a machine is alive.
        machine_timeout: Time without a look after which the tasks of a machine go to others.
        drive_timeout: Time a machine waits for a drive that is away before it leaves the run, long enough for a server to be serviced.
    """

    scout_frames: Annotated[int, msgspec.Meta(ge=0)] = 2
    retries: Annotated[int, msgspec.Meta(ge=0)] = 3
    task_timeout: timedelta | None = None
    interval: timedelta = timedelta(seconds=3)
    machine_timeout: timedelta = timedelta(seconds=30)
    drive_timeout: timedelta = timedelta(hours=4)


class Run(msgspec.Struct, frozen=True, kw_only=True):
    """Path of a saved queue, from the folder a program starts in where it is relative, and the settings its machines share."""

    queue: str
    settings: RunSettings = RunSettings()

    @property
    def file(self) -> QueueFile:
        """Queue every machine of the run reads."""
        return QueueFile(path=Path(os.path.abspath(self.queue)))


class _Turns:
    """Order in which this machine renders for the runs it takes part in: one at a time, those started earlier first. A run with nothing to render here lets the next one go on."""

    def __init__(self, host: HostCommands) -> None:
        self.folder = host.files.folder / LOCKS / ".turns" / host.machine
        self.ticket, self.rendering = self.folder / f"{time.time_ns():020d}-{os.getpid()}", self.folder / "rendering"
        self.passed = 0

    def others(self) -> tuple[str, ...]:
        """Returns the tickets of the other runs, each locked for as long as its run lasts, and removes free ones older than its own. A newer one can belong to a run about to lock it."""

        def over(ticket: Path) -> bool:
            free = with_lock(ticket, lambda: Ok(ticket), timeout=timedelta())
            return free.bind(lambda path: remove_file(path) if path.name < self.ticket.name else Ok(path)).is_ok()

        return tuple(path.name for path in self.folder.glob("[0-9]*") if path != self.ticket and not over(path))

    @property
    def earlier(self) -> int:
        """Counts the runs that go before this one."""
        return sum(name < self.ticket.name for name in self.others())

    @property
    def last(self) -> bool:
        """Whether this machine takes part in no other run."""
        return not self.others() and with_lock(self.rendering, lambda: Ok(None), timeout=timedelta()).is_ok()

    def take(self, render: Callable[[], Outcome[None]], /) -> Outcome[None]:
        """Renders while no other run does, or answers at once. A run lets one look pass for each that goes before it, in which that one would have begun."""
        earlier = self.earlier

        def turn() -> Outcome[Outcome[None]]:
            if self.passed < earlier:
                self.passed += 1
                return Ok(Ok(None))
            self.passed = 0
            return Ok(render())

        match with_lock(self.rendering, turn, timeout=timedelta()):
            case Ok(answer):
                return answer
            case Error(faults) if faults[0].reason is not Reason.LOCKED:
                return Error(faults)
            case _:
                self.passed = 0
                return Ok(None)


class _Supervisor:
    """What this machine knows between two looks at the queue. Its worker's output arrives on a thread of its own, under `signal`."""

    def __init__(self, run: Run, host: HostCommands, changed: Callable[[RenderQueue, Update[Progress]], object]) -> None:
        self.settings, self.file, self.host, self.changed = run.settings, run.file, host, changed
        self.signal = threading.Condition()
        self.finished = dict[Task, Rendered]()
        self.handed = dict[Task, None]()
        self.started = 0.0
        self.pace: timedelta | None = None
        self.crashes = Counter[Task]()
        self.failing = set[str]()
        self.failures: tuple[Failure, ...] = ()
        self.heartbeats = Heartbeats()
        self.interrupted = self.productive = False
        self.away: float | None = None
        self.queue: RenderQueue | None = None
        self.progress = Progress()

    @property
    def tasks(self) -> tuple[Task, ...]:
        """Tasks the last record gives this machine."""
        return self.progress.machines.get(self.host.machine, ())

    @property
    def present(self) -> bool:
        """Whether this machine is in the run, as far as it could read."""
        return self.away is not None or self.host.machine in self.progress.machines

    @property
    def wanted(self) -> bool:
        """Whether the run has a task this machine can render, as the last look left it."""
        return self.away is None and self.queue is not None and bool(self.progress.advanced(self.queue, self.host.machine, room=1).machines.get(self.host.machine))

    # --- [QUEUE]

    def look(self, *, takes: bool) -> Outcome[None]:
        """Shows that this machine is alive, reads the queue, and records what is finished here with the tasks it takes next.

        While the drive is away the worker goes on with what it has, and everything finished is recorded once the drive is back.
        A drive that makes a look hang holds up every machine, so each is given its time to beat again after it.

        Returns:
            Ok, also for a drive that is away, or the fault of one away for too long, a record nobody can read, a removed queue, or a run this machine could not join.
        """
        now = time.monotonic()
        with self.signal:
            rendered, running = self.finished.copy(), tuple(self.handed)
        room = 0 if not takes else 1 if self.pace is None else max(1, math.ceil(self.settings.interval / max(self.pace, timedelta(milliseconds=1))))

        def advanced(queue: RenderQueue, seen: Progress, beats: Mapping[str, bytes]) -> Outcome[None]:
            self.heartbeats = self.heartbeats.heard(beats, now)
            silent = self.heartbeats.silent(self.settings.machine_timeout, now)

            def change(held: Progress) -> Progress:
                return held.advanced(queue, self.host.machine, rendered=rendered, failures=self.failures, running=running, room=room, silent=silent, scout_frames=self.settings.scout_frames)

            def recorded(update: Update[Progress]) -> None:
                with self.signal:
                    self.finished = {task: mark for task, mark in self.finished.items() if task not in rendered}
                self.pace = next((mark.elapsed for mark in reversed(rendered.values())), self.pace)
                self.queue, self.progress, self.failures = queue, update.after, ()
                if update.after != update.before:
                    self.changed(queue, update)

            return (Ok(Update(before=seen, after=seen)) if change(seen) == seen else self.file.progress.update(lambda held: Ok(change(held)), timeout=self.settings.interval)).map(recorded)

        def read(state: tuple[RenderQueue, Progress]) -> Outcome[None]:
            queue, seen = state
            return self.file.beats(seen.machines.keys() - {self.host.machine}).bind(partial(advanced, queue, seen))

        answer = self.file.beat(self.host.machine).bind(lambda _: self.file.read()).bind(read)
        if time.monotonic() - now > self.settings.machine_timeout.total_seconds():
            self.heartbeats = Heartbeats()
        match answer:
            case Error(faults) if all(fault.reason is Reason.LOCKED or (self.queue is not None and fault.reason in {Reason.UNREADABLE, Reason.UNWRITABLE}) for fault in faults):
                if self.file.cleared:
                    return Error(Fault.of(JobReason.CANCELLED, self.file.path))
                self.away = now if self.away is None else self.away
                if any(fault.reason is not Reason.LOCKED for fault in faults):
                    self.interrupted, self.heartbeats = True, Heartbeats()
                return Error(faults) if now - self.away > self.settings.drive_timeout.total_seconds() and self.queue is not None else Ok(None)
            case _:
                self.away = None
                return answer

    def wait(self, limit: timedelta, ready: Callable[[], bool] = lambda: False) -> None:
        """Waits for the next look, or until `ready` holds after a word from the worker."""
        with self.signal:
            self.signal.wait_for(ready, limit.total_seconds())

    # --- [WORKER]

    def traced(self, queue: RenderQueue, task: Task, elapsed: timedelta, faults: Faults | None = None, /) -> int | None:
        """Writes the span of a task that has just ended, linked to those it waited for, and returns its id, none for one nobody records."""
        submitted, end = self.progress.submitted, time.time_ns()
        origin = submitted.get_span_context()
        needs = (need.span for need in self.progress.awaited(queue, task) if need.span is not None and origin.is_valid)
        span = TRACER.start_span(
            "render",
            set_span_in_context(submitted),
            links=tuple(Link(SpanContext(origin.trace_id, need, is_remote=True, trace_flags=origin.trace_flags)) for need in needs),
            attributes={"render.job": queue.keyed[task.job].title, "render.frame": task.frame, "render.machine": self.host.machine, **({} if task.tile is None else {"render.tile": task.tile})},
            start_time=end - elapsed // timedelta(microseconds=1) * 1000,
        )
        written = span.get_span_context().span_id if span.is_recording() else None
        if faults is not None:
            record_faults(span, faults)
        span.end(end)
        return written

    def reports(self, queue: RenderQueue, root: str, lines: Iterable[bytes], /) -> Iterator[bytes]:
        """Takes the reports out of what a worker prints."""

        def named(file: str) -> str:
            path = PurePath(os.path.normpath(file))
            return path.relative_to(root).as_posix() if path.is_relative_to(root) else file

        for line in lines:
            match FinishedTask.read(line):
                case Some(FinishedTask(task=task, elapsed=elapsed, files=files)):
                    span = self.traced(queue, task, elapsed)
                    mark = Rendered(frame=task.frame, tile=task.tile, elapsed=elapsed, machine=self.host.machine, files=tuple(map(named, files)), span=span)
                    with self.signal:
                        self.handed.pop(task, None)
                        self.finished[task] = mark
                        self.started, self.productive = time.monotonic(), True
                        self.signal.notify_all()
                case _:
                    yield line

    def render(self, queue: RenderQueue, key: str, /) -> Outcome[None]:
        """Renders tasks of a job in one worker for as long as this machine has some, then looks at the queue and judges how the worker ended."""
        jobs = self.file.located(queue).jobs
        job = jobs[queue.keys.index(key)]
        batch = Batch(job=job, producer=None if job.raw_source is None else jobs[job.raw_source])
        self.handed, self.started = dict.fromkeys(self.tasks), time.monotonic()
        self.pace, self.interrupted, self.productive = None, False, False
        argv, reports = self.host.argv(self.host.work, file=job.file), partial(self.reports, queue, job.output_root)
        answer = self.host.run(self.file.log(self.host.machine), argv, partial(self.feed, key, batch), owned=True, lines=reports)

        def judged(_: None) -> None:
            """Counts the end of the worker against the task it was on, unless others took that one over while this machine slept."""
            lost = tuple(task for task in self.handed if task in self.tasks)
            self.handed.clear()
            if self.productive:
                self.failing.discard(key)
            faults = answer.swap().default_with(lambda _: Fault.of(Reason.UNMET, job.title, member="a report of every task its worker was given"))
            reason, cause = faults[0].reason, faults[0].cause
            crashed = reason is JobReason.EXPIRED or (isinstance(cause, subprocess.CalledProcessError) and cause.returncode != 1)
            if lost:
                self.traced(queue, lost[0], timedelta(seconds=time.monotonic() - self.started), faults)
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
        self.failures = (*self.failures, Failure(job=task.job, machine=self.host.machine, reason=last_words(faults), task=None if joins or whole else task, tiles=whole or not joins))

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
            return child.returncode is not None or (self.away is None and bool(self.finished) and len(self.finished) >= len(self.handed))

        def ended() -> Outcome[None]:
            """Reads from the last look whether the worker may go on."""
            with self.signal:
                running, overdue = tuple(self.handed), time.monotonic() - self.started
            progress, limit = self.progress, self.settings.task_timeout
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
                    case _ if quitting is None and self.away is None and not given():
                        send(None)
                        quitting = time.monotonic()
                    case _ if quitting is not None and time.monotonic() - quitting > self.settings.machine_timeout.total_seconds():
                        return Error(Fault.of(JobReason.CANCELLED, batch.job.title))
                    case _:
                        pass
            return Ok(None)

    # --- [RUN]

    def supervise(self, turns: _Turns, /) -> Outcome[Progress]:
        """Takes part in the run until it has ended or this machine was asked to leave, and renders whenever its turn has come."""
        machine, records = self.host.machine, self.file.progress
        parted: Outcome[object] = Ok(None)

        def started(held: Progress) -> Outcome[Progress]:
            """Makes the record where there is none, and answers an earlier request to leave, as someone started this machine since."""
            return Ok(msgspec.structs.replace(held, leaving=held.leaving - {machine}))

        def left() -> None:
            nonlocal parted
            if machine in self.progress.machines:
                parted = records.update(lambda held: Ok(held.left(machine)), timeout=self.settings.interval)

        def work() -> Outcome[None]:
            """Renders for as long as the run has a task for this machine, one job at a time while runs started earlier may want the machine back."""
            outcome = self.look(takes=True)
            while outcome.is_ok() and self.away is None and self.tasks and self.queue is not None:
                outcome = self.render(self.queue, self.tasks[0].job).bind(lambda _: self.look(takes=not turns.earlier) if self.present else Ok(None))
            return outcome

        with ExitStack() as scope:
            scope.callback(left)
            outcome = (
                make_folder(self.file.log(machine).parent)
                .bind(lambda _: records.found())
                .bind(lambda held: records.update(started, initial=Progress.begun()) if held.filter(lambda progress: machine not in progress.leaving).is_none() else Ok(None))
                .bind(lambda _: self.look(takes=False))
            )
            while outcome.is_ok() and self.present:
                outcome = turns.take(work) if self.wanted else Ok(None)
                if outcome.is_ok() and self.present:
                    self.wait(self.settings.interval)
                    outcome = self.look(takes=False)
        return combined(outcome, parted).map(lambda *_: self.progress)


# --- [OPERATIONS] -----------------------------------------------------------------------


def supervise(
    run: Run, host: HostCommands, /, *, changed: Callable[[RenderQueue, Update[Progress]], None] = lambda _queue, _update: None, awake: bool = False, power_off: PowerOff | None = None
) -> Outcome[Progress]:
    """Renders a saved queue on this machine beside any other that does, until the run has ended.

    Machines share nothing but the folder of the queue, and none is in charge. Each takes a task at a time, so one that sleeps, crashes or loses power costs what it was rendering.
    Another machine takes that over after `RunSettings.machine_timeout`. While the drive is away each goes on with what it holds, and leaves the run after `RunSettings.drive_timeout`.
    One machine renders for one run at a time, in the order they were started, and goes on with the next while an earlier one has nothing for it. Until its turn comes it stays in the run without a task.

    Args:
        run: Saved queue and the settings its machines share.
        host: How this machine starts a worker, and the name it takes part under.
        changed: Called with the queue and the record before and after each change this machine wrote, so one machine of the run tells of each. It runs on a thread of its own, in order, and delays no rendering. What it raises is raised here once the run has ended, and the machine then stays on.
        awake: Holds off system sleep meanwhile, the display free to sleep. Where nothing can, as on a server without a session, a warning says so and the machine renders all the same.
        power_off: Action taken once every task of the run is finished, unless someone calls it off or this machine still takes part in another run, which it is then left to.

    Returns:
        The state of the run once it has ended, one that failed with the reasons in its failures, or once this machine has left it.
        `UNREADABLE` where this machine does not see the queue, `UNMET` where another Blender or extension saved it, which the run then says of every job,
        `LOCKED` while it already takes part, and any other fault for a run it could not go on with, followed by why its record still lists this machine where it does.
    """
    told = list[Future[None]]()
    with ExitStack() as scope:
        if awake:
            scope.enter_context(keep.running())
        teller = scope.enter_context(ThreadPoolExecutor(max_workers=1))
        turns, supervisor = _Turns(host), _Supervisor(run, host, lambda queue, update: told.append(teller.submit(copy_context().run, changed, queue, update)))

        def joined(queue: RenderQueue) -> Outcome[Progress]:
            if (missing := host.missing(queue)) is None:
                return with_lock(run.file.lease(host.machine), lambda: with_lock(turns.ticket, lambda: supervisor.supervise(turns)).bind(ended), timeout=timedelta())
            failures = tuple(Failure(job=key, machine=host.machine, reason=f"misses {missing}") for key in queue.keys)
            noted = run.file.progress.update(lambda held: Ok(msgspec.structs.replace(held, failures=tuple(dict.fromkeys((*held.failures, *failures))))), initial=Progress.begun())
            return noted.bind(lambda _: Error(Fault.of(Reason.UNMET, host.machine, member=missing)))

        def ended(progress: Progress) -> Outcome[Progress]:
            if progress.ending is not Status.SUCCEEDED or supervisor.queue is None:
                return Ok(progress)
            return QueueFiles(folder=run.file.path.parent).release(run.file.key, run.file.located(supervisor.queue).raw_paths).bind(lambda _: powered_off(progress))

        def powered_off(progress: Progress) -> Outcome[Progress]:
            if power_off is None or not turns.last:
                return Ok(progress)
            deadline = time.monotonic() + power_off.delay.total_seconds()
            while (left := deadline - time.monotonic()) > 0:
                supervisor.wait(min(run.settings.interval, timedelta(seconds=left)))
                progress = run.file.progress.read().default_value(progress)
                if progress.stays_on or progress.ending is not Status.SUCCEEDED or not turns.last:
                    return Ok(progress)
            if any(held.exception() is not None for held in told):
                return Ok(progress)
            return (_shut_down if power_off.perform is None else power_off.perform)().map(lambda _: progress)

        answer = run.file.jobs.read().bind(joined)
    seq.iter(Future.result)(told)
    return answer


def _shut_down() -> Outcome[None]:
    """Asks the system to shut this machine down."""
    argv = ("shutdown", "/s", "/t", "0") if sys.platform == "win32" else ("osascript", "-e", 'tell application "System Events" to shut down') if sys.platform == "darwin" else ("shutdown", "-h", "now")
    try:
        subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        return Error(Fault.of(Reason.FAILED, shlex.join(argv), error))
    return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HostCommands", "PowerOff", "Run", "RunSettings", "supervise"]
