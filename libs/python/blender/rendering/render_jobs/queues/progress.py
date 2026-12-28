"""Frame receipts, resumable progress and completion forecasts."""

from collections import Counter
import datetime
from enum import auto, Enum, IntEnum
from fractions import Fraction
from functools import partial
from itertools import filterfalse, groupby
import math
from operator import add
from pathlib import Path
from statistics import fmean, StatisticsError
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
from rasm.render_jobs.errors import JobReason

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import ContentHash
from rasm.render_jobs.queues.control import ControlAddress, Request
from rasm.render_jobs.queues.inventory import Job, RenderQueue

# --- [TYPES] ----------------------------------------------------------------------------


class Liveness(Enum):
    """State of unfinished run."""

    ACTIVE = auto()
    STOPPED = auto()


class Ending(IntEnum):
    """State of finished run."""

    SUCCEEDED = auto()
    FAILED = auto()
    CANCELLED = auto()


class FrameTime(msgspec.Struct, frozen=True, kw_only=True):
    """Measured render time of one finished step."""

    job: int
    frame: int
    elapsed: datetime.timedelta


class Forecast(msgspec.Struct, frozen=True, kw_only=True):
    """Render duration left with finish time."""

    left: datetime.timedelta
    finish: Option[datetime.datetime]


class Progress(msgspec.Struct, frozen=True, kw_only=True):
    """Progress record of one queue run."""

    queue: ContentHash
    control: ControlAddress | None = None
    marks: tuple[FrameTime, ...] = ()
    ending: Ending | None = None
    pending: tuple[tuple[int, int], ...] = ()

    @classmethod
    def resumed(cls, found: Option[tuple[Self, datetime.datetime]], key: ContentHash, control: ControlAddress | None = None, *, queue: RenderQueue | None = None) -> Self:
        """Resumes the same unfinished queue, discarding incomplete whole-output receipts when its inventory is supplied."""
        match found:
            case Some((held, _)) if held.queue == key and held.ending is not Ending.SUCCEEDED:
                progress = held.recovered(queue) if queue is not None else held
                return msgspec.structs.replace(progress, control=control, ending=None)
            case _:
                return cls(queue=key, control=control)

    def recovered(self, queue: RenderQueue, /, *, part: int | None = None) -> Self:
        """Discards partial receipts for whole outputs across the queue or in one job."""
        jobs = enumerate(queue.jobs) if part is None else ((part, queue.jobs[part]),)
        whole = {index: job.frames.numbers for index, job in jobs if job.whole_output}
        if not whole:
            return self
        completed = {(mark.job, mark.frame) for mark in self.marks if (frames := whole.get(mark.job)) is not None and mark.frame in frames}
        incomplete = {index for index, count in Counter(index for index, _ in completed).items() if count < len(whole[index])}
        return msgspec.structs.replace(self, marks=tuple(mark for mark in self.marks if mark.job not in incomplete)) if incomplete else self

    @property
    def elapsed(self) -> datetime.timedelta:
        """Measured render time of every mark."""
        return sum((mark.elapsed for mark in self.marks), datetime.timedelta())

    @property
    def marked(self) -> frozenset[tuple[int, int]]:
        """Job and frame pairs recorded as complete."""
        return frozenset((mark.job, mark.frame) for mark in self.marks)

    def remaining(self, queue: RenderQueue) -> tuple[tuple[int, int], ...]:
        """Returns renders no mark covers."""
        return tuple(filterfalse(self.marked.__contains__, queue))

    def awaiting(self, queue: RenderQueue) -> tuple[tuple[int, int], ...]:
        """Returns the assigned frames a worker still owes, excluding stale frames from resumed progress."""
        marked = self.marked
        return tuple(step for step in self.pending if step in queue and step not in marked)

    def unfinished(self, job: Job, part: int) -> bool:
        """Reports whether any frame of the given job still needs a receipt."""
        numbers = job.frames.numbers
        return len({mark.frame for mark in self.marks if mark.job == part and mark.frame in numbers}) < len(numbers)

    def requested(self, request: Request) -> Outcome[None]:
        """Sends a live command to the attempt holding this progress."""
        return self.control.send(request) if self.control is not None else Error(Fault.of(JobReason.UNREACHABLE, request, member="live queue supervisor"))

    def done(self, queue: RenderQueue) -> Fraction:
        """Returns share of queue renders marks cover."""
        return Fraction(self._finished(queue).total(), queue.frame_count)

    def phase(self, beat: datetime.datetime, now: datetime.datetime, stale: datetime.timedelta, /, *, owned: bool) -> Liveness | Ending:
        """Returns the ending, live ownership, or recent heartbeat of a legacy run."""
        return option.of_optional(self.ending).default_with(lambda: Liveness.ACTIVE if owned or (self.control is None and now - beat < stale) else Liveness.STOPPED)

    def forecast(self, queue: RenderQueue, now: datetime.datetime) -> Option[Forecast]:
        """Forecasts renders left at each job's measured seconds per weight, the mean rate for unmeasured jobs, `NOTHING` before any mark or past the longest duration."""
        finished = self._finished(queue)
        measured = sorted((mark for mark in self.marks if (mark.job, mark.frame) in queue), key=lambda mark: mark.job)
        rates = {
            part: fmean(times[1:] or times) / queue.jobs[part].weight for part, marks in groupby(measured, key=lambda mark: mark.job) for times in ([mark.elapsed.total_seconds() for mark in marks],)
        }
        return (
            catch(fmean, exception=StatisticsError)(rates.values())
            .to_option()
            .map(lambda average: math.fsum((len(job.frames.numbers) - finished[part]) * job.weight * rates.get(part, average) for part, job in enumerate(queue.jobs)))
            .bind(lambda seconds: catch(datetime.timedelta, exception=OverflowError)(seconds=seconds).to_option())
            .map(lambda left: Forecast(left=left, finish=catch(add, exception=OverflowError)(now, left).to_option()))
        )

    def _finished(self, queue: RenderQueue) -> Counter[int]:
        return Counter(step[0] for step in self.marked if step in queue)


PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)

# --- [OPERATIONS] -----------------------------------------------------------------------


def observed(path: Path) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
    """Reads progress record with heartbeat moment, `NOTHING` when absent."""

    def beaten(progress: Progress) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
        return (
            catch(path.stat, exception=OSError)().map(lambda stat: Some((progress, datetime.datetime.fromtimestamp(stat.st_mtime, datetime.UTC)))).map_error(partial(Fault.of, Reason.UNREADABLE, path))
        )

    return RecordFile(path=path, decoder=PROGRESS_DECODER).found().bind(lambda found: found.map(beaten).default_value(Ok(NOTHING)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PROGRESS_DECODER", "Ending", "Forecast", "FrameTime", "Liveness", "Progress", "observed"]
