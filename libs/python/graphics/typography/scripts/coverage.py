"""Characters a face maps: the languages it sets, the signs they share, and the characters it leaves out by reason."""

from functools import cached_property, reduce
from operator import or_
lazy import collections.abc
lazy import unicodedata

import msgspec
lazy from fontTools.unicodedata import block

from rasm.typography.corpora import Corpus
from rasm.typography.scripts.arabic import ARABIC
from rasm.typography.scripts.languages import Code, Composite, Language
from rasm.typography.scripts.persian import PERSIAN

# --- [TYPES] ----------------------------------------------------------------------------


class Coverage(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Characters a face answers for, a Persian and Arabic text face's by default.

    Attributes:
        languages: Languages the face sets. The first owns what two languages draw alike, their digits among it.
        characters: Characters required beside the languages' own.
        composites: Signs drawn from the face's other glyphs where it lacks them.
        excluded: Characters the face leaves unmapped by the reason they leave, presentation forms of them included.
        blocks: Unicode blocks whose other characters the face keeps where it draws or can compose them.
    """

    languages: tuple[Language, ...] = (PERSIAN, ARABIC)
    characters: frozenset[Code] = frozenset({
        *(0x0609, 0x060A, 0x060C, 0x061B, 0x061C, 0x061F, 0x0640, 0x066A, 0x066B, 0x066C),
        *range(0x200C, 0x200F + 1),
        *(0x00A7, 0x00AB, 0x00B1, 0x00BB, 0x2010, 0x2011, 0x2026, 0x2032, 0x2033, 0x2039, 0x203A, 0x2212, 0x2248, 0x2260, 0x25CC),
    })
    composites: tuple[Composite, ...] = (
        Composite(code=0x0609, base=0x066A, repeats=1),
        Composite(code=0x060A, base=0x066A, repeats=2),
        Composite(code=0x2010, base=0x002D),
        Composite(code=0x25CC, base=0x062B, reference=0x0627, height=0.75, circle=12),
        Composite(code=0x00B1, base=0x002B, below=(0x2212,), reference=0x002B, aligned="centered"),
        Composite(code=0x2248, base=0x007E, below=(0x007E,), reference=0x003D, aligned="centered"),
        Composite(code=0x2260, base=0x003D, over=(0x002F,), reference=0x003D, aligned="centered"),
        Composite(code=0x00A7, base=0x0053, below=(0x0053,), gap=-2.5, reference=0x0053, height=0.62, aligned="centered"),
        Composite(code=0x2032, base=0x0027, slant=15.0),
        Composite(code=0x2033, base=0x0027, after=(0x0027,), gap=0.6, slant=15.0),
    )
    excluded: frozendict[str, frozenset[Code]] = frozendict({
        "South Asian letter or sign outside Persian and Arabic": frozenset({
            *(0x0604, 0x0657, 0x0658, 0x0674, 0x0679, 0x0688, 0x0691, 0x06AA),
            *(0x06BA, 0x06BE, 0x06C1, 0x06C2, 0x06C3, 0x06D2, 0x06D3, 0x06D4),
        }),
        "Subtending sign drawn at one width over any digit count": frozenset(range(0x0600, 0x0603 + 1)),
        "Soft hyphen, hosts hide it and draw their own hyphen at a break": frozenset({0x00AD}),
        "Latin small capital N the originals hang a hamza sign on": frozenset({0x0274}),
        "Greek question mark, canonically U+003B and absent from normalized text": frozenset({0x037E}),
        "Control character no host draws": frozenset({0x0000, 0x000D}),
        "Private Use art, re-encoded in ornament sets alone": frozenset(range(0xE000, 0xF8FF + 1)),
    })
    blocks: frozenset[str] = frozenset({
        "Basic Latin",
        "Latin-1 Supplement",
        "Spacing Modifier Letters",
        "Arabic",
        "Arabic Supplement",
        "Arabic Extended-A",
        "General Punctuation",
        "Currency Symbols",
        "Letterlike Symbols",
        "Number Forms",
        "Mathematical Operators",
        "Geometric Shapes",
        "Arabic Presentation Forms-A",
        "Arabic Presentation Forms-B",
    })

    @cached_property
    def required(self) -> frozenset[int]:
        """Characters the face must map."""
        return frozenset((*self.characters, *(*language.required for language in self.languages)))

    @cached_property
    def corpus(self) -> Corpus:
        """Texts of every language the face sets."""
        return reduce(or_, (language.corpus for language in self.languages), Corpus())

    def exclusion(self, code: int, /) -> str | None:
        """Returns the reason a character is left out, by itself or by a character its decomposition names, `None` for one the face can map."""
        named = {code, *(int(part, 16) for part in unicodedata.decomposition(chr(code)).split() if not part.startswith("<"))}
        return next((reason for reason, codes in self.excluded.items() if named & codes), None)

    def missing(self, encoded: collections.abc.Set[int], /) -> tuple[int, ...]:
        """Returns the required characters a font leaves unmapped, ascending."""
        return tuple(sorted(self.required - encoded))

    def unexpected(self, encoded: collections.abc.Set[int], /) -> tuple[int, ...]:
        """Returns the mapped characters neither required, left out by a reason, nor inside a kept block, ascending."""
        return tuple(sorted(code for code in encoded - self.required if self.exclusion(code) is None and block(chr(code)) not in self.blocks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coverage"]
