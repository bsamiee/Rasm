"""Frame receipts, resumable progress and completion forecasts."""

from collections import Counter
import datetime
from enum import auto, Enum, IntEnum
from fractions import Fraction
from functools import partial
from itertools import groupby
import math
from operator import add
from pathlib import Path
from statistics import fmean, StatisticsError
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import ContentHash, RecordFile
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.control import ControlAddress, Request
from rasm.render_jobs.queues.inventory import Job, RenderQueue

# --- [TYPES] ---------------------------------------------------------------------------


class Liveness(Enum):
    """State of unfinished run."""

    ACTIVE = auto()
    STOPPED = auto()


class Ending(IntEnum):
    """State of finished run."""

    SUCCEEDED = auto()
    FAILED = auto()
    CANCELLED = auto()


# --- [MODELS] --------------------------------------------------------------------------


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
                whole = {part: job.frames.numbers for part, job in enumerate(queue.jobs) if job.whole_output} if queue is not None else {}
                finished = Counter(part for part, frame in held.marked if part in whole and frame in whole[part]) if whole else Counter()
                partial_outputs = {part for part, count in finished.items() if count < len(whole[part])}
                marks = tuple(mark for mark in held.marks if mark.job not in partial_outputs) if partial_outputs else held.marks
                return msgspec.structs.replace(held, control=control, ending=None, marks=marks)
            case _:
                return cls(queue=key, control=control)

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
        marked = self.marked
        return tuple((part, frame) for part, job in enumerate(queue.jobs) for frame in job.frames.numbers if (part, frame) not in marked)

    def awaiting(self, queue: RenderQueue) -> tuple[tuple[int, int], ...]:
        """Returns the assigned frames a worker still owes, excluding stale frames from resumed progress."""
        marked = self.marked
        return tuple(step for step in self.pending if 0 <= step[0] < len(queue.jobs) and step[1] in queue.jobs[step[0]].frames.numbers and step not in marked)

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
        measured = sorted((mark for mark in self.marks if mark.job in finished and mark.frame in queue.jobs[mark.job].frames.numbers), key=lambda mark: mark.job)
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
        return Counter(part for part, frame in self.marked if 0 <= part < len(queue.jobs) and frame in queue.jobs[part].frames.numbers)


# --- [CODECS] --------------------------------------------------------------------------

PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)

# --- [OPERATIONS] -----------------------------------------------------------------------


def observed(path: Path) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
    """Reads progress record with heartbeat moment, `NOTHING` when absent."""

    def beaten(progress: Progress) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
        return (
            catch(path.stat, exception=OSError)().map(lambda stat: Some((progress, datetime.datetime.fromtimestamp(stat.st_mtime, datetime.UTC)))).map_error(partial(Fault.of, Reason.UNREADABLE, path))
        )

    return RecordFile(path=path, decoder=PROGRESS_DECODER).found().bind(lambda found: found.map(beaten).default_value(Ok(NOTHING)))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["PROGRESS_DECODER", "Ending", "Forecast", "FrameTime", "Liveness", "Progress", "observed"]
