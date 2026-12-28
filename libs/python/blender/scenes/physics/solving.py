"""Frames of smoke and fire solved from a recording and stored as volumes, each kept while everything it was solved from is the same."""

from collections.abc import Callable, Generator, Mapping
from dataclasses import dataclass, field
from functools import cache, partial
from itertools import accumulate
from pathlib import Path
import shutil
from typing import Final
from uuid import uuid4

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.metal import Queue
from rasm.physics.grids import Grid, grid_mark, GRIDS, write_grids
from rasm.physics.recording import Recording
from rasm.physics.shapes import MeshField
from rasm.records.faults import accumulated, keyed, Outcome
from rasm.records.files import atomic_write, make_folder
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.progress import continued
from rasm.solvers.simulations import Frame, Solver, SolverLibrary
from rasm.solvers.timelines import SolverSettings, Timeline

# --- [VALUES] ---------------------------------------------------------------------------

_FLUID: Final = "fluid"
_HISTORY: Final = 1 << 30
_THICKEST: Final = 1.0e4
_UNSEEN: Final = 1.0e-3
_WARMED: Final = 0.5
_BURNING: Final = 1.0e-5
_STILL: Final = 1.0e-3

# --- [TYPES] ----------------------------------------------------------------------------


class _Plan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Frames of a recording: the folder they go to, what each step was solved from, and those no earlier folder holds."""

    recording: Recording
    folder: Path
    marks: tuple[str, ...]
    missing: Mapping[Path, int]


@dataclass(slots=True, eq=False)
class FluidSolver:
    """A box solved on this Mac, which goes on from the first step that changed since the last time. One thread uses it at a time."""

    _timeline: Timeline | None = field(default=None, init=False)

    def frames(self, recording: Recording, folder: Path, /, *earlier: Path, remember: Callable[[Path], None] | None = None) -> Generator[float, None, Outcome[Path]]:
        """Solves the frames of a recording into a folder of their own, and takes over those an earlier one holds.

        Blender keeps what it read at a path for as long as it runs, so frames that changed need another path. The folder is named by what its last frame was solved from, and by which steps are frames.

        Args:
            recording: Everything the solver needs of the scene.
            folder: Folder the one of these frames is made in, beside those of earlier solves.
            remember: Records a folder before its first write so that a cancelled solve can be reclaimed.
            *earlier: Folders of frames elsewhere that may hold some of these, as those of the file this one is a copy of.

        Returns:
            Folder of the frames, which are `0001.vdb` and so on, or a fault for a machine without Metal and for a flow that grew without bound.

        Yields:
            Share of the steps solved.
        """
        opened = _library().bind(lambda library: library.identity.bind(lambda identity: _planned(recording, folder, earlier, identity, remember)).map(lambda plan: (library, plan)))
        return (yield from continued(opened, lambda pair: self._solved(*pair) if pair[1].missing else _finished(pair[1].folder)))

    def _solved(self, library: SolverLibrary, plan: _Plan, /) -> Generator[float, None, Outcome[Path]]:
        """Solves what is missing in the order of its time, a step of the lead at a time in a box that never ran."""
        recording = plan.recording
        timeline = self._timed(library, recording)
        if isinstance(timeline, Error):
            return timeline
        held, count = timeline.ok, len(recording.moments)
        for index in range(0 if held.solvers else min(plan.missing.values())):
            reached = held.at(index * recording.step)
            if isinstance(reached, Error):
                return reached
            yield index / count
        for path, index in plan.missing.items():
            stored = held.at(index * recording.step).bind(partial(_stored, held.solvers, recording, path, plan.marks[index]))
            if isinstance(stored, Error):
                return stored
            yield (index + 1) / count
        return Ok(plan.folder)

    def _timed(self, library: SolverLibrary, recording: Recording, /) -> Outcome[Timeline]:
        """Hands the recording to the simulation of before, or starts one where the length of a step is another."""
        last = len(recording.moments) - 1

        def driven(time: float) -> Mapping[str, object]:
            return {"scene": _renewed(recording.moments[min(round(time / recording.step), last)])}

        settings = {_FLUID: SolverSettings(kind=_FLUID, made=recording.made, driven=driven)}
        held = self._timeline
        if held is not None and held.frame == recording.step:
            return held.edit(settings).map(lambda _: held)
        self._timeline = started = Timeline(library=library, frame=recording.step, history=_HISTORY, settings=settings)
        return Ok(started)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _library() -> Outcome[SolverLibrary]:
    """Opens the native library once for the session, as it compiles its pipelines on first use."""
    return Queue.shared().bind(SolverLibrary.open)


# --- [FRAMES]


def _planned(recording: Recording, folder: Path, earlier: tuple[Path, ...], identity: ContentHash, remember: Callable[[Path], None] | None, /) -> Outcome[_Plan]:
    """States what each frame is solved from, which is all that came before it, and links those an earlier folder holds."""
    first = content_hash(Recording, identity, msgspec.structs.astuple(recording.box), recording.made, recording.step, recording.quantities)
    marks = tuple(mark.hex() for mark in accumulate(map(_marked, recording.moments), partial(content_hash, Recording), initial=first))[1:]
    target = folder / content_hash(Recording, marks[-1], recording.first, recording.stride).hex()
    names = {f"{number:04}.vdb": index for number, index in enumerate(recording.frames, 1)}
    needed = {marks[index] for index in names.values()}
    held = dict[str, Path]()
    for prior in dict.fromkeys((*earlier, target, *folder.glob("*/"))):
        if not needed and prior != target:
            break
        files = prior.glob("*.vdb") if prior in {target, *earlier} else (prior / name for name, index in names.items() if marks[index] in needed)
        available = {mark: file for file in files for mark in grid_mark(file).to_list() if mark in needed or prior == target}
        if prior in earlier and prior.parent == folder and len(available) == len(names) and all(available.get(marks[index]) == prior / name for name, index in names.items()):
            target, held = prior, available
            break
        if prior == target and prior in earlier:
            target = folder / uuid4().hex
        held.update(available)
        needed.difference_update(available)
    if remember is not None:
        remember(target)
    frames = {target / name: index for name, index in names.items()}
    taken = make_folder(target).bind(lambda _: accumulated(_linked(held[mark], path) for path, index in frames.items() if (mark := marks[index]) in held and held[mark] != path))
    return taken.map(lambda _: _Plan(recording=recording, folder=target, marks=marks, missing={path: index for path, index in frames.items() if marks[index] not in held}))


def _finished(folder: Path, /) -> Generator[float, None, Outcome[Path]]:
    yield 1.0
    return Ok(folder)


def _linked(source: Path, target: Path, /) -> Outcome[Path]:
    """Gives a frame a second name, or copies it on a drive without them."""

    def staged(stage: Path) -> Outcome[Path]:
        try:
            stage.hardlink_to(source)
        except OSError:
            shutil.copyfile(source, stage)
        return Ok(stage)

    return atomic_write(target, staged)


def _stored(solvers: Mapping[str, Solver], recording: Recording, path: Path, mark: str, frame: Frame, /) -> Outcome[Path]:
    """Writes what the box holds at one time, without the cells whose smoke nobody could see."""
    box, solver = recording.box, solvers[_FLUID]
    unit, across = numpy.asarray(box.unit), float(numpy.linalg.norm(box.size))

    def grid(name: str, values: NDArray[numpy.float32]) -> Grid:
        match name:
            case "smoke":
                return Grid(values=values, tolerance=_UNSEEN / (_THICKEST * across))
            case "temperature":
                return Grid(values=values, outside=recording.air, tolerance=_WARMED)
            case "burning":
                return Grid(values=values, tolerance=_BURNING)
            case "color":
                return Grid(values=numpy.where(values.any(axis=-1, keepdims=True), values, numpy.float32(1.0)), outside=1.0)
            case _:
                return Grid(values=(values / unit).astype(numpy.float32), tolerance=_STILL)

    read = keyed((name, frame.field(solver, name).map(lambda volume: volume.read())) for name in recording.quantities)
    grids = read.map(lambda held: {GRIDS[name]: grid(name, values) for name, values in held.items()})
    return grids.bind(lambda held: write_grids(path, held, numpy.asarray(box.origin) / unit, numpy.asarray(box.size) / unit, mark))


# --- [SCENES]


def _marked(value: object, /) -> object:
    """States a scene by what decides it, a mesh by the hash of its triangles."""
    match value:
        case MeshField(mark=mark):
            return mark
        case Mapping():
            return {str(name): _marked(held) for name, held in value.items()}
        case tuple():
            return tuple(map(_marked, value))
        case _:
            return value


def _renewed(value: object, /) -> object:
    """Copies a scene, so that what is measured of its meshes goes once the solver has taken it."""
    match value:
        case MeshField():
            return msgspec.structs.replace(value)
        case Mapping():
            return {str(name): _renewed(held) for name, held in value.items()}
        case tuple():
            return tuple(map(_renewed, value))
        case _:
            return value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FluidSolver"]
