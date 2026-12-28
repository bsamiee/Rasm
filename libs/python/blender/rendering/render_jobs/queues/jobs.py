"""Jobs of a render queue, the frames and tiles they render, and the order machines take them in."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cached_property
from graphlib import TopologicalSorter
import hashlib
from heapq import heappop, heappush
from itertools import pairwise
import math
from pathlib import Path
import re
from typing import Annotated, Final, Self

from expression import Error, Ok, Option, option
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count
from rasm.records.hashes import content_hash
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

KEY: Final = re.compile(r"[0-9a-f]{32}")

# --- [TYPES] ----------------------------------------------------------------------------


class Marker(msgspec.Struct, frozen=True, kw_only=True):
    """Timeline marker binding camera from its frame on."""

    frame: int
    camera: str


class JobCamera(msgspec.Struct, frozen=True, kw_only=True):
    """Cameras of a job: one for every frame, or those its markers switch between."""

    camera: str | None = None
    markers: tuple[Marker, ...] = ()

    @property
    def names(self) -> tuple[str, ...]:
        """Cameras some frame can render through."""
        return tuple(dict.fromkeys(marker.camera for marker in self.markers)) or tuple(option.of_optional(self.camera).to_list())

    @property
    def cuts(self) -> frozenset[int]:
        """Frames a marker switches the camera at. The first marker's camera shows before it too, so it cuts nothing, nor does one that names the camera already shown."""
        shown = sorted({marker.frame: marker.camera for marker in reversed(self.markers)}.items())
        return frozenset(frame for (_, before), (frame, camera) in pairwise(shown) if camera != before)

    def at(self, frame: int) -> Option[str]:
        """Returns the camera of the last marker reached, else of the first marker, else the one camera of the job."""
        return option.of_optional(min(self.markers, key=lambda marker: (marker.frame > frame, abs(marker.frame - frame)), default=self).camera)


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

    def neighbors(self, frame: int, camera: JobCamera, /) -> tuple[int | None, int | None]:
        """Returns the scene frames before and after one, none past the range or across a camera cut."""
        cuts = camera.cuts
        return frame - 1 if frame > self.start and frame not in cuts else None, frame + 1 if frame < self.end and frame + 1 not in cuts else None


class Task(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """What a machine renders in one go: a frame of a job, one tile of that frame, or a whole movie under its first frame."""

    job: str
    frame: int
    tile: int | None = None


class Job(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Scene or view layer render over a frame range, each frame in square tiles of `tile` pixels a side when set. A whole output commits every frame together.

    `made_from` is a hash of all data-blocks its pictures are made from, `None` where nobody can tell one of them.
    """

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
    made_from: str | None = None

    @property
    def stores_frames(self) -> bool:
        """Whether frames or tiles wait beside the job's file until something reads them."""
        return bool(self.raw_frames) or self.tile is not None

    @property
    def raw_path(self) -> Path:
        """Folder of stored frames and tiles, beside this job's file."""
        return Path(self.file).with_suffix(".raw")

    @property
    def title(self) -> str:
        """Scene, layer when set, and frame range."""
        return " ".join((self.scene, *option.of_optional(self.layer).to_list(), f"{self.frames.start}-{self.frames.end}"))

    @cached_property
    def tiles(self) -> range:
        """Tiles of a frame by their position in `tile_regions`, none for frames rendered whole."""
        return range(0 if self.tile is None else len(tile_regions(self.pixels, self.tile)))

    @property
    def weight(self) -> int:
        """Rendered pixels times samples of a frame, pixels alone for an engine whose sample count no host member states."""
        return math.prod(self.pixels, start=option.of_optional(self.samples).default_value(1))


class RenderQueue(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Jobs in render order, with the Blender and the extension that saved them and alone render them the same.

    A queue for machines that mount a drive at different places holds its paths relative to the folder it is saved in, so its keys are the same on each.
    `data_blocks` holds a hash of each data-block that a picture of its jobs is made from, by type and name.
    """

    jobs: Annotated[tuple[Job, ...], msgspec.Meta(min_length=1)]
    blender: str
    extension: str
    data_blocks: Mapping[str, str | None] = msgspec.field(default_factory=dict)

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
    def key(self) -> str:
        """Content hash of every job and version, naming the queue's file and folder."""
        return content_hash(RenderQueue, self).hex()

    @cached_property
    def keys(self) -> tuple[str, ...]:
        """Key of each job, read from all that decides its pictures and where they go. A job keeps it, and with it its finished frames, when the queue is reordered or its frame range or tile size changes."""

        def key(job: Job) -> str:
            frames = job.frames if job.whole_output else Frames(start=0, end=0, step=0)
            return content_hash(
                Job, msgspec.structs.replace(job, frames=frames, tile=None, prerequisites=(), raw_frames=(), raw_source=None), None if job.raw_source is None else key(self.jobs[job.raw_source])
            ).hex()

        return tuple(map(key, self.jobs))

    @cached_property
    def keyed(self) -> Mapping[str, Job]:
        """Jobs by key."""
        return dict(zip(self.keys, self.jobs, strict=True))

    @property
    def raw_paths(self) -> tuple[Path, ...]:
        """Folders of stored frames beside this queue's own snapshots, leaving out a job file saved anywhere else."""
        return tuple(job.raw_path for job in self.jobs for file in (Path(job.file),) if job.stores_frames and file.match("snapshots/*/[0-9]*_*.blend") and KEY.fullmatch(file.parent.name))

    # --- [TASKS]

    def tasks(self, scout_frames: int = 0) -> tuple[Task, ...]:
        """Returns every task in render order: a job after its prerequisites, the first `scout_frames` frames of each ready job before the rest of any, and a frame after its tiles."""

        def ordered() -> Iterator[Task]:
            graph = TopologicalSorter(self.dependencies)
            graph.prepare()
            ready: list[tuple[bool, int, range]] = []
            while graph.is_active():
                for part in graph.get_ready():
                    heappush(ready, (False, part, self.jobs[part].frames.numbers))
                later, part, frames = heappop(ready)
                job, key = self.jobs[part], self.keys[part]
                if 0 < scout_frames < len(frames) and not later and not job.whole_output:
                    heappush(ready, (True, part, frames[scout_frames:]))
                    frames = frames[:scout_frames]
                else:
                    graph.done(part)
                for joined in (frames,) if job.whole_output else ((frame,) for frame in frames):
                    yield from (Task(job=key, frame=frame, tile=tile) for frame in joined for tile in job.tiles)
                    yield Task(job=key, frame=joined[0])

        return self._orders.get(scout_frames) or self._orders.setdefault(scout_frames, tuple(dict.fromkeys(ordered())))

    def whole(self, task: Task) -> Task:
        """Returns the frame or movie a tile is part of, and any other task itself, as one of a job no longer in the queue."""
        job = self.keyed.get(task.job)
        return task if task.tile is None or job is None else Task(job=task.job, frame=job.frames.start if job.whole_output else task.frame)

    def frames(self, task: Task) -> int:
        """Counts the finished frames a task delivers, none for a tile."""
        job = self.keyed[task.job]
        return 0 if task.tile is not None else len(job.frames.numbers) if job.whole_output else 1

    def weight(self, task: Task) -> float:
        """Returns the share of a job's work in a task, a frame in tiles divided evenly between them and joining them."""
        return self._weights[task.job, task.tile is None]

    @cached_property
    def _orders(self) -> dict[int, tuple[Task, ...]]:
        """Orders asked for so far, by scout frames."""
        return {}

    @cached_property
    def _weights(self) -> Mapping[tuple[str, bool], float]:
        """Weight of a tile and of a whole task of each job."""
        shares = {key: job.weight / (len(job.tiles) + 1) for key, job in self.keyed.items()}
        return {(key, whole): share * (len(self.keyed[key].frames.numbers) if whole and self.keyed[key].whole_output else 1) for key, share in shares.items() for whole in (False, True)}

    # --- [EDITING]

    def arranged(self, order: Iterable[int], /) -> Outcome[Self]:
        """Keeps the jobs at these positions, in this order.

        Returns:
            The shorter or reordered queue, or an `OUTSIDE` fault for no job, a position twice or past the end, or one left out that a kept job needs.
        """
        kept = tuple(order)
        places = {part: place for place, part in enumerate(kept)}
        needed = places.keys() | {needed for part in places if part in range(len(self.jobs)) for needed in self.jobs[part].prerequisites}
        if not kept or len(places) < len(kept) or needed != places.keys() or not needed <= self.dependencies.keys():
            return Error(Fault.of(Reason.OUTSIDE, type(self), kept, member="distinct job positions with the prerequisites of each"))
        return Ok(
            msgspec.structs.replace(
                self,
                jobs=tuple(
                    msgspec.structs.replace(job, prerequisites=tuple(places[part] for part in job.prerequisites), raw_source=None if job.raw_source is None else places[job.raw_source])
                    for job in (self.jobs[part] for part in kept)
                ),
            )
        )

    def with_paths(self, place: Callable[[str], str], /) -> Self:
        """Returns the queue with `place` applied to every path of its jobs, a folder keeping its last slash."""

        def placed(job: Job) -> Job:
            outputs = {output: f"{place(path)}{'/' if path.endswith('/') else ''}" for output, path in job.outputs.items()}
            return msgspec.structs.replace(job, file=place(job.file), output_root=place(job.output_root), outputs=outputs)

        return msgspec.structs.replace(self, jobs=tuple(map(placed, self.jobs)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def tile_regions(pixels: tuple[int, int], side: int, /) -> tuple[tuple[int, int, int, int], ...]:
    """Divides a picture into square tiles, in rows from the bottom left as render borders count, those at the far edges cut to the picture.

    Returns:
        Left, bottom, width and height of each tile in pixels, a task's `tile` its position.
    """
    width, height = pixels
    return tuple((left, bottom, min(side, width - left), min(side, height - bottom)) for bottom in range(0, height, side) for left in range(0, width, side))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Frames", "Job", "JobCamera", "Marker", "RenderQueue", "Task", "tile_regions"]
