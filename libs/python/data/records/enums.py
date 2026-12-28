"""Text enums whose members hold fields."""

from enum import StrEnum
from typing import Self

from typing_extensions import Format, get_annotations

# --- [TYPES] ----------------------------------------------------------------------------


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FieldEnum"]
