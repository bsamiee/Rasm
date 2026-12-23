"""Face design records: scripts, genres, treatments, value overrides, and the text and ornament faces they describe."""

from enum import auto, StrEnum
from typing import Annotated, ClassVar
lazy from itertools import batched
lazy import math
lazy import unicodedata

import msgspec
from ufoLib2.objects.info import WidthClass
lazy from ufo2ft.fontInfoData import normalizeNameForPostscript, normalizeStringForPostscript

from rasm.records.fields import Name
from rasm.typography.faces.coverage import Coverage
from rasm.typography.faces.layout import Tag

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ALIASES]

type Style = Annotated[str, msgspec.Meta(pattern=r"\A[A-Z][A-Za-z]*(?: [A-Z][A-Za-z]*)*\Z")]
type Code = Annotated[int, msgspec.Meta(ge=0, le=0x10FFFF)]
type Weight = Annotated[int, msgspec.Meta(ge=1, le=1000)]
type Em = Annotated[float, msgspec.Meta(ge=0.0, le=4.0)]
type Ratio = Annotated[float, msgspec.Meta(gt=0.0)]
type Band = tuple[Em, Em]

# --- [SCRIPTS]


class Recipe(StrEnum):
    """Construction of a rebuilt mark from the face's own letters and nuqta."""

    BAR = auto()
    DOUBLED = auto()
    HEAD = auto()
    HEADS = auto()
    TEETH = auto()
    RING = auto()
    STEM = auto()
    DOTS = auto()


class Foot(StrEnum):
    """Height a derived glyph sits at: its foot at its own lowest point, at the baseline, or at the reference glyph's middle, or its middle on the reference glyph's middle."""

    OWN = auto()
    BASE = auto()
    MIDDLE = auto()
    CENTER = auto()


class Arrangement(StrEnum):
    """Placement of each further part of a derived glyph against the drawing before it: under it, over its middle clipped to its height, or after it in a row."""

    STACKED = auto()
    OVERLAID = auto()
    ROW = auto()


class Derived(msgspec.Struct, frozen=True, kw_only=True):
    """Glyph drawn from a model glyph: scaled to a share of a reference glyph's height, joined by further glyphs a gap of model strokes apart, slanted, turned, set at a foot, or its lowest small piece repeated in a row or around a circle."""

    code: Code
    variant: str | None = None
    model: Code | Name
    parts: tuple[Code, ...] = ()
    arrangement: Arrangement = Arrangement.STACKED
    gap: float = 1.0
    slant: Annotated[float, msgspec.Meta(gt=-45.0, lt=45.0)] = 0.0
    turned: bool = False
    foot: Foot = Foot.OWN
    reference: Code | None = None
    height: Ratio | None = None
    repeats: int = 0
    around: int = 0
    kept: bool = True


class Script(msgspec.Struct, frozen=True, kw_only=True):
    """Code points and texts the rules of one writing system read, stated once here and in no rule."""

    scripts: frozenset[str]
    stem: Code
    dotted: Code
    head: Code
    teeth: Code
    kashida: Code | None
    carrier: Code | None
    spaces: tuple[Code, ...]
    vowels: tuple[Code, Code]
    recipes: frozendict[Code, Recipe]
    iqlab: tuple[Code, ...]
    hairlines: frozenset[Code]
    counters: tuple[Code, ...]
    standing: frozenset[Code]
    locl: frozendict[Code, Code]
    language: tuple[Tag, Tag]
    rlig: frozendict[Code, frozenset[Code]]
    derived: tuple[Derived, ...]
    digits: tuple[Code, Code]
    shared: frozenset[int]
    signs: frozendict[Code, tuple[str, ...]]

    @staticmethod
    def spelled(*codes: int) -> frozendict[int, tuple[str, ...]]:
        """Returns word signs by the rows of words their compatibility decomposition spells, as many rows as the square root of the word count rounds up to."""
        return frozendict({
            code: tuple(" ".join(row) for row in batched(words, math.ceil(len(words) / math.ceil(math.sqrt(len(words))))))
            for code in codes
            if (words := unicodedata.normalize("NFKD", chr(code)).split())
        })


# --- [GENRES]


class Genre(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower):
    """Face class with the script, coverage, bands, and values its rules measure against, `spurs` set where rules cut needle spurs under the join band, each case stating its class defaults."""

    script: Script = Script(
        scripts=frozenset({"Arab"}),
        stem=0x0627,
        dotted=0x0628,
        head=0x0648,
        teeth=0x0633,
        kashida=0x0640,
        carrier=0x25CC,
        spaces=(0x0020, 0x00A0),
        vowels=(0x064E, 0x0650),
        recipes=frozendict({
            **dict.fromkeys((0x064E, 0x0650, 0x0618, 0x061A), Recipe.BAR),
            **dict.fromkeys((0x064B, 0x064D, 0x08F0, 0x08F2), Recipe.DOUBLED),
            **dict.fromkeys((0x064F, 0x0619), Recipe.HEAD),
            **dict.fromkeys((0x064C, 0x08F1), Recipe.HEADS),
            0x0651: Recipe.TEETH,
            **dict.fromkeys((0x0652, 0x06DF, 0x06E0, 0x06EA, 0x06EB, 0x06EC), Recipe.RING),
            0x0670: Recipe.STEM,
            0x06DB: Recipe.DOTS,
        }),
        iqlab=(0x06E2, 0x06ED),
        hairlines=frozenset({0x06DD, 0x06DE, 0x06E9, 0xFD3E, 0xFD3F, 0x060D, 0x060E, 0x060F}),
        counters=(0x0645, 0x0641, 0x0642, 0x0648, 0x0624, 0x0647, 0x0635, 0x0637, 0x0639, 0x0629),
        standing=frozenset({0x0627, 0x062F, 0x0630}),
        locl=frozendict({0x0643: 0x06A9, 0x064A: 0x06CC, 0x0664: 0x06F4, 0x0665: 0x06F5, 0x0666: 0x06F6}),
        language=("arab", "FAR "),
        rlig=frozendict({0x0644: frozenset({0x0627, 0x0622, 0x0623, 0x0625, 0x0671})}),
        derived=(
            Derived(code=0x06F7, model=0x06F8, turned=True, kept=False),
            Derived(code=0x066B, model=0x0631, reference=0x06F1, height=0.6),
            Derived(code=0x066B, variant="far", model=0x002F),
            Derived(code=0x066C, model=0x060C, turned=True, foot=Foot.MIDDLE, reference=0x06F1),
            Derived(code=0x066C, variant="far", model=0x060C, turned=True, foot=Foot.BASE),
            Derived(code=0x0609, model=0x066A, repeats=1),
            Derived(code=0x060A, model=0x066A, repeats=2),
            Derived(code=0x2010, model=0x002D),
            Derived(code=0x25CC, model=0x062B, reference=0x0627, height=0.75, around=12),
            Derived(code=0x00B1, model=0x002B, parts=(0x2212,), reference=0x002B, foot=Foot.CENTER),
            Derived(code=0x2248, model=0x007E, parts=(0x007E,), reference=0x003D, foot=Foot.CENTER),
            Derived(code=0x2260, model=0x003D, parts=(0x002F,), arrangement=Arrangement.OVERLAID, reference=0x003D, foot=Foot.CENTER),
            Derived(code=0x00A7, model=0x0053, parts=(0x0053,), gap=-2.5, reference=0x0053, height=0.62, foot=Foot.CENTER),
            Derived(code=0x2032, model=0x0027, slant=15.0),
            Derived(code=0x2033, model=0x0027, parts=(0x0027,), arrangement=Arrangement.ROW, gap=0.6, slant=15.0),
        ),
        digits=(0x06F0, 0x0660),
        shared=frozenset({0, 1, 2, 3, 7, 8, 9}),
        signs=Script.spelled(0xFDF2, 0xFDF4, 0xFDFA, 0xFDFB, 0xFDFC) | {0xFDFD: ("بِسْمِ ٱللَّهِ ٱلرَّحْمَٰنِ ٱلرَّحِيمِ",), 0x060B: ("فرٰ",)},
    )
    coverage: Coverage = Coverage()
    mark: tuple[Ratio, Ratio] = (0.48, 0.82)
    pitch: Band = (1.70, 2.04)
    alif: Em | None = 0.70
    word_ratio: Ratio = 3.4
    word_band: Band = (0.213, 0.411)
    nuqta_floor: Em = 1 / 24
    stack_gap: Em = 0.03
    clearance: Em = 0.03
    mark_floor: Ratio | None = None
    spurs: bool = False
    hinting: bool = False


class TextNaskh(Genre, frozen=True, kw_only=True):
    """Book Naskh read at text sizes, the one class with a mark floor."""

    mark_floor: Ratio | None = 0.05
    spurs: bool = True


class BlackNaskh(Genre, frozen=True, kw_only=True):
    """Heavy display Naskh with marks lighter against its stems."""

    mark: tuple[Ratio, Ratio] = (0.32, 0.57)
    spurs: bool = True


class Thuluth(Genre, frozen=True, kw_only=True):
    """Thuluth display hand."""

    spurs: bool = True


class Kufi(Genre, frozen=True, kw_only=True):
    """Kufi and geometric faces, kept at their drawn size."""

    mark: tuple[Ratio, Ratio] = (0.30, 0.42)
    alif: Em | None = None


class DotMatrix(Kufi, frozen=True, kw_only=True):
    """Faces drawn as dots on a matrix pitch, kept at their drawn size."""


class Ruqah(Genre, frozen=True, kw_only=True):
    """Ruqah hand with close word spacing."""

    word_ratio: Ratio = 1.88


class Diwani(Ruqah, frozen=True, kw_only=True):
    """Diwani hand with close word spacing."""


type Genres = TextNaskh | BlackNaskh | Thuluth | Kufi | DotMatrix | Ruqah | Diwani

# --- [TREATMENTS]


class Treatment(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower):
    """Effect a face applies over its planned outlines, `filled` where letters stay solid fills and `pieced` where it draws them in pieces no dot stands apart from."""

    filled: ClassVar[bool] = True
    pieced: ClassVar[bool] = False


class Sheared(Treatment, frozen=True, kw_only=True):
    """Italic shear in degrees, positive leaning left."""

    angle: Annotated[float, msgspec.Meta(gt=-45.0, lt=45.0)]


class Ringed(Treatment, frozen=True, kw_only=True):
    """Outline face, each glyph drawn as a ring."""

    filled: ClassVar[bool] = False


class Contour(Treatment, frozen=True, kw_only=True):
    """Contour face, each glyph drawn as a ring and a channel around a core."""

    filled: ClassVar[bool] = False
    pieced: ClassVar[bool] = True


class Shadow(Treatment, frozen=True, kw_only=True):
    """Ringed face drawn with a cast shadow."""

    filled: ClassVar[bool] = False
    pieced: ClassVar[bool] = True


class Segmented(Treatment, frozen=True, kw_only=True):
    """Face built of separate segments, each letter several fills."""

    filled: ClassVar[bool] = False
    pieced: ClassVar[bool] = True


type Treatments = Sheared | Ringed | Contour | Shadow | Segmented

# --- [FACES]


class Advance(StrEnum):
    """Digit advance kind, each kind's OpenType feature setting the digits at it."""

    TABULAR = auto()
    PROPORTIONAL = auto()

    @property
    def feature(self) -> str:
        """OpenType feature tag setting digits at this advance."""
        return "tnum" if self is Advance.TABULAR else "pnum"

    @property
    def other(self) -> Advance:
        """The advance kind the face's alternate digits take."""
        return Advance.PROPORTIONAL if self is Advance.TABULAR else Advance.TABULAR


class Values(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Per-face overrides of genre values and rule inputs, unset where the genre decides."""

    mark: Ratio | None = None
    alif: Em | None = None
    word_ratio: Ratio | None = None
    nuqta_floor: Em | None = None
    stack_gap: Em | None = None
    counter: Em | None = None
    zero: Ratio | None = None
    digit_advance: Advance | None = None
    digit_bearing: Em | None = None
    marks_drawn: bool = False
    fatha_angle: float | None = None
    fatha_length: Em | None = None
    ring_open: Ratio | None = None
    tail: Ratio | None = None
    lowest_ppem: Annotated[int, msgspec.Meta(ge=1)] | None = None


class _Named(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower, forbid_unknown_fields=True):
    """Face named by its family, its style, and a suffix naming a family of its own."""

    family: Name
    style: Style
    suffix: str | None = None

    @property
    def typographic(self) -> str:
        """Typographic family name, the suffix naming a face that forms its own family (`Bannai Outline`)."""
        return self.family if self.suffix is None else f"{self.family} {self.suffix}"

    @property
    def postscript(self) -> str:
        """PostScript name ufo2ft writes from the typographic family and style, names joined without spaces (`BannaiOutline-Regular`)."""
        normalized: str = normalizeStringForPostscript(normalizeNameForPostscript(f"{self.typographic}-{self.style}"))
        return normalized


class Face(_Named, frozen=True, kw_only=True):
    """Text face with weight, width, treatments, and value overrides, its genre filled from its family."""

    weight: Weight = 400
    width: WidthClass = WidthClass.NORMAL
    treatments: tuple[Treatments, ...] = ()
    values: Values = Values()
    genre: Genres = TextNaskh()

    @property
    def dotted(self) -> Code | None:
        """Reference letter for measuring separate dots."""
        return None if isinstance(self.genre, DotMatrix) or any(treatment.pieced for treatment in self.treatments) else self.genre.script.dotted


class OrnamentFace(_Named, frozen=True, kw_only=True):
    """Ornament face re-encoded from a first Private Use code point."""

    first: Code = 0xE000


type Faces = Face | OrnamentFace

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Advance",
    "Arrangement",
    "Band",
    "BlackNaskh",
    "Code",
    "Contour",
    "Derived",
    "Diwani",
    "DotMatrix",
    "Em",
    "Face",
    "Faces",
    "Foot",
    "Genre",
    "Genres",
    "Kufi",
    "OrnamentFace",
    "Ratio",
    "Recipe",
    "Ringed",
    "Ruqah",
    "Script",
    "Segmented",
    "Shadow",
    "Sheared",
    "Style",
    "TextNaskh",
    "Thuluth",
    "Treatment",
    "Treatments",
    "Values",
    "Weight",
]
