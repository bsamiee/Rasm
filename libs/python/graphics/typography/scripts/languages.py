"""Letters and marks that decide the drawing of a joining script, and what one language needs of a face that sets it."""

from enum import auto, StrEnum
from itertools import batched
import math
from typing import Annotated, Literal
import unicodedata

import msgspec
lazy from uharfbuzz import ot_tag_to_language

from rasm.records.fields import Name
from rasm.typography.corpora import Corpus
from rasm.typography.sources.lookups import Tag

# --- [TYPES] ----------------------------------------------------------------------------

type Code = Annotated[int, msgspec.Meta(ge=0, le=0x10FFFF)]
type Ratio = Annotated[float, msgspec.Meta(gt=0.0)]


class Tashkil(StrEnum):
    """Shape a vowel or reading mark takes when it is drawn from a face's own letters: its stem, the head of its waw, the teeth of its seen, its nuqta, or a ring."""

    FATHA = auto()
    FATHATAN = auto()
    DAMMA = auto()
    DAMMATAN = auto()
    SHADDA = auto()
    SUKUN = auto()
    DAGGER_ALEF = auto()
    THREE_DOTS = auto()


class Script(msgspec.Struct, frozen=True, kw_only=True):
    """Letters, marks and signs whose drawing decides the rest of a joining script, Arabic by default.

    Attributes:
        code: ISO 15924 code.
        stem: Letter whose height and stroke the face is measured by.
        dotted: Letter with one dot, the face's nuqta.
        head: Letter whose head draws a damma.
        teeth: Letter whose teeth draw a shadda.
        kashida: Character that lengthens a join.
        dotted_circle: Base a mark stands on without a letter.
        spaces: Spaces set to the word space, the plain one first.
        vowels: Vowel above and vowel below that seat every other mark.
        marks: Vowel and reading marks by the shape each takes.
        iqlab: Small meems a tanwin is reduced before.
        hairlines: Signs drawn thinner than the vowels.
        counters: Letters whose counters close first at small sizes.
        rhythm: Upright letters whose following gap every other gap is kerned to.
        required_ligatures: Letters after each letter that a text may not set apart from it.
        tails: Joining groups whose final and isolated forms return in a tail.
    """

    code: str = "Arab"
    stem: Code = 0x0627
    dotted: Code = 0x0628
    head: Code = 0x0648
    teeth: Code = 0x0633
    kashida: Code | None = 0x0640
    dotted_circle: Code | None = 0x25CC
    spaces: tuple[Code, ...] = (0x0020, 0x00A0)
    vowels: tuple[Code, Code] = (0x064E, 0x0650)
    marks: frozendict[Code, Tashkil] = frozendict({
        **dict.fromkeys((0x064E, 0x0650, 0x0618, 0x061A), Tashkil.FATHA),
        **dict.fromkeys((0x064B, 0x064D, 0x08F0, 0x08F2), Tashkil.FATHATAN),
        **dict.fromkeys((0x064F, 0x0619), Tashkil.DAMMA),
        **dict.fromkeys((0x064C, 0x08F1), Tashkil.DAMMATAN),
        0x0651: Tashkil.SHADDA,
        **dict.fromkeys((0x0652, 0x06DF, 0x06E0, 0x06EA, 0x06EB, 0x06EC), Tashkil.SUKUN),
        0x0670: Tashkil.DAGGER_ALEF,
        0x06DB: Tashkil.THREE_DOTS,
    })
    iqlab: tuple[Code, ...] = (0x06E2, 0x06ED)
    hairlines: frozenset[Code] = frozenset({0x06DD, 0x06DE, 0x06E9, 0xFD3E, 0xFD3F, 0x060D, 0x060E, 0x060F})
    counters: tuple[Code, ...] = (0x0645, 0x0641, 0x0642, 0x0648, 0x0624, 0x0647, 0x0635, 0x0637, 0x0639, 0x0629)
    rhythm: frozenset[Code] = frozenset({0x0627, 0x062F, 0x0630})
    required_ligatures: frozendict[Code, frozenset[Code]] = frozendict({0x0644: frozenset({0x0627, 0x0622, 0x0623, 0x0625, 0x0671})})
    tails: frozenset[str] = frozenset({"BEH", "NOON", "YEH", "FARSI YEH", "KAF", "GAF"})


class Composite(msgspec.Struct, frozen=True, kw_only=True):
    """Sign drawn from other glyphs of the face that lacks it.

    Attributes:
        code: Code point of the sign.
        base: Code point or glyph name the drawing starts from.
        below: Glyphs set under the drawing before each.
        over: Glyphs centered over the drawing before each and cut to its height.
        after: Glyphs set in a row after the drawing before each.
        gap: Distance between two parts in strokes of the base, negative for an overlap.
        height: Share of the reference's height the base is scaled to.
        reference: Code point of the glyph the height and alignment are read from, the base where none is named.
        aligned: Foot on the baseline, foot raised to the middle of the reference, or middle on that middle. The drawing keeps its own height where none is named.
        slant: Lean in degrees.
        turned: Whether the drawing is turned by half a circle.
        repeats: Copies of the lowest small piece set in a row before the drawing.
        circle: Copies of the lowest small piece set around a circle in place of the drawing.
        local: Whether the sign is a form of its language alone, set by `locl` over the sign other languages read.
        redrawn: Whether the sign is drawn even where the face has its own.
    """

    code: Code
    base: Code | Name
    below: tuple[Code, ...] = ()
    over: tuple[Code, ...] = ()
    after: tuple[Code, ...] = ()
    gap: float = 1.0
    height: Ratio | None = None
    reference: Code | None = None
    aligned: Literal["baseline", "raised", "centered"] | None = None
    slant: Annotated[float, msgspec.Meta(gt=-45.0, lt=45.0)] = 0.0
    turned: bool = False
    repeats: int = 0
    circle: int = 0
    local: bool = False
    redrawn: bool = False


class Language(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Language a face sets.

    Attributes:
        system: OpenType language system tag.
        required: Code points its text needs, apart from the punctuation every language of the script shares.
        zero: Zero of its digits.
        localized: Letters and digits its text draws as another code point's glyph.
        composites: Signs drawn from other glyphs for its text.
        word_ligatures: Words Unicode encodes as one sign, by the rows of text each is set in.
        corpus: Texts a face is measured and checked on.
    """

    system: Tag
    required: frozenset[Code]
    zero: Code
    localized: frozendict[Code, Code] = frozendict()
    composites: tuple[Composite, ...] = ()
    word_ligatures: frozendict[Code, tuple[str, ...]] = frozendict()
    corpus: Corpus = Corpus()

    @property
    def tag(self) -> str:
        """BCP 47 tag of the language."""
        return str(ot_tag_to_language(self.system))

    @staticmethod
    def spelled(*codes: int) -> frozendict[int, tuple[str, ...]]:
        """Returns word ligatures by the words their compatibility decomposition spells, in as many rows as the square root of the word count rounds up to."""
        return frozendict({
            code: tuple(" ".join(row) for row in batched(words, math.ceil(len(words) / math.ceil(math.sqrt(len(words))))))
            for code in codes
            if (words := unicodedata.normalize("NFKD", chr(code)).split())
        })


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Composite", "Language", "Script", "Tashkil"]
