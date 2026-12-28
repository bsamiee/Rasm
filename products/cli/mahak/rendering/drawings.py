"""Surfaces ready to draw: what forms one or the maps that hold it, what a worker draws of it and what the renderer found."""

from collections.abc import Iterable, Mapping
import copy
from functools import cache
from itertools import chain, starmap
from pathlib import Path
import sys
from typing import ClassVar, Final, override, Self

from expression import Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Provenance
from rasm.mahak.views.frames import Factor, Frame
from rasm.mahak.views.shots import Channel
from rasm.mahak.views.regions import SurfaceRegion
from rasm.records.faults import completed, keyed, Outcome
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.programs import Program
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import Area, TextureSet

if sys.platform != "win32":
    import resource

# --- [VALUES] ---------------------------------------------------------------------------

LIBRARY: Final = "materials"

# --- [TYPES] ----------------------------------------------------------------------------

type Files = Mapping[str, bytes | Path]

# --- [WORK]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """One window a worker draws, each picture into the file its frame names as its `source`, of the surface its request forms, or of `maps` by the meters they span across, down and from their lowest height to their highest."""

    window: SurfaceRegion
    maps: tuple[float, float, float] | None = None

    def files(self, maps: Iterable[Path] = (), /) -> Files:
        """The files a worker reads it from."""
        return {"job.json": msgspec.json.encode(self), **{f"maps/{file.name}": file for file in maps}}

    @classmethod
    def read(cls, folder: Path, /) -> tuple[Self, tuple[Path, ...]]:
        """Reads it back, with its maps."""
        return msgspec.json.decode((folder / "job.json").read_bytes(), type=cls), tuple(folder.glob("maps/*"))


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a renderer found while it drew a window.

    - `pictures`, `samples`: Columns and rows of each picture by its name, and the mean of samples a pixel of it took
    - `refused`, `faults`: Why nothing was drawn, and why what was drawn is void
    - `motion`: What moves as the camera does, in shares of the mean color and in Oklab lightness
    - `seconds`: Time that forming the surface, building the scene and drawing took
    - `memory`: Most gigabytes held by the end of each of them, nothing on Windows
    """

    pictures: Mapping[str, tuple[int, int]] = {}
    samples: Mapping[str, float] = {}
    refused: str = ""
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}
    seconds: Mapping[str, float] = {}
    memory: Mapping[str, float] = {}


# --- [SURFACES]


class Drawing(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a worker forms from `files` at any place and pitch, a `build.sh` among them run first.

    - `name`: Identifies all its pixels follow from
    - `bounds`: Meters it spans, none for a surface without an end
    - `texel`: Meters between the texels of its least detailed map, zero for one formed at any scale
    - `estimated`: What is only guessed of it
    """

    name: str
    provenance: Provenance
    files: Files = {}
    bounds: tuple[float, float] | None = None
    texel: float = 0.0
    estimated: frozenset[Factor] = frozenset()

    def framed(self, _window: SurfaceRegion, frame: Frame, size: tuple[int, int], /) -> Frame:
        """States a drawn picture by the columns and rows it has."""
        return copy.replace(frame, columns=size[0], rows=size[1], estimated=self.estimated)


class Mapped(Drawing, frozen=True, kw_only=True):
    """A surface that maps hold, `relief` the meters the full range of their heights stands for."""

    plots: ClassVar[tuple[tuple[Channel, str], ...]] = (Channel.COLOR, "base_color"), (Channel.ROUGHNESS, "specular_roughness"), (Channel.HEIGHT, "height")
    textures: TextureSet
    relief: float = 0.0

    def described(self, _medium: Medium, /) -> str:
        """The maps, the meters they span and the files left over."""
        named = ", ".join(file.suffix.replace("_", " ") for file in self.textures.files.values())
        unread = ", ".join(file.name for file in self.textures.unmatched)
        return ", ".join(filter(None, (f"maps of {named}", self.provenance.settings["width"], unread and f"unused files: {unread}")))

    def shown(self, _subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """Shows the set as one surface."""
        return Ok({"": self})

    @property
    def absent(self) -> frozenset[Channel]:
        """Maps the set cannot show on their own, including heights without a scale."""
        return frozenset(channel for channel, name in self.plots if (channel is Channel.HEIGHT and self.relief == 0.0) or not any(file.holds(name) for file in self.textures.files.values()))

    def cut(self, windows: Mapping[Path, SurfaceRegion], scratch: Path, /) -> Outcome[Mapping[Path, Files]]:
        """Cuts the area of each window out of every map, as fine as the window shows them and none enlarged."""

        def texels(window: SurfaceRegion, /) -> int:
            """Counts those of the window along the longer side of the maps, which a repeating set covers a part of."""
            return max(1, round(max(self.textures.covered(_area(window)) or window.size) / window.pitch))

        def parted(count: int, held: tuple[Path, ...], /) -> Outcome[tuple[tuple[Path, Files], ...]]:
            sets = self.textures.cut({scratch / folder.name: _area(windows[folder]) for folder in held}, texels=count)

            def beside(folder: Path, part: TextureSet, /) -> tuple[Path, Files]:
                return folder, Job(window=windows[folder], maps=(*(part.size or windows[folder].size), self.relief)).files(part.files)

            return sets.map(lambda parts: tuple(map(beside, held, parts)))

        sized = grouped((texels(window), folder) for folder, window in windows.items())
        return completed(starmap(parted, sized.items())).map(lambda groups: dict(chain.from_iterable(groups)))

    @override
    def framed(self, window: SurfaceRegion, frame: Frame, size: tuple[int, int], /) -> Frame:
        """States too where on the maps the picture lies and how many of their texels it holds."""
        drawn, held, (wide, high) = super().framed(window, frame, size), self.textures.window(_area(window)), self.textures.native
        across, down = self.textures.size or window.size
        sampled = round(min(size) * min(1.0, window.pitch / (self.texel or window.pitch)))
        width = frame.width * held.width * across / wide / min(window.size[0], across)
        placed = {} if frame.origin is None else {"origin": (held.left * across / wide, held.top * down / high), "width": width}
        return msgspec.structs.replace(drawn, sampled=sampled, **placed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def most_held(*, children: bool = False) -> float:
    """Most gigabytes this process has held, or the largest of those it started. Windows tells neither."""
    if sys.platform == "win32":
        return 0.0
    used = resource.getrusage(resource.RUSAGE_CHILDREN if children else resource.RUSAGE_SELF)
    return used.ru_maxrss * (1 if sys.platform == "darwin" else 1024) / 1e9


@cache
def packed(library: MaterialLibrary, /) -> Outcome[tuple[str, Mapping[str, Path]]]:
    """Finds the files another machine opens a library by, each under the name `LIBRARY` gives it there.

    The library of meshes, which measures an object, lies beside it or, where both were built, in a folder of its own name.

    Returns:
        What their content names all of them, and the files, or the fault of one that is missing.
    """
    binary, *shaders = library.native.files
    base, meshes = binary.stem.removeprefix("lib"), "rasm-meshes"
    measuring = next((folder for folder in (binary.parent, binary.parent.with_name(meshes)) if (folder / f"{meshes}.json").is_file()), binary.parent)
    files = {
        **{file.name.replace(base, LIBRARY): file for file in (binary, *shaders, binary.with_name(f"{base}.json"))},
        **{name: measuring / name for name in (binary.name.replace(base, meshes), f"{meshes}.json")},
    }
    return keyed((name, file_hash(file)) for name, file in files.items()).map(lambda held: (content_hash(MaterialLibrary, held).hex(), files))


def opened(folder: Path, /) -> Outcome[Program | SurfaceLibrary]:
    """Opens the design with the library that read it, or the surface a press built."""
    if (folder / "surface.so").is_file():
        return SurfaceLibrary.open(folder)
    return MaterialLibrary.open(path=folder / LIBRARY).bind(lambda library: Design.read(library, folder / "design.json")).bind(Design.program)


def jobs(drawing: Drawing, windows: Mapping[Path, SurfaceRegion], scratch: Path, /) -> Outcome[Mapping[Path, Files]]:
    """States the files a worker draws each window from, by the folder the window is for."""
    match drawing:
        case Mapped():
            return drawing.cut(windows, scratch)
        case _:
            return Ok({folder: Job(window=window).files() for folder, window in windows.items()})


def _area(window: SurfaceRegion, /) -> Area:
    return Area(*window.origin, *window.size)
