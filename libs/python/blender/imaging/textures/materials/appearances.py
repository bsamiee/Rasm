"""How pictures look, in the few numbers a search compares, measured and compared as the looks of a material library are."""

from collections.abc import Iterable, Mapping
import ctypes
from itertools import batched
import math
from pathlib import Path
from typing import Annotated, Final, Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.files.buffers import premultiplied, reduced, rgba, unassociated
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.texture_sets import read_plane

# --- [VALUES] ---------------------------------------------------------------------------

_SHORTER: Final = 256
"""Pixels a picture is averaged down to along its shorter side, as patterns are measured from 4 to 128 pixels across."""

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PICTURES]


class Appearance(msgspec.Struct, frozen=True):
    """How a picture looks, which a tool can keep beside the picture and compare without it.

    - `colors`: Lightness, green to red and blue to yellow in Oklab, then the share of the picture near that color, one color after another by falling share
    - `octaves`: Statistics of the pattern at each size, from the finest up. Empty for colors stated without a picture
    - `finest`: Wavelength of the first size as a share of the width
    - `width`: Meters the picture spans, 0 where nobody knows
    """

    colors: tuple[float, ...]
    octaves: tuple[float, ...] = ()
    finest: float = 1.0
    width: float = 0.0

    @classmethod
    def of(cls, library: MaterialLibrary, picture: Path | Plane, /, *, width: float | None = None) -> Outcome[Self]:
        """Measures a photograph or any other picture.

        Args:
            library: Library whose looks it is compared with, on a machine that can form no material too.
            picture: Image file, or rows of pixels from the top in linear Rec.709. A lane after the color says how far a pixel counts, 0 for one to leave out.
            width: Meters it spans, which lets a search tell a large pattern from a small one.

        Returns:
            Its appearance, or a fault for a file that cannot be read or a picture without a pixel that counts.
        """
        native = library.native

        def averaged(plane: Plane, /) -> Outcome[Plane]:
            if plane.ndim != 3 or not plane.size:
                return Error(Fault.of(Reason.OUTSIDE, "picture", plane.shape, member="rows and columns of colors"))
            rows, columns, lanes = plane.shape
            scale = min(1.0, _SHORTER / min(rows, columns), 3 * _SHORTER / max(rows, columns))
            weighed = premultiplied(rgba(numpy.asarray(plane, numpy.float32), alpha_channel=1 if lanes == 2 else None))
            return reduced(weighed, (0.0, 0.0, columns, rows), (max(1, round(columns * scale)), max(1, round(rows * scale)))).map(unassociated)

        def measured(pixels: Plane, /) -> Outcome[Self]:
            structure, (rows, columns, _) = native.records.types.structure, pixels.shape
            held, texels = structure("Appearance_measurement")(), pixels.ctypes.data_as(ctypes.POINTER(structure("packed_float4")))
            answer = native.call("material_appearance_measure", "picture", texels, columns, rows, 0.0 if width is None else width, held)
            return answer.map(lambda _: cls(_lanes(held.colors, held.color_count), _lanes(held.octaves, held.octave_count), held.finest, held.width))

        return (read_plane(picture, color=True) if isinstance(picture, Path) else Ok(picture)).bind(averaged).bind(measured)

    @classmethod
    def of_colors(cls, colors: Mapping[tuple[float, float, float], float], /) -> Self:
        """States colors in linear Rec.709 without a picture, each with how much of a material it covers beside the others."""
        held = sorted(colors.items(), key=lambda row: row[1], reverse=True)
        lab = xyz_to_oklab(numpy.array([color for color, _ in held], numpy.float64) @ BT709_RGB_TO_XYZ.T)
        shares = numpy.array([share for _, share in held], numpy.float64)
        return cls(tuple(numpy.column_stack((lab, shares / shares.sum())).ravel().tolist()))

    @property
    def palette(self) -> tuple[tuple[float, ...], ...]:
        """Its colors one by one, each with its lightness, green to red, blue to yellow and share."""
        return tuple(batched(self.colors, 4, strict=True))


# --- [DIFFERENCES]


class TextureDifference(msgspec.Struct, frozen=True, kw_only=True):
    """How far the pattern of one picture lies from that of another.

    - `distance`: 0 for the same pattern, 1 for two unrelated materials
    - `coarseness`: Size of the second pattern over the first, `None` unless both widths are known
    - `width`: Meters the first picture spans if its pattern is as large as the second, `None` unless the width of the second alone is known
    - `turn`: Radians that bring the first pattern onto the second
    - `contrast`, `chroma`: Contrast and variation of color of the second over the first
    - `edges`: Difference in how sharp and how one-sided the marks are
    - `direction`: Difference in how the patterns run after the turn
    - `regularity`: Above 0 where the second repeats more evenly
    """

    distance: float
    coarseness: float | None
    width: float | None
    turn: float
    contrast: float
    chroma: float
    edges: float
    direction: float
    regularity: float


class Difference(msgspec.Struct, frozen=True, kw_only=True):
    """How far the look of one picture lies from that of another.

    - `distance`: Color and texture together, 0 for the same look and 1 for two unrelated materials
    - `color`: The same for the colors alone
    - `light`: Light taken to fall on the second picture over that on the first, in stops for long, medium and short waves
    - `pairs`: Colors that went together by falling share, each as its place in the first palette, its place in the second and the share
    - `texture`: `None` where either has no pattern
    """

    distance: float
    color: float
    light: tuple[float, float, float]
    pairs: tuple[tuple[int, int, float], ...]
    texture: TextureDifference | None


class Comparison(msgspec.Struct, frozen=True, kw_only=True):
    """What counts when pictures are compared.

    - `color`, `texture`: Weight of each. Colors stated without a picture are compared by color alone
    - `stops`: Usual difference of exposure between two pictures, 0 to take colors as they stand
    - `tint`: Usual difference of tint between their lamps, 0 for lamps of one color
    - `unmatched`: Share of each picture that may go without a match, as mortar or a window. Left out, half where a single color is asked for and else nothing
    - `upright`: Whether a pattern that runs another way is another pattern
    """

    color: NonNegative = 1.0
    texture: NonNegative = 2.0
    stops: Annotated[float, msgspec.Meta(ge=0.0, le=8.0)] = 1.0
    tint: Unit = 0.15
    unmatched: Annotated[float, msgspec.Meta(ge=0.0, le=0.9)] | None = None
    upright: bool = False

    def differences(self, library: MaterialLibrary, first: Appearance, others: Iterable[Appearance], /) -> Outcome[tuple[Difference, ...]]:
        """Compares a picture with each of the others, in their order."""
        native = library.native
        usual = 0.5 if len(first.palette) == 1 and not first.octaves else 0.0
        stated = {"stops": self.stops, "tint": self.tint, "unmatched": usual if self.unmatched is None else self.unmatched, "turning": 0 if self.upright else 1}
        records = combined(native.records.record("Appearance_comparison", stated), _recorded(library, first), accumulated(_recorded(library, other) for other in others))
        return records.map(lambda settings, one, rows: tuple(self._told(one, row, native.read("material_appearance_compare", one, row, settings)) for row in rows))

    def _told(self, first: ctypes.Structure, second: ctypes.Structure, found: ctypes.Structure, /) -> Difference:
        color, texture = found.color, found.texture
        weight, size = self.texture if first.octave_count else 0.0, 2.0**texture.octaves
        apart = self.color * color.distance + weight * (texture.distance if texture.compared else 1.0)
        shares = numpy.frombuffer(color.matches, numpy.float32)
        return Difference(
            distance=apart / (self.color + weight) if self.color + weight else math.inf,
            color=color.distance,
            light=(color.light.x, color.light.y, color.light.z),
            pairs=tuple((*divmod(at, len(second.colors)), float(shares[at])) for at in numpy.argsort(-shares, kind="stable").tolist() if shares[at] > 0.0),
            texture=TextureDifference(
                distance=texture.distance,
                coarseness=size if first.width and second.width else None,
                width=size if second.width and not first.width else None,
                turn=texture.turn,
                contrast=2.0**texture.contrast,
                chroma=2.0**texture.chroma,
                edges=texture.edges,
                direction=texture.direction,
                regularity=texture.regularity,
            )
            if texture.compared
            else None,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _recorded(library: MaterialLibrary, look: Appearance, /) -> Outcome[ctypes.Structure]:
    """Fills the record a comparison reads, or tells that a look holds more than one takes."""
    held = library.native.records.types.structure("Appearance_measurement")()
    colors, octaves = (numpy.frombuffer(rows, numpy.float32).reshape(len(rows), -1) for rows in (held.colors, held.octaves))
    if len(look.colors) > colors.size or len(look.octaves) > octaves.size:
        return Error(Fault.of(Reason.OUTSIDE, "appearance", len(look.palette), member=f"at most {len(colors)} colors and {len(octaves)} sizes of pattern"))
    colors.flat[: len(look.colors)], octaves.flat[: len(look.octaves)] = look.colors, look.octaves
    held.color_count, held.octave_count = len(look.colors) // colors.shape[1], len(look.octaves) // octaves.shape[1]
    held.finest, held.width = look.finest, look.width
    return Ok(held)


def _lanes(rows: "ctypes.Array[ctypes.Structure]", count: int, /) -> tuple[float, ...]:
    """Numbers of the first records of an array, one record after another."""
    return tuple(numpy.frombuffer(rows, numpy.float32).reshape(len(rows), -1)[:count].ravel().tolist())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Appearance", "Comparison"]
