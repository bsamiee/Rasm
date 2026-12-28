"""Light of a scene as a picture without a subject, in the form every host saves: setups, the ranges a seed draws them from, and the stock ones by name."""

from bisect import bisect
from collections.abc import Callable, Mapping
from functools import partial
from importlib.resources import files
from itertools import accumulate
import math
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Any, Final, Literal

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import converted_value, Fault, Outcome, Reason
from rasm.records.fields import Finite, NonNegative, Unit
from rasm.records.files import atomic_write, read_bytes
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

type Range = tuple[Finite, Finite]
type ReferenceFamily = Literal["studio", "sky", "portrait", "cinematic", "environment"]

# --- [SETUPS]


class Gel(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Color a lamp takes from the gel before it, in linear Rec.709."""

    color: Rgb


class Highlight(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Glow of one lamp, its center from -1 at the left and lower edges of the frame to 1 at the right and upper."""

    center: tuple[Finite, Finite]
    sharpness: NonNegative
    intensity: NonNegative
    gel: Gel


class Rim(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Glow that rises toward the edges from a distance to the middle, 1 at the nearest edge."""

    amount: NonNegative
    radius: Annotated[float, msgspec.Meta(ge=0.0, le=1.5)]
    falloff: NonNegative
    gel: Gel


class Blinds(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Shadows of the slats of a blind, with the light left behind a slat."""

    slats: NonNegative
    shade: Unit


class Dapples(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Spots of light through leaves or off water, each spread what the last spot has over the first."""

    count: Annotated[int, msgspec.Meta(ge=0, le=256)]
    seed: Annotated[int, msgspec.Meta(ge=0, lt=2**32)]
    sharpness: NonNegative
    sharpness_spread: NonNegative
    intensity: NonNegative
    intensity_spread: NonNegative


class ReferenceLighting(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Even light, its slope and vignette, and the lamps, rim, blinds and dapples over them."""

    tint: Gel
    level: NonNegative = 0.0
    gradient: tuple[Finite, Finite] = (0.0, 0.0)
    vignette: Unit = 0.0
    rim: Rim | None = None
    blinds: Blinds | None = None
    dapples: Dapples | None = None
    highlights: tuple[Highlight, ...] = ()

    def plane(self, size: int, *, height: int | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Samples unclipped RGB at pixel centers, rows from the top, with a square extent by default."""
        rows = size if height is None else height
        return self.sample(((numpy.arange(size) + 0.5) / size)[None, :], ((rows - numpy.arange(rows) - 0.5) / rows)[:, None])

    def sample(self, u: NDArray[numpy.float64], v: NDArray[numpy.float64], /) -> Outcome[NDArray[numpy.float32]]:
        """Samples RGB at broadcastable normalized coordinates, with origin at the lower left."""
        xs, ys = 2.0 * u - 1.0, 2.0 * v - 1.0

        @numpy.errstate(over="ignore", under="ignore")
        def glow(x: float, y: float, sharpness: float) -> NDArray[numpy.float64]:
            return numpy.asarray(numpy.exp(-numpy.square((xs - x) * math.sqrt(sharpness))) * numpy.exp(-numpy.square((ys - y) * math.sqrt(sharpness))))

        def dappled(spots: Dapples) -> NDArray[numpy.float64]:
            drawn = (drawn_words(spots.seed, 4 * spots.count) >> 8).reshape(-1, 4) * 2.0**-24
            shone = (
                (spots.intensity + intensity * spots.intensity_spread) * glow(2.0 * x - 1.0, 2.0 * y - 1.0, spots.sharpness + sharpness * spots.sharpness_spread)
                for x, y, sharpness, intensity in drawn
            )
            return sum(shone, start=numpy.zeros(numpy.broadcast_shapes(xs.shape, ys.shape)))

        def shaded(light: NDArray[numpy.float64], blinds: Blinds) -> NDArray[numpy.float64]:
            period = numpy.remainder(blinds.slats * ys, 2.0)
            return numpy.asarray(light * (blinds.shade + (1.0 - blinds.shade) * ((period > 0.0) & (period < 1.0)))[..., None])

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def formed() -> NDArray[numpy.float32]:
            reach, rim = numpy.hypot(xs, ys), self.rim
            even = self.level + numpy.maximum((self.gradient[0] * (xs + 1.0) + self.gradient[1] * (ys + 1.0)) / 2.0, 0.0) + (0.0 if self.dapples is None else dappled(self.dapples))
            lit = sum((glow(*lamp.center, lamp.sharpness)[..., None] * lamp.intensity * lamp.gel.color for lamp in self.highlights), start=even[..., None] * self.tint.color)
            light = shaded(lit, self.blinds) if self.blinds is not None and self.blinds.slats else lit
            edge = 0.0 if rim is None else (rim.amount * numpy.where(reach > rim.radius, numpy.maximum(reach - rim.radius, 0.0) ** rim.falloff, 0.0))[..., None] * rim.gel.color
            return numpy.ascontiguousarray((light + edge) * (1.0 - self.vignette * numpy.minimum(numpy.square(reach), 1.0))[..., None], dtype=numpy.float32)

        return formed().map_error(partial(Fault.of, Reason.OUTSIDE, self, member="light float32 holds"))


# --- [DISTRIBUTIONS]


class HighlightArea(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Part of the frame a lamp falls in, from -1 to 1 across and up, its gels as likely as one another."""

    across: Range
    up: Range
    gels: Annotated[tuple[Gel, ...], msgspec.Meta(min_length=1)]


class HighlightSet(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Areas that hold a lamp in one picture, counted from 1, and the chance of this set against the others."""

    share: NonNegative
    areas: tuple[Annotated[int, msgspec.Meta(ge=1)], ...]


class ReferenceDistribution(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Ranges a seed draws a setup from, each a least and a most, and the chance of each part."""

    areas: tuple[HighlightArea, ...]
    sets: Annotated[tuple[HighlightSet, ...], msgspec.Meta(min_length=1)]
    tints: Annotated[tuple[Gel, ...], msgspec.Meta(min_length=1)]
    sharpness: Range
    intensity: Range
    level: Range
    gradient: Range
    rim: Range = (0.0, 0.0)
    vignette: Range = (0.0, 0.0)
    blinds: tuple[Blinds, ...] = ()
    dapples: tuple[Dapples, ...] = ()
    rim_chance: Unit = 0.0
    vignette_chance: Unit = 0.0
    blinds_chance: Unit = 0.0
    dapples_chance: Unit = 0.0

    def drawn(self, seed: int, /) -> ReferenceLighting:
        """Returns the setup of a seed. Each choice has a draw of its own, so a changed range leaves the others as they fell."""
        words = tuple(map(int, drawn_words(seed, 16 + 8 * max(len(row.areas) for row in self.sets))))

        def unit(place: int) -> float:
            return (words[place] >> 8) * 2.0**-24

        def within(limits: Range, place: int) -> float:
            return limits[0] + (limits[1] - limits[0]) * unit(place)

        def chosen[T](items: tuple[T, ...], place: int) -> T:
            return items[words[place] * len(items) >> 32]

        def lamp(area: HighlightArea, at: int) -> Highlight:
            center = within(area.across, at), within(area.up, at + 1)
            return Highlight(center=center, sharpness=within(self.sharpness, at + 2), intensity=within(self.intensity, at + 3), gel=chosen(area.gels, at + 4))

        shares = tuple(accumulate(row.share for row in self.sets))
        areas = self.sets[min(bisect(shares, unit(0) * shares[-1]), len(shares) - 1)].areas
        return ReferenceLighting(
            tint=chosen(self.tints, 1),
            level=within(self.level, 2),
            gradient=(within(self.gradient, 3), within(self.gradient, 4)),
            rim=msgspec.structs.replace(_RIM, amount=within(self.rim, 6)) if unit(5) < self.rim_chance else None,
            vignette=within(self.vignette, 8) if unit(7) < self.vignette_chance else 0.0,
            blinds=chosen(self.blinds, 10) if unit(9) < self.blinds_chance else None,
            dapples=msgspec.structs.replace(chosen(self.dapples, 12), seed=seed) if unit(11) < self.dapples_chance else None,
            highlights=tuple(lamp(self.areas[area - 1], 16 + 8 * index) for index, area in enumerate(areas)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn_words(seed: int, count: int, /) -> NDArray[numpy.uint32]:
    """Returns the first 32-bit words a seed draws, alike in every host that draws a setup."""

    def mixed(word: NDArray[numpy.uint32]) -> NDArray[numpy.uint32]:
        first = (word ^ word >> 16) * numpy.uint32(0x21F0AAAD)
        second = (first ^ first >> 15) * numpy.uint32(0x735A2D97)
        return numpy.asarray(second ^ second >> 15, dtype=numpy.uint32)

    return mixed(mixed(numpy.asarray([seed], dtype=numpy.uint32)) + numpy.arange(count, dtype=numpy.uint32))


# --- [LOOKS]


def named_looks[T](kind: str, made: Callable[[Mapping[str, Any]], T], looks: Mapping[str, Mapping[str, Any]], /) -> dict[str, T]:
    """Returns the stock looks of a native record by title, each made from what it states in full."""
    return {look.get("title", label(name)): made(laid(looks, kind, look)) for name, look in looks[kind].items()}


def laid(looks: Mapping[str, Mapping[str, Any]], kind: str, stated: Any, under: Any = None, /) -> Any:
    """Lays a look of a native record over the one it stands on, each part in full. A name alone stands for the look of that name, and the entries of a list change by theirs."""
    match stated, under:
        case Mapping(), [*entries]:
            return [laid(looks, kind, stated.get(entry["name"], {}), entry) for entry in entries if stated.get(entry["name"], entry) is not None]
        case [*entries], _:
            return [laid(looks, kind, entry) for entry in entries]
        case ((str() | Mapping()), _):
            own = stated if isinstance(stated, Mapping) else {"base": stated}
            held = laid(looks, kind, looks[kind][str(own["base"])]) if "base" in own else under or {}
            changes = {key: value for key, value in own.items() if key not in {"base", "family", "source", "synonyms", "title"}}
            return {**held, **changes, **{key: laid(looks, part, changes[key], held.get(key)) for key, part in _PARTS.items() if key in changes}}
        case _:
            return stated


# --- [FILES]


def read_setup(path: Path, /) -> Outcome[tuple[str, ReferenceLighting]]:
    """Reads a saved setup with its name, from a file that holds the setup alone and is named for it, or one that holds `Name` beside the setup in `Value`."""

    def named(saved: object) -> Outcome[tuple[str, ReferenceLighting]]:
        name, look = (saved["Name"], saved["Value"]) if isinstance(saved, dict) and saved.keys() >= {"Name", "Value"} else (path.stem, saved)
        stated = {key: value for key, value in look.items() if key != "name"} if isinstance(look, dict) else look
        return (
            catch(laid, exception=KeyError)(LOOKS, _LIGHTING, stated)
            .map_error(lambda error: Fault.of(Reason.ABSENT, path, member=error.args[0]))
            .bind(lambda whole: converted_value(tuple[str, ReferenceLighting], path, (name, whole)))
        )

    return read_bytes(path).bind(lambda data: catch(msgspec.json.decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.UNREADABLE, path))).bind(named)


def write_setup(path: Path, lighting: ReferenceLighting, /) -> Outcome[Path]:
    """Writes a setup every host opens, under the name of its file."""
    return atomic_write(path, msgspec.json.format(msgspec.json.encode(lighting), indent=4))


# --- [VALUES] ---------------------------------------------------------------------------

LOOKS: Final = msgspec.json.decode(files().joinpath("reference_lighting.json").read_bytes(), type=dict[str, dict[str, dict[str, Any]]])
_LIGHTING: Final = "imaging_reference_lighting"
_PARTS: Final[Mapping[str, str]] = MappingProxyType(
    {"areas": "imaging_highlight_area", "blinds": "imaging_blinds", "dapples": "imaging_dapples", "highlights": "imaging_highlight", "rim": "imaging_rim"}
    | {"cards": "imaging_studio_card", "lamps": "imaging_studio_lamp", "rig": "imaging_studio_rig", "sky": "imaging_studio_sky"}
    | dict.fromkeys(("gel", "gels", "tint", "tints"), "imaging_gel")
)
"""Record a part of a look is a look of."""
_RIM: Final = next(iter(named_looks("imaging_rim", lambda look: msgspec.convert(look, Rim), LOOKS).values()))

GELS: Final[Mapping[str, Gel]] = MappingProxyType(named_looks("imaging_gel", lambda look: msgspec.convert(look, Gel), LOOKS))
DISTRIBUTIONS: Final[Mapping[str, ReferenceDistribution]] = MappingProxyType(named_looks("imaging_reference_distribution", lambda look: msgspec.convert(look, ReferenceDistribution), LOOKS))
REFERENCES: Final[Mapping[str, tuple[ReferenceFamily, ReferenceLighting]]] = MappingProxyType({
    title: (look["family"], lighting)
    for (title, lighting), look in zip(named_looks(_LIGHTING, lambda look: msgspec.convert(look, ReferenceLighting), LOOKS).items(), LOOKS[_LIGHTING].values(), strict=True)
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DISTRIBUTIONS",
    "GELS",
    "REFERENCES",
    "Blinds",
    "Dapples",
    "Gel",
    "Highlight",
    "HighlightArea",
    "HighlightSet",
    "ReferenceDistribution",
    "ReferenceLighting",
    "Rim",
    "read_setup",
    "write_setup",
]
