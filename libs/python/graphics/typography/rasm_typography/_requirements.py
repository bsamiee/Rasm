"""Requirements a build meets per genre and treatment, each measuring its own breaches over runs of a build and its original shaped once each, and the findings they give over a build, its original, a corpus, and approved shaping."""

import sys
from typing import Annotated
lazy from functools import cache, partial, reduce
lazy from heapq import nlargest
lazy from itertools import combinations, pairwise, zip_longest
lazy import math
lazy from operator import gt, lt
lazy from pathlib import Path

import msgspec
lazy from expression import Option
lazy from expression.extra.result import catch
lazy from fontTools.misc.transform import Offset
lazy from fontTools.ttLib.tables.otTables import LigatureSubst
lazy from pathops import PathOp, PathOpsError

from rasm_typography._faces.declaration import Band, Em, Face, Faces, OrnamentFace, Ratio, Sheared
lazy from rasm_records import Fault, Outcome, reached, Reason
lazy from rasm_typography._faces import coverage
lazy from rasm_typography._faces.glyphs import fetched, Joining, Joinings, Point, Side
lazy from rasm_typography._faces.importing import subtables
lazy from rasm_typography._faces.names import GlyphName
lazy from rasm_typography._outlines import measure, paths
lazy from rasm_typography._rules import measures
lazy from rasm_typography._rules.fits import Outlines
lazy from rasm_typography._rules.plans import planned
lazy from rasm_typography._shaping.corpus import Corpus
lazy from rasm_typography._shaping.expectations import Expected
lazy from rasm_typography._shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_DOTS = (0.25, 3.5)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [REQUIREMENTS]


class _Requirement(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower):
    """Property a build holds, its tag the finding's requirement name."""


class Expectations(_Requirement, frozen=True, kw_only=True):
    """An approval exists, every approved test shapes to its expectation, and no test shapes to a forbidden glyph."""

    @staticmethod
    def measured(binary: Binary, /, *, approved: Option[Expected], **_: object) -> tuple[tuple[str, str, str], ...]:
        """Every approved test shaping apart from its expectation, an absent approval its own breach."""
        return approved.map(lambda expected: expected.regressed(binary)).default_value((("shaping", "absent", "approved"),))


class Reachable(_Requirement, frozen=True, kw_only=True):
    """No corpus line shapes to glyph 0 under any shaper and language."""

    shapers: tuple[str, ...] = ("ot", *(("coretext",) if sys.platform == "darwin" else ()))

    def measured(self, binary: Binary, /, *, corpus: Corpus, **_: object) -> tuple[tuple[str, float | str, float | str], ...]:
        """Counts glyph 0 under every shaper and language, with native backend failures reported independently."""
        notdef, shaped = binary.order[0], catch(binary.shaped, exception=RuntimeError)
        return tuple(
            (f"{text} under {shaper} {'dflt' if language is None else language}", measured, bound)
            for shaper in self.shapers
            for language in corpus.languages
            for text in corpus.lines
            for measured, bound in (
                shaped(text, language=language, shapers=(shaper,)).map(lambda run: (float(run.names.count(notdef)), 0.0)).default_with(lambda error: (str(error), "available shaper")),
            )
            if measured != bound
        )


class Covered(_Requirement, frozen=True, kw_only=True, tag="coverage"):
    """Every required code point mapped and every mapped one required, excluded, or inside a kept block."""

    @staticmethod
    def measured(binary: Binary, /, *, coverage: coverage.Coverage, **_: object) -> tuple[tuple[str, str, str], ...]:
        """Every required code point the build leaves unmapped and every mapped one the coverage holds no record of."""
        return (
            *((f"U+{code:04X}", "unmapped", "required") for code in coverage.uncovered(binary.encoded)),
            *((f"U+{code:04X}", "mapped", "required, excluded, or kept") for code in coverage.unrecorded(binary.encoded)),
        )


class MarkClearance(_Requirement, frozen=True, kw_only=True):
    """Marks clear their own cluster and stand a gap in em from every other, and where the plan reads letters as carrying dots apart from their drawing, dots and hamzas clear other letters."""

    gap: Em
    dotted: bool

    def measured(self, binary: Binary, /, *, corpus: Corpus, joinings: Joinings, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Mark and dot gaps over the matrix, letter pairs unwrapped and between two dual-joining letters, and whole words, under each corpus language.

        Args:
            binary: Build to shape.
            corpus: Runs and languages to shape.
            joinings: Unicode joining type and group of each code point.

        Returns:
            The lowest gap of each glyph pair under its reach, with the run that showed it.
        """
        boxes, split, held, minimum = cache(paths.bounds), cache(partial(_split, binary, _nuqta(binary) if self.dotted else 0.0)), binary.marks, self.gap * binary.upem
        gap = cache(lambda piece, glyph, shift: measure.gap(paths.transformed(piece, shift), binary.outline(glyph)))
        around = next((chr(code) for code in corpus.letters if Joining.of(joinings, code) is Joining.DUAL), None)
        rows = (
            (tuple(sorted((placed.glyph, other.glyph))), (apart / binary.upem, reach / binary.upem, text))
            for text in dict.fromkeys((*corpus.matrix, *corpus.pairs(), *corpus.pairs(around), *corpus.word_runs))
            for extents in dict.fromkeys(binary.placed_extents(text, language) for language in corpus.languages)
            for placed, _ in extents
            for pieces, reaches in (((binary.outline(placed.glyph),), (minimum, 0.0)) if placed.glyph in held else (split(placed.glyph)[1], (0.0, -math.inf)),)
            for piece in pieces
            if (box := boxes(piece))
            for other, extent in extents
            if other is not placed
            and box.shifted(placed.x, placed.y).grown(reach := reaches[other.cluster == placed.cluster]) & extent
            and (apart := gap(piece, other.glyph, Offset(placed.x - other.x, placed.y - other.y))) < reach
        )
        return tuple((f"{' '.join(pair)} in {text}", measured, bound) for pair, (measured, bound, text) in reversed(dict(sorted(rows, reverse=True)).items()))


class PartClearance(_Requirement, frozen=True, kw_only=True):
    """Neighbouring glyphs that do not join, parted by a non-joining letter, ZWNJ, or space, keep a gap in em between their bodies, a body the whole drawing where the plan reads no dots apart."""

    gap: Em
    dotted: bool

    def measured(self, binary: Binary, /, *, corpus: Corpus, joinings: Joinings, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Least gap between the bodies of each two neighbouring unjoined glyphs over the prose, marked, word, and ZWNJ lines under each corpus language, held at the gap."""
        held, split = binary.marks, cache(partial(_split, binary, _nuqta(binary) if self.dotted else 0.0))

        @cache
        def apart(left: str, right: str, dx: float, dy: float, /) -> float:
            return measure.gap(split(left)[0], paths.transformed(split(right)[0], Offset(dx, dy)))

        rows = (
            ((a.glyph, b.glyph), (distance / binary.upem, text))
            for text in dict.fromkeys((*corpus.plain, *corpus.marked, *corpus.words, *corpus.zwnj))
            for language in corpus.languages
            for a, b in pairwise(placed for placed, _ in binary.placed_extents(text, language) if placed.glyph not in held)
            if not _joined(joinings, a.glyph, b.glyph) and (distance := apart(a.glyph, b.glyph, b.x - a.x, b.y - a.y)) < self.gap * binary.upem
        )
        return tuple((f"{' '.join(pair)} in {text}", distance, self.gap) for pair, (distance, text) in reversed(dict(sorted(rows, reverse=True)).items()))


class MarkSide(_Requirement, frozen=True, kw_only=True):
    """Every below mark sits wholly under the baseline, on each letter form and ligature component it attaches to."""

    @staticmethod
    def measured(binary: Binary, /, *, corpus: Corpus, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Top of each below mark over the matrix and ligature lines under each corpus language, held at the baseline."""
        below = frozenset(glyph for glyph in binary.marks if (codes := GlyphName.parse(glyph).codes) and Side.of(codes[0]) is Side.BELOW)
        rows = (
            (placed.glyph, (box.ymax / binary.upem, text))
            for text in dict.fromkeys((*corpus.matrix, *corpus.ligatures))
            for language in corpus.languages
            for placed, box in binary.placed_extents(text, language)
            if placed.glyph in below and box.ymax > 0
        )
        return tuple((f"{glyph} in {text}", top, 0.0) for glyph, (top, text) in reversed(dict(sorted(rows, reverse=True)).items()))


class MarkLine(_Requirement, frozen=True, kw_only=True):
    """Single above marks over one letter form share one bottom line within a tolerance in em."""

    tolerance: Em = 0.04

    def measured(self, binary: Binary, /, *, corpus: Corpus, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Spread of the bottoms of the single above marks over each letter form, held within a tolerance in em."""
        stacks, held = ("", *(stack for stack in corpus.vowel_stacks if len(stack) == 1 and Side.of(ord(stack)) is Side.ABOVE)), binary.marks
        return tuple(
            dict.fromkeys(
                (_letter(binary, form, language), spread / binary.upem, self.tolerance)
                for code in corpus.letters
                for language in corpus.languages
                for form, *marked in zip(*(corpus.forms(code, stack) for stack in stacks), strict=True)
                if (bottoms := tuple(box.ymin for text in marked for placed, box in binary.placed_extents(text, language) if placed.glyph in held))
                and (spread := max(bottoms) - min(bottoms)) > self.tolerance * binary.upem
            )
        )


class LigatureArea(_Requirement, frozen=True, kw_only=True):
    """Each ligature holds a ratio of its components' filled area and spans that ratio of its advance."""

    ratio: Ratio = 0.5

    def measured(self, binary: Binary, /, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Filled area of each GSUB ligature against its components' summed area and its span against its advance, zero references meeting either bound."""
        font = binary.tables
        ligatures = dict.fromkeys(
            (font["hmtx"][rule.LigGlyph][0], tuple(binary.order[font.getGlyphID(glyph)] for glyph in (rule.LigGlyph, first, *rule.Component)))
            for lookup in (font["GSUB"].table.LookupList.Lookup if "GSUB" in font else ())
            for sub in subtables(lookup)
            if isinstance(sub, LigatureSubst)
            for first, rules in sub.ligatures.items()
            for rule in rules
        )
        return tuple(
            dict.fromkeys(
                (f"{target} {aspect}", measured / reference, self.ratio)
                for advance, (target, *parts) in ligatures
                for whole, box in ((math.fsum(paths.area(binary.outline(part)) for part in parts), binary.extent(target)),)
                for aspect, measured, reference in (("area", paths.area(binary.outline(target)), whole), ("span", box.width if box else 0.0, advance))
                if measured < self.ratio * reference
            )
        )


class JoinParity(_Requirement, frozen=True, kw_only=True):
    """Joined letter pairs keep their distance with `kern` on and off."""

    @staticmethod
    def measured(binary: Binary, /, *, corpus: Corpus, joinings: Joinings, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Distance between the pen positions of each joined letter pair with `kern` on against off, held at zero."""
        held = binary.marks

        def steps(text: str, language: str | None, features: frozendict[str, bool], /) -> tuple[tuple[str, str, float], ...]:
            letters = (placed for placed in binary.shaped(text, language=language, features=features).placed if placed.glyph not in held)
            return tuple((a.glyph, b.glyph, b.x - a.x) for a, b in pairwise(letters) if _joined(joinings, a.glyph, b.glyph))

        return tuple(
            dict.fromkeys(
                (f"{a} {b} in {text}", (on - off) / binary.upem, 0.0)
                for text in (*corpus.plain, *corpus.marked, *corpus.zwnj, *corpus.words)
                for language in corpus.languages
                for (a, b, on), (_, _, off) in zip(steps(text, language, frozendict()), steps(text, language, frozendict(kern=False)), strict=False)
                if on != off
            )
        )


class Seam(_Requirement, frozen=True, kw_only=True):
    """Seam columns composited glyph by glyph stay inside a band of the merged outline's filled area at each pixel size, abutting edges compositing short under it and overlaps compositing twice over it."""

    band: tuple[Ratio, Ratio] = (0.87, 1.58)
    sizes: tuple[Annotated[int, msgspec.Meta(ge=1)], ...] = (12, 16, 24, 96)

    @property
    def overlap(self) -> float:
        """Least overlap in em each of two joined glyphs reaches into the other, two equal partial covers of one pixel at the smallest size, the worst seam cell, compositing at the band's floor."""
        return (1 - 2 * math.sqrt(1 - self.band[0])) / (2 * min(self.sizes))

    def measured(self, binary: Binary, /, *, corpus: Corpus, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Filled area of each seam column composited glyph by glyph against the merged outline, per pixel cell at each size, held inside a band.

        Args:
            binary: Build to shape.
            corpus: Seam lines to shape.

        Returns:
            The lowest and highest column ratio of each line and size outside the band.
        """

        def ratios(outlines: tuple[tuple[tuple[tuple[Point, ...], ...], paths.Box], ...], size: int, /) -> tuple[float, ...]:
            unit, box = binary.upem / size, reduce(paths.Box.__or__, (extent for _, extent in outlines))
            left, bottom, right, top = math.floor(box.xmin / unit), math.floor(box.ymin / unit), math.ceil(box.xmax / unit), math.ceil(box.ymax / unit)
            return tuple(
                math.fsum(1 - math.prod(1 - cell for cell in row) for row in zip(*(measure.column_coverage(part, strip, top - bottom, axis=1) for part in parts), strict=True)) / whole
                for strip in paths.Box(xmin=left * unit, ymin=bottom * unit, xmax=right * unit, ymax=top * unit).strips(right - left)
                if len(parts := tuple(part for outline, extent in outlines if extent & strip and (part := paths.combined(outline, (strip.contour,), PathOp.INTERSECTION)))) > 1
                if (whole := math.fsum(measure.column_coverage(paths.union(*parts), strip, top - bottom, axis=1)))
            )

        return tuple(
            (f"{text} at {size} ppem", measured, limit)
            for text in corpus.seam
            for runs in (
                tuple(
                    tuple((paths.transformed(binary.outline(placed.glyph), Offset(placed.x, placed.y)), extent) for placed, extent in run)
                    for run in dict.fromkeys(binary.placed_extents(text, language) for language in corpus.languages)
                    if run
                ),
            )
            for size in self.sizes
            if (found := tuple(*ratios(run, size) for run in runs))
            for measured, limit, breached in ((min(found), self.band[0], lt), (max(found), self.band[1], gt))
            if breached(measured, limit)
        )


class Distinct(_Requirement, frozen=True, kw_only=True):
    """No two digits of one script reach an intersection over union bound."""

    bound: Ratio = 0.9

    def measured(self, binary: Binary, /, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Intersection over union of every two digits of one script, held under a bound."""
        digits = sorted((code - int(chr(code)), glyph) for code, glyph in binary.encoded.items() if chr(code).isdecimal())
        return tuple(
            (f"{a} {b}", overlap, self.bound) for (zero, a), (other, b) in combinations(digits, 2) if zero == other and (overlap := paths.iou(binary.outline(a), binary.outline(b))) >= self.bound
        )


class LineMetrics(_Requirement, frozen=True, kw_only=True, tag="metrics"):
    """Line pitch in em inside its band, the original's pitch where none is stated, and win metrics over every glyph and corpus run."""

    pitch: Band | None = None

    def measured(self, binary: Binary, /, *, original: Binary, corpus: Corpus, **_: object) -> tuple[tuple[str, float, float], ...]:
        """Line pitch in em inside its band, and win ascent and descent over every glyph and every corpus and matrix run the face reaches.

        Args:
            binary: Build to measure.
            original: Font the build was imported from.
            corpus: Lines and matrix runs the win metrics cover.

        Returns:
            The line pitch outside its band and each win metric short of the outline extent.
        """
        upm, line, os2 = binary.upem, _pitch(binary), binary.header.os2
        low, high = self.pitch or (_pitch(original),) * 2
        extents = (
            *((glyph, box) for glyph in binary.order if (box := binary.extent(glyph))),
            *(
                (text, reduce(paths.Box.__or__, (box for _, box in run)))
                for text in (*corpus.lines, *corpus.matrix)
                for language in corpus.languages
                if (run := binary.placed_extents(text, language)) and all(placed.glyph != binary.order[0] for placed, _ in run)
            ),
        )
        return (
            *(("line pitch", line, bound) for bound in (min(max(line, low), high),) if bound != line),
            *nlargest(1, ((f"win ascent at {subject}", box.ymax / upm, os2.us_win_ascent / upm) for subject, box in extents if box.ymax > os2.us_win_ascent), key=lambda breach: breach[1]),
            *nlargest(1, ((f"win descent at {subject}", -box.ymin / upm, os2.us_win_descent / upm) for subject, box in extents if -box.ymin > os2.us_win_descent), key=lambda breach: breach[1]),
        )


class Identity(_Requirement, frozen=True, kw_only=True):
    """Each letter form keeps the original's dots and hamzas, piece for piece, each piece's elongation within a ratio of the original's, wherever the build moves them."""

    shape: Ratio = 1.5

    def measured(self, binary: Binary, /, *, original: Binary, corpus: Corpus, **_: object) -> tuple[tuple[str, str, str], ...]:
        """Pieces apart from the body of each letter form both fonts draw, paired in size order, held where either of a pair is a dot or hamza.

        Args:
            binary: Build to measure.
            original: Font the build's source was imported from.
            corpus: Letters whose forms are measured.

        Returns:
            Each letter form with a dot or hamza the other font lacks, partnered by a piece outside the dot window widened by the elongation ratio, or parting past the elongation ratio, as both fonts' dot elongations.
        """
        pairs = dict.fromkeys(
            (glyph, former)
            for code in corpus.letters
            for form in corpus.forms(code)
            for language in corpus.languages
            if (glyph := _letter(binary, form, language)) != binary.order[0] and (former := _letter(original, form, language)) != original.order[0]
        )
        low, high = _DOTS[0] / self.shape, _DOTS[1] * self.shape

        def shapes(font: Binary, nuqta: float, glyph: str, /) -> tuple[tuple[float, float, bool], ...]:
            held, dots = font.pieces(glyph), _split(font, nuqta, glyph)[1]
            body = reached((piece for _, piece in held[:1]), lambda piece: (other for _, other in held if other is not piece and measure.gap(piece, other) < 1))
            return tuple((size / nuqta if nuqta else math.inf, measure.moments(piece).elongation, piece in dots and piece not in body) for size, piece in held[1:])

        built, previous = (cache(partial(shapes, font, _nuqta(font))) for font in (binary, original))
        return tuple(
            (glyph, measured, bound)
            for glyph, former in pairs
            for mine, theirs in ((built(glyph), previous(former)),)
            if any(
                not low <= min(size, former_size) <= max(size, former_size) <= high or max(elongation, former_elongation) >= self.shape * min(elongation, former_elongation)
                for (size, elongation, dot), (former_size, former_elongation, former_dot) in zip_longest(mine, theirs, fillvalue=(0.0, 0.0, False))
                if dot or former_dot
            )
            for measured, bound in ((" ".join(f"{elongation:.2f}" for _, elongation, dot in pieces if dot) or "none" for pieces in (mine, theirs)),)
        )


type Requirements = Expectations | Reachable | Covered | MarkClearance | PartClearance | MarkSide | MarkLine | LigatureArea | JoinParity | Seam | Distinct | LineMetrics | Identity

# --- [FINDINGS]


class Finding(msgspec.Struct, frozen=True, kw_only=True):
    """Requirement a build misses on one subject, with the measured value and its bound."""

    requirement: str
    subject: str
    measured: float | str
    bound: float | str


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEASURES]


def _nuqta(binary: Binary, /) -> float:
    """Median area of the pieces apart from the largest across the mapped letters, the dot most of them draw."""
    return measures.middle(tuple(size for code, glyph in binary.encoded.items() if chr(code).isalpha() for size, _ in binary.pieces(glyph)[1:]))


def _split(binary: Binary, nuqta: float, glyph: str, /) -> tuple[tuple[tuple[Point, ...], ...], tuple[tuple[tuple[Point, ...], ...], ...]]:
    """Body of a glyph and its dots and hamzas, the pieces apart from its largest of a quarter to 3.5 nuqtas off the baseline at its joining edges, a larger one a split body part, a smaller one a fragment, one crossing the baseline at a joining edge its stroke, all body at zero nuqta."""
    form, advance, held = GlyphName.parse(glyph).form, binary.tables["hmtx"][glyph][0], binary.pieces(glyph) if nuqta else ((0.0, binary.outline(glyph)),)
    loose = tuple(piece for size, piece in held[1:] if _DOTS[0] * nuqta <= size <= _DOTS[1] * nuqta and not measures.joining(form, advance, paths.bounds(piece)))
    return (tuple(contour for _, piece in held if piece not in loose for contour in piece), loose)


def _joined(joinings: Joinings, left: str, right: str, /) -> bool:
    """Whether two glyphs side by side join, the left one joining the letter before it and the right one the letter after it, a join-causing glyph on both sides."""
    later, former = map(GlyphName.parse, (left, right))
    return all(joins or any(Joining.of(joinings, code) is Joining.CAUSING for code in name.codes) for name, joins in ((later, later.form.right), (former, former.form.left)))


def _letter(binary: Binary, form: str, language: str | None, /) -> str:
    """Drawn glyph the letter of a form run shapes to, the joiners before it and the marks after it passed over."""
    cluster = len(form.encode()) - len(form.lstrip("\N{ZERO WIDTH JOINER}").encode())
    found = max((placed for placed, _ in binary.placed_extents(form, language) if placed.cluster <= cluster and placed.glyph not in binary.marks), key=lambda placed: placed.cluster, default=None)
    return binary.order[0] if found is None else found.glyph


def _pitch(binary: Binary, /) -> float:
    """Line pitch in em the `hhea` ascender, descender, and line gap state."""
    hhea = binary.header.hhea
    return (hhea.ascent - hhea.descent + hhea.line_gap) / binary.upem


# --- [VERIFICATION]


def requirements(face: Faces, /) -> tuple[Requirements, ...]:
    """Derives the requirements of a face from its genre, its treatments, and whether its plan reads letters as carrying dots apart, an ornament face holding the ones art without letters meets.

    Args:
        face: Design record of the face.

    Returns:
        The requirements in measure order.
    """
    match face:
        case Face(genre=genre, treatments=treatments):
            filled, dotted = all(treatment.filled for treatment in treatments), any(isinstance(rule, Outlines) and rule.dot is not None for rule in planned(face))
            return (
                Expectations(),
                Reachable(),
                Covered(),
                MarkClearance(gap=genre.clearance, dotted=dotted),
                PartClearance(gap=genre.clearance, dotted=dotted),
                MarkSide(),
                MarkLine(),
                LigatureArea(),
                JoinParity(),
                *((Seam(),) if filled else ()),
                Distinct(),
                LineMetrics(pitch=genre.pitch),
                *((Identity(),) if filled and dotted and not any(isinstance(treatment, Sheared) for treatment in treatments) else ()),
            )
        case OrnamentFace():
            return (Covered(), LineMetrics())


def verified(binary: Binary, face: Faces, /, *, coverage: coverage.Coverage, original: Binary, corpus: Corpus, approved: Option[Expected], cache: Path) -> Outcome[tuple[Finding, ...]]:
    """Measures every requirement of a face's build independently and accumulates their findings, an empty tuple passing.

    Args:
        binary: Built font.
        face: Design record whose requirements the build meets.
        coverage: Code points the build answers for, a text face's genre coverage or the mappings an ornament face's source states.
        original: Font the source was imported from.
        corpus: Runs every shaping measure reads.
        approved: Approved shaping of the face, `NOTHING` before its first approval.
        cache: Folder holding the pinned Unicode joining table, downloaded where it lacks a copy.

    Returns:
        Ok(findings) in requirement order, `FAILED` for a measure the native boolean refuses, and the faults of holding the pinned Unicode joining table.
    """
    return fetched(cache).bind(
        lambda joinings: catch(tuple[Finding, ...], exception=PathOpsError)(
            Finding(requirement=str(type(requirement).__struct_config__.tag), subject=subject, measured=measured, bound=bound)
            for requirement in requirements(face)
            for subject, measured, bound in requirement.measured(binary, coverage=coverage, original=original, corpus=corpus, approved=approved, joinings=joinings)
        ).map_error(partial(Fault.of, Reason.FAILED, face.postscript))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Covered",
    "Distinct",
    "Expectations",
    "Finding",
    "Identity",
    "JoinParity",
    "LigatureArea",
    "LineMetrics",
    "MarkClearance",
    "MarkLine",
    "MarkSide",
    "PartClearance",
    "Reachable",
    "Requirements",
    "Seam",
    "requirements",
    "verified",
]
