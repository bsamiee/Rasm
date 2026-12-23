"""Outline fits: union and tidy, straight art snapped, needle spurs cut at the join band, one nuqta, open counters, and the nuqta floor."""

from functools import partial
lazy import cmath
lazy from collections.abc import Iterable
lazy import copy
lazy from itertools import accumulate, combinations, groupby, pairwise, starmap
lazy import math
lazy from statistics import fmean
lazy import unicodedata

lazy from expression import Ok
lazy from expression.collections import Block
lazy from fontTools.misc.transform import Offset
lazy from pathops import PathOp
lazy from scipy.optimize import root_scalar

from rasm.typography.faces.declaration import Code, Em, Ratio
from rasm.typography.rules import measures
lazy from rasm.records.faults import Outcome
lazy from rasm.typography.faces.glyphs import Glyph, Letter, Point, Source
lazy from rasm.typography.faces.names import Form, GlyphName
lazy from rasm.typography.outlines import measure, paths

# --- [TYPES] ----------------------------------------------------------------------------


class Outlines(measures.Rule, frozen=True, kw_only=True):
    """Points merged, joins smoothed, slivers dropped, straight art snapped, spurs under the join band cut from the body, counters opened, single dots redrawn as the nuqta and spread to the gaps they had, and held the floor off their letter, each side of it apart."""

    merge: Em = 0.004
    corner: float = 25.0
    sliver: Em = 0.004
    floor: Em | None = None
    spurs: bool = False
    snap: Em | None = None
    opened: Em | None = None
    letters: tuple[int, ...] = ()
    dot: Code | None = None
    single: tuple[Ratio, Ratio] = (0.6, 1.5)
    shape: Ratio = 1.5
    spread: Ratio = 3.0

    def applied(self, source: Source, /, **_: object) -> Outcome[Source]:
        """Cleans every drawn glyph and redraws each letter's single dots as the face's nuqta, at least the floor off the body."""
        widths = frozendict({source.key(code, form): width * source.upm for width in (self.opened,) if width is not None for code in self.letters for form in Form})
        canonical = measures.nuqta(source, self.dot)
        fit = partial(_fit, self, measures.band(source) if self.spurs else None, canonical, paths.area(canonical), widths, source.upm)
        return Ok(source.replaced(*(fit(glyph) for glyph in source.glyphs if glyph.contours)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _fit(rule: Outlines, joins: tuple[float, float] | None, canonical: tuple[tuple[Point, ...], ...], nuqta: float, widths: frozendict[str, float], em: float, glyph: Glyph, /) -> Glyph:
    """Snaps straight art, merges near points, drops slivers, smooths shallow joins, cuts spurs under the join band, opens narrow counters, and redraws the single dots of one glyph as the nuqta."""
    match rule.snap:
        case snap if snap is not None and (points := tuple(*contour for contour in glyph.contours)) and sum(not point.on for point in points) <= 0.05 * len(points):
            xs, ys = _levels((point.x for point in points), snap * em), _levels((point.y for point in points), snap * em)
            snapped = tuple(tuple(Point(x=xs[point.x], y=ys[point.y], on=point.on) for point in contour) for contour in glyph.contours)
        case _:
            snapped = glyph.contours
    near = rule.merge * em
    merged = tuple(
        tuple(held for held, after in pairwise((*scan, Point(x=math.inf, y=math.inf))) if math.hypot(after.x - held.x, after.y - held.y) >= near)
        for contour in filter(None, snapped)
        for scan in (accumulate(contour[1:], lambda held, point: held if math.hypot(point.x - held.x, point.y - held.y) < near and (held.on or not point.on) else point, initial=contour[0]),)
    )
    smoothed = tuple(
        kept
        for piece in paths.pieces(paths.union(merged))
        if measure.stroke(piece) >= rule.sliver * em
        for contour in piece
        for scan in (
            accumulate(
                pairwise((*contour, contour[0])),
                lambda before, edge: (
                    before
                    if edge[0].on
                    and before.on == edge[1].on
                    and abs(math.degrees(cmath.phase(complex(edge[0].x - before.x, before.y - edge[0].y) * complex(edge[1].x - edge[0].x, edge[1].y - edge[0].y)))) < rule.corner
                    else edge[0]
                ),
                initial=contour[-1],
            ),
        )
        for kept in (tuple(point for before, point in pairwise(scan) if point is not before),)
        if len(kept) > 2
    )
    match glyph.role:
        case Letter() if not any(map(unicodedata.decomposition, map(chr, glyph.name.codes))):
            whole, dots = measures.dotted(copy.replace(glyph, contours=smoothed), nuqta)
        case _:
            whole, dots = smoothed, ()
    match joins, glyph:
        case (low, high), Glyph(role=Letter(), name=GlyphName(form=Form(left=True))) if (ink := paths.bounds(whole)) and ink.ymin < low:
            under = paths.combined(whole, (copy.replace(ink, ymax=low).contour,), PathOp.INTERSECTION)
            cut = paths.combined(whole, tuple(*piece for piece in paths.pieces(under) if (extent := paths.bounds(piece)) and extent.width < (high - low) / 2), PathOp.DIFFERENCE)
        case (_, _), Glyph(role=Letter(), name=GlyphName(form=Form(left=True))):
            cut = paths.union(whole)
        case _:
            cut = whole
    width = widths.get(glyph.name.text)
    widened = () if width is None else tuple(paths.offset(void, (width - span) / 2) for void in measure.counters(cut) if (span := 2 * measure.inradius(void)) < width)
    body = paths.combined(cut, paths.union(*widened), PathOp.DIFFERENCE) if widened else cut
    rows = tuple(
        (canonical, model.middle, centre, box.middle, size)
        if rule.single[0] < size / nuqta < rule.single[1] and max(own := measure.moments(dot).elongation, stretch) < rule.shape * min(own, stretch)
        else (dot, box.middle, centre, box.middle, size)
        for model, held in ((paths.bounds(canonical), paths.bounds(tuple(*dot for dot in dots))),)
        if model and held
        for centre, stretch in ((held.middle, measure.moments(canonical).elongation),)
        for dot in dots
        for size, box in ((paths.area(dot), paths.bounds(dot)),)
        if box
    )
    growth = math.sqrt(nuqta / fmean(sizes)) if (sizes := tuple(size for shape, *_, size in rows if shape is canonical)) else 1.0
    widest = rule.spread * growth
    parted = growth * min(starmap(measure.gap, combinations(dots, 2)), default=0.0)

    def spaced(spread: float, /) -> tuple[tuple[tuple[Point, ...], ...], ...]:
        return tuple(paths.transformed(shape, Offset(x + spread * (across - x) - dx, y + spread * (up - y) - dy)) for shape, (dx, dy), (x, y), (across, up), _ in rows)

    def apart(spread: float, /) -> float:
        return min(starmap(measure.gap, combinations(spaced(spread), 2)), default=math.inf) - parted

    redrawn = spaced(growth if apart(growth) >= 0 else widest if apart(widest) < 0 else root_scalar(apart, bracket=(growth, widest)).root)
    match rule.floor, paths.bounds(body):
        case share, paths.Box() as frame if share is not None:
            floor = share * em
            lifted = (
                contour
                for sign, side in zip((1.0, -1.0), Block(redrawn).partition(lambda dot: measure.moments(dot).centre[1] > frame.middle[1]), strict=True)
                for group in (paths.union(*side),)
                if (moving := paths.bounds(group))
                for bound in (abs(frame.ymax - moving.ymin if sign > 0 else moving.ymax - frame.ymin) + frame.height + moving.height + floor,)
                for contour in (
                    paths.transformed(group, Offset(0.0, sign * root_scalar(lambda rise: measure.gap(body, paths.transformed(group, Offset(0.0, sign * rise))) - floor, bracket=(0.0, bound)).root))
                    if measure.gap(body, group) < floor
                    else group
                )
            )
            return copy.replace(glyph, contours=(*body, *lifted))
        case _:
            return copy.replace(glyph, contours=(*body, *(*dot for dot in redrawn)))


def _levels(values: Iterable[float], tolerance: float, /) -> frozendict[float, float]:
    """Maps each of one or more values to the mean of its run, a run holding sorted values within `tolerance` of its first."""
    ordered = sorted(set(values))
    starts = dict(zip(ordered, accumulate(ordered[1:], lambda start, value: start if value - start <= tolerance else value, initial=ordered[0]), strict=True))
    return frozendict({value: centre for _, run in groupby(ordered, key=starts.__getitem__) for held in (tuple(run),) for centre in (fmean(held),) for value in held})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Outlines"]
