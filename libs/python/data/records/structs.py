"""Record bases for union cases and for records holding arrays."""

import sys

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ArrayRecord", "Case"]
