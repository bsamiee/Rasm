"""Render queue jobs, cameras, and frame ranges, the progress record of a queue run, and its duration forecast."""

from collections import Counter
from collections.abc import Mapping
import datetime
from enum import auto, Enum, IntEnum
from fractions import Fraction
from functools import partial
from graphlib import TopologicalSorter
import hashlib
from itertools import groupby
import math
from operator import add
from pathlib import Path
from statistics import fmean, StatisticsError
from typing import Annotated, Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Case, Count
from rasm.records.stores import content_hash, ContentHash, RecordFile

from ..errors import RenderReason
from ..outputs import Output
from .control import ControlAddress, Request

# --- [TYPES] ----------------------------------------------------------------------------

type JobCamera = MarkedCamera | FixedCamera


class Liveness(Enum):
    """State of unfinished run."""

    ACTIVE = auto()
    STOPPED = auto()


class Ending(IntEnum):
    """State of finished run."""

    SUCCEEDED = auto()
    FAILED = auto()
    CANCELLED = auto()


# --- [MODELS] ---------------------------------------------------------------------------

# --- [QUEUE]


class Frames(msgspec.Struct, frozen=True, kw_only=True):
    """Frame range with step."""

    start: int
    end: int
    step: Annotated[int, msgspec.Meta(ge=0)]

    def __post_init__(self) -> None:
        """Validates start at or before end."""
        match self.start, self.end:
            case start, end if start > end:
                raise ValueError((start, end))

    @property
    def numbers(self) -> range:
        """Frames a render writes, the start alone at step zero."""
        return range(self.start, self.end + 1, self.step or self.end - self.start + 1)


class Marker(msgspec.Struct, frozen=True, kw_only=True):
    """Timeline marker binding camera from its frame on."""

    frame: int
    camera: str


class MarkedCamera(Case, frozen=True, kw_only=True):
    """Scene camera switched at camera markers."""

    camera: str | None = None
    markers: tuple[Marker, ...] = ()

    def at(self, frame: int) -> Option[str]:
        """Returns camera of last marker reached, else first marker, else scene camera."""
        return option.of_optional(min(self.markers, key=lambda marker: (marker.frame > frame, abs(marker.frame - frame)), default=self).camera)


class FixedCamera(Case, frozen=True, kw_only=True):
    """One camera for every job frame."""

    camera: str


class RenderFrames(Case, frozen=True, kw_only=True):
    """Scene and frame numbers for a direct render command."""

    scene: str
    frames: Annotated[tuple[int, ...], msgspec.Meta(min_length=1)]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """Scene or view layer render over a frame range. A whole output commits every frame together."""

    file: str
    digest: Annotated[bytes, msgspec.Meta(min_length=hashlib.sha256().digest_size, max_length=hashlib.sha256().digest_size)]
    scene: str
    layer: str | None = None
    engine: str
    frames: Frames
    camera: JobCamera
    pixels: tuple[Count, Count]
    samples: Count | None = None
    output_root: str
    outputs: Mapping[Output, str]
    passes: tuple[str, ...]
    whole_output: bool = False
    prerequisites: tuple[Annotated[int, msgspec.Meta(ge=0)], ...] = ()
    raw_frames: tuple[int, ...] = ()
    raw_source: int | None = None
    snapshot_root: str | None = None
    extension_render: bool = False

    @property
    def requires_extension(self) -> bool:
        """Whether the job requires extension rendering or temporal frame exchange."""
        return self.extension_render or bool(self.raw_frames) or self.raw_source is not None

    @property
    def raw_path(self) -> Path:
        """Raw frame receipts beside this producer snapshot."""
        return Path(self.file).with_suffix(".raw")

    @property
    def title(self) -> str:
        """Scene, layer when set, and frame range."""
        return " ".join((self.scene, *option.of_optional(self.layer).to_list(), f"{self.frames.start}-{self.frames.end}"))

    @property
    def weight(self) -> int:
        """Rendered pixels times samples, pixels alone for an engine whose sample count no host member states."""
        return math.prod(self.pixels, start=option.of_optional(self.samples).default_value(1))


class RenderQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Jobs in render order with Blender and extension versions."""

    jobs: Annotated[tuple[Job, ...], msgspec.Meta(min_length=1)]
    blender: str
    extension: str

    def __post_init__(self) -> None:
        """Validates prerequisites as acyclic job indices."""
        match {prerequisite for job in self.jobs for prerequisite in job.prerequisites}.difference(range(len(self.jobs))):
            case unknown if unknown:
                raise ValueError(unknown)
            case _:
                pass
        TopologicalSorter({part: job.prerequisites for part, job in enumerate(self.jobs)}).prepare()
        match tuple(source for job in self.jobs if (source := job.raw_source) is not None and (source not in job.prerequisites or not self.jobs[source].raw_frames)):
            case orphaned if orphaned:
                raise ValueError("raw sources must be producer prerequisites", orphaned)
            case _:
                pass

    @property
    def key(self) -> ContentHash:
        """Content hash preserving saved keys when optional job fields take their defaults."""
        jobs = [
            {
                name: value
                for name, value in msgspec.structs.asdict(job).items()
                if (name not in {"whole_output", "extension_render"} or value) and (name not in {"raw_frames", "raw_source", "snapshot_root"} or value not in {(), None})
            }
            for job in self.jobs
        ]
        return content_hash(RenderQueue, {**msgspec.structs.asdict(self), "jobs": jobs})

    @property
    def stem(self) -> str:
        """Hex key naming queue files and folders."""
        return self.key.hex()

    @property
    def steps(self) -> tuple[tuple[int, int], ...]:
        """Job index and frame of every render, in job order."""
        return tuple((index, frame) for index, job in enumerate(self.jobs) for frame in job.frames.numbers)

    @property
    def frame_count(self) -> int:
        """Number of render steps over all jobs."""
        return sum(len(job.frames.numbers) for job in self.jobs)


# --- [PROGRESS]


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
        return self.control.send(request) if self.control is not None else Error(Fault.of(RenderReason.UNREACHABLE, request, member="live queue supervisor"))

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


# --- [CODECS] ---------------------------------------------------------------------------

RENDER_QUEUE_DECODER: Final = msgspec.json.Decoder(RenderQueue)
PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)

# --- [OPERATIONS] -----------------------------------------------------------------------


def observed(path: Path) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
    """Reads progress record with heartbeat moment, `NOTHING` when absent."""

    def beaten(progress: Progress) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
        return (
            catch(path.stat, exception=OSError)().map(lambda stat: Some((progress, datetime.datetime.fromtimestamp(stat.st_mtime, datetime.UTC)))).map_error(partial(Fault.of, Reason.UNREADABLE, path))
        )

    return RecordFile(path=path, decoder=PROGRESS_DECODER).found().bind(lambda found: found.map(beaten).default_value(Ok(NOTHING)))


def saved_key(stem: str) -> Option[ContentHash]:
    """Parses a hex queue stem as a `ContentHash` when round-tripping losslessly."""
    return catch(lambda: msgspec.convert(bytes.fromhex(stem), type=ContentHash), exception=ValueError)().to_option().filter(lambda key: key.hex() == stem)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "PROGRESS_DECODER",
    "RENDER_QUEUE_DECODER",
    "Ending",
    "FixedCamera",
    "Forecast",
    "FrameTime",
    "Frames",
    "Job",
    "JobCamera",
    "Liveness",
    "MarkedCamera",
    "Marker",
    "Progress",
    "RenderFrames",
    "RenderQueue",
    "observed",
    "saved_key",
]
