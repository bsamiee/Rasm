"""Sets: a folder of maps of one surface as a library ships it, with the kind of each map, the meters it spans and the squares cut from it for a view."""

from collections.abc import Mapping
from enum import StrEnum
from pathlib import Path
from typing import Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.mahak.grading import Channel
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Map(StrEnum):
    """One kind of map a set holds, with the words a file name states it by."""

    BASE = "base", ("basecolor", "albedo", "diffuse", "color")
    ROUGH = "rough", ("rough",)
    GLOSS = "gloss", ("gloss",)
    METAL = "metal", ("metallic", "metalness")
    NORMAL = "normal", ("normal",)
    HEIGHT = "height", ("displacement", "height")

    words: tuple[str, ...]

    def __new__(cls, name: str, words: tuple[str, ...]) -> Self:
        """Builds a kind of map that holds its words."""
        member = str.__new__(cls, name)
        member._value_, member.words = name, words
        return member


class Stated(msgspec.Struct, frozen=True):
    """What a set of maps states of itself in the `source.json` beside them."""

    size_m: tuple[float, float] | None = None
    height_scale_m: float | None = None


class Set(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a folder of maps holds, with the meters it spans and its relief in meters where stated."""

    folder: Path
    span: float | None = None
    relief: float | None = None

    @classmethod
    def of(cls, folder: Path, width: float | None, /) -> Self:
        """Reads a set with what its `source.json` states, `width` standing for a span it leaves out."""
        stated = catch(Path.read_bytes, exception=OSError)(folder / "source.json").map(msgspec.json.Decoder(Stated).decode).default_value(Stated())
        return cls(folder=folder, span=width or (min(stated.size_m) if stated.size_m else None), relief=stated.height_scale_m)

    @property
    def maps(self) -> Mapping[Map, Path]:
        """File of each kind of map the set holds, found by the word its name states."""
        files = sorted(file for file in self.folder.iterdir() if file.is_file() and file.stem.casefold() != "preview")
        found = {kind: next((file for word in kind.words for file in files if word in file.stem.casefold().replace(" ", "").replace("_", "")), None) for kind in Map}
        return {kind: file for kind, file in found.items() if file is not None}


# --- [OPERATIONS] -----------------------------------------------------------------------


def cut(source: Path, target: Path, origin: tuple[float, float], share: float, texels: int, /) -> Outcome[Path]:
    """Cuts the square of a map that starts at `origin` and spans `share` of its width into a file of at most `texels` a side, never enlarged."""
    image = OpenImageIO.ImageBuf(str(source))
    width, height = image.spec().width, image.spec().height
    side = max(8, min(width, height, round(width * share)))
    left, top = (round(place * (extent - side)) for place, extent in zip(origin, (width, height), strict=True))
    part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + side, top, top + side))
    sized = OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, texels, 0, texels)) if side > texels else part
    return Ok(target) if sized.write(str(target)) else Error(Fault.of(Reason.UNWRITABLE, target, sized.geterror() or image.geterror()))


def planes_of(staged: Path, /) -> Mapping[str, NDArray[numpy.float64]]:
    """Reads the linear color, roughness and height of the first patch cut from a set, as far as the set holds them."""

    def plane(kind: Map, /) -> NDArray[numpy.float64] | None:
        file = staged / f"0-{kind}.tif"
        return OpenImageIO.ImageBuf(str(file)).get_pixels(OpenImageIO.DOUBLE) if file.exists() else None

    base, rough, gloss, height = (plane(kind) for kind in (Map.BASE, Map.ROUGH, Map.GLOSS, Map.HEIGHT))
    roughness = rough if rough is not None else None if gloss is None else 1.0 - gloss
    found = {
        Channel.COLOR: None if base is None else srgb_eotf(base[..., :3]),
        Channel.ROUGHNESS: None if roughness is None else roughness[..., 0],
        Channel.HEIGHT: None if height is None else height[..., 0],
    }
    return {channel: held_plane for channel, held_plane in found.items() if held_plane is not None}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Map", "Set", "Stated", "cut", "planes_of"]
