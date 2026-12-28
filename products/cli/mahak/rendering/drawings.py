"""Surfaces ready to draw: what forms one or the maps that hold it, what a worker draws of it and what the renderer found."""

from collections.abc import Iterable, Mapping
import copy
from itertools import chain, starmap
from pathlib import Path
from typing import override, Self

from expression import Ok
import msgspec

from rasm.mahak.subjects.sources import Provenance
from rasm.mahak.views.frames import Factor, Frame
from rasm.mahak.views.windows import Window
from rasm.records.faults import completed, Outcome
from rasm.records.iterables import grouped
from rasm.textures.materials.texture_sets import Area, TextureSet

# --- [TYPES] ----------------------------------------------------------------------------

# --- [WORK]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """One window a worker draws, of the surface the files of its request form, or of the maps beside it by the meters they span across, down and from their lowest height to their highest."""

    window: Window
    maps: tuple[float, float, float] | None = None

    def files(self, maps: Iterable[Path] = (), /) -> Mapping[str, bytes | Path]:
        """The files a worker reads it from, by their names."""
        return {"job.json": msgspec.json.encode(self), **{f"maps/{file.name}": file for file in maps}}

    @classmethod
    def read(cls, folder: Path, /) -> tuple[Self, tuple[Path, ...]]:
        """Reads it back, with its maps."""
        return msgspec.json.decode((folder / "job.json").read_bytes(), type=cls), tuple(folder.glob("maps/*"))


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a renderer found while it drew a window.

    `pictures` are the columns and rows of those it wrote, by their file, and `samples` the mean a pixel of each took.
    `refused` says why nothing was drawn and `faults` why what was drawn is void. `motion` is what moves as the camera
    does, in shares of the mean color and in Oklab lightness. `seconds` are those that forming the surface, building the
    scene and drawing took.
    """

    pictures: Mapping[str, tuple[int, int]] = {}
    refused: tuple[str, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}
    samples: Mapping[str, float] = {}
    seconds: Mapping[str, float] = {}


# --- [SURFACES]


class Drawing(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a worker forms from files at any place and pitch, a `build.sh` among them run first.

    `name` identifies all its pixels follow from. `bounds` are the meters it spans, none for a surface without an end,
    and `estimated` names what is only guessed of it.
    """

    name: str
    provenance: Provenance
    files: Mapping[str, bytes | Path] = {}
    bounds: tuple[float, float] | None = None
    estimated: frozenset[Factor] = frozenset()

    @property
    def texel(self) -> float:
        """Meters between the texels of its least detailed map, zero for a surface formed at any scale."""
        return 0.0

    @property
    def unused(self) -> tuple[Path, ...]:
        """Files beside it that no map was read from."""
        return ()

    def shown(self, _window: Window, frame: Frame, size: tuple[int, int], /) -> Frame:
        """States a drawn picture by the columns and rows it has."""
        return copy.replace(frame, columns=size[0], rows=size[1], estimated=self.estimated)


class Mapped(Drawing, frozen=True, kw_only=True):
    """A surface that maps hold, `relief` the meters the full range of their heights stands for."""

    textures: TextureSet
    relief: float = 0.0

    @property
    @override
    def texel(self) -> float:
        return self.textures.texel or 0.0

    @property
    @override
    def unused(self) -> tuple[Path, ...]:
        return self.textures.unmatched

    def cut(self, windows: Mapping[Path, Window], scratch: Path, /) -> Outcome[Mapping[Path, Mapping[str, bytes | Path]]]:
        """Cuts the area of each window out of every map, as fine as the window shows them and none enlarged."""

        def texels(window: Window, /) -> int:
            """Counts those of the window along the longer side of the maps, which a repeating set covers a part of."""
            return max(1, round(max(self.textures.covered(_area(window)) or window.across) / window.pitch))

        def parted(count: int, held: tuple[Path, ...], /) -> Outcome[dict[Path, Mapping[str, bytes | Path]]]:
            def beside(folder: Path, part: TextureSet, /) -> Mapping[str, bytes | Path]:
                window = windows[folder]
                return Job(window=window, maps=(*(part.size or window.across), self.relief)).files(part.files)

            sets = self.textures.cut({scratch / folder.name: _area(windows[folder]) for folder in held}, texels=count)
            return sets.map(lambda parts: {folder: beside(folder, part) for folder, part in zip(held, parts, strict=True)})

        sized = grouped((texels(window), folder) for folder, window in windows.items())
        return completed(starmap(parted, sized.items())).map(lambda groups: dict(chain.from_iterable(group.items() for group in groups)))

    @override
    def shown(self, window: Window, frame: Frame, size: tuple[int, int], /) -> Frame:
        """States too where on the maps the picture lies and how many of their texels it holds."""
        drawn, held, (wide, high) = super().shown(window, frame, size), self.textures.window(_area(window)), self.textures.native
        across, down = self.textures.size or window.across
        sampled = round(min(size) * min(1.0, window.pitch / (self.texel or window.pitch)))
        width = frame.width * held.width * across / wide / min(window.across[0], across)
        placed = {} if frame.origin is None else {"origin": (held.left * across / wide, held.top * down / high), "width": width}
        return msgspec.structs.replace(drawn, sampled=sampled, **placed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def jobs(drawing: Drawing, windows: Mapping[Path, Window], scratch: Path, /) -> Outcome[Mapping[Path, Mapping[str, bytes | Path]]]:
    """States the files a worker draws each window from, by the folder the window is for."""
    match drawing:
        case Mapped():
            return drawing.cut(windows, scratch)
        case _:
            return Ok({folder: Job(window=window).files() for folder, window in windows.items()})


def _area(window: Window, /) -> Area:
    return Area(*window.origin, *window.across)
