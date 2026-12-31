"""Glyph names derived from code points, positional form, and variant suffixes."""

from enum import auto
from functools import cached_property
import sys
from typing import Annotated, ClassVar, override, Self
lazy import copy

import msgspec
lazy from fontTools import agl

from rasm.records.structs import FieldEnum
lazy from rasm.fonts.scripts.joining import JoiningType

# --- [VALUES] ---------------------------------------------------------------------------

JOINER = "\N{ZERO WIDTH JOINER}"

# --- [TYPES] ----------------------------------------------------------------------------

type Code = Annotated[int, msgspec.Meta(ge=0, le=sys.maxunicode)]


class Form(FieldEnum):
    """OpenType form of a letter and its joins to the preceding (right) and following (left) letters."""

    ISOL = auto(), False, False
    INIT = auto(), False, True
    MEDI = auto(), True, True
    FINA = auto(), True, False

    right: bool
    left: bool

    @classmethod
    def joined(cls, *, right: bool, left: bool) -> Form:
        """Returns the form joining on the stated sides."""
        return next(form for form in cls if (form.right, form.left) == (right, left))

    @classmethod
    def of(cls, code: int, /) -> tuple[Form, ...]:
        """Returns the forms a character's joining type gives it, isolated first."""
        joining = JoiningType.of(code)
        right, left = joining in {JoiningType.DUAL, JoiningType.RIGHT}, joining in {JoiningType.DUAL, JoiningType.LEFT}
        return tuple(form for form in cls if form.right <= right and form.left <= left)

    def opened(self, text: str, /) -> str:
        """Holds the joining sides of a run open with zero width joiners."""
        return f"{JOINER * self.right}{text}{JOINER * self.left}"


class GlyphName(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Glyph stem as nonempty code points or an unencoded name, with its positional form and variant suffixes, `LIMIT` the length the `post` table and AGL allow."""

    LIMIT: ClassVar[int] = 63

    stem: str | Annotated[tuple[int, ...], msgspec.Meta(min_length=1)]
    form: Form = Form.ISOL
    suffixes: tuple[str, ...] = ()

    @classmethod
    def parse(cls, text: str, /) -> Self:
        """Returns the name a rendered text states, its stem a base name where any component decodes to no code point."""
        stem, *suffixes = (text,) if text.startswith(".") else text.split(".")
        decoded = tuple(agl.toUnicode(part) for part in stem.split("_"))
        return cls(
            stem=tuple(map(ord, "".join(decoded))) if all(decoded) else stem,
            form=next((Form(suffix) for suffix in suffixes if suffix in Form), Form.ISOL),
            suffixes=tuple(suffix for suffix in suffixes if suffix not in Form),
        )

    @property
    def codes(self) -> tuple[int, ...]:
        """Unicode code points the stem names, empty for an unencoded glyph."""
        return () if isinstance(self.stem, str) else self.stem

    @cached_property
    def base(self) -> str:
        """Name of the letter without the contextual alternates applied to it."""
        kept = tuple(suffix for suffix in self.suffixes if not suffix.startswith("calt"))
        return self.text if kept == self.suffixes else copy.replace(self, suffixes=kept).text

    @cached_property
    def text(self) -> str:
        """Rendered name: AGL names below U+0600, `uniXXXX` above, components joined by `_`, suffixes after `.`."""
        stem = (
            self.stem
            if isinstance(self.stem, str)
            else "_".join(agl.UV2AGL[code] if code < 0x0600 and code in agl.UV2AGL else f"uni{code:04X}" if code <= 0xFFFF else f"u{code:05X}" for code in self.stem)
        )
        return ".".join((stem, *((self.form.value,) if self.form is not Form.ISOL else ()), *self.suffixes))

    @override
    def __str__(self) -> str:
        """Returns the rendered name."""
        return self.text

    def contextual(self, number: int, /) -> GlyphName:
        """Returns this name with a numbered contextual alternate suffix."""
        return copy.replace(self, suffixes=(*self.suffixes, f"calt{number}"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Form", "GlyphName"]
