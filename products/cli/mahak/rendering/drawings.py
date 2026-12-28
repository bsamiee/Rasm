"""Surfaces ready to draw: what forms one or the maps that hold it, what a worker draws of it and what the renderer found."""

from collections.abc import Mapping, Sequence
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import Final

from expression import Ok
import msgspec

from rasm.mahak.subjects.captures import Provenance
from rasm.mahak.subjects.surfaces import Maps
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.shots import Scale
from rasm.mahak.views.windows import Window
from rasm.records.faults import accumulated, completed, Outcome
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped
from rasm.textures.materials.texture_sets import Area, HeightRange, TextureSet

# --- [VALUES] ---------------------------------------------------------------------------

TRUSTED: Final = 0.5

# --- [TYPES] ----------------------------------------------------------------------------


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """One window a worker draws, of the surface formed by the files beside it, or of the maps beside it by the meters they cover from its corner and those the full range of their heights stands for."""

    window: Window
    covered: tuple[float, float] | None = None
    relief: float = 0.0


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a renderer found while it drew a window.

    `refused` says why nothing was drawn and `faults` why what was drawn is void. `motion` is what moves as the
    camera does, in shares of the mean color and in Oklab lightness. `whites` is the linear Rec.709 a white card in
    the plane reads in the light of each picture.
    """

    refused: tuple[str, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    whites: Mapping[str, tuple[float, float, float]] = {}
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}


class Drawing(msgspec.Struct, frozen=True, kw_only=True):
    """A surface with a physical extent, whatever formed it: files a worker forms it from, a `build.sh` among them run first, or the maps that hold it.

    `name` identifies all its pixels follow from. `bounds` are the meters it spans, none for a surface without an
    end. `relief` is the meters the full range of its height map stands for and `scale` how the size of its textures is known.
    """

    name: str
    provenance: Provenance
    files: Mapping[str, bytes | Path] = {}
    bounds: tuple[float, float] | None = None
    textures: TextureSet | None = None
    relief: float = 0.0
    scale: Scale = Scale.STATED

    @property
    def texel(self) -> float:
        """Meters between the texels of its least detailed map, zero for a surface formed at any scale."""
        return 0.0 if self.textures is None else self.textures.texel or 0.0

    def jobs(self, windows: Sequence[Window], scratch: Path, /) -> Outcome[tuple[tuple[Job, Mapping[str, Path]], ...]]:
        """States what a worker needs to draw each window, cutting its area out of every map without enlarging any."""
        match self.textures:
            case None:
                return Ok(tuple((Job(window=window), {}) for window in windows))
            case textures:
                pass

        def shown(window: Window, /) -> int:
            """Texels of the window along the longer side of the maps, which a repeating set covers a part of."""
            return max(1, round(max(textures.covered(_area(window)) or window.across) / window.pitch))

        def cut(texels: int, held: tuple[tuple[int, Window], ...], /) -> Outcome[tuple[tuple[int, tuple[Job, Mapping[str, Path]]], ...]]:
            return textures.cut({scratch / str(at): _area(window) for at, window in held}, texels=texels).map(
                lambda sets: tuple(
                    (at, (Job(window=window, covered=part.size, relief=self.relief), {f"maps/{file.name}": file for file in part.files.values()}))
                    for (at, window), part in zip(held, sets, strict=True)
                )
            )

        sized = grouped((shown(window), (at, window)) for at, window in enumerate(windows))
        return completed(starmap(cut, sized.items())).map(lambda groups: tuple(job for _, job in sorted((row for group in groups for row in group), key=lambda row: row[0])))

    def shown(self, window: Window, frame: Frame, size: tuple[int, int], white: tuple[float, float, float] | None, /) -> Frame:
        """States a drawn picture by its real size, where on the maps it lies, how many of their texels it holds and the exposure it was taken at."""
        columns, rows = size
        drawn = msgspec.structs.replace(frame, columns=columns, rows=rows, white=white or frame.white, scale=frame.scale if self.textures is None else self.scale)
        match self.textures:
            case TextureSet(size=(across, down), native=(wide, high), texel=float(texel)) as textures:
                held = textures.window(_area(window))
                sharp = msgspec.structs.replace(drawn, sampled=round(min(columns, rows) * min(1.0, window.pitch / texel)))
                width = (frame.width or window.across[0]) * held.width * across / wide / min(window.across[0], across)
                return sharp if frame.origin is None else msgspec.structs.replace(sharp, origin=(held.left * across / wide, held.top * down / high), width=width)
            case _:
                return drawn


# --- [OPERATIONS] -----------------------------------------------------------------------


def _area(window: Window, /) -> Area:
    return Area(*window.origin, *window.across)


def mapped(maps: Maps, /) -> Outcome[Drawing]:
    """Measures a map set, one without a stated size taken as a meter across. Heights its normal map contradicts stand for nothing."""
    columns, rows = maps.textures.native
    textures = maps.textures if maps.textures.size is not None else msgspec.structs.replace(maps.textures, size=(1.0, rows / columns))

    def drawing(found: HeightRange, hashes: tuple[bytes, ...], /) -> Drawing:
        relief = (found.depth if maps.relief is None else maps.relief) if found.agreement is None or found.agreement >= TRUSTED else 0.0
        return Drawing(
            name=content_hash(Drawing, textures.size, relief, tuple(zip((file.name for file in maps.files), hashes, strict=True))).hex(),
            provenance=maps.provenance,
            bounds=textures.size,
            textures=textures,
            relief=relief,
            scale=Scale.STATED if maps.textures.size is not None else Scale.ASSUMED,
        )

    return textures.relief().bind(lambda found: accumulated(map(file_hash, maps.files)).map(partial(drawing, found)))
