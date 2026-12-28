"""Record bases for union cases and for records holding arrays, and text enums whose members hold fields."""

from collections.abc import Mapping
from enum import StrEnum
from functools import cache
import sys
from types import MappingProxyType
from typing import get_args, get_origin, Self, TypeAliasType

from expression import Some
from expression.collections import seq
import msgspec
from typing_extensions import Format, get_annotations

# --- [TYPES] ----------------------------------------------------------------------------


class ArrayRecord(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Record whose array fields, held directly or in an option, are read-only from construction."""

    def __post_init__(self) -> None:
        """Marks every array field read-only."""
        ndarray = getattr(sys.modules.get("numpy"), "ndarray", ())
        seq.iter(lambda array: array.setflags(write=False))(array for value in msgspec.structs.astuple(self) if isinstance(array := value.some if isinstance(value, Some) else value, ndarray))


class Case(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=True):
    """Union case record tagged by its class name."""


class FieldEnum(StrEnum):
    """Text enum whose members hold a value for each field the class annotates, in the order of the annotations.

    `SMALL = "small", 0.3` beside `limit: float` gives `SMALL.limit`. The text alone is the value a codec reads and
    writes. A row with a value too many or too few raises while the class is built.
    """

    def __new__(cls, value: str, *fields: object) -> Self:
        """Keys the member by its text alone and gives it its fields."""
        member = str.__new__(cls, value)
        member._value_ = value
        for name, field in zip(get_annotations(cls, format=Format.FORWARDREF), fields, strict=True):
            setattr(member, name, field)
        return member


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def case_types(union: TypeAliasType, /) -> Mapping[str, type[Case]]:
    """Returns the record classes of a tagged union by tag, in declaration order."""
    return MappingProxyType({str(case.__struct_config__.tag): case for kind in get_args(union.__value__) for case in (get_origin(kind) or kind,)})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ArrayRecord", "Case", "FieldEnum", "case_types"]
