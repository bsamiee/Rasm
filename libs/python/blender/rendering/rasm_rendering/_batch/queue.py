"""Render queue jobs, cameras, and frame ranges, the progress record of a queue run, and its duration forecast."""

from collections import Counter
from collections.abc import Mapping
import datetime
from enum import auto, Enum, IntEnum
from fractions import Fraction
from functools import partial
from graphlib import TopologicalSorter
import hashlib
import math
from operator import add
from pathlib import Path
from statistics import fmean
from typing import Annotated, Final, Self

from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm_records import Case, content_hash, ContentHash, Count, Fault, Outcome, Reason, RecordFile
from rasm_rendering._batch.control import ControlAddress
from rasm_rendering._outputs import Output

# --- [TYPES] ----------------------------------------------------------------------------

type _Digest = Annotated[bytes, msgspec.Meta(min_length=hashlib.sha256().digest_size, max_length=hashlib.sha256().digest_size)]
type JobCamera = MarkedCamera | FixedCamera
type _Phase = Liveness | Ending


class Liveness(Enum):
    """State of unfinished run."""

    ACTIVE = auto()
    STOPPED = auto()


class Ending(IntEnum):
    """State of finished run."""

    SUCCEEDED = 1
    FAILED = 2
    CANCELLED = 3


# --- [MODELS] ---------------------------------------------------------------------------

# --- [QUEUE]


class Frames(msgspec.Struct, frozen=True, kw_only=True):
    """Frame range with step."""

    start: int
    end: int
    step: Annotated[int, msgspec.Meta(ge=0)]

    def __post_init__(self) -> None:
        """Validates start at or before end."""
        if self.start > self.end:
            raise ValueError((self.start, self.end))

    @property
    def numbers(self) -> range:
        """Frames a render writes."""
        return range(self.start, self.end + 1, self.step) if self.step else range(self.start, self.start + 1)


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
        by_frame = lambda marker: marker.frame
        marker = max((marker for marker in self.markers if marker.frame <= frame), key=by_frame, default=None) or min(self.markers, key=by_frame, default=None)
        return option.of_optional(marker).map(lambda marker: marker.camera).or_else_with(lambda: option.of_optional(self.camera))


class FixedCamera(Case, frozen=True, kw_only=True):
    """One camera for every job frame."""

    camera: str


class RenderFrames(Case, frozen=True, kw_only=True):
    """Scene and frame numbers for a direct render command."""

    scene: str
    frames: Annotated[tuple[int, ...], msgspec.Meta(min_length=1)]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """Scene or view layer render over a frame range."""

    file: str
    digest: _Digest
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
    prerequisites: tuple[Annotated[int, msgspec.Meta(ge=0)], ...] = ()
    raw_frames: tuple[int, ...] = ()
    raw_source: int | None = None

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
        width, height = self.pixels
        return width * height * (self.samples if self.samples is not None else 1)


class RenderQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Jobs in render order with Blender and extension versions."""

    jobs: Annotated[tuple[Job, ...], msgspec.Meta(min_length=1)]
    blender: str
    extension: str

    def __post_init__(self) -> None:
        """Validates prerequisites as acyclic job indices."""
        if unknown := ({prerequisite for job in self.jobs for prerequisite in job.prerequisites}.difference(range(len(self.jobs)))):
            raise ValueError(unknown)
        TopologicalSorter({part: job.prerequisites for part, job in enumerate(self.jobs)}).prepare()
        if orphaned := tuple(job.raw_source for job in self.jobs if job.raw_source is not None and (job.raw_source not in job.prerequisites or not self.jobs[job.raw_source].raw_frames)):
            raise ValueError("raw sources must be producer prerequisites", orphaned)

    @property
    def key(self) -> ContentHash:
        """Content hash preserving the saved keys of queues without temporal fields."""
        jobs: list[dict[str, object]] = []
        for job in self.jobs:
            fields: dict[str, object] = msgspec.structs.asdict(job)
            if not job.raw_frames:
                del fields["raw_frames"]
            if job.raw_source is None:
                del fields["raw_source"]
            jobs.append(fields)
        fields: dict[str, object] = msgspec.structs.asdict(self)
        fields["jobs"] = jobs
        return content_hash(RenderQueue, fields)

    @property
    def stem(self) -> str:
        """Hex key naming queue files and folders."""
        return self.key.hex()

    @property
    def steps(self) -> tuple[tuple[int, int], ...]:
        """Job index and frame of every render, in job order."""
        return tuple((index, frame) for index, job in enumerate(self.jobs) for frame in job.frames.numbers)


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
    def resumed(cls, found: Option[tuple[Self, datetime.datetime]], key: ContentHash, control: ControlAddress | None = None) -> Self:
        """Starts run, resuming the observed record of the same queue that did not succeed."""
        return (
            found
            .map(lambda observed: observed[0])
            .filter(lambda held: held.queue == key)
            .filter(lambda held: held.ending is not Ending.SUCCEEDED)
            .map(lambda held: msgspec.structs.replace(held, control=control, ending=None))
            .default_with(lambda: cls(queue=key, control=control))
        )

    @property
    def elapsed(self) -> datetime.timedelta:
        """Measured render time of every mark."""
        return sum((mark.elapsed for mark in self.marks), datetime.timedelta())

    def remaining(self, queue: RenderQueue) -> tuple[tuple[int, int], ...]:
        """Returns renders no mark covers."""
        marked = {(mark.job, mark.frame) for mark in self.marks}
        return tuple((part, frame) for part, job in enumerate(queue.jobs) for frame in job.frames.numbers if (part, frame) not in marked)

    def done(self, queue: RenderQueue) -> Fraction:
        """Returns share of queue renders marks cover."""
        total = sum(len(job.frames.numbers) for job in queue.jobs)
        return Fraction(total - sum(self._remaining_counts(queue)), total)

    def phase(self, beat: datetime.datetime, now: datetime.datetime, stale: datetime.timedelta, /, *, owned: bool) -> _Phase:
        """Returns the ending, live ownership, or recent heartbeat of a legacy run."""
        ending: Option[_Phase] = option.of_optional(self.ending)
        return ending.default_with(lambda: Liveness.ACTIVE if owned or (self.control is None and now - beat < stale) else Liveness.STOPPED)

    def forecast(self, queue: RenderQueue, now: datetime.datetime) -> Option[Forecast]:
        """Forecasts renders left at each job's measured seconds per weight, the mean rate for unmeasured jobs, `NOTHING` before any mark or past the longest duration."""
        jobs = dict(enumerate(queue.jobs))
        timed: dict[int, list[float]] = {}
        for mark in self.marks:
            timed.setdefault(mark.job, []).append(mark.elapsed.total_seconds())
        if not (rates := {part: fmean(times[1:] or times) / jobs[part].weight for part, times in sorted(timed.items())}):
            return NOTHING
        average = fmean(rates.values())
        counts = self._remaining_counts(queue)
        seconds = math.fsum(counts[part] * job.weight * rates.get(part, average) for part, job in jobs.items())
        return catch(datetime.timedelta, exception=OverflowError)(seconds=seconds).to_option().map(lambda left: Forecast(left=left, finish=catch(add, exception=OverflowError)(now, left).to_option()))

    def _remaining_counts(self, queue: RenderQueue) -> tuple[int, ...]:
        marked = {(mark.job, mark.frame) for mark in self.marks}
        finished = Counter(part for part, frame in marked if 0 <= part < len(queue.jobs) and frame in queue.jobs[part].frames.numbers)
        return tuple(len(job.frames.numbers) - finished[part] for part, job in enumerate(queue.jobs))


# --- [CODECS] ---------------------------------------------------------------------------

RENDER_QUEUE_DECODER: Final = msgspec.json.Decoder(RenderQueue)
PROGRESS_DECODER: Final = msgspec.json.Decoder(Progress)

# --- [OPERATIONS] -----------------------------------------------------------------------


def observed(path: Path) -> Outcome[Option[tuple[Progress, datetime.datetime]]]:
    """Reads progress record with heartbeat moment, `NOTHING` when absent."""

    def beaten(progress: Progress) -> Outcome[tuple[Progress, datetime.datetime]]:
        return catch(path.stat, exception=OSError)().map(lambda stat: (progress, datetime.datetime.fromtimestamp(stat.st_mtime, datetime.UTC))).map_error(partial(Fault.of, Reason.UNREADABLE, path))

    return RecordFile(path=path, decoder=PROGRESS_DECODER).found().bind(lambda found: found.map(lambda progress: beaten(progress).map(Some)).default_value(Ok(NOTHING)))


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
]
