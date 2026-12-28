"""Files exchanged with a drawing worker, one job per surface region."""

from collections.abc import Iterable, Mapping
import copy
from itertools import chain, starmap
from pathlib import Path
import sys
from typing import ClassVar, Final, override, Self

from expression import Ok
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Provenance
from rasm.mahak.views.frames import Factor, Frame
from rasm.mahak.views.regions import SurfaceRegion
from rasm.mahak.views.shots import Channel
from rasm.records.faults import completed, Outcome
from rasm.records.iterables import grouped
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.programs import Program
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import Area, TextureSet

if sys.platform != "win32":
    import resource

# --- [VALUES] ---------------------------------------------------------------------------

LIBRARY_STEM: Final = "materials"

# --- [TYPES] ----------------------------------------------------------------------------

type FileBundle = Mapping[str, bytes | Path]

# --- [WORK]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """Single surface region dispatched to a worker, with optional map bounds `(width, height, relief)`."""

    region: SurfaceRegion
    maps: tuple[float, float, float] | None = None

    def files(self, maps: Iterable[Path] = (), /) -> FileBundle:
        """Texture maps travel under their original names for channel recognition."""
        return {"job.json": msgspec.json.encode(self), **{f"maps/{file.name}": file for file in maps}}

    @classmethod
    def read(cls, folder: Path, /) -> tuple[Self, tuple[Path, ...]]:
        """An empty file list uses the worker's shared surface."""
        return msgspec.json.decode((folder / "job.json").read_bytes(), type=cls), tuple(folder.glob("maps/*"))


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Sample counts are per pixel, elapsed times in seconds and peak resident memory in GB."""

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
    """An unbounded surface can be drawn at any width."""

    name: str
    provenance: Provenance
    files: FileBundle = {}
    bounds: tuple[float, float] | None = None
    texel: float = 0.0
    estimated: frozenset[Factor] = frozenset()

    def jobs(self, regions: Mapping[Path, SurfaceRegion], _scratch: Path, /) -> Outcome[tuple[FileBundle, Mapping[Path, FileBundle]]]:
        """Procedural jobs share the design and carry only the region."""
        return Ok((self.files, {folder: Job(region=region).files() for folder, region in regions.items()}))

    def describe_frame(self, _region: SurfaceRegion, frame: Frame, size: tuple[int, int], /) -> Frame:
        """Records rendered pixel dimensions and uncertainty flags on `frame`."""
        return copy.replace(frame, columns=size[0], rows=size[1], estimated=self.estimated)


class MapSetDrawing(Drawing, frozen=True, kw_only=True):
    """Drawable surface backed by a `TextureSet` and physical height range in meters."""

    plots: ClassVar[tuple[tuple[Channel, str], ...]] = (Channel.COLOR, "base_color"), (Channel.ROUGHNESS, "specular_roughness"), (Channel.HEIGHT, "height")
    textures: TextureSet
    relief: float = 0.0

    def describe(self, _medium: Medium, /) -> str:
        """Summary of map channels, physical span, and unused files."""
        named = ", ".join(file.suffix.replace("_", " ") for file in self.textures.files.values())
        unread = ", ".join(file.name for file in self.textures.unmatched)
        return ", ".join(filter(None, (f"maps of {named}", self.provenance.settings["width"], unread and f"unused files: {unread}")))

    def load(self, _subject: str, /) -> Outcome[Mapping[str, Drawing]]:
        """A map set has one unnamed specimen."""
        return Ok({"": self})

    @property
    def missing_channels(self) -> frozenset[Channel]:
        """Map channels unavailable for standalone display (including unscaled height)."""
        return frozenset(channel for channel, name in self.plots if (channel is Channel.HEIGHT and self.relief == 0.0) or not any(file.holds(name) for file in self.textures.files.values()))

    @override
    def jobs(self, regions: Mapping[Path, SurfaceRegion], scratch: Path, /) -> Outcome[tuple[FileBundle, Mapping[Path, FileBundle]]]:

        def texel_count(region: SurfaceRegion, /) -> int:
            return max(1, round(max(self.textures.covered(_region_area(region)) or region.size) / region.pitch))

        def cut_group(count: int, folders: tuple[Path, ...], /) -> Outcome[tuple[tuple[Path, FileBundle], ...]]:
            sets = self.textures.cut({scratch / folder.name: _region_area(regions[folder]) for folder in folders}, texels=count)

            def bundle(folder: Path, part: TextureSet, /) -> tuple[Path, FileBundle]:
                return folder, Job(region=regions[folder], maps=(*(part.size or regions[folder].size), self.relief)).files(part.files)

            return sets.map(lambda parts: tuple(map(bundle, folders, parts)))

        sized = grouped((texel_count(region), folder) for folder, region in regions.items())
        return completed(starmap(cut_group, sized.items())).map(lambda groups: (self.files, dict(chain.from_iterable(groups))))

    @override
    def describe_frame(self, region: SurfaceRegion, frame: Frame, size: tuple[int, int], /) -> Frame:
        drawn, held, (wide, high) = super().describe_frame(region, frame, size), self.textures.window(_region_area(region)), self.textures.native
        across, down = self.textures.size or region.size
        sampled = round(min(size) * min(1.0, region.pitch / (self.texel or region.pitch)))
        width = frame.width * held.width * across / wide / min(region.size[0], across)
        placed = {} if frame.origin is None else {"origin": (held.left * across / wide, held.top * down / high), "width": width}
        return msgspec.structs.replace(drawn, sampled=sampled, **placed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def peak_memory_gb(*, children: bool = False) -> float:
    """Peak resident set size in gigabytes for this process or its children (0 on Windows)."""
    if sys.platform == "win32":
        return 0.0
    used = resource.getrusage(resource.RUSAGE_CHILDREN if children else resource.RUSAGE_SELF)
    return used.ru_maxrss * (1 if sys.platform == "darwin" else 1024) / 1e9


def open_surface(folder: Path, /) -> Outcome[Program | SurfaceLibrary]:
    """Opens a compiled print `SurfaceLibrary` or procedural material `Program` in `folder`."""
    if (folder / "surface.so").is_file():
        return SurfaceLibrary.open(folder)
    return MaterialLibrary.open(path=folder / LIBRARY_STEM).bind(lambda library: Design.read(library, folder / "design.json")).bind(Design.program)


def _region_area(region: SurfaceRegion, /) -> Area:
    return Area(*region.origin, *region.size)
