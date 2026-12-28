"""Declared faces: names, weight, coverage, and the proportions every drawing step works to and every check measures against."""

from enum import StrEnum
from typing import Annotated, Self
lazy import math

import msgspec
from ufoLib2.objects.info import WidthClass
lazy from ufo2ft.fontInfoData import normalizeNameForPostscript, normalizeStringForPostscript

from rasm.records.fields import Name
from rasm.typography.scripts.coverage import Coverage
from rasm.typography.scripts.languages import Script

# --- [TYPES] ----------------------------------------------------------------------------

type Em = Annotated[float, msgspec.Meta(ge=0.0, le=4.0)]
type Ratio = Annotated[float, msgspec.Meta(gt=0.0)]
type Count = Annotated[int, msgspec.Meta(ge=1)]

# --- [PROPORTIONS]


class Proportions(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Measures a face is drawn to and checked against, a text Naskh's by default. Lengths are in em, and a stem height is the height of the script's stem letter.

    Attributes:
        alef_height: Height of the stem letter, `None` to keep the drawn size.
        line_pitch: Least and greatest distance between baselines.
        counter_width: Least width of the counters that close first, `None` to keep them.
        dot_gap: Least gap of a dot or hamza off its letter.
        dot_sizes: Areas read as one dot, in nuqtas.
        dot_elongation: Factor two shapes' elongations may differ by and still be one shape.
        dot_spread: Greatest factor a letter's dots are spread by to keep their gaps.
        tail_length: Longest final or isolated letter with a returning tail in stem heights, `None` to keep every tail.
        tail_step: Distance between the columns a tail is read at.
        tail_margin: Ends of a tail left out of its reading.
        tail_slope: Steepest rise of a stroke a tail is shortened along.
        tail_least: Share of that stroke a tail keeps.
        spurs_cut: Whether needle spurs under the join are cut.
        merge_distance: Distance under which two contour points become one.
        smooth_angle: Turn in degrees under which a contour point is dropped as a join of one curve.
        sliver: Mean stroke under which a piece is dropped.
        snap: Distance under which points of straight art share a coordinate, `None` to leave them.
        mark_weight: Stroke of a vowel over the stem's, `None` to hold the drawn one to `mark_weights`.
        mark_weights: Least and greatest stroke of a vowel over the stem's.
        least_mark_weight: Least stroke of a vowel in stem heights, `None` for no floor.
        stroke_tolerance: Share a mark's or digit's stroke may stray from its pen before it is redrawn.
        marks_kept: Whether marks the original draws stay as drawn.
        mark_gap: Gap between two stacked marks.
        mark_lifts: Farthest a mark moves off a neighbor that does not join its letter, and off one that does.
        mark_depth: Marks on one letter that move together.
        wide_marks: Vowel widths past which a mark is seated as a wide one.
        small_marks: Size of the marks Unicode names small beside their full forms.
        fatha_angle: Lean of the vowel stroke in degrees, `None` for the drawn one.
        fatha_length: Length of a drawn vowel stroke, `None` for 0.3 stem heights.
        sukun_counter: Least diameter of the counter of a sukun over the whole ring's, `None` to keep it.
        letter_mark_width: Greatest width of a letter drawn as a mark.
        letter_mark_height: Greatest height of a letter drawn as a mark in stem heights.
        clearance: Least gap between glyphs that do not join, their marks included.
        joined_dot_gap: Gap a dot keeps off a letter joined to its own.
        word_space_ratio: Word space over the gap inside words.
        word_space: Least and greatest word space.
        kern_tolerance: Difference from the gap after an upright letter that is left unkerned.
        kern_rows: Bands of the line two letters are compared in.
        kashida_length: Advance of one kashida.
        join_density: Least and greatest coverage of a pixel column over a join, composited glyph by glyph, against the joined outline.
        join_sizes: Pixel sizes the joins are composited at.
        proportional_digits: Whether digits default to proportional widths, the tabular ones reached by `tnum`.
        digit_bearing: Bearing of proportional digits, `None` for the drawn median.
        zero_width: Width of the zero in stem heights, `None` to keep it.
        digit_overlap: Overlap from which two digits read as one.
        word_ligature_size: Greatest width and height in stem heights of a word ligature set in rows.
        mark_line: Greatest spread of the feet of single marks over one letter.
        ligature_area: Least share of its letters' area, and of its own advance, a ligature fills.
    """

    alef_height: Em | None = 0.70
    line_pitch: tuple[Em, Em] = (1.70, 2.04)
    counter_width: Em | None = None
    dot_gap: Em = 1 / 24
    dot_sizes: tuple[Ratio, Ratio] = (0.6, 1.5)
    dot_elongation: Ratio = 1.5
    dot_spread: Ratio = 3.0
    tail_length: Ratio | None = None
    tail_step: Em = 0.004
    tail_margin: Em = 0.02
    tail_slope: Ratio = 0.35
    tail_least: Ratio = 0.5
    spurs_cut: bool = True
    merge_distance: Em = 0.004
    smooth_angle: float = 25.0
    sliver: Em = 0.004
    snap: Em | None = None
    mark_weight: Ratio | None = None
    mark_weights: tuple[Ratio, Ratio] = (0.48, 0.82)
    least_mark_weight: Ratio | None = 0.05
    stroke_tolerance: Ratio = 0.08
    marks_kept: bool = False
    mark_gap: Em = 0.03
    mark_lifts: tuple[Em, Em] = (0.1, 0.46)
    mark_depth: Count = 2
    wide_marks: Ratio = 1.15
    small_marks: Ratio = 0.75
    fatha_angle: float | None = None
    fatha_length: Em | None = None
    sukun_counter: Ratio | None = None
    letter_mark_width: Em = 0.42
    letter_mark_height: Ratio = 0.45
    clearance: Em = 0.03
    joined_dot_gap: Em = 0.015
    word_space_ratio: Ratio = 3.4
    word_space: tuple[Em, Em] = (0.213, 0.411)
    kern_tolerance: Em = 0.03
    kern_rows: Count = 32
    kashida_length: Em = 0.25
    join_density: tuple[Ratio, Ratio] = (0.87, 1.58)
    join_sizes: tuple[Count, ...] = (12, 16, 24, 96)
    proportional_digits: bool = False
    digit_bearing: Em | None = None
    zero_width: Ratio | None = None
    digit_overlap: Ratio = 0.9
    word_ligature_size: tuple[Ratio, Ratio] = (1.5, 1.6)
    mark_line: Em = 0.04
    ligature_area: Ratio = 0.5

    @property
    def join_overlap(self) -> float:
        """Least overlap in em each of two joined glyphs reaches into the other, two equal partial covers of one pixel at the smallest size compositing at the least join density."""
        return (1 - 2 * math.sqrt(1 - self.join_density[0])) / (2 * min(self.join_sizes))


class Genre(StrEnum):
    """Traditions of Arabic letters with the proportions each starts from."""

    TEXT_NASKH = "text-naskh", Proportions()
    BLACK_NASKH = "black-naskh", Proportions(mark_weights=(0.32, 0.57), least_mark_weight=None)
    THULUTH = "thuluth", Proportions(least_mark_weight=None)
    KUFI = "kufi", Proportions(alef_height=None, mark_weights=(0.30, 0.42), least_mark_weight=None, spurs_cut=False)
    RUQAH = "ruqah", Proportions(word_space_ratio=1.88, least_mark_weight=None, spurs_cut=False)
    DIWANI = "diwani", Proportions(word_space_ratio=1.88, least_mark_weight=None, spurs_cut=False)

    proportions: Proportions

    def __new__(cls, token: str, proportions: Proportions) -> Self:
        """Keeps a genre's proportions on its member."""
        genre = str.__new__(cls, token)
        genre._value_, genre.proportions = token, proportions
        return genre


class Effect(StrEnum):
    """Treatment of the letters, each with whether it leaves them solid and whether it draws them in pieces no dot stands apart from."""

    OUTLINE = "outline", False, False
    CONTOUR = "contour", False, True
    SHADOW = "shadow", False, True
    STENCIL = "stencil", False, True
    DOT_MATRIX = "dot-matrix", True, True

    solid: bool
    pieced: bool

    def __new__(cls, token: str, solid: bool, pieced: bool) -> Self:  # ruff: ignore[boolean-annotated-positional-parameter]
        """Keeps what an effect does to the letters on its member."""
        effect = str.__new__(cls, token)
        effect._value_, effect.solid, effect.pieced = token, solid, pieced
        return effect


# --- [FACES]


class _Named(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Face named by its family, its style, and a suffix naming a family of its own."""

    family: Name
    style: Annotated[str, msgspec.Meta(pattern=r"\A[A-Z][A-Za-z]*(?: [A-Z][A-Za-z]*)*\Z")]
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
    """Text face.

    Attributes:
        family: Family name.
        style: Style name (`Bold Italic`).
        suffix: Word that sets the face in a family of its own beside its family (`Outline`).
        weight: OpenType weight class.
        width: OpenType width class.
        italic_angle: Lean of the letters in degrees, positive to the left as Arabic italics lean.
        effects: Treatments the original draws its letters in.
        proportions: Measures the face is drawn to, one of `Genre`'s or a copy with changes.
        coverage: Languages and characters the face sets.
        script: Letters the drawing is measured by.
        units_per_em: Units per em of the drawn face.
        lowest_ppem: Lowest readable pixel size, `None` for the size at which its counters are a pixel wide.
        hinted: Whether ttfautohint hints the compiled font.
    """

    weight: Annotated[int, msgspec.Meta(ge=1, le=1000)] = 400
    width: WidthClass = WidthClass.NORMAL
    italic_angle: Annotated[float, msgspec.Meta(gt=-45.0, lt=45.0)] = 0.0
    effects: tuple[Effect, ...] = ()
    proportions: Proportions = Genre.TEXT_NASKH.proportions
    coverage: Coverage = Coverage()
    script: Script = Script()
    units_per_em: Count = 2048
    lowest_ppem: Count | None = None
    hinted: bool = False

    @property
    def dotted(self) -> int | None:
        """Letter whose dot is the face's nuqta, `None` where an effect draws letters in pieces."""
        return None if any(effect.pieced for effect in self.effects) else self.script.dotted


class OrnamentFace(_Named, frozen=True, kw_only=True):
    """Set of ornaments on Private Use code points.

    Attributes:
        family: Family name.
        style: Style name.
        suffix: Word that sets the face in a family of its own beside its family.
        first: Code point the first ornament without one of its own takes.
        word_space: Word space in em.
        duplicate_overlap: Overlap from which two drawings are one ornament.
        proportions: Measures the drawings are cleaned to.
        coverage: Characters the set can map.
    """

    first: Annotated[int, msgspec.Meta(ge=0, le=0x10FFFF)] = 0xE000
    word_space: Em = 0.217
    duplicate_overlap: Ratio = 0.998
    proportions: Proportions = Proportions(spurs_cut=False, sliver=0.001, snap=0.006)
    coverage: Coverage = Coverage(
        languages=(), characters=frozenset(), composites=(), excluded=frozendict(), blocks=frozenset({"Private Use Area", "Basic Latin", "Latin-1 Supplement", "General Punctuation"})
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Effect", "Face", "Genre", "OrnamentFace", "Proportions"]
