"""Finished frames of a run, what each machine in it holds, and how the run goes on from there."""

from collections.abc import Collection, Iterable, Iterator, Mapping
import datetime
from enum import auto, Enum, IntEnum
from functools import cached_property, reduce
from itertools import chain, islice, takewhile
import math
from operator import add
from statistics import fmean
from types import MappingProxyType
from typing import Final, Self

from expression import NOTHING, Option
from expression.extra.result import catch
import msgspec

from rasm.render_jobs.queues.inventory import RenderQueue, Task

# --- [TYPES] ----------------------------------------------------------------------------


class Liveness(Enum):
    """State of a run that has not ended."""

    ACTIVE = auto()
    STOPPING = auto()
    STOPPED = auto()


class JobPhase(Enum):
    """State of one job of a run."""

    WAITING = auto()
    RENDERING = auto()
    FINISHED = auto()
    REFUSED = auto()


class Ending(IntEnum):
    """How a run ended."""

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
    span: str | None = None


class Refusal(msgspec.Struct, frozen=True, kw_only=True):
    """What a machine gave up and why: one task, or every task of a job, its tiles left to the machine when only joining them failed."""

    job: str
    machine: str
    reason: str
    task: Task | None = None
    tiles: bool = True

    def covers(self, task: Task, /) -> bool:
        """Whether the machine leaves a task to others."""
        return task.job == self.job and self.task in {None, task} and (self.tiles or task.tile is None)


class JobState(msgspec.Struct, frozen=True, kw_only=True):
    """Where a job of a run stands, with the finished frames of its range and why machines gave up any of it."""

    phase: JobPhase
    frames: int
    reasons: tuple[str, ...] = ()


class Forecast(msgspec.Struct, frozen=True, kw_only=True):
    """Render duration left with finish time."""

    left: datetime.timedelta
    finish: Option[datetime.datetime]


class Progress(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, dict=True):
    """State of a run, one record for every machine in it.

    Finished tasks are held by job key, so they outlast an edited queue. `machines` holds the tasks each machine has taken and not finished.
    `trace` names the span that first submitted the run, as a W3C `traceparent`.
    """

    finished: Mapping[str, tuple[Rendered, ...]] = MappingProxyType({})
    machines: Mapping[str, tuple[Task, ...]] = MappingProxyType({})
    refusals: tuple[Refusal, ...] = ()
    leaving: frozenset[str] = frozenset()
    stopping: bool = False
    stays_on: bool = False
    ending: Ending | None = None
    trace: str | None = None

    # --- [READING]

    def remaining(self, queue: RenderQueue, lead_frames: int = 0) -> tuple[Task, ...]:
        """Returns the tasks left in render order, the tiles of a finished frame finished with it."""
        done = self._tasks
        return tuple(task for task in queue.tasks(lead_frames) if task not in done and (task.tile is None or queue.whole(task) not in done))

    def done(self, queue: RenderQueue) -> float:
        """Returns the share of the queue's work that is finished."""
        return 1.0 - math.fsum(map(queue.weight, self.remaining(queue))) / math.fsum(map(queue.weight, queue.tasks()))

    def frames(self, queue: RenderQueue) -> int:
        """Counts the frames whose files are finished."""
        done = self._tasks
        return sum(queue.frames(task) for task in queue.tasks() if task in done)

    def job(self, queue: RenderQueue, key: str, /) -> JobState:
        """Returns where one job stands, read from its own entries alone, so a list can ask for each of its rows on every draw.

        A job is refused once the run has ended without it, or once every machine in the run has given it up whole.
        """
        job = queue.keyed[key]
        numbers = job.frames.numbers
        finished = sum(rendered.tile is None and rendered.frame in numbers for rendered in self.finished.get(key, ()))
        frames = len(numbers) * finished if job.whole_output else finished
        refusals = tuple(refusal for refusal in self.refusals if refusal.job == key)
        closed = {refusal.machine for refusal in refusals if refusal.task is None and refusal.tiles}
        match frames >= len(numbers), any(task.job == key for tasks in self.machines.values() for task in tasks):
            case True, _:
                phase = JobPhase.FINISHED
            case _, True:
                phase = JobPhase.RENDERING
            case _ if refusals and (self.ending is Ending.FAILED or self.machines.keys() <= closed):
                phase = JobPhase.REFUSED
            case _:
                phase = JobPhase.WAITING
        return JobState(phase=phase, frames=frames, reasons=tuple(dict.fromkeys(f"{refusal.machine}: {refusal.reason}" for refusal in refusals)))

    @property
    def elapsed(self) -> datetime.timedelta:
        """Render time of every finished task, added up over the machines."""
        return sum((rendered.elapsed for rendered in chain.from_iterable(self.finished.values())), datetime.timedelta())

    def phase(self, *, alive: bool) -> Liveness | Ending:
        """Returns how the run ended, or what an unfinished one does while some machine in it is alive."""
        match self.ending:
            case None:
                return Liveness.STOPPED if not alive else Liveness.STOPPING if self.stopping else Liveness.ACTIVE
            case ending:
                return ending

    def forecast(self, queue: RenderQueue, now: datetime.datetime) -> Option[Forecast]:
        """Forecasts the time left when every machine in the run goes on at the mean pace so far.

        Jobs are measured apart, each without the first task of a machine, which loads the scene. A job nothing measured takes the mean of the others.

        Returns:
            `NOTHING` before any task has finished, or past the longest duration.
        """

        def pace(key: str) -> float | None:
            marks = self.finished.get(key, ())
            first = {rendered.machine: rendered for rendered in reversed(marks)}
            measured = tuple(rendered for rendered in marks if first[rendered.machine] is not rendered) or marks
            tasks = (Task(job=key, frame=rendered.frame, tile=rendered.tile) for rendered in measured)
            weight = math.fsum(queue.keyed[key].weight * queue.frames(task) if task.tile is None else queue.weight(task) for task in tasks)
            return math.fsum(rendered.elapsed.total_seconds() for rendered in measured) / weight if measured else None

        paces = {key: held for key in queue.keyed if (held := pace(key)) is not None}
        if not paces:
            return NOTHING
        mean = fmean(paces.values())
        seconds = math.fsum(queue.weight(task) * paces.get(task.job, mean) for task in self.remaining(queue)) / max(len(self.machines), 1)
        return catch(datetime.timedelta, exception=OverflowError)(seconds=seconds).to_option().map(lambda left: Forecast(left=left, finish=catch(add, exception=OverflowError)(now, left).to_option()))

    @cached_property
    def _tasks(self) -> frozenset[Task]:
        return frozenset(Task(job=key, frame=rendered.frame, tile=rendered.tile) for key, marks in self.finished.items() for rendered in marks)

    def awaited(self, queue: RenderQueue, task: Task, /) -> tuple[Rendered, ...]:
        """Returns what a task waited for: the last of its tiles to finish, or the last finished task of each job it reads."""
        tiles = {(tile.frame, tile.tile) for tile in queue.tiles(task)}
        joined = tuple(mark for mark in self.finished.get(task.job, ()) if (mark.frame, mark.tile) in tiles)[-1:]
        return joined or tuple(marks[-1] for part in queue.keyed[task.job].prerequisites if (marks := self.finished.get(queue.keys[part], ())))

    # --- [DIRECTING]

    def stopped(self, machines: Collection[str] = ()) -> Self:
        """Asks the named machines to leave the run, or every machine to end it. Each ends its worker first, and what it finished stays finished."""
        match self.ending:
            case None if machines:
                return msgspec.structs.replace(self, leaving=self.leaving.union(machines).intersection(self.machines))
            case None:
                return msgspec.structs.replace(self, stopping=True, ending=None if self.machines else Ending.CANCELLED)
            case _:
                return self

    def resumed(self) -> Self:
        """Opens a run that ended or was asked to stop again, for the jobs machines gave up too."""
        return msgspec.structs.replace(self, refusals=(), leaving=frozenset(), stopping=False, stays_on=False, ending=None)

    def requeued(self, tasks: Iterable[Task], /) -> Self:
        """Has finished tasks rendered again."""
        again = frozenset(tasks)
        kept = {key: tuple(rendered for rendered in marks if Task(job=key, frame=rendered.frame, tile=rendered.tile) not in again) for key, marks in self.finished.items()}
        return msgspec.structs.replace(self, finished={key: marks for key, marks in kept.items() if marks})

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
        refusals: tuple[Refusal, ...] = (),
        running: tuple[Task, ...] = (),
        room: int = 0,
        silent: Collection[str] = (),
        lead_frames: int = 0,
    ) -> Self:
        """Records what one machine did since it last wrote, and gives it what to render next.

        A machine goes on with the frame it has open, then opens the first one nobody is on, and helps with another machine's frame when none is left.

        Args:
            queue: Queue as it now stands. Tasks no longer in it are dropped from every machine.
            machine: Machine writing, which joins the run with its first record.
            rendered: Tasks it finished, in order.
            refusals: What it gave up since it last wrote.
            running: Tasks its worker has yet to finish. One that another machine has taken or finished meanwhile leaves its share.
            room: Tasks it can hold at once, all of one job.
            silent: Machines to take out of the run, whose tasks go to others.
            lead_frames: Frames of each job rendered before the rest of any.

        Returns:
            The next record, ended once nothing is left, once every machine was asked to stop, or once no machine has a task it can render.
        """
        noted = msgspec.structs.replace(self, finished=self._with(queue, rendered), refusals=(*self.refusals, *refusals))
        left = noted.remaining(queue, lead_frames)
        if self.ending is not None or not left:
            return msgspec.structs.replace(noted, machines={}, leaving=frozenset(), ending=self.ending or Ending.SUCCEEDED)

        waiting, unfinished = frozenset(left), {task.job for task in left}
        others = {name: tuple(task for task in tasks if task in waiting) for name, tasks in self.machines.items() if name != machine and name not in silent}
        taken = frozenset(chain.from_iterable(others.values()))
        held = tuple(task for task in running if task in waiting and task not in taken)
        blocked = {key for key, job in queue.keyed.items() if any(queue.keys[part] in unfinished for part in job.prerequisites)}

        def ready(name: str) -> Iterator[Task]:
            refused = tuple(refusal for refusal in noted.refusals if refusal.machine == name)
            return (
                task
                for task in left
                if task.job not in blocked and task not in taken and task not in held and not any(refusal.covers(task) for refusal in refused) and waiting.isdisjoint(queue.tiles(task))
            )

        def taking() -> Iterator[Task]:
            opened = next(((task.job, task.frame) for task in (*held[::-1], *tuple(rendered)[::-1])), None)
            busy = {(task.job, task.frame) for task in taken}
            ranked = sorted(ready(machine), key=lambda task: 0 if (frame := (task.job, task.frame)) == opened else 1 if frame not in busy else 2)
            return takewhile(lambda task: task.job == (*held, ranked[0])[0].job, ranked)

        renders = not self.stopping and machine not in self.leaving
        machines = {**others, machine: (*held, *(islice(taking(), room - len(held)) if renders and room > len(held) else ()))}
        workers = () if self.stopping else machines.keys() - self.leaving
        if not any(machines.values()) and not any(task for name in workers for task in ready(name)):
            return msgspec.structs.replace(noted, machines={}, leaving=frozenset(), ending=Ending.FAILED if workers else Ending.CANCELLED)
        noted = msgspec.structs.replace(noted, machines=machines)
        return noted if renders or held or not workers else noted.left(machine)

    def left(self, machine: str, /) -> Self:
        """Takes a machine out of the run with the tasks it holds."""
        machines = {name: tasks for name, tasks in self.machines.items() if name != machine}
        return msgspec.structs.replace(self, machines=machines, leaving=self.leaving - {machine}, ending=Ending.CANCELLED if self.stopping and not machines else self.ending)

    def _with(self, queue: RenderQueue, rendered: Mapping[Task, Rendered], /) -> Mapping[str, tuple[Rendered, ...]]:
        """Adds finished tasks to those of their job, each once, a frame taking in the time of its tiles."""

        def added(held: Mapping[str, tuple[Rendered, ...]], task: Task) -> Mapping[str, tuple[Rendered, ...]]:
            marks, known = held.get(task.job, ()), task.job in queue.keyed
            whole, tiles = (queue.whole(task), {(tile.frame, tile.tile) for tile in queue.tiles(task)}) if known else (task, set[tuple[int, int | None]]())
            if any((mark.frame, mark.tile) in {(task.frame, task.tile), (whole.frame, whole.tile)} for mark in marks):
                return held
            elapsed = sum((mark.elapsed for mark in marks if (mark.frame, mark.tile) in tiles), rendered[task].elapsed)
            return {**held, task.job: (*(mark for mark in marks if (mark.frame, mark.tile) not in tiles), msgspec.structs.replace(rendered[task], elapsed=elapsed))}

        return reduce(added, rendered, self.finished)


PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)


class Heartbeats(msgspec.Struct, frozen=True, kw_only=True):
    """Last beat of each machine and when it changed on this machine's own clock, as the clocks of two machines and their drive disagree."""

    beats: Mapping[str, tuple[bytes, float]] = MappingProxyType({})

    def heard(self, beats: Mapping[str, bytes], now: float, /) -> Self:
        """Takes in the beats read at a moment, a machine seen for the first time counted as alive then."""
        return type(self)(beats={name: held if (held := self.beats.get(name)) is not None and held[0] == beat else (beat, now) for name, beat in beats.items()})

    def silent(self, limit: datetime.timedelta, now: float, /) -> frozenset[str]:
        """Returns the machines whose beat has not changed for at least `limit`."""
        return frozenset(name for name, (_, since) in self.beats.items() if now - since >= limit.total_seconds())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ending", "Forecast", "Heartbeats", "JobPhase", "JobState", "Liveness", "Progress", "Refusal", "Rendered"]
