"""Unicode joining types and joining groups, read from the `ArabicShaping.txt` of Unicode 18 beside this module."""

from enum import StrEnum
from functools import cache
from importlib import resources
lazy import csv
lazy import unicodedata

# --- [TYPES] ----------------------------------------------------------------------------


class JoiningType(StrEnum):
    """Sides a character joins its neighbors on, each value its Unicode `Joining_Type` code."""

    DUAL = "D"
    RIGHT = "R"
    LEFT = "L"
    NONE = "U"
    CAUSING = "C"
    TRANSPARENT = "T"

    @classmethod
    def of(cls, code: int, /) -> JoiningType:
        """Returns the joining type of a code point, transparent for unlisted marks and format controls."""
        joining, _ = _table().get(code, (None, None))
        return cls(joining) if joining is not None else cls.TRANSPARENT if unicodedata.category(chr(code)) in {"Mn", "Me", "Cf"} else cls.NONE


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _table() -> frozendict[int, tuple[str, str]]:
    lines = resources.files(__name__.rpartition(".")[0]).joinpath("ArabicShaping.txt").read_text(encoding="utf-8").splitlines()
    rows = csv.reader((line for line in lines if line.strip() and not line.startswith("#")), delimiter=";", skipinitialspace=True)
    return frozendict({int(code, 16): (joining, group) for code, _, joining, group in rows})


def listed(code: int, /) -> bool:
    """Whether Unicode lists a character's joining behavior, as it does for every letter of a cursive script and for no other letter."""
    return code in _table()


def joining_group(code: int, /) -> str | None:
    """Returns the Unicode `Joining_Group` of a letter (`BEH`), whose members share one body, `None` for a character in no group."""
    _, group = _table().get(code, (None, None))
    return None if group == "No_Joining_Group" else group


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JoiningType", "joining_group"]
