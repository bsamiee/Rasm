"""What a built font is checked for, and the shaping of it a person approved, in the JSON Fontspector and fontbakery read."""

from collections.abc import Callable, Collection, Iterable, Iterator
from dataclasses import dataclass
from enum import auto, StrEnum
from functools import cache, cached_property, partial, reduce
import sys
from typing import Self
lazy from heapq import nlargest
lazy from itertools import combinations, groupby, pairwise, product, zip_longest
lazy import math
lazy from operator import gt, lt
lazy from tempfile import NamedTemporaryFile
lazy from unicodedata import decimal

import msgspec
lazy from expression.extra.result import catch
lazy from fontTools.ttLib.tables.otTables import LigatureSubst
lazy import ots
lazy from pathops import PathOpsError

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.records.iterables import reachable
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face, OrnamentFace
lazy from rasm.typography.scripts.joining import JoiningType
lazy from rasm.typography.sources.glyphs import Side
lazy from rasm.typography.sources.lookups import native_layout, subtables
lazy from rasm.typography.sources.names import GlyphName
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [VALUES] ---------------------------------------------------------------------------

_DOTS = (0.25, 3.5)

# --- [TYPES] ----------------------------------------------------------------------------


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
    def of(cls, font: CompiledFont, corpus: Corpus, /) -> Self:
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

    def regressions(self, font: CompiledFont, /) -> tuple[tuple[str, str, str], ...]:
        """Returns each test a font shapes apart from its expectation and each forbidden glyph a test shapes to, as input, shaped glyphs, and bound."""
        forbidden = frozenset(self.configuration.forbidden_glyphs)
        runs = tuple((test, font.shaped(test.input, language=test.language)) for test in self.tests)
        return (
            *((test.input, run.serialized, test.expectation) for test, run in runs if run.serialized != test.expectation),
            *((test.input, name, "no forbidden glyph") for test, run in runs for name in run.names if name in forbidden),
        )


class Check(StrEnum):
    """Checks of a font, each measured by the face's own proportions.

    Attributes:
        SHAPING: Every approved text shapes as approved and to no forbidden glyph.
        MISSING_GLYPHS: No text shapes to the missing glyph.
        CHARACTERS: Every required character is mapped, and no unexpected one is.
        MARK_CLEARANCE: Marks stand clear of every glyph but their own letter, and dots of every other letter.
        LETTER_CLEARANCE: Letters that do not join stand clear of each other.
        MARK_SIDE: Marks under a letter sit under the baseline.
        MARK_LINE: Single marks over one letter share one foot line.
        LIGATURES: Ligatures fill enough of their letters' area and of their advance.
        JOIN_KERNING: Kerning moves no two joined letters.
        JOINS: Joins composited glyph by glyph look as dense as the joined outline.
        DIGITS: No two digits of one language look alike.
        LINE_METRICS: The line pitch is inside its band, and the Windows metrics cover every glyph and text.
        DOTS: Every letter form keeps its original's dots and hamzas.
        SANITIZER: The OpenType Sanitizer browsers run accepts the font.
    """

    SHAPING = auto()
    MISSING_GLYPHS = auto()
    CHARACTERS = auto()
    MARK_CLEARANCE = auto()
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

    @classmethod
    def of(cls, face: Face | OrnamentFace, /) -> tuple[Check, ...]:
        """Returns the checks a face's drawing can pass: an ornament face holds no letters, letters drawn as rings or in pieces composite no solid join, and slanted letters or ones drawn in pieces lose the original's dot shapes."""
        match face:
            case Face(effects=effects, dotted=dotted, italic_angle=angle):
                solid = all(effect.solid for effect in effects)
                left_out = {*(() if solid else (cls.JOINS,)), *(() if solid and dotted is not None and not angle else (cls.DOTS,))}
                return tuple(check for check in cls if check not in left_out)
            case OrnamentFace():
                return cls.CHARACTERS, cls.LINE_METRICS, cls.SANITIZER


class Finding(msgspec.Struct, frozen=True, kw_only=True):
    """What a font misses: the check, the glyphs, text or file it was measured on, and the measured value beside its bound."""

    check: str
    subject: str
    measured: float | str
    bound: float | str


type _Breach = tuple[str, float | str, float | str]


@dataclass(frozen=True, kw_only=True)
class _Letters:
    font: CompiledFont
    apart: bool = True

    @cached_property
    def nuqta(self) -> float:
        """Median area of the pieces apart from the largest across the mapped letters, the dot most of them draw."""
        return measures.middle(tuple(piece.area for code, name in self.font.encoded.items() if chr(code).isalpha() for piece in self.font.outline(name).groups[1:]))

    @cached_property
    def split(self) -> Callable[[str], tuple[Outline, tuple[Outline, ...]]]:
        """Body of a glyph and its dots and hamzas, the pieces apart from its largest of a quarter to 3.5 nuqtas off the baseline at its joining edges, a larger one a split body part, a smaller one a fragment, one crossing the baseline at a joining edge its stroke."""

        @cache
        def parted(name: str, /) -> tuple[Outline, tuple[Outline, ...]]:
            outline = self.font.outline(name)
            if not self.apart or not self.nuqta:
                return outline, ()
            form, advance = GlyphName.parse(name).form, self.font.tables["hmtx"][name][0]
            loose = tuple(piece for piece in outline.groups[1:] if _DOTS[0] * self.nuqta <= piece.area <= _DOTS[1] * self.nuqta and not measures.joining(form, advance, piece.bounds))
            return sum((piece for piece in outline.groups if piece not in loose), start=Outline()), loose

        return parted


@dataclass(frozen=True, kw_only=True)
class _Subject:
    """CompiledFont under check with what it is checked against and the readings its checks share."""

    font: CompiledFont
    face: Face | OrnamentFace
    original: CompiledFont
    corpus: Corpus
    approved: ShapingTests | None
    shapers: tuple[str, ...]

    @cached_property
    def letters(self) -> _Letters:
        """Letters of the font parted into bodies and dots, none apart where the face draws its letters in pieces."""
        return _Letters(font=self.font, apart=isinstance(self.face, Face) and self.face.dotted is not None)

    def lines(self, *texts: tuple[str, ...]) -> Iterator[tuple[str, str | None]]:
        """Each text once under each language of the corpus."""
        return ((text, language) for text in dict.fromkeys(text for kind in texts for text in kind) for language in self.corpus.languages)


# --- [OPERATIONS] -----------------------------------------------------------------------


def checked(
    font: CompiledFont,
    face: Face | OrnamentFace,
    /,
    *,
    original: CompiledFont,
    corpus: Corpus | None = None,
    approved: ShapingTests | None = None,
    checks: Collection[Check] = tuple(Check),
    shapers: tuple[str, ...] = ("ot", *(("coretext",) if sys.platform == "darwin" else ())),
) -> Outcome[tuple[Finding, ...]]:
    """Runs the checks a face can pass on a font built for it and collects what each finds.

    Args:
        font: Built font.
        face: Face the font was built to.
        original: Font the face was built from.
        corpus: Texts to shape, the ones of the face's languages where none are given.
        approved: Approved shaping, which `Check.SHAPING` finds nothing against where none is given.
        checks: Checks to run, every one that applies to the face by default.
        shapers: HarfBuzz shapers `Check.MISSING_GLYPHS` shapes under.

    Returns:
        Ok(findings) in `Check` order, empty for a font that passes, `FAILED` for an outline skia-pathops refuses.
    """
    subject = _Subject(font=font, face=face, original=original, corpus=face.coverage.corpus if corpus is None else corpus, approved=approved, shapers=shapers)
    return catch(tuple[Finding, ...], exception=PathOpsError)(
        Finding(check=check, subject=where, measured=measured, bound=bound) for check in Check.of(face) if check in checks for where, measured, bound in _MEASURES[check](subject)
    ).map_error(partial(Fault.of, Reason.FAILED, face.postscript))


# --- [TEXT]


def _shaping(subject: _Subject, /) -> Iterable[_Breach]:
    return () if subject.approved is None else subject.approved.regressions(subject.font)


def _missing_glyphs(subject: _Subject, /) -> Iterable[_Breach]:
    """Missing glyphs of each text under each shaper and language, a shaper HarfBuzz lacks its own finding."""
    font = subject.font
    shaped = catch(font.shaped, exception=RuntimeError)
    return (
        (f"{text} under {shaper} {language or 'dflt'}", measured, bound)
        for shaper in subject.shapers
        for text, language in subject.lines(subject.corpus.lines)
        for measured, bound in (
            shaped(text, language=language, shapers=(shaper,)).map(lambda run: (float(run.names.count(font.order[0])), 0.0)).default_with(lambda error: (str(error), "available shaper")),
        )
        if measured != bound
    )


def _characters(subject: _Subject, /) -> Iterable[_Breach]:
    coverage, codes = subject.face.coverage, subject.font.encoded.keys()
    return (
        *((f"U+{code:04X}", "unmapped", "required") for code in coverage.missing(codes)),
        *((f"U+{code:04X}", "mapped", coverage.exclusion(code) or "required or in a kept block") for code in coverage.unexpected(codes)),
    )


# --- [CLEARANCE]


def _mark_clearance(subject: _Subject, /) -> Iterable[_Breach]:
    """Lowest gap of each mark, and of each dot, to each glyph beside it, over the letter and mark matrix, letter pairs alone and between two dual-joining letters, and whole words."""
    font, corpus, marks, split = subject.font, subject.corpus, subject.font.marks, subject.letters.split
    minimum = subject.face.proportions.clearance * font.upem
    gap = cache(lambda piece, name, dx, dy: piece.shifted(dx, dy).gap(font.outline(name)))
    around = next((chr(code) for code in corpus.letters if JoiningType.of(code) is JoiningType.DUAL), None)
    rows = (
        (tuple(sorted((glyph.name, other.name))), (apart / font.upem, reach / font.upem, text))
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
    return ((f"{' '.join(pair)} in {text}", measured, bound) for pair, (measured, bound, text) in _least_by_subject(rows))


def _letter_clearance(subject: _Subject, /) -> Iterable[_Breach]:
    """Least gap between the bodies of each two neighboring glyphs that do not join, over the prose, marked, word, and ZWNJ lines."""
    font, corpus, split, clearance = subject.font, subject.corpus, subject.letters.split, subject.face.proportions.clearance

    @cache
    def apart(left: str, right: str, dx: float, dy: float, /) -> float:
        return split(left)[0].gap(split(right)[0].shifted(dx, dy))

    rows = (
        ((a.name, b.name), (distance / font.upem, text))
        for text, language in subject.lines(corpus.plain, corpus.marked, corpus.words, corpus.zwnj)
        for a, b in pairwise(glyph for glyph, _ in font.inked(text, language) if glyph.name not in font.marks)
        if not _joined(a.name, b.name) and (distance := apart(a.name, b.name, b.x - a.x, b.y - a.y)) < clearance * font.upem
    )
    return ((f"{' '.join(pair)} in {text}", distance, clearance) for pair, (distance, text) in _least_by_subject(rows))


# --- [MARKS]


def _mark_side(subject: _Subject, /) -> Iterable[_Breach]:
    """Top of each mark under a letter or ligature, held at the baseline."""
    font = subject.font
    below = frozenset(name for name in font.marks if (codes := GlyphName.parse(name).codes) and Side.of(codes[0]) is Side.BELOW)
    rows = (
        (glyph.name, (box.ymax / font.upem, text))
        for text, language in subject.lines(subject.corpus.matrix, subject.corpus.ligatures)
        for glyph, box in font.inked(text, language)
        if glyph.name in below and box.ymax > 0
    )
    return ((f"{name} in {text}", top, 0.0) for name, (top, text) in _least_by_subject(rows))


def _mark_line(subject: _Subject, /) -> Iterable[_Breach]:
    """Spread of the feet of the single marks over each letter form."""
    font, corpus, tolerance = subject.font, subject.corpus, subject.face.proportions.mark_line
    stacks = ("", *(vowel for vowel in corpus.vowels if len(vowel) == 1 and Side.of(ord(vowel)) is Side.ABOVE))
    return dict.fromkeys(
        (_letter(font, form, language), spread / font.upem, tolerance)
        for code in corpus.letters
        for language in corpus.languages
        for form, *marked in zip(*(corpus.forms(code, stack) for stack in stacks), strict=True)
        if (feet := tuple(box.ymin for text in marked for glyph, box in font.inked(text, language) if glyph.name in font.marks)) and (spread := max(feet) - min(feet)) > tolerance * font.upem
    )


# --- [JOINS]


def _join_kerning(subject: _Subject, /) -> Iterable[_Breach]:
    """Difference `kern` makes to the distance between two joined letters."""
    font, corpus = subject.font, subject.corpus

    def steps(text: str, language: str | None, features: frozendict[str, bool], /) -> tuple[tuple[str, str, float], ...]:
        letters = (glyph for glyph in font.shaped(text, language=language, features=features).glyphs if glyph.name not in font.marks)
        return tuple((a.name, b.name, b.x - a.x) for a, b in pairwise(letters) if _joined(a.name, b.name))

    return dict.fromkeys(
        (f"{a} {b} in {text}", (on - off) / font.upem, 0.0)
        for text, language in subject.lines(corpus.plain, corpus.marked, corpus.zwnj, corpus.words)
        for (a, b, on), (_, _, off) in zip(steps(text, language, frozendict()), steps(text, language, frozendict(kern=False)), strict=False)
        if on != off
    )


def _joins(subject: _Subject, /) -> Iterable[_Breach]:
    """Lowest and highest density of a pixel column over a join, composited glyph by glyph against the joined outline, abutting edges short under it and overlaps twice over it."""
    font, (least, most) = subject.font, subject.face.proportions.join_density

    def ratios(line: tuple[tuple[Outline, Box], ...], size: int, /) -> Iterator[float]:
        unit, box = font.upem / size, reduce(Box.__or__, (extent for _, extent in line))
        left, bottom, right, top = math.floor(box.xmin / unit), math.floor(box.ymin / unit), math.ceil(box.xmax / unit), math.ceil(box.ymax / unit)
        return (
            math.fsum(1 - math.prod(1 - cell for cell in row) for row in zip(*(part.densities(column, top - bottom, axis=1) for part in parts), strict=True)) / whole
            for column in Box(xmin=left * unit, ymin=bottom * unit, xmax=right * unit, ymax=top * unit).strips(right - left)
            if len(parts := tuple(part for outline, extent in line if extent & column and (part := outline & column.outline))) > 1
            if (whole := math.fsum(Outline.union(*parts).densities(column, top - bottom, axis=1)))
        )

    return (
        (f"{text} at {size} ppem", measured, limit)
        for text in subject.corpus.joins
        for lines in (
            tuple(
                tuple((font.outline(glyph.name).shifted(glyph.x, glyph.y), extent) for glyph, extent in line)
                for line in dict.fromkeys(font.inked(text, language) for language in subject.corpus.languages)
                if line
            ),
        )
        for size in subject.face.proportions.join_sizes
        if (found := tuple(*ratios(line, size) for line in lines))
        for measured, limit, breached in ((min(found), least, lt), (max(found), most, gt))
        if breached(measured, limit)
    )


# --- [GLYPHS]


def _ligatures(subject: _Subject, /) -> Iterable[_Breach]:
    """Filled area of each GSUB ligature against its letters' summed area and its span against its advance."""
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
        (f"{target} {aspect}", measured / reference, share)
        for advance, (target, *parts) in ligatures
        for drawing in (font.outline(target),)
        for aspect, measured, reference in (("area", drawing.area, math.fsum(font.outline(part).area for part in parts)), ("span", drawing.bounds.width if drawing.bounds else 0.0, advance))
        if measured < share * reference
    )


def _digits(subject: _Subject, /) -> Iterable[_Breach]:
    """Overlap of every two digits of one language."""
    font, bound = subject.font, subject.face.proportions.digit_overlap
    digits = sorted((code - digit, name) for code, name in font.encoded.items() if (digit := decimal(chr(code), None)) is not None)
    return (
        (f"{a} {b}", overlap, bound)
        for _, family in groupby(digits, key=lambda entry: entry[0])
        for a, b in combinations((name for _, name in family), 2)
        if (overlap := font.outline(a).overlap(font.outline(b))) >= bound
    )


def _dots(subject: _Subject, /) -> Iterable[_Breach]:
    """Pieces apart from the body of each letter form both fonts draw, paired in size order, held where either of a pair is a dot or hamza: one the other font lacks, one paired with a piece outside the dot sizes, or one of another elongation, as both fonts' dot elongations."""
    font, original, corpus, factor = subject.font, subject.original, subject.corpus, subject.face.proportions.dot_elongation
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

    built, previous = (cache(partial(shapes, letters)) for letters in (subject.letters, _Letters(font=original)))
    return (
        (name, measured, bound)
        for name, former in pairs
        for mine, theirs in ((built(name), previous(former)),)
        if any(
            not low <= min(size, former_size) <= max(size, former_size) <= high or max(elongation, former_elongation) >= factor * min(elongation, former_elongation)
            for (size, elongation, dot), (former_size, former_elongation, former_dot) in zip_longest(mine, theirs, fillvalue=(0.0, 0.0, False))
            if dot or former_dot
        )
        for measured, bound in ((" ".join(f"{elongation:.2f}" for _, elongation, dot in pieces if dot) or "none" for pieces in (mine, theirs)),)
    )


# --- [FONT]


def _line_metrics(subject: _Subject, /) -> Iterable[_Breach]:
    """Line pitch in em outside its band, an ornament face's being its original's pitch, and the farthest drawing past each Windows metric."""
    font, original, corpus, metrics = subject.font, subject.original, subject.corpus, subject.font.metrics
    line = metrics.line_pitch / font.upem
    low, high = subject.face.proportions.line_pitch if isinstance(subject.face, Face) else (original.metrics.line_pitch / original.upem,) * 2
    extents = (
        *((name, box) for name in font.order if (box := font.outline(name).bounds)),
        *((text, box) for text, language in subject.lines(corpus.lines, corpus.matrix) if (box := font.extent(text, language))),
    )
    over = ((f"win ascent at {where}", box.ymax / font.upem, metrics.win_ascent / font.upem) for where, box in extents if box.ymax > metrics.win_ascent)
    under = ((f"win descent at {where}", -box.ymin / font.upem, metrics.win_descent / font.upem) for where, box in extents if -box.ymin > metrics.win_descent)
    return (
        *(("line pitch", line, bound) for bound in (min(max(line, low), high),) if bound != line),
        *nlargest(1, over, key=lambda breach: breach[1]),
        *nlargest(1, under, key=lambda breach: breach[1]),
    )


def _sanitizer(subject: _Subject, /) -> Iterable[_Breach]:
    with NamedTemporaryFile(suffix=".ttf", delete_on_close=False) as file:
        file.write(subject.font.data)
        file.close()
        result = ots.sanitize(file.name, capture_output=True)
    refusal = result.stderr.decode(errors="replace").replace(file.name, "font").strip()
    return () if result.returncode == 0 else (("font", refusal or f"exit {result.returncode}", "accepted"),)


# --- [READINGS]


def _least_by_subject[K, V](rows: Iterable[tuple[K, V]], /) -> Iterator[tuple[K, V]]:
    return (next(group) for _, group in groupby(sorted(rows), key=lambda row: row[0]))


def _joined(left: str, right: str, /) -> bool:
    """Whether two glyphs side by side join, the left one joining the letter before it and the right one the letter after it, a join-causing glyph on both sides."""
    later, former = map(GlyphName.parse, (left, right))
    return all(joins or any(JoiningType.of(code) is JoiningType.CAUSING for code in name.codes) for name, joins in ((later, later.form.right), (former, former.form.left)))


def _letter(font: CompiledFont, form: str, language: str | None, /) -> str:
    """Drawn glyph the letter of a form run shapes to, the joiners before it and the marks after it passed over."""
    cluster = len(form.encode()) - len(form.lstrip("\N{ZERO WIDTH JOINER}").encode())
    found = max((glyph for glyph, _ in font.inked(form, language) if glyph.cluster <= cluster and glyph.name not in font.marks), key=lambda glyph: glyph.cluster, default=None)
    return font.order[0] if found is None else found.name


# --- [COMPOSITION] ----------------------------------------------------------------------

_MEASURES = frozendict[Check, Callable[[_Subject], Iterable[_Breach]]]({
    Check.SHAPING: _shaping,
    Check.MISSING_GLYPHS: _missing_glyphs,
    Check.CHARACTERS: _characters,
    Check.MARK_CLEARANCE: _mark_clearance,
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
})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Check", "Finding", "ShapingConfiguration", "ShapingTest", "ShapingTests", "checked"]
