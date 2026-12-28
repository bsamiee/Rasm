"""What a built font is checked for, and the shaping of it a person approved, in the JSON Fontspector and fontbakery read."""

from collections.abc import Callable, Collection, Iterable, Iterator
from dataclasses import dataclass
from enum import auto, StrEnum
from functools import cache, cached_property, partial, reduce
import sys
from typing import override, Self
lazy from heapq import nlargest
lazy from itertools import combinations, pairwise, product, zip_longest
lazy import math
lazy from operator import gt, lt
lazy from pathlib import Path
lazy import re
lazy import subprocess
lazy from tempfile import TemporaryDirectory
lazy from unicodedata import decimal

import msgspec
lazy from expression.extra.result import catch
lazy from fontTools.ttLib.tables.otTables import LigatureSubst
lazy import numpy
lazy import ots
lazy from pathops import PathOpsError
lazy import shapely

lazy from rasm.fonts.corpora import Corpus, mark_runs
lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.drawing.lines import grown, stands_clear
lazy from rasm.fonts.faces import Face, OrnamentFace
lazy from rasm.fonts.opentype import OpenTypeFont, PositionedGlyph
lazy from rasm.fonts.scripts.joining import JoiningType
lazy from rasm.fonts.sources.glyphs import Glyph, Side
lazy from rasm.fonts.sources.lookups import native_layout, subtables
lazy from rasm.fonts.sources.names import GlyphName
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

_DOTS = (0.25, 3.5)

_JOINER = "\N{ZERO WIDTH JOINER}"

# --- [TYPES] ----------------------------------------------------------------------------

# --- [FINDINGS]


class Check(StrEnum):
    """Checks of a font, each measured by the face's own proportions.

    Attributes:
        SHAPING: Every approved text shapes as approved and to no forbidden glyph.
        MISSING_GLYPHS: No text shapes to the missing glyph.
        CHARACTERS: Every required character is mapped, and no unexpected one is.
        MARK_CLEARANCE: Marks stand clear of every glyph but their own letter, and dots of every other letter.
        MARK_DISTANCE: Marks a word moves off their seats stand near what keeps them from there.
        LETTER_CLEARANCE: Letters that do not join stand clear of each other.
        MARK_SIDE: Marks under a letter sit under the baseline.
        MARK_LINE: Single marks over one letter share one foot line.
        LIGATURES: Ligatures fill enough of their letters' area and of their advance.
        JOIN_KERNING: Kerning moves no two joined letters.
        JOINS: Joins composited glyph by glyph look as dense as the joined outline.
        DIGITS: No two digits of one language look alike.
        LINE_METRICS: The line height is inside its band, and the Windows metrics cover every glyph and text.
        DOTS: Every letter form keeps its original's dots and hamzas.
        SANITIZER: The OpenType Sanitizer browsers run accepts the font.
        FONTSPECTOR: Fontspector's Universal profile passes the font beside its family, through the `fontspector` program on `PATH`.
    """

    SHAPING = auto()
    MISSING_GLYPHS = auto()
    CHARACTERS = auto()
    MARK_CLEARANCE = auto()
    MARK_DISTANCE = auto()
    LETTER_CLEARANCE = auto()
    MARK_SIDE = auto()
    MARK_LINE = auto()
    LIGATURES = auto()
    JOIN_KERNING = auto()
    JOINS = auto()
    DIGITS = auto()
    LINE_METRICS = auto()
    DOTS = auto()
    SANITIZER = auto()
    FONTSPECTOR = auto()

    @classmethod
    def of(cls, face: Face | OrnamentFace, /) -> tuple[Check, ...]:
        """Returns the checks a face's drawing can pass: an ornament face holds no letters, letters drawn as rings or in pieces composite no solid join, and slanted letters or ones drawn in pieces lose the original's dot shapes."""
        match face:
            case Face(effects=effects, dotted=dotted, italic_angle=angle):
                solid = all(effect.solid for effect in effects)
                left_out = {*(() if solid else (cls.JOINS,)), *(() if solid and dotted is not None and not angle else (cls.DOTS,))}
                return tuple(check for check in cls if check not in left_out)
            case OrnamentFace():
                return cls.CHARACTERS, cls.LINE_METRICS, cls.SANITIZER, cls.FONTSPECTOR


class Finding(msgspec.Struct, frozen=True, kw_only=True):
    """What a font misses, lengths in units of the font and so of the UFO built beside it.

    Attributes:
        check: Check that found it.
        subject: Glyphs, characters, word or table it was measured on.
        measured: What the font has.
        bound: What the check asks for.
        text: Text that shows it, `None` where the subject shows it alone.
    """

    check: Check
    subject: str
    measured: float | str
    bound: float | str
    text: str | None = None

    @override
    def __str__(self) -> str:
        """Returns the finding as a line for a person."""
        place = self.subject if self.text is None else f"{self.subject} in {self.text}"
        measured, bound = (value if isinstance(value, str) else f"{value:.4g}" for value in (self.measured, self.bound))
        return f"{self.check} {place}: {measured}, asked {bound}"


# --- [APPROVALS]


class ShapingTest(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Input text, the language it shapes under, and the glyph list its shaping must equal."""

    input: str
    expectation: str
    language: str | None = None


class ShapingConfiguration(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Glyphs no test may shape to."""

    forbidden_glyphs: tuple[str, ...] = ()


class ShapingTests(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Shaping tests of a font and what holds for all of them."""

    configuration: ShapingConfiguration = ShapingConfiguration()
    tests: tuple[ShapingTest, ...]

    @classmethod
    def of(cls, font: OpenTypeFont, corpus: Corpus, /) -> Self:
        """Records how a font shapes every corpus line under each corpus language, its missing glyph forbidden."""
        return cls(
            configuration=ShapingConfiguration(forbidden_glyphs=font.order[:1]),
            tests=tuple(ShapingTest(input=line, expectation=font.shaped(line, language=language).serialized, language=language) for line, language in product(corpus.lines, corpus.languages)),
        )

    @classmethod
    def decoded(cls, raw: bytes, /) -> Outcome[Self]:
        """Decodes shaping test JSON.

        Returns:
            Ok(tests), `INVALID` for malformed JSON or invalid field values.
        """
        return catch(msgspec.json.Decoder(cls).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.INVALID, "shaping tests"))

    @property
    def encoded(self) -> bytes:
        """Indented JSON with sorted mapping keys and a final newline, equal records giving equal bytes."""
        return msgspec.json.format(msgspec.json.encode(self, order="deterministic")) + b"\n"

    def regressions(self, font: OpenTypeFont, /) -> tuple[Finding, ...]:
        """Returns each word a font shapes apart from its test, with its language and the glyphs of both, then each forbidden glyph a test shapes to. Tests recorded from the last release compare two releases."""
        forbidden, finding = frozenset(self.configuration.forbidden_glyphs), partial(Finding, check=Check.SHAPING)
        runs = tuple((test, font.shaped(test.input, language=test.language)) for test in self.tests)
        return (
            *(
                finding(subject=f"{word[1]} under {test.language or 'dflt'}", measured="|".join(now) or "no glyph", bound="|".join(then) or "no glyph", text=test.input)
                for test, run in runs
                if run.serialized != test.expectation
                for shaped, approved in ((_by_word(test.input, run.serialized), _by_word(test.input, test.expectation)),)
                for word in sorted(shaped.keys() | approved.keys())
                for now, then in ((shaped.get(word, ()), approved.get(word, ())),)
                if now != then
            ),
            *(finding(subject=name, measured="shaped", bound="forbidden", text=test.input) for test, run in runs for name in dict.fromkeys(run.names) if name in forbidden),
        )


def _by_word(text: str, serialized: str, /) -> dict[tuple[int, str], tuple[str, ...]]:
    """Glyphs of a serialized run by the word their cluster starts in, a space with the word before it."""
    words = tuple((len(text[: found.start()].encode()), found[0]) for found in re.finditer(r"\S+", text))
    clusters = ((int(cluster[1]) if (cluster := re.search(r"=(\d+)", glyph)) else 0, glyph) for glyph in serialized.split("|"))
    return grouped((max((word for word in words if word[0] <= cluster), default=(0, text)), glyph) for cluster, glyph in clusters)


# --- [SUBJECTS]

type _Breach = tuple[str, float | str, float | str, str | None]


class _Result(msgspec.Struct, frozen=True, kw_only=True):
    severity: str
    code: str | None = None
    message: str | None = None


class _Checked(msgspec.Struct, frozen=True, kw_only=True):
    check_id: str
    subresults: tuple[_Result, ...] = ()


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    """Fontspector's checks by the file or folder they ran on, then by profile section."""

    results: frozendict[str, frozendict[str, tuple[_Checked, ...]]]


@dataclass(frozen=True, kw_only=True)
class _Letters:
    """Glyphs of a font parted into bodies and dots, none apart where its letters are drawn in pieces."""

    font: OpenTypeFont
    pieced: bool = False

    @cached_property
    def nuqta(self) -> float:
        """Median area of the pieces apart from the largest across the mapped letters, the dot most of them draw."""
        return 0.0 if self.pieced else measures.middle(tuple(piece.area for code, name in self.font.encoded.items() if chr(code).isalpha() for piece in self.font.outline(name).groups[1:]))

    @cached_property
    def split(self) -> Callable[[str], tuple[Outline, tuple[Outline, ...]]]:
        """Body of a glyph and its dots and hamzas, a piece over 3.5 nuqtas a split body part and one under a quarter a fragment."""
        return cache(lambda name: measures.dotted(Glyph(name=GlyphName.parse(name), advance=self.font.tables["hmtx"][name][0], outline=self.font.outline(name)), self.nuqta, _DOTS))


@dataclass(frozen=True, kw_only=True)
class _Subject:
    """Font under check with what it is checked against and the readings its checks share."""

    font: OpenTypeFont
    face: Face | OrnamentFace
    original: OpenTypeFont
    approved: ShapingTests | None
    family: Collection[OpenTypeFont]
    shapers: tuple[str, ...]

    @cached_property
    def letters(self) -> _Letters:
        """Letters of the font."""
        return _Letters(font=self.font, pieced=isinstance(self.face, OrnamentFace) or self.face.dotted is None)

    def lines(self, *texts: tuple[str, ...]) -> Iterator[tuple[str, str | None]]:
        """Each text once under each language of the corpus."""
        return ((text, language) for text in dict.fromkeys(*kind for kind in texts) for language in self.face.coverage.corpus.languages)


# --- [OPERATIONS] -----------------------------------------------------------------------


def checked(
    font: OpenTypeFont,
    face: Face | OrnamentFace,
    /,
    *,
    original: OpenTypeFont,
    approved: ShapingTests | None = None,
    family: Collection[OpenTypeFont] = (),
    checks: Collection[Check] = tuple(Check),
    shapers: tuple[str, ...] = ("ot", *(("coretext",) if sys.platform == "darwin" else ())),
) -> Outcome[tuple[Finding, ...]]:
    """Runs the checks a face can pass on a font built for it and collects what each finds.

    What a check needs and lacks is a finding of its own: approved shaping, a shaper HarfBuzz was built without, the `fontspector` program. Leave the check out of `checks` to do without it.

    Args:
        font: Built font.
        face: Face the font was built to, whose texts it is shaped with.
        original: Font the face was built from.
        approved: Approved shaping.
        family: Other fonts of the family, which Fontspector reads beside it.
        checks: Checks to run, every one that applies to the face by default.
        shapers: HarfBuzz shapers `Check.MISSING_GLYPHS` shapes under.

    Returns:
        Ok(findings) in `Check` order, empty for a font that passes, `FAILED` for an outline skia-pathops refuses.
    """
    subject = _Subject(font=font, face=face, original=original, approved=approved, family=family, shapers=shapers)
    return catch(tuple[Finding, ...], exception=PathOpsError)(
        Finding(check=check, subject=where, measured=measured, bound=bound, text=text) for check in Check.of(face) if check in checks for where, measured, bound, text in _MEASURES[check](subject)
    ).map_error(partial(Fault.of, Reason.FAILED, face.postscript))


# --- [TEXT]


def _shaping(subject: _Subject, /) -> Iterable[_Breach]:
    if subject.approved is None:
        return (("every text", "unapproved", "approved", None),)
    return ((found.subject, found.measured, found.bound, found.text) for found in subject.approved.regressions(subject.font))


def _missing_glyphs(subject: _Subject, /) -> Iterable[_Breach]:
    """Characters of each text that shape to the missing glyph under each shaper and language, a shaper HarfBuzz lacks its own finding."""
    font = subject.font

    def missing(text: str, language: str | None, shaper: str, /) -> Iterable[_Breach]:
        try:
            run = font.shaped(text, language=language, shapers=(shaper,))
        except RuntimeError as error:
            return ((shaper, str(error), "available shaper", None),)
        lost = (text.encode()[glyph.cluster :].decode()[0] for glyph in run.glyphs if glyph.name == font.order[0])
        return ((f"U+{ord(character):04X} under {shaper} {language or 'dflt'}", "no glyph", "a glyph", text) for character in lost)

    return dict.fromkeys(row for shaper in subject.shapers for text, language in subject.lines(subject.face.coverage.corpus.lines) for row in missing(text, language, shaper))


def _characters(subject: _Subject, /) -> Iterable[_Breach]:
    coverage, codes = subject.face.coverage, subject.font.encoded.keys()
    return (
        *((f"U+{code:04X}", "unmapped", "required", None) for code in coverage.missing(codes)),
        *((f"U+{code:04X}", "mapped", "required or in a kept block", None) for code in coverage.unexpected(codes)),
    )


# --- [CLEARANCE]


def _mark_clearance(subject: _Subject, /) -> Iterable[_Breach]:
    """Lowest gap of each mark, and of each dot, to each glyph beside it, over the letter and mark matrix, letter pairs alone and between two dual-joining letters, and whole words. Digits a number sign encloses stand as near to it as they are drawn."""
    font, corpus, split = subject.font, subject.face.coverage.corpus, subject.letters.split
    marks = frozenset(name for name in font.marks if all(decimal(chr(code), None) is None for code in GlyphName.parse(name).codes))
    minimum = subject.face.proportions.clearance * font.upem
    gap = cache(lambda piece, name, dx, dy: piece.shifted(dx, dy).gap(font.outline(name)))
    around = next((chr(code) for code in corpus.letters if JoiningType.of(code) is JoiningType.DUAL), None)
    return _worst(
        (" ".join(sorted((glyph.name, other.name))), apart, reach, text)
        for text in dict.fromkeys((*corpus.matrix, *corpus.pairs(), *corpus.pairs(around), *corpus.word_runs))
        for line in dict.fromkeys(font.inked(text, language) for language in corpus.languages)
        for glyph, _ in line
        for pieces, reaches in (((font.outline(glyph.name),), (minimum, 0.0)) if glyph.name in marks else (split(glyph.name)[1], (0.0, -math.inf)),)
        for piece in pieces
        if (box := piece.bounds)
        for other, extent in line
        if other is not glyph
        and box.shifted(glyph.x, glyph.y).grown(reach := reaches[other.cluster == glyph.cluster]) & extent
        and (apart := gap(piece, other.name, glyph.x - other.x, glyph.y - other.y)) < reach
    )


def _mark_distance(subject: _Subject, /) -> Iterable[_Breach]:
    """How far each mark of a word could go back toward the height its letter alone seats it at, without the other marks of a ligature, and still keep the clearance off every other glyph."""
    font, proportions = subject.font, subject.face.proportions
    clearance, bound, grain = (share * font.upem for share in (proportions.clearance, proportions.mark_distance, 0.005))
    around = cache(lambda name: grown((font.outline(name).region,), clearance - 1))
    alone = cache(lambda text, language: tuple(_marked(font, text, language))[:1])

    def seats(letters: tuple[PositionedGlyph, ...], typed: str, language: str | None, /) -> Iterator[float]:
        """Height each mark stands at over its letter alone, none where the font draws the letter otherwise then."""
        form, parts = GlyphName.parse(letters[0].name).form, tuple(mark_runs(typed))
        texts = ("".join(part for other, (carried, part) in enumerate(parts) if other == place or not carried) for place, (marked, _) in enumerate(parts) if marked)
        return (
            mark.y - held[0].y
            for text in texts
            for held, marks, _ in alone(f"{_JOINER * form.right}{text}{_JOINER * form.left}", language)
            if [glyph.name for glyph in held] == [glyph.name for glyph in letters]
            for mark in marks
        )

    def free(glyph: PositionedGlyph, away: float, others: Iterable[PositionedGlyph], /) -> float:
        """Way back that is clear, of the distance a glyph stands from its seat."""
        ways = numpy.append(numpy.arange(grain, abs(away), grain), abs(away))
        moves = numpy.column_stack((numpy.full_like(ways, glyph.x), glyph.y - math.copysign(1.0, away) * ways))
        clear = numpy.logical_and.reduce([stands_clear(font.outline(glyph.name).region, around(other.name), numpy.array(((other.x, other.y),)), moves)[0] for other in others])
        return float(ways[-1] if clear.all() else ways[clear.argmin()] - grain)

    return _worst(
        (mark.name, back, bound, text)
        for text, language in subject.lines(subject.face.coverage.corpus.word_runs)
        for letters, marks, typed in _marked(font, text, language)
        for held in (tuple(seats(letters, typed, language)),)
        if len(held) == len(marks)
        for mark, seat in zip(marks, held, strict=True)
        if abs(away := mark.y - letters[0].y - seat) > grain and (back := free(mark, away, (glyph for glyph, _ in font.inked(text, language) if glyph is not mark and glyph not in letters))) > bound
    )


def _letter_clearance(subject: _Subject, /) -> Iterable[_Breach]:
    """Least gap between the bodies of each two neighboring glyphs that do not join, over the prose, marked, word, and ZWNJ lines."""
    font, corpus, split, clearance = subject.font, subject.face.coverage.corpus, subject.letters.split, subject.face.proportions.clearance * subject.font.upem

    @cache
    def apart(left: str, right: str, dx: float, dy: float, /) -> float:
        return split(left)[0].gap(split(right)[0].shifted(dx, dy))

    return _worst(
        (f"{a.name} {b.name}", distance, clearance, text)
        for text, language in subject.lines(corpus.plain, corpus.marked, corpus.words, corpus.zwnj)
        for a, b in pairwise(glyph for glyph, _ in font.inked(text, language) if glyph.name not in font.marks)
        if not _joined(a.name, b.name) and (distance := apart(a.name, b.name, b.x - a.x, b.y - a.y)) < clearance
    )


# --- [MARKS]


def _mark_side(subject: _Subject, /) -> Iterable[_Breach]:
    """Top of each mark under a letter or ligature, held at the baseline."""
    font = subject.font
    below = frozenset(name for name in font.marks if (codes := GlyphName.parse(name).codes) and Side.of(codes[0]) is Side.BELOW)
    return _worst(
        (glyph.name, box.ymax, 0.0, text)
        for text, language in subject.lines(subject.face.coverage.corpus.matrix, subject.face.coverage.corpus.ligatures)
        for glyph, box in font.inked(text, language)
        if glyph.name in below and box.ymax > 0
    )


def _mark_line(subject: _Subject, /) -> Iterable[_Breach]:
    """Spread of the feet of the single marks over each letter form."""
    font, corpus, tolerance = subject.font, subject.face.coverage.corpus, subject.face.proportions.mark_line * subject.font.upem
    stacks = ("", *(vowel for vowel in corpus.vowels if len(vowel) == 1 and Side.of(ord(vowel)) is Side.ABOVE))
    return dict.fromkeys(
        (_letter(font, form, language), spread, tolerance, form)
        for code in corpus.letters
        for language in corpus.languages
        for form, *marked in zip(*(corpus.forms(code, stack) for stack in stacks), strict=True)
        if (feet := tuple(box.ymin for text in marked for glyph, box in font.inked(text, language) if glyph.name in font.marks)) and (spread := max(feet) - min(feet)) > tolerance
    )


# --- [JOINS]


def _join_kerning(subject: _Subject, /) -> Iterable[_Breach]:
    """Difference `kern` makes to the distance between two joined letters."""
    font, corpus = subject.font, subject.face.coverage.corpus

    def steps(text: str, language: str | None, features: frozendict[str, bool], /) -> tuple[tuple[str, float], ...]:
        letters = (glyph for glyph in font.shaped(text, language=language, features=features).glyphs if glyph.name not in font.marks)
        return tuple((f"{a.name} {b.name}", b.x - a.x) for a, b in pairwise(letters) if _joined(a.name, b.name))

    return dict.fromkeys(
        (pair, on - off, 0.0, text)
        for text, language in subject.lines(corpus.plain, corpus.marked, corpus.zwnj, corpus.words)
        for (pair, on), (_, off) in zip(steps(text, language, frozendict()), steps(text, language, frozendict(kern=False)), strict=False)
        if on != off
    )


def _joins(subject: _Subject, /) -> Iterable[_Breach]:
    """Lowest and highest density of a pixel column over a join, composited glyph by glyph against the joined outline, abutting edges short under it and overlaps twice over it."""
    font, (least, most) = subject.font, subject.face.proportions.join_density

    def ratios(line: tuple[tuple[str, shapely.Geometry, Box], ...], size: int, /) -> Iterator[tuple[float, str]]:
        unit, box = font.upem / size, reduce(Box.__or__, (extent for _, _, extent in line))
        left, bottom, right, top = math.floor(box.xmin / unit), math.floor(box.ymin / unit), math.ceil(box.xmax / unit), math.ceil(box.ymax / unit)
        rows = unit * numpy.arange(bottom, top)
        return (
            (float((1 - numpy.prod(1 - shares, axis=0)).sum()) * unit * unit / whole, " ".join(name for name, _ in parts))
            for column in Box(xmin=left * unit, ymin=bottom * unit, xmax=right * unit, ymax=top * unit).strips(right - left)
            for frame in (shapely.box(*msgspec.structs.astuple(column)),)
            if len(parts := tuple((name, part) for name, region, extent in line if extent & column and (part := shapely.intersection(region, frame)).area)) > 1
            if (whole := shapely.union_all([part for _, part in parts]).area)
            for shares in (
                shapely.area(
                    shapely.intersection(numpy.array([part for _, part in parts])[:, None], shapely.box(numpy.full_like(rows, column.xmin), rows, numpy.full_like(rows, column.xmax), rows + unit))
                )
                / (unit * unit),
            )
        )

    return (
        (f"{names} at {size} ppem", density, limit, text)
        for text in subject.face.coverage.corpus.joins
        for lines in (
            tuple(
                tuple((glyph.name, shapely.transform(font.outline(glyph.name).region, lambda points, at=(glyph.x, glyph.y): points + at), extent) for glyph, extent in line)
                for line in dict.fromkeys(font.inked(text, language) for language in subject.face.coverage.corpus.languages)
                if line
            ),
        )
        for size in subject.face.proportions.join_sizes
        if (found := tuple(*ratios(line, size) for line in lines))
        for (density, names), limit, breached in ((min(found), least, lt), (max(found), most, gt))
        if breached(density, limit)
    )


# --- [GLYPHS]


def _ligatures(subject: _Subject, /) -> Iterable[_Breach]:
    """Filled area of each GSUB ligature as a share of its letters' summed area, and its span as a share of its advance."""
    font, tables, share = subject.font, subject.font.tables, subject.face.proportions.ligature_area
    _, _, lookups = native_layout(tables.get("GSUB"))
    ligatures = dict.fromkeys(
        (tables["hmtx"][rule.LigGlyph][0], tuple(font.order[tables.getGlyphID(name)] for name in (rule.LigGlyph, first, *rule.Component)))
        for lookup in lookups
        for sub in subtables(lookup)
        if isinstance(sub, LigatureSubst)
        for first, rules in sub.ligatures.items()
        for rule in rules
    )
    return dict.fromkeys(
        (f"{target} {aspect}", measured / reference, share, None)
        for advance, (target, *parts) in ligatures
        for drawing in (font.outline(target),)
        for aspect, measured, reference in (("area", drawing.area, math.fsum(font.outline(part).area for part in parts)), ("span", drawing.bounds.width if drawing.bounds else 0.0, advance))
        if measured < share * reference
    )


def _digits(subject: _Subject, /) -> Iterable[_Breach]:
    """Overlap of every two digits of one language."""
    font, bound = subject.font, subject.face.proportions.digit_overlap
    digits = grouped((code - digit, name) for code, name in sorted(font.encoded.items()) if (digit := decimal(chr(code), None)) is not None)
    return ((f"{a} {b}", overlap, bound, None) for family in digits.values() for a, b in combinations(family, 2) if (overlap := font.outline(a).overlap(font.outline(b))) >= bound)


def _dots(subject: _Subject, /) -> Iterable[_Breach]:
    """Pieces apart from the body of each letter form both fonts draw, paired in size order, held where either of a pair is a dot or hamza: one the other font lacks, one paired with a piece outside the dot sizes, or one of another elongation, told as each dot's length over its width."""
    font, original, corpus, factor = subject.font, subject.original, subject.face.coverage.corpus, subject.face.proportions.dot_elongation
    low, high = _DOTS[0] / factor, _DOTS[1] * factor
    pairs = dict.fromkeys(
        (name, former)
        for code in corpus.letters
        for form in corpus.forms(code)
        for language in corpus.languages
        if (name := _letter(font, form, language)) != font.order[0] and (former := _letter(original, form, language)) != original.order[0]
    )

    def shapes(letters: _Letters, name: str, /) -> tuple[tuple[float, float, bool], ...]:
        pieces, (_, dots) = letters.font.outline(name).groups, letters.split(name)
        body = reachable(pieces[:1], lambda piece: (other for other in pieces if other is not piece and piece.gap(other) < 1))
        return tuple((piece.area / letters.nuqta if letters.nuqta else math.inf, piece.elongation, piece in dots and piece not in body) for piece in pieces[1:])

    def told(pieces: tuple[tuple[float, float, bool], ...], /) -> str:
        return " ".join(f"{elongation:.2f}" for _, elongation, dot in pieces if dot) or "no dot"

    built, previous = (cache(partial(shapes, letters)) for letters in (subject.letters, _Letters(font=original)))
    return (
        (name, measured, bound, None)
        for name, former in pairs
        for mine, theirs in ((built(name), previous(former)),)
        if any(
            not low <= min(size, former_size) <= max(size, former_size) <= high or max(elongation, former_elongation) >= factor * min(elongation, former_elongation)
            for (size, elongation, dot), (former_size, former_elongation, former_dot) in zip_longest(mine, theirs, fillvalue=(0.0, 0.0, False))
            if dot or former_dot
        )
        for measured, bound in (map(told, (mine, theirs)),)
    )


# --- [FONT]


def _line_metrics(subject: _Subject, /) -> Iterable[_Breach]:
    """Line height outside its band, an ornament face's being its original's, and the farthest drawing past each Windows metric."""
    font, original, corpus, metrics = subject.font, subject.original, subject.face.coverage.corpus, subject.font.metrics
    low, high = (share * font.upem for share in (subject.face.proportions.line_height if isinstance(subject.face, Face) else (original.metrics.line_height / original.upem,) * 2))
    extents = (
        *((f" of {name}", None, box) for name in font.order if (box := font.outline(name).bounds)),
        *(("", text, box) for text, language in subject.lines(corpus.lines, corpus.matrix) if (box := font.ink_bounds(text, language))),
    )
    over = ((f"win ascent{glyph}", metrics.win_ascent, box.ymax, text) for glyph, text, box in extents if box.ymax > metrics.win_ascent)
    under = ((f"win descent{glyph}", metrics.win_descent, -box.ymin, text) for glyph, text, box in extents if -box.ymin > metrics.win_descent)
    return (
        *(("line height", metrics.line_height, bound, None) for bound in (min(max(metrics.line_height, low), high),) if abs(bound - metrics.line_height) >= 1),
        *nlargest(1, over, key=lambda breach: breach[2]),
        *nlargest(1, under, key=lambda breach: breach[2]),
    )


def _sanitizer(subject: _Subject, /) -> Iterable[_Breach]:
    with TemporaryDirectory() as folder:
        path = Path(folder, "font.ttf")
        path.write_bytes(subject.font.data)
        result = ots.sanitize(str(path), capture_output=True)
    refusal = result.stderr.decode(errors="replace").replace(str(path), "font").strip()
    return () if result.returncode == 0 else (("font", refusal or f"exit {result.returncode}", "accepted", None),)


def _fontspector(subject: _Subject, /) -> Iterable[_Breach]:
    """Failures on the font and on the folder of its family, an ornament set free to draw every tile at one advance without being monospaced."""
    exempt = {"opentype/monospace"} if isinstance(subject.face, OrnamentFace) else set[str]()
    with TemporaryDirectory() as folder:
        home = Path(folder).resolve()
        fonts = (*subject.family, subject.font)
        paths = tuple(home / f"{font.tables['name'].getDebugName(6) or index}.ttf" for index, font in enumerate(fonts))
        for path, font in zip(paths, fonts, strict=True):
            path.write_bytes(font.data)
        try:
            report = msgspec.json.decode(subprocess.run(("fontspector", "--quiet", "--skip-network", "--json", "-", *dict.fromkeys(paths)), capture_output=True).stdout, type=_Report)
        except (OSError, msgspec.DecodeError) as error:
            return (("report", str(error), "readable", None),)
    return (
        (check.check_id, " ".join(f"{result.severity} {result.code or ''} {result.message or ''}".split()), "at most WARN", None)
        for place in (paths[-1], home)
        for section in report.results.get(str(place), {}).values()
        for check in section
        if check.check_id not in exempt
        for result in check.subresults
        if result.severity in {"FAIL", "ERROR", "FATAL"}
    )


# --- [READINGS]


def _worst(rows: Iterable[tuple[str, float, float, str]], /) -> Iterator[_Breach]:
    """The row farthest off its bound of each subject."""
    return (max(held, key=lambda row: abs(row[1] - row[2])) for held in grouped((row[0], row) for row in rows).values())


def _marked(font: OpenTypeFont, text: str, language: str | None, /) -> Iterator[tuple[tuple[PositionedGlyph, ...], tuple[PositionedGlyph, ...], str]]:
    """Glyphs of each letter or ligature of a right-to-left text that carries marks, its marks in the order they are typed, and the characters of both."""
    glyphs, typed = tuple(glyph for glyph, _ in font.inked(text, language))[::-1], text.encode()
    starts = sorted({glyph.cluster for glyph in glyphs if glyph.name not in font.marks})
    for start, end in pairwise((*starts, len(typed))):
        letters, marks = (tuple(glyph for glyph in glyphs if start <= glyph.cluster < end and (glyph.name in font.marks) is carried) for carried in (False, True))
        if marks:
            yield letters, marks, typed[start:end].decode()


def _joined(left: str, right: str, /) -> bool:
    """Whether two glyphs side by side join, the left one joining the letter before it and the right one the letter after it, a join-causing glyph on both sides."""
    later, former = map(GlyphName.parse, (left, right))
    return all(joins or any(JoiningType.of(code) is JoiningType.CAUSING for code in name.codes) for name, joins in ((later, later.form.right), (former, former.form.left)))


def _letter(font: OpenTypeFont, form: str, language: str | None, /) -> str:
    """Drawn glyph the letter of a form run shapes to, the joiners before it and the marks after it passed over."""
    cluster = len(form.encode()) - len(form.lstrip(_JOINER).encode())
    found = max((glyph for glyph, _ in font.inked(form, language) if glyph.cluster <= cluster and glyph.name not in font.marks), key=lambda glyph: glyph.cluster, default=None)
    return font.order[0] if found is None else found.name


# --- [COMPOSITION] ----------------------------------------------------------------------

_MEASURES = frozendict[Check, Callable[[_Subject], Iterable[_Breach]]]({
    Check.SHAPING: _shaping,
    Check.MISSING_GLYPHS: _missing_glyphs,
    Check.CHARACTERS: _characters,
    Check.MARK_CLEARANCE: _mark_clearance,
    Check.MARK_DISTANCE: _mark_distance,
    Check.LETTER_CLEARANCE: _letter_clearance,
    Check.MARK_SIDE: _mark_side,
    Check.MARK_LINE: _mark_line,
    Check.LIGATURES: _ligatures,
    Check.JOIN_KERNING: _join_kerning,
    Check.JOINS: _joins,
    Check.DIGITS: _digits,
    Check.LINE_METRICS: _line_metrics,
    Check.DOTS: _dots,
    Check.SANITIZER: _sanitizer,
    Check.FONTSPECTOR: _fontspector,
})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Check", "Finding", "ShapingConfiguration", "ShapingTest", "ShapingTests", "checked"]
