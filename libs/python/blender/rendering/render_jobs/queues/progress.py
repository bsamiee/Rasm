"""Finished frames of a run, what each machine in it holds, and how the run goes on from there."""

from collections.abc import Collection, Iterable, Iterator, Mapping
import datetime
from enum import auto, StrEnum
from functools import cached_property
from heapq import nsmallest
from itertools import chain, takewhile
import math
from statistics import fmean
from types import MappingProxyType
from typing import Self

from expression import NOTHING, Option
from expression.extra.result import catch
import msgspec
from opentelemetry import context, propagate
from opentelemetry.trace import get_current_span, Span

from rasm.records.iterables import grouped
from rasm.render_jobs.queues.jobs import RenderQueue, Task

# --- [TYPES] ----------------------------------------------------------------------------


class Status(StrEnum):
    """Where a run or one of its jobs stands. Both are `WAITING` until a machine renders them and then `RENDERING`. A job ends as `SUCCEEDED` or `FAILED`, a run as either or `CANCELLED`."""

    WAITING = auto()
    RENDERING = auto()
    STOPPING = auto()
    STOPPED = auto()
    SUCCEEDED = auto()
    FAILED = auto()
    CANCELLED = auto()


class Rendered(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Finished frame, tile or movie of a job, the time it took and the machine that finished it.

    `files` it wrote are relative to the job's output folder where they are beneath it. `span` is the id of its span in the trace of the run.
    """

    frame: int
    tile: int | None
    elapsed: datetime.timedelta
    machine: str
    files: tuple[str, ...] = ()
    span: int | None = None


class Failure(msgspec.Struct, frozen=True, kw_only=True):
    """What a machine gave up and why: one task, or every task of a job, its tiles left to the machine when only joining them failed."""

    job: str
    machine: str
    reason: str
    task: Task | None = None
    tiles: bool = True

    def covers(self, task: Task, /) -> bool:
        """Whether the machine leaves a task to others."""
        return task.job == self.job and (self.task is None or self.task == task) and (self.tiles or task.tile is None)


class JobState(msgspec.Struct, frozen=True, kw_only=True):
    """Where a job of a run stands, with the finished frames of its range and which of the others each machine gave up and why."""

    status: Status
    frames: int
    reasons: tuple[str, ...] = ()


class Progress(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, dict=True):
    """State of a run, one record for every machine in it.

    Finished tasks are held by job key, so they outlast an edited queue. `machines` holds the tasks each machine has taken and not finished.
    `trace` holds what a propagator wrote of the span that first submitted the run.
    """

    finished: Mapping[str, tuple[Rendered, ...]] = MappingProxyType({})
    machines: Mapping[str, tuple[Task, ...]] = MappingProxyType({})
    failures: tuple[Failure, ...] = ()
    leaving: frozenset[str] = frozenset()
    stopping: bool = False
    stays_on: bool = False
    ending: Status | None = None
    trace: Mapping[str, str] = MappingProxyType({})

    @classmethod
    def begun(cls) -> Self:
        """Returns the record of a run submitted in the current span."""
        carrier: dict[str, str] = {}
        propagate.inject(carrier)
        return cls(trace=carrier)

    # --- [READING]

    @cached_property
    def rendered(self) -> Mapping[Task, Rendered]:
        """Finished tasks, those of each job in the order they were finished."""
        return {Task(job=key, frame=mark.frame, tile=mark.tile): mark for key, marks in self.finished.items() for mark in marks}

    def remaining(self, queue: RenderQueue, scout_frames: int = 0) -> tuple[Task, ...]:
        """Returns the tasks left in render order, the tiles of a finished frame finished with it."""
        done = self.rendered
        return tuple(task for task in queue.tasks(scout_frames) if task not in done and (task.tile is None or queue.whole(task) not in done))

    def done(self, queue: RenderQueue) -> float:
        """Returns the share of the queue's work that is finished."""
        return 1.0 - math.fsum(map(queue.weight, self.remaining(queue))) / math.fsum(map(queue.weight, queue.tasks()))

    def frames(self, queue: RenderQueue) -> int:
        """Counts the frames whose files are finished."""
        return sum(queue.frames(task) for task in queue.tasks() if task in self.rendered)

    def job(self, queue: RenderQueue, key: str, /) -> JobState:
        """Returns where one job stands, read from its own entries alone, so a list can ask for each of its rows on every draw.

        A job has failed once the run has ended without it, or once every machine in the run has given it up whole.
        """
        job = queue.keyed[key]
        numbers = job.frames.numbers
        finished = sum(mark.tile is None and mark.frame in numbers for mark in self.finished.get(key, ()))
        frames = job.delivered * finished
        failures = tuple(failure for failure in self.failures if failure.job == key)
        given_up = grouped(((failure.machine, failure.reason), failure.task) for failure in failures)
        closed = {failure.machine for failure in failures if failure.task is None and failure.tiles}
        match frames >= len(numbers), any(task.job == key for tasks in self.machines.values() for task in tasks):
            case True, _:
                status = Status.SUCCEEDED
            case _, True:
                status = Status.RENDERING
            case _ if failures and (self.ending is Status.FAILED or self.machines.keys() <= closed):
                status = Status.FAILED
            case _:
                status = Status.WAITING
        return JobState(status=status, frames=frames, reasons=tuple(f"{machine}{_named(tasks)}: {reason}" for (machine, reason), tasks in given_up.items()))

    @property
    def elapsed(self) -> datetime.timedelta:
        """Render time of every finished task, added up over the machines."""
        return sum((mark.elapsed for mark in chain.from_iterable(self.finished.values())), datetime.timedelta())

    def forecast(self, queue: RenderQueue, now: datetime.datetime) -> Option[datetime.datetime]:
        """Forecasts when the run is finished if every machine that renders goes on at the mean pace so far.

        Jobs are measured apart, each without the first task of a machine, which loads the scene. A job nothing measured takes the mean of the others.

        Returns:
            `NOTHING` before any task has finished, or past the last moment a date can state.
        """

        def pace(key: str) -> float | None:
            marks = self.finished.get(key, ())
            first = {mark.machine: mark for mark in reversed(marks)}
            measured = tuple(mark for mark in marks if first[mark.machine] is not mark) or marks
            job = queue.keyed[key]
            weight = math.fsum(job.weight * job.delivered if mark.tile is None else job.share for mark in measured)
            return math.fsum(mark.elapsed.total_seconds() for mark in measured) / weight if measured else None

        paces = {key: held for key in queue.keyed if (held := pace(key)) is not None}
        if not paces:
            return NOTHING
        mean = fmean(paces.values())
        seconds = math.fsum(queue.weight(task) * paces.get(task.job, mean) for task in self.remaining(queue)) / max(sum(map(bool, self.machines.values())), 1)
        return catch(lambda: now + datetime.timedelta(seconds=seconds), exception=OverflowError)().to_option()

    def awaited(self, queue: RenderQueue, task: Task, /) -> tuple[Rendered, ...]:
        """Returns what a task waited for: the last of its tiles to finish, or the last finished task of each job it reads."""
        job = queue.keyed[task.job]
        marks = reversed(self.finished.get(task.job, ())) if task.tile is None and job.tiles else ()
        tile = next((mark for mark in marks if mark.tile is not None and (job.whole_output or task.frame == mark.frame)), None)
        if tile is not None:
            return (tile,)
        return tuple(done[-1] for part in job.prerequisites if (done := self.finished.get(queue.keys[part], ())))

    @property
    def submitted(self) -> Span:
        """Span that first submitted the run, the current one for a run nobody traced."""
        return get_current_span(propagate.extract(self.trace, context.get_current()))

    # --- [DIRECTING]

    def stopped(self, machines: Collection[str] = ()) -> Self:
        """Asks the named machines to leave the run, or every machine to end it. Each ends its worker first, and what it finished stays finished."""
        match self.ending:
            case None if machines:
                return msgspec.structs.replace(self, leaving=self.leaving.union(machines).intersection(self.machines))
            case None:
                return msgspec.structs.replace(self, stopping=True, ending=None if self.machines else Status.CANCELLED)
            case _:
                return self

    def resumed(self) -> Self:
        """Opens a run that ended or was asked to stop again, for the jobs machines gave up too."""
        return msgspec.structs.replace(self, failures=(), leaving=frozenset(), stopping=False, stays_on=False, ending=None)

    def requeued(self, tasks: Iterable[Task], /) -> Self:
        """Has finished tasks rendered again."""
        again = frozenset(tasks)
        return msgspec.structs.replace(self, finished=grouped((task.job, mark) for task, mark in self.rendered.items() if task not in again))

    def kept_on(self) -> Self:
        """Keeps on the machines that would shut down once the run has succeeded."""
        return msgspec.structs.replace(self, stays_on=True)

    # --- [RENDERING]

    def advanced(
        self,
        queue: RenderQueue,
        machine: str,
        /,
        *,
        rendered: Mapping[Task, Rendered] = MappingProxyType({}),
        failures: tuple[Failure, ...] = (),
        running: tuple[Task, ...] = (),
        room: int = 0,
        silent: Collection[str] = (),
        scout_frames: int = 0,
    ) -> Self:
        """Records what one machine did since it last wrote, and gives it what to render next.

        A machine goes on with the frame it has open, then opens the first one nobody is on, and helps with another machine's frame when none is left.

        Args:
            queue: Queue as it now stands. Tasks no longer in it are dropped from every machine.
            machine: Machine writing, which joins the run with its first record.
            rendered: Tasks it finished, in order.
            failures: What it gave up since it last wrote.
            running: Tasks its worker has yet to finish. One that another machine has taken or finished meanwhile leaves its share.
            room: Tasks it can hold at once, all of one job.
            silent: Machines to take out of the run, whose tasks go to others.
            scout_frames: Frames of each job rendered before the rest of any.

        Returns:
            The next record, ended once nothing is left, once every machine was asked to stop, or once no machine has a task it can render.
        """
        noted = msgspec.structs.replace(self, finished=self._with(queue, rendered), failures=(*self.failures, *failures)) if rendered or failures else self
        left = noted.remaining(queue, scout_frames)
        if self.ending is not None or not left:
            return msgspec.structs.replace(noted, machines={}, leaving=frozenset(), ending=self.ending or Status.SUCCEEDED)

        waiting, unfinished = frozenset(left), {task.job for task in left}
        others = {name: tuple(task for task in tasks if task in waiting) for name, tasks in self.machines.items() if name != machine and name not in silent}
        taken = frozenset(chain.from_iterable(others.values()))
        held = tuple(task for task in running if task in waiting and task not in taken)
        blocked = {key for key, job in queue.keyed.items() if any(queue.keys[part] in unfinished for part in job.prerequisites)}
        closed = {queue.whole(task) for task in left if task.tile is not None}.union(taken, held)

        def ready(name: str) -> Iterator[Task]:
            failed = tuple(failure for failure in noted.failures if failure.machine == name)
            return (task for task in left if task.job not in blocked and task not in closed and not any(failure.covers(task) for failure in failed))

        def taking() -> Iterator[Task]:
            opened = held[-1] if held else next(reversed(tuple(rendered)), None)
            busy = {(task.job, task.frame) for task in taken}
            preferred = None if opened is None else (opened.job, opened.frame)
            ranked = nsmallest(room - len(held), ready(machine), key=lambda task: ((frame := (task.job, task.frame)) != preferred, frame in busy))
            return takewhile(lambda task: task.job == (held or ranked)[0].job, ranked)

        renders = not self.stopping and machine not in self.leaving
        machines = {**others, machine: (*held, *taking()) if renders and room > len(held) else held}
        workers = () if self.stopping else machines.keys() - self.leaving
        if not any(machines.values()) and not any(any(ready(name)) for name in workers):
            return msgspec.structs.replace(noted, machines={}, leaving=frozenset(), ending=Status.FAILED if workers else Status.CANCELLED)
        noted = msgspec.structs.replace(noted, machines=machines)
        return noted if renders or held or not workers else noted.left(machine)

    def left(self, machine: str, /) -> Self:
        """Takes a machine out of the run with the tasks it holds."""
        machines = {name: tasks for name, tasks in self.machines.items() if name != machine}
        return msgspec.structs.replace(self, machines=machines, leaving=self.leaving - {machine}, ending=Status.CANCELLED if self.stopping and not machines else self.ending)

    def _with(self, queue: RenderQueue, rendered: Mapping[Task, Rendered], /) -> Mapping[str, tuple[Rendered, ...]]:
        """Adds finished tasks to those of their job, each once, a frame taking in the time of its tiles."""

        def added(key: str, tasks: tuple[Task, ...]) -> tuple[Rendered, ...]:
            previous = {Task(job=key, frame=mark.frame, tile=mark.tile): mark for mark in self.finished.get(key, ())}
            fresh = {task: rendered[task] for task in tasks if task not in previous and queue.whole(task) not in previous}
            marks = {**previous, **fresh}
            joined = grouped((whole, mark.elapsed) for task, mark in marks.items() if task.tile is not None and (whole := queue.whole(task)) in fresh and whole != task)
            return tuple(
                msgspec.structs.replace(mark, elapsed=sum(joined[task], mark.elapsed)) if task in joined else mark
                for task, mark in marks.items()
                if task.tile is None or queue.whole(task) not in joined
            )

        incoming = grouped((task.job, task) for task in rendered)
        return {**self.finished, **{key: added(key, tasks) for key, tasks in incoming.items()}}


class Heartbeats(msgspec.Struct, frozen=True, kw_only=True):
    """Last beat of each machine and when it changed on this machine's own clock, as the clocks of two machines and their drive disagree."""

    beats: Mapping[str, tuple[bytes, float]] = MappingProxyType({})

    def heard(self, beats: Mapping[str, bytes], now: float, /) -> Self:
        """Takes in the beats read at a moment, a machine seen for the first time counted as alive then."""
        return type(self)(beats={name: held if (held := self.beats.get(name)) is not None and held[0] == beat else (beat, now) for name, beat in beats.items()})

    def silent(self, limit: datetime.timedelta, now: float, /) -> frozenset[str]:
        """Returns the machines whose beat has not changed for at least `limit`."""
        return frozenset(name for name, (_, since) in self.beats.items() if now - since >= limit.total_seconds())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _named(tasks: tuple[Task | None, ...], /) -> str:
    """Names the frames of what a machine gave up for one reason, nothing where it was a whole job."""
    frames = tuple(dict.fromkeys(str(task.frame) for task in tasks if task is not None))
    return "" if None in tasks else f", frame{'s' if len(frames) > 1 else ''} {', '.join(frames)}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Failure", "JobState", "Progress", "Rendered", "Status"]
