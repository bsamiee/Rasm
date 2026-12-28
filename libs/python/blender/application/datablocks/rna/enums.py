"""Static and dynamic Blender enum items derived from RNA, typed enums, and tagged union cases."""

from collections.abc import Iterable
import enum
from functools import reduce
import inspect
from typing import overload, override, Self, TypeAliasType
import zlib

import bpy
import numpy

from rasm.records.names import label
from rasm.records.structs import case_types

# --- [TYPES] ----------------------------------------------------------------------------

type EnumItem = tuple[str, str, str, str, int]
type IconedItem = tuple[str, str, str, int, int]
type EnumRow = tuple[str, str, str] | tuple[str, str, str, int] | EnumItem | IconedItem | None


class DescribedEnum(enum.StrEnum):
    """Enum whose members state a description beside their value, `WORLD = auto(), "Width in world units"`.

    `auto()` takes the member name as value. The value is the item identifier and what a codec stores, so rewording a description keeps saved settings.
    """

    description: str

    @staticmethod
    @override
    def _generate_next_value_(name: str, start: int, count: int, last_values: list[str]) -> str:
        return name

    def __new__(cls, value: str, description: str = "", /) -> Self:
        """Keys the member by its value alone."""
        member = str.__new__(cls, value)
        member._value_, member.description = value, description
        return member


# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def enum_items(source: type[enum.Enum] | TypeAliasType | Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem]) -> tuple[EnumItem, ...]: ...
@overload
def enum_items(source: Iterable[IconedItem]) -> tuple[IconedItem, ...]: ...
@overload
def enum_items(source: Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem]) -> tuple[EnumItem | IconedItem, ...]: ...
def enum_items(source: type[enum.Enum] | TypeAliasType | Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem]) -> tuple[EnumItem | IconedItem, ...]:
    """Returns enum property items for an enum class, a tagged union of records, or rows, a row without a value numbered by its identifier so saved files keep their choice.

    An enum member gives its name in words, a `DescribedEnum` member its description, a flag member its bits, and a union case its class name and docstring.
    """
    match source:
        case type() as kind if issubclass(kind, enum.Flag):
            return tuple((name, label(name.lower()), "", "NONE", member.value) for member in kind for name in (str(member.name),))
        case type() as kind if issubclass(kind, enum.Enum):
            return numbered_items(
                (member.value, label(member.name.lower()), member.description) if isinstance(member, DescribedEnum) else (member.name, label(member.name.lower()), "") for member in kind
            )
        case TypeAliasType() as union:
            return numbered_items((tag, label(case.__name__), inspect.getdoc(case) or "") for tag, case in case_types(union).items())
        case rows:
            return numbered_items(rows)


def numbered_items(rows: Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem], /) -> tuple[EnumItem | IconedItem, ...]:
    """Gives a row without a value the number its identifier hashes to, exact in a single-precision float, refusing two identifiers of one number."""
    mask = (1 << (numpy.finfo(numpy.float32).nmant + 1)) - 1

    def hashed(identifier: str) -> int:
        return zlib.crc32(identifier.encode()) & mask

    def item(row: bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem) -> tuple[EnumItem | IconedItem, bool]:
        match row:
            case bpy.types.EnumPropertyItem() as host:
                fixed = any(host.identifier in prop.enum_items_static for prop in host.rna_ancestors() if isinstance(prop, bpy.types.EnumProperty))
                return (host.identifier, host.name, host.description, host.icon, host.value if fixed else hashed(host.identifier)), not fixed
            case (identifier, name, description):
                return (identifier, name, description or "", "NONE", hashed(identifier)), True
            case _:
                return row, False

    seen: dict[int | str, tuple[int | str, bool]] = {}
    aliases: dict[int | str, int | str] = {}

    def reserve(key: int | str, target: int | str, /, *, generated: bool) -> None:
        prior, prior_generated = seen.get(key, (target, False))
        prefix = () if isinstance(key, int) else (key,)
        match target != prior, generated or prior_generated:
            case True, True:
                raise ValueError((*prefix, prior, target))
            case _ if generated and key in aliases:
                raise ValueError((*prefix, target, aliases[key]))
            case True, False:
                aliases[key] = target
            case _:
                pass
        seen[key] = (prior, prior_generated or generated)

    def reserved(entry: tuple[EnumItem | IconedItem, bool], /) -> EnumItem | IconedItem:
        current, generated = entry
        identifier, value = current[0], current[4]
        reserve(value, identifier, generated=generated)
        reserve(identifier, value, generated=generated)
        return current

    return tuple(map(reserved, map(item, rows)))


def items_or_none[R: EnumItem | IconedItem](rows: tuple[R, ...], /) -> tuple[R | EnumItem, *tuple[R | EnumItem, ...]]:
    """Returns a dynamic enum's rows, falling back to the host's `NONE` item at value 0 when empty."""
    match rows:
        case (first, *rest):
            return (first, *rest)
        case _:
            return (("NONE", "None", "", "NONE", 0),)


def enum_flag[F: enum.Flag](kind: type[F], names: Iterable[str]) -> F:
    """Returns the flag an `ENUM_FLAG` property's identifier set holds, iterating members in declaration order."""
    return reduce(kind.__or__, (kind[name] for name in names), kind(0))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DescribedEnum", "EnumItem", "EnumRow", "IconedItem", "enum_flag", "enum_items", "items_or_none"]
