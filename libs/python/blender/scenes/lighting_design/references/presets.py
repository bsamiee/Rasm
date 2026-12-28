"""Gels, setups and distributions by name, the document every host reads them from, and setups a person saved."""

from bisect import bisect
from collections.abc import Mapping
from enum import auto, StrEnum
from importlib.resources import files
from itertools import accumulate
from pathlib import Path
import re
from types import MappingProxyType
from typing import Annotated, Any, Final, get_args

from expression.extra.result import catch
import msgspec

from rasm.lighting_design.references.setups import Blinds, Dapples, drawn_words, Gel, Highlight, ReferenceLighting, Rim
from rasm.records.faults import converted_value, Fault, Outcome, Reason
from rasm.records.fields import Finite, NonNegative, Unit
from rasm.records.files import atomic_write, read_bytes
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

type Range = tuple[Finite, Finite]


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

        def lamp(area: HighlightArea, place: int) -> Highlight:
            return Highlight(
                center=(within(area.across, place), within(area.up, place + 1)),
                sharpness=within(self.sharpness, place + 2),
                intensity=within(self.intensity, place + 3),
                gel=chosen(area.gels, place + 4),
            )

        shares = tuple(accumulate(row.share for row in self.sets))
        areas = self.sets[min(bisect(shares, unit(0) * shares[-1]), len(shares) - 1)].areas
        return ReferenceLighting(
            tint=chosen(self.tints, 1),
            level=within(self.level, 2),
            gradient=(within(self.gradient, 3), within(self.gradient, 4)),
            rim=msgspec.structs.replace(usual(Rim), amount=within(self.rim, 6)) if unit(5) < self.rim_chance else None,
            vignette=within(self.vignette, 8) if unit(7) < self.vignette_chance else 0.0,
            blinds=chosen(self.blinds, 10) if unit(9) < self.blinds_chance else None,
            dapples=msgspec.structs.replace(chosen(self.dapples, 12), seed=seed) if unit(11) < self.dapples_chance else None,
            highlights=tuple(lamp(self.areas[area - 1], 16 + 8 * index) for index, area in enumerate(areas)),
        )


class ReferenceFamily(StrEnum):
    """Lighting reference family."""

    STUDIO = auto()
    SKY = auto()
    PORTRAIT = auto()
    CINEMATIC = auto()
    ENVIRONMENT = auto()


# --- [OPERATIONS] -----------------------------------------------------------------------


def record(kind: type[msgspec.Struct], /) -> str:
    """Returns the native record a class mirrors."""
    return f"imaging_{re.sub(r'(?<=[a-z])(?=[A-Z])', '_', kind.__name__).lower()}"


def named_looks[T: msgspec.Struct](kind: type[T], /) -> dict[str, T]:
    """Returns the stock looks of a class by title, the first the usual one."""
    return {str(look.get("title", label(name))): msgspec.convert(_whole(kind, look), kind) for name, look in LOOKS[record(kind)].items()}


def usual[T: msgspec.Struct](kind: type[T], /) -> T:
    """Returns the first stock look of a class."""
    return next(iter(named_looks(kind).values()))


def read_look[T: msgspec.Struct](kind: type[T], look: object, /) -> Outcome[T]:
    """Reads a look a person or another host wrote, `ABSENT` fault for the name of an unknown one and `INVALID` for anything else no host knows."""
    return (
        catch(_whole, exception=KeyError)(kind, look)
        .map_error(lambda error: Fault.of(Reason.ABSENT, record(kind), member=error.args[0]))
        .bind(lambda whole: converted_value(kind, record(kind), whole))
    )


def _whole(kind: type[msgspec.Struct], look: object, /) -> dict[str, object]:
    """Lays a look over the one it stands on, each part in full. A name alone stands for the look of that name."""
    own = {str(key): value for key, value in look.items()} if isinstance(look, Mapping) else {"base": look}
    parts = {field.encode_name: _part(field.type) for field in msgspec.structs.fields(kind)}

    def filled(part: type[msgspec.Struct] | None, value: object) -> object:
        match part, value:
            case (None, _) | (_, None):
                return value
            case held, list():
                return [_whole(held, entry) for entry in value]
            case held, _:
                return _whole(held, value)

    under = _whole(kind, LOOKS[record(kind)][str(own["base"])]) if "base" in own else {}
    return under | {key: filled(parts.get(key), value) for key, value in own.items() if key not in _ABOUT}


def _part(form: Any, /) -> type[msgspec.Struct] | None:
    return form if isinstance(form, type) and issubclass(form, msgspec.Struct) else next((found for held in get_args(form) if (found := _part(held)) is not None), None)


def read_setup(path: Path, /) -> Outcome[tuple[str, ReferenceLighting]]:
    """Reads a saved setup with its name, from a file that holds the setup alone and is named for it, or one that holds `Name` beside the setup in `Value`."""

    def named(saved: object) -> Outcome[tuple[str, ReferenceLighting]]:
        match saved:
            case {"Name": str(name), "Value": look}:
                return read_look(ReferenceLighting, look).map(lambda lighting: (name, lighting))
            case _:
                return read_look(ReferenceLighting, saved).map(lambda lighting: (path.stem, lighting))

    return read_bytes(path).bind(lambda data: catch(msgspec.json.decode, exception=msgspec.DecodeError)(data).map_error(lambda error: Fault.of(Reason.UNREADABLE, path, error))).bind(named)


def write_setup(path: Path, lighting: ReferenceLighting, /) -> Outcome[Path]:
    """Writes a setup every host opens, under the name of its file."""
    return atomic_write(path, msgspec.json.format(msgspec.json.encode(lighting), indent=4))


# --- [VALUES] ---------------------------------------------------------------------------

LOOKS: Final = msgspec.json.decode(files().joinpath("reference_lighting.json").read_bytes(), type=dict[str, dict[str, dict[str, object]]])
_ABOUT: Final = frozenset({"base", "family", "name", "source", "synonyms", "title"})

GELS: Final[Mapping[str, Gel]] = MappingProxyType(named_looks(Gel))
REFERENCES: Final[Mapping[str, tuple[ReferenceFamily, ReferenceLighting]]] = MappingProxyType({
    title: (msgspec.convert(look["family"], ReferenceFamily), lighting)
    for (title, lighting), look in zip(named_looks(ReferenceLighting).items(), LOOKS[record(ReferenceLighting)].values(), strict=True)
})
DISTRIBUTIONS: Final[Mapping[str, ReferenceDistribution]] = MappingProxyType(named_looks(ReferenceDistribution))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DISTRIBUTIONS", "GELS", "REFERENCES", "HighlightArea", "HighlightSet", "ReferenceDistribution", "read_setup", "write_setup"]
