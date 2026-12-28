"""Words and labels read from identifiers."""

import re

# --- [OPERATIONS] -----------------------------------------------------------------------


def words(name: str, /) -> tuple[str, ...]:
    """Returns the words a name spells, each case change, digit run, and separator a boundary, an acronym run kept whole (`HDRTone` as `HDR`, `Tone`)."""
    return tuple(re.findall(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+", name))


def label(name: str, /) -> str:
    """Formats a name as title-cased words and preserves acronyms."""
    return " ".join(word if word.isupper() else word.capitalize() for word in words(name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["label", "words"]
