"""Frame ranges, camera choices and job dependencies in a render queue."""

from collections.abc import Iterator, Mapping
from graphlib import TopologicalSorter
import hashlib
import math
from pathlib import Path
from typing import Annotated, Final

from expression import Option, option
from expression.extra.result import catch
import msgspec

from rasm.records.fields import Count
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.structs import Case
from rasm.render_jobs.outputs import Output

# --- [TYPES] ----------------------------------------------------------------------------


class Frames(msgspec.Struct, frozen=True, kw_only=True):
    """Frame range with step."""

    start: int
    end: int
    step: Annotated[int, msgspec.Meta(ge=0)]

    def __post_init__(self) -> None:
        """Reject a reversed frame range."""
        if self.start > self.end:
            raise ValueError((self.start, self.end))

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


type JobCamera = MarkedCamera | FixedCamera


class RenderFrames(Case, frozen=True, kw_only=True):
    """Scene and frame numbers for a direct render command."""

    scene: str
    frames: Annotated[tuple[int, ...], msgspec.Meta(min_length=1)]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """Scene or view layer render over a frame range, each frame in square tiles of `tile` pixels a side when set. A whole output commits every frame together."""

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
    tile: Count | None = None
    prerequisites: tuple[Annotated[int, msgspec.Meta(ge=0)], ...] = ()
    raw_frames: tuple[int, ...] = ()
    raw_source: int | None = None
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
        graph = self.dependencies
        unknown = {part for prerequisites in graph.values() for part in prerequisites} - graph.keys()
        if unknown:
            raise ValueError(unknown)
        TopologicalSorter(graph).prepare()
        orphaned = tuple(source for job in self.jobs if (source := job.raw_source) is not None and (source not in job.prerequisites or not self.jobs[source].raw_frames))
        if orphaned:
            raise ValueError("raw sources must be producer prerequisites", orphaned)

    @property
    def dependencies(self) -> dict[int, tuple[int, ...]]:
        """Job indices and the jobs each depends on."""
        return {part: job.prerequisites for part, job in enumerate(self.jobs)}

    @property
    def key(self) -> ContentHash:
        """Content hash of every job and version."""
        return content_hash(RenderQueue, self)

    @property
    def stem(self) -> str:
        """Hex key naming queue files and folders."""
        return self.key.hex()

    @property
    def raw_paths(self) -> tuple[Path, ...]:
        """Raw frame folders beside this queue's own snapshots, leaving out a job file saved anywhere else."""
        return tuple(
            job.raw_path for part, job in enumerate(self.jobs) for file in (Path(job.file),) if job.raw_frames and file.match(f"snapshots/*/{part}_*.blend") and saved_key(file.parent.name).is_some()
        )

    @property
    def steps(self) -> tuple[tuple[int, int], ...]:
        """Job index and frame of every render, in job order."""
        return tuple(self)

    def __iter__(self) -> Iterator[tuple[int, int]]:
        """Yield job indices and frame numbers in render order."""
        return ((part, frame) for part, job in enumerate(self.jobs) for frame in job.frames.numbers)

    def __contains__(self, step: tuple[int, int], /) -> bool:
        """Locate a frame within the specified job."""
        part, frame = step
        return 0 <= part < len(self.jobs) and frame in self.jobs[part].frames.numbers

    @property
    def frame_count(self) -> int:
        """Number of render steps over all jobs."""
        return sum(len(job.frames.numbers) for job in self.jobs)


RENDER_QUEUE_DECODER: Final = msgspec.json.Decoder(RenderQueue)

# --- [OPERATIONS] -----------------------------------------------------------------------


def saved_key(stem: str) -> Option[ContentHash]:
    """Parses a hex queue stem as a `ContentHash` when round-tripping losslessly."""
    return catch(lambda: msgspec.convert(bytes.fromhex(stem), type=ContentHash), exception=ValueError)().to_option().filter(lambda key: key.hex() == stem)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_QUEUE_DECODER", "FixedCamera", "Frames", "Job", "JobCamera", "MarkedCamera", "Marker", "RenderFrames", "RenderQueue", "saved_key"]
