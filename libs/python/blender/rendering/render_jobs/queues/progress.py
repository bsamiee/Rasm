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

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import ContentHash
from rasm.render_jobs.errors import JobReason
from rasm.render_jobs.queues.control import ControlAddress, Request
from rasm.render_jobs.queues.inventory import Frames, RenderQueue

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

    @classmethod
    def resumed(cls, held: Option[Self], key: ContentHash, control: ControlAddress | None = None) -> Self:
        """Continues an unfinished run of the same queue, or starts a new one."""
        match held:
            case Some(progress) if progress.queue == key and progress.ending is not Ending.SUCCEEDED:
                return msgspec.structs.replace(progress, control=control, ending=None)
            case _:
                return cls(queue=key, control=control)

    def delivered(self, part: int, frames: Frames, elapsed: datetime.timedelta, /) -> Self:
        """Marks frames of one job as rendered, each at an even share of the time they took."""
        numbers = frames.numbers
        return msgspec.structs.replace(self, marks=(*self.marks, *(FrameTime(job=part, frame=frame, elapsed=elapsed / len(numbers)) for frame in numbers)))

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

    def requested(self, request: Request) -> Outcome[None]:
        """Sends a live command to the attempt holding this progress."""
        return self.control.send(request) if self.control is not None else Error(Fault.of(JobReason.UNREACHABLE, request, member="live queue supervisor"))

    def done(self, queue: RenderQueue) -> Fraction:
        """Returns share of queue renders marks cover."""
        return Fraction(self._finished(queue).total(), queue.frame_count)

    def phase(self, *, alive: bool) -> Liveness | Ending:
        """Returns how the run ended, or whether the supervisor of an unfinished one is alive."""
        return option.of_optional(self.ending).default_value(Liveness.ACTIVE if alive else Liveness.STOPPED)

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
