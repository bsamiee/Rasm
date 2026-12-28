"""Worker job contracts, render reports, drawable surfaces, and library packaging."""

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
from rasm.mahak.views.regions import SurfaceRegion
from rasm.mahak.views.shots import Channel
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

LIBRARY_STEM: Final = "materials"

# --- [TYPES] ----------------------------------------------------------------------------

type FileBundle = Mapping[str, bytes | Path]

# --- [WORK]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """Single surface region dispatched to a worker, with optional map bounds `(width, height, relief)`."""

    region: SurfaceRegion
    maps: tuple[float, float, float] | None = None

    def files(self, maps: Iterable[Path] = (), /) -> FileBundle:
        """Job manifest and optional map files to stage for a worker."""
        return {"job.json": msgspec.json.encode(self), **{f"maps/{file.name}": file for file in maps}}

    @classmethod
    def read(cls, folder: Path, /) -> tuple[Self, tuple[Path, ...]]:
        """Loads `job.json` and any staged map files from `folder`."""
        return msgspec.json.decode((folder / "job.json").read_bytes(), type=cls), tuple(folder.glob("maps/*"))


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Render output metadata, sample counts, timings, peak memory (GB), and validation faults."""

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
    """Drawable procedural, print, or mapped surface packaged for a worker."""

    name: str
    provenance: Provenance
    files: FileBundle = {}
    bounds: tuple[float, float] | None = None
    texel: float = 0.0
    estimated: frozenset[Factor] = frozenset()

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
        """Returns this map set as a single drawable surface."""
        return Ok({"": self})

    @property
    def missing_channels(self) -> frozenset[Channel]:
        """Map channels unavailable for standalone display (including unscaled height)."""
        return frozenset(channel for channel, name in self.plots if (channel is Channel.HEIGHT and self.relief == 0.0) or not any(file.holds(name) for file in self.textures.files.values()))

    def cut_jobs(self, regions: Mapping[Path, SurfaceRegion], scratch: Path, /) -> Outcome[Mapping[Path, FileBundle]]:
        """Crops map files to each region's footprint at native or coarser texel density."""

        def texel_count(region: SurfaceRegion, /) -> int:
            return max(1, round(max(self.textures.covered(_region_area(region)) or region.size) / region.pitch))

        def cut_group(count: int, folders: tuple[Path, ...], /) -> Outcome[tuple[tuple[Path, FileBundle], ...]]:
            sets = self.textures.cut({scratch / folder.name: _region_area(regions[folder]) for folder in folders}, texels=count)

            def bundle(folder: Path, part: TextureSet, /) -> tuple[Path, FileBundle]:
                return folder, Job(region=regions[folder], maps=(*(part.size or regions[folder].size), self.relief)).files(part.files)

            return sets.map(lambda parts: tuple(map(bundle, folders, parts)))

        sized = grouped((texel_count(region), folder) for folder, region in regions.items())
        return completed(starmap(cut_group, sized.items())).map(lambda groups: dict(chain.from_iterable(groups)))

    @override
    def describe_frame(self, region: SurfaceRegion, frame: Frame, size: tuple[int, int], /) -> Frame:
        """Records rendered dimensions, effective texel sampling, and map-space origin on `frame`."""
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


@cache
def pack_library(library: MaterialLibrary, /) -> Outcome[tuple[str, Mapping[str, Path]]]:
    """Collects native material and mesh library files under canonical worker names with their content digest."""
    binary, *shaders = library.native.files
    base, meshes = binary.stem.removeprefix("lib"), "rasm-meshes"
    measuring = next((folder for folder in (binary.parent, binary.parent.with_name(meshes)) if (folder / f"{meshes}.json").is_file()), binary.parent)
    files = {
        **{file.name.replace(base, LIBRARY_STEM): file for file in (binary, *shaders, binary.with_name(f"{base}.json"))},
        **{name: measuring / name for name in (binary.name.replace(base, meshes), f"{meshes}.json")},
    }
    return keyed((name, file_hash(file)) for name, file in files.items()).map(lambda held: (content_hash(MaterialLibrary, held).hex(), files))


def open_surface(folder: Path, /) -> Outcome[Program | SurfaceLibrary]:
    """Opens a compiled print `SurfaceLibrary` or procedural material `Program` in `folder`."""
    if (folder / "surface.so").is_file():
        return SurfaceLibrary.open(folder)
    return MaterialLibrary.open(path=folder / LIBRARY_STEM).bind(lambda library: Design.read(library, folder / "design.json")).bind(Design.program)


def build_jobs(drawing: Drawing, regions: Mapping[Path, SurfaceRegion], scratch: Path, /) -> Outcome[Mapping[Path, FileBundle]]:
    """Builds staged worker file bundles for every surface region in `regions`."""
    match drawing:
        case MapSetDrawing():
            return drawing.cut_jobs(regions, scratch)
        case _:
            return Ok({folder: Job(region=region).files() for folder, region in regions.items()})


def _region_area(region: SurfaceRegion, /) -> Area:
    return Area(*region.origin, *region.size)
