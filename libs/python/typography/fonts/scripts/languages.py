"""Languages a face sets, Arabic and Persian among them: the letters, marks and signs each needs, and the characters a face maps for them."""

from enum import auto, StrEnum
from functools import cached_property, reduce
from importlib import resources
from itertools import batched
import math
from operator import or_
from typing import Annotated, Literal
import unicodedata
lazy import collections.abc

import msgspec
lazy from fontTools.unicodedata import block
lazy from uharfbuzz import ot_tag_to_language

from rasm.fonts.corpora import Corpus
from rasm.fonts.sources.lookups import Tag
from rasm.fonts.sources.names import Code
from rasm.records.fields import Name, Positive

# --- [TYPES] ----------------------------------------------------------------------------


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
        tanwin: Silent letters a tanwin leans on, the only ones after it in its word.
        unvoweled: Alefs that carry no vowel inside a ligature.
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
    tanwin: frozenset[Code] = frozenset({0x0627, 0x0649})
    unvoweled: frozenset[Code] = frozenset({0x0622, 0x0627, 0x0671})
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
    height: Positive | None = None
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


PERSIAN = Language(
    system="FAR ",
    required=frozenset({
        *range(0x0621, 0x0624 + 1),
        *range(0x0626, 0x063A + 1),
        *range(0x0641, 0x064A + 1),
        *range(0x064B, 0x0652 + 1),
        *range(0x06F0, 0x06F9 + 1),
        *(0x060B, 0x0654, 0x0670, 0x067E, 0x0686, 0x0698, 0x06A9, 0x06AF, 0x06C0, 0x06CC, 0xFDFC),
    }),
    zero=0x06F0,
    localized=frozendict({0x0643: 0x06A9, 0x064A: 0x06CC, 0x0664: 0x06F4, 0x0665: 0x06F5, 0x0666: 0x06F6}),
    composites=(
        Composite(code=0x06F7, base=0x06F8, turned=True),
        Composite(code=0x066B, base=0x0631, reference=0x06F1, height=0.6),
        Composite(code=0x066B, base=0x002F, local=True),
        Composite(code=0x066C, base=0x060C, turned=True, reference=0x06F1, aligned="raised"),
        Composite(code=0x066C, base=0x060C, turned=True, aligned="baseline", local=True),
    ),
    word_ligatures=Language.spelled(0xFDFC) | {0x060B: ("فرٰ",)},
    corpus=msgspec.toml.decode(resources.files(__name__.rpartition(".")[0]).joinpath("persian.toml").read_bytes(), type=Corpus),
)

ARABIC = Language(
    system="ARA ",
    required=frozenset({
        *range(0x060D, 0x061A + 1),
        *range(0x0621, 0x063A + 1),
        *range(0x0641, 0x0656 + 1),
        *range(0x0660, 0x0669 + 1),
        *range(0x06D6, 0x06ED + 1),
        *range(0x08F0, 0x08F2 + 1),
        *(0x066D, 0x0670, 0x0671, 0xFD3E, 0xFD3F, 0xFDF2, 0xFDF4, 0xFDFA, 0xFDFB, 0xFDFD),
    }),
    zero=0x0660,
    composites=(Composite(code=0x066B, base=0x0631, reference=0x0661, height=0.6), Composite(code=0x066C, base=0x060C, turned=True, reference=0x0661, aligned="raised")),
    word_ligatures=Language.spelled(0xFDF2, 0xFDF4, 0xFDFA, 0xFDFB) | {0xFDFD: ("بِسْمِ ٱللَّهِ ٱلرَّحْمَٰنِ ٱلرَّحِيمِ",)},
    corpus=msgspec.toml.decode(resources.files(__name__.rpartition(".")[0]).joinpath("arabic.toml").read_bytes(), type=Corpus),
)


class Coverage(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Characters a face answers for, a Persian and Arabic text face's by default.

    Attributes:
        languages: Languages the face sets. The first owns what two languages draw alike, their digits among it.
        characters: Characters required beside the languages' own.
        composites: Signs drawn from the face's other glyphs where it lacks them.
        excluded: Characters the face leaves unmapped by the reason they leave, presentation forms of them included.
        blocks: Unicode blocks whose other characters the face keeps where it draws or can compose them.
        texts: Texts the face is measured and checked on, the languages' own where none are given.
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
    texts: Corpus | None = None

    @cached_property
    def required(self) -> frozenset[int]:
        """Characters the face must map."""
        return frozenset((*self.characters, *(*language.required for language in self.languages)))

    @cached_property
    def corpus(self) -> Corpus:
        """Texts the face is measured and checked on."""
        return reduce(or_, (language.corpus for language in self.languages), Corpus()) if self.texts is None else self.texts

    def exclusion(self, code: int, /) -> str | None:
        """Returns the reason a character is left out, by itself or by a character its decomposition names, `None` for one the face can map or a language needs."""
        named = {code, *(int(part, 16) for part in unicodedata.decomposition(chr(code)).split() if not part.startswith("<"))} - self.required
        return next((reason for reason, codes in self.excluded.items() if named & codes), None)

    def missing(self, encoded: collections.abc.Set[int], /) -> tuple[int, ...]:
        """Returns the required characters a font leaves unmapped, ascending."""
        return tuple(sorted(self.required - encoded))

    def unexpected(self, encoded: collections.abc.Set[int], /) -> tuple[int, ...]:
        """Returns the mapped characters neither required, left out by a reason, nor inside a kept block, ascending."""
        return tuple(sorted(code for code in encoded - self.required if self.exclusion(code) is None and block(chr(code)) not in self.blocks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ARABIC", "PERSIAN", "Composite", "Coverage", "Language", "Script", "Tashkil"]
