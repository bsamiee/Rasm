"""Record bases for union cases and for records holding arrays."""

from collections.abc import Mapping
from functools import cache
import sys
from types import MappingProxyType
from typing import get_args, get_origin, TypeAliasType

from expression import Some
from expression.collections import seq
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class ArrayRecord(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Record whose array fields, held directly or in an option, are read-only from construction."""

    def __post_init__(self) -> None:
        """Marks every array field read-only."""
        ndarray = getattr(sys.modules.get("numpy"), "ndarray", ())
        seq.iter(lambda array: array.setflags(write=False))(array for value in msgspec.structs.astuple(self) if isinstance(array := value.some if isinstance(value, Some) else value, ndarray))


class Case(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=True):
    """Union case record tagged by its class name."""


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def case_types(union: TypeAliasType, /) -> Mapping[str, type[Case]]:
    """Returns the record classes of a tagged union by tag, in declaration order."""
    return MappingProxyType({str(case.__struct_config__.tag): case for kind in get_args(union.__value__) for case in (get_origin(kind) or kind,)})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ArrayRecord", "Case", "case_types"]
