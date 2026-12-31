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


class JobCamera(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Cameras of a job: one for every frame, or those its markers switch between."""

    camera: str | None = None
    markers: tuple[Marker, ...] = ()

    @property
    def names(self) -> tuple[str, ...]:
        """Cameras some frame can render through."""
        return tuple(dict.fromkeys(marker.camera for marker in self.markers)) or tuple(option.of_optional(self.camera).to_list())

    @cached_property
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
        return range(0) if self.tile is None else _tiles(self.pixels, self.tile)

    @cached_property
    def weight(self) -> int:
        """Rendered pixels times samples of a frame, pixels alone for an engine whose sample count no host member states."""
        return math.prod(self.pixels, start=self.samples or 1)

    @cached_property
    def delivered(self) -> int:
        """Frames delivered together by a whole task."""
        return len(self.frames.numbers) if self.whole_output else 1

    @cached_property
    def share(self) -> float:
        """Work of a frame divided evenly between its tiles and the task joining them."""
        return self.weight / (len(self.tiles) + 1)

    def with_paths(self, place: Callable[[str], str], /) -> Self:
        """Applies a change of location to the file and every output, preserving directory markers."""
        outputs = {output: f"{place(path)}{'/' if path.endswith('/') else ''}" for output, path in self.outputs.items()}
        return msgspec.structs.replace(self, file=place(self.file), output_root=place(self.output_root), outputs=outputs)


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
        if unknown := set(self._order).difference(range(len(self.jobs))):
            raise ValueError(unknown)
        orphaned = tuple(source for job in self.jobs if (source := job.raw_source) is not None and (source not in job.prerequisites or not self.jobs[source].raw_frames))
        if orphaned:
            raise ValueError("raw sources must be producer prerequisites", orphaned)

    @cached_property
    def key(self) -> str:
        """Content hash of every job and version, naming the queue's file and folder."""
        return content_hash(RenderQueue, self).hex()

    @cached_property
    def keys(self) -> tuple[str, ...]:
        """Key of each job, read from all that decides its pictures and where they go. A job keeps it, and with it its finished frames, when the queue is reordered or its frame range or tile size changes."""
        keys = [""] * len(self.jobs)
        still = Frames(start=0, end=0, step=0)
        for part in self._order:
            job = self.jobs[part]
            source = None if job.raw_source is None else keys[job.raw_source]
            normalized = msgspec.structs.replace(job, frames=job.frames if job.whole_output else still, tile=None, prerequisites=(), raw_frames=(), raw_source=None)
            keys[part] = content_hash(Job, normalized, source).hex()
        return tuple(keys)

    @cached_property
    def keyed(self) -> Mapping[str, Job]:
        """Jobs by key."""
        return dict(zip(self.keys, self.jobs, strict=True))

    @property
    def raw_paths(self) -> tuple[Path, ...]:
        """Folders of stored frames beside this queue's own snapshots, leaving out a job file saved anywhere else."""
        return tuple(job.raw_path for job in self.jobs for file in (Path(job.file),) if job.stores_frames and file.match("snapshots/*/[0-9]*_*.blend") and KEY.fullmatch(file.parent.name))

    @cached_property
    def _dependencies(self) -> dict[int, tuple[int, ...]]:
        """Job indices and the jobs each depends on."""
        return {part: job.prerequisites for part, job in enumerate(self.jobs)}

    @cached_property
    def _order(self) -> tuple[int, ...]:
        """Validates the dependency graph and orders source jobs before the jobs that read them."""
        return tuple(TopologicalSorter(self._dependencies).static_order())

    # --- [SCHEDULING]

    def tasks(self, scout_frames: int = 0) -> tuple[Task, ...]:
        """Returns every task in render order: a job after its prerequisites, the first `scout_frames` frames of each ready job before the rest of any, and a frame after its tiles."""

        def ordered() -> Iterator[Task]:
            graph = TopologicalSorter(self._dependencies)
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
        return job.delivered if task.tile is None else 0

    def weight(self, task: Task) -> float:
        """Returns the share of a job's work in a task, a frame in tiles divided evenly between them and joining them."""
        job = self.keyed[task.job]
        return job.share * job.delivered if task.tile is None else job.share

    @cached_property
    def _orders(self) -> dict[int, tuple[Task, ...]]:
        """Orders asked for so far, by scout frames."""
        return {}

    # --- [EDITING]

    def arranged(self, order: Iterable[int], /) -> Outcome[Self]:
        """Keeps the jobs at these positions, in this order.

        Returns:
            The shorter or reordered queue, or an `OUTSIDE` fault for no job, a position twice or past the end, or one left out that a kept job needs.
        """
        kept = tuple(order)
        places = {part: place for place, part in enumerate(kept)}
        graph = self._dependencies
        if not kept or len(places) != len(kept) or places.keys() - graph.keys() or any(need not in places for part in kept for need in graph[part]):
            return Error(Fault.of(Reason.OUTSIDE, type(self), kept, member="distinct job positions with the prerequisites of each"))
        jobs = tuple(
            msgspec.structs.replace(job, prerequisites=tuple(map(places.__getitem__, job.prerequisites)), raw_source=None if job.raw_source is None else places[job.raw_source])
            for job in map(self.jobs.__getitem__, kept)
        )
        return Ok(msgspec.structs.replace(self, jobs=jobs))

    def with_paths(self, place: Callable[[str], str], /) -> Self:
        """Returns the queue with `place` applied to every path of its jobs, a folder keeping its last slash."""
        return msgspec.structs.replace(self, jobs=tuple(job.with_paths(place) for job in self.jobs))


# --- [OPERATIONS] -----------------------------------------------------------------------


def tile_regions(pixels: tuple[int, int], side: int | None, /, *, index: int | None = None) -> tuple[tuple[int, int, int, int], ...]:
    """Divides a picture into square tiles, in rows from the bottom left as render borders count, those at the far edges cut to the picture.

    Returns:
        Left, bottom, width and height in pixels for all tiles or just the requested index, empty outside the grid. A frame without a tile size has one region.
    """
    width, height = pixels
    size = max(1, *pixels) if side is None else side
    tiles = _tiles(pixels, size)
    columns = len(range(0, width, size))
    return tuple(
        (left, bottom, min(size, width - left), min(size, height - bottom))
        for position in (tiles if index is None else filter(tiles.__contains__, (index,)))
        for row, column in (divmod(position, columns),)
        for left, bottom in ((column * size, row * size),)
    )


def _tiles(pixels: tuple[int, int], side: int, /) -> range:
    return range(math.prod(len(range(0, length, side)) for length in pixels))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Frames", "Job", "JobCamera", "Marker", "RenderQueue", "Task", "tile_regions"]
