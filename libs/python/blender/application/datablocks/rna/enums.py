"""Static and dynamic Blender enum items derived from RNA, typed enums, and tagged union cases."""

from collections.abc import Iterable
import enum
from functools import reduce
import inspect
from typing import overload, override, Self, TypeAliasType
import zlib

import bpy
import numpy

from rasm.records.iterables import grouped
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
def enum_items(source: type[enum.Enum] | TypeAliasType | Iterable[bpy.types.EnumPropertyItem | enum.Enum | tuple[str, str, str | None] | EnumItem]) -> tuple[EnumItem, ...]: ...
@overload
def enum_items(source: Iterable[IconedItem]) -> tuple[IconedItem, ...]: ...
@overload
def enum_items(source: Iterable[bpy.types.EnumPropertyItem | enum.Enum | tuple[str, str, str | None] | EnumItem | IconedItem]) -> tuple[EnumItem | IconedItem, ...]: ...
def enum_items(source: type[enum.Enum] | TypeAliasType | Iterable[bpy.types.EnumPropertyItem | enum.Enum | tuple[str, str, str | None] | EnumItem | IconedItem]) -> tuple[EnumItem | IconedItem, ...]:
    """Returns enum property items for an enum class, a tagged union of records, or rows, members of an enum among them.

    A member gives its name in words, a `DescribedEnum` member its description, a flag member its bits, and a union case its class name and docstring. A row without a value takes the
    number its identifier hashes to, exact in a single-precision float, so saved files keep their choice when rows come and go.

    Raises:
        ValueError: Such a number is that of another row too.
    """
    match source:
        case TypeAliasType() as union:
            entries = tuple(numbered((tag, label(case.__name__), inspect.getdoc(case) or "")) for tag, case in case_types(union).items())
        case rows:
            entries = tuple(numbered(row) for row in rows)
    pairs = grouped((key, (other, hashed)) for row, hashed in entries for key, other in ((row[0], row[4]), (row[4], row[0])))
    match tuple((key, *others) for key, held in pairs.items() if len(others := dict(held)) > 1 and any(hashed for _, hashed in held)):
        case ():
            return tuple(row for row, _ in entries)
        case shared:
            raise ValueError(shared)


def numbered(row: bpy.types.EnumPropertyItem | enum.Enum | tuple[str, str, str | None] | EnumItem | IconedItem, /) -> tuple[EnumItem | IconedItem, bool]:
    """Returns a row with its number, and whether that number is the hash of its identifier."""

    def hashed(identifier: str, name: str, description: str, icon: str = "NONE") -> tuple[EnumItem, bool]:
        return (identifier, name, description, icon, zlib.crc32(identifier.encode()) & ((1 << (numpy.finfo(numpy.float32).nmant + 1)) - 1)), True

    match row:
        case DescribedEnum() as member:
            return hashed(member.value, label(member.name.lower()), member.description)
        case enum.Flag() as member:
            return (str(member.name), label(str(member.name).lower()), "", "NONE", member.value), False
        case enum.Enum() as member:
            return hashed(member.name, label(member.name.lower()), "")
        case bpy.types.EnumPropertyItem() as host if any(host.identifier in prop.enum_items_static for prop in host.rna_ancestors() if isinstance(prop, bpy.types.EnumProperty)):
            return (host.identifier, host.name, host.description, host.icon, host.value), False
        case bpy.types.EnumPropertyItem() as host:
            return hashed(host.identifier, host.name, host.description, host.icon)
        case (identifier, name, description):
            return hashed(identifier, name, description or "")
        case _:
            return row, False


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
