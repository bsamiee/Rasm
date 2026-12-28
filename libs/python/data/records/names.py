"""Words and labels read from identifiers, file names and titles in any script."""

from collections.abc import Iterable
from functools import cache
import re
from typing import Final
import unicodedata

# --- [VALUES] ---------------------------------------------------------------------------

_WORD: Final = re.compile(r"(?:Um*+)+(?!l)|(?:Um*+)?(?:lm*+)+|(?:om*+)+|(?:0m*+)+")

# --- [OPERATIONS] -----------------------------------------------------------------------


def words(name: str, /) -> tuple[str, ...]:
    """Returns the words a name spells, each case change, digit run and separator a boundary, an acronym run kept whole (`HDRTone` as `HDR`, `Tone`).

    Letters without case (Persian, Chinese) form words of their own, and marks and zero width joiners stay with the letter they follow.
    """
    return tuple(name[found.start() : found.end()] for found in _WORD.finditer("".join(map(_kind, name))))


@cache
def _kind(character: str, /) -> str:
    """Classifies a character as upper case (`U`), lower case (`l`), other letter (`o`), digit (`0`), mark or joiner (`m`), or separator."""
    match unicodedata.category(character):
        case "Lu" | "Lt":
            return "U"
        case "Ll":
            return "l"
        case "Lo" | "Lm":
            return "o"
        case "Nd" | "Nl" | "No":
            return "0"
        case "Mn" | "Mc" | "Me":
            return "m"
        case _:
            return "m" if character in "\N{ZERO WIDTH NON-JOINER}\N{ZERO WIDTH JOINER}" else " "


def counted(name: str, /) -> tuple[tuple[bool, int, str], ...]:
    """Returns a key that sorts names as a person counts them, `take 9` before `take 10`."""
    return tuple((part.isdecimal(), int(part) if part.isdecimal() else 0, part) for part in words(name))


def numbered(names: Iterable[str], /) -> tuple[int, ...]:
    """Returns the last number of each name where names differ in nothing else (`shot2_0001`, `shot2_0002`), and nothing where they do or one has none."""
    parts = tuple(re.fullmatch(r"(.*?)(\d+)(\D*)", name) for name in names)
    held = tuple(part for part in parts if part is not None)
    return tuple(int(part[2]) for part in held) if len(held) == len(parts) and len({(part[1], part[3]) for part in held}) == 1 else ()


def label(name: str, /) -> str:
    """Formats a name as title-cased words and preserves acronyms."""
    return " ".join(word if word.isupper() else word.capitalize() for word in words(name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["counted", "label", "numbered", "words"]
