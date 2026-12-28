"""Contours cleaned of stray points, slivers and spurs, counters opened, and each letter's dots redrawn as the face's one nuqta."""

lazy import cmath
lazy from collections.abc import Iterable
lazy import copy
lazy from functools import partial
lazy from itertools import accumulate, combinations, groupby, pairwise, starmap
lazy import math
lazy from statistics import fmean
lazy import unicodedata

lazy from expression import Ok
lazy from expression.collections import Block
lazy from scipy.optimize import root_scalar

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face, OrnamentFace, Proportions
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Source
lazy from rasm.fonts.sources.names import Form, GlyphName
lazy from rasm.fonts.sources.outlines import Outline, Point
lazy from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def cleaned(source: Source, face: Face | OrnamentFace, /) -> Outcome[Source]:
    """Cleans every drawn glyph, cuts spurs under the join, opens the counters that close first, and redraws each letter's single dots as the face's nuqta at least the dot gap off its body."""
    proportions, (counters, letter) = face.proportions, (face.script.counters, face.dotted) if isinstance(face, Face) else ((), None)
    widths = frozendict({source.key(code, form): width * source.upem for width in (proportions.counter_width,) if width is not None for code in counters for form in Form})
    join = (line, *stroke) if proportions.spurs_cut and (line := measures.line(source)) is not None and (stroke := measures.join(source)) is not None else None
    clean = measures.naming(partial(_cleaned, proportions, join, measures.nuqta(source, letter), widths, source.upem))
    return Ok(source.replaced(*(clean(glyph) for glyph in source.glyphs if glyph.outline)))


def _cleaned(proportions: Proportions, join: tuple[float, float, float] | None, nuqta: Outline, widths: frozendict[str, float], em: float, glyph: Glyph, /) -> Glyph:
    smoothed = _smoothed(proportions, em, glyph.outline)
    match glyph.role:
        case Role.LETTER if not any(map(unicodedata.decomposition, map(chr, glyph.name.codes))):
            whole, dots = measures.dotted(copy.replace(glyph, outline=smoothed), nuqta.area)
        case _:
            whole, dots = smoothed, ()
    cut = _cut(join, glyph, whole)
    width = widths.get(glyph.name.text)
    widened = () if width is None else tuple(void.offset((width - span) / 2) for void in cut.counters if (span := 2 * void.inradius) < width)
    body = cut - Outline.union(*widened) if widened else cut
    return copy.replace(glyph, outline=sum(_raised(proportions.dot_gap * em, body, _redrawn(proportions, nuqta, dots)), start=body))


# --- [CONTOURS]


def _smoothed(proportions: Proportions, em: float, outline: Outline, /) -> Outline:
    """Snaps the points of straight art, merges near points, drops slivers, and drops the points of shallow joins."""
    match proportions.snap:
        case snap if snap is not None and (points := tuple(*contour for contour in outline.contours)) and sum(not point.on for point in points) <= 0.05 * len(points):
            xs, ys = _levels((point.x for point in points), snap * em), _levels((point.y for point in points), snap * em)
            contours = tuple(tuple(Point(x=xs[point.x], y=ys[point.y], on=point.on) for point in contour) for contour in outline.contours)
        case _:
            contours = outline.contours
    near = proportions.merge_distance * em
    merged = tuple(
        tuple(held for held, after in pairwise((*scan, Point(x=math.inf, y=math.inf))) if math.hypot(after.x - held.x, after.y - held.y) >= near)
        for contour in filter(None, contours)
        for scan in (accumulate(contour[1:], lambda held, point: held if math.hypot(point.x - held.x, point.y - held.y) < near and (held.on or not point.on) else point, initial=contour[0]),)
    )
    return Outline(
        tuple(
            kept
            for piece in Outline.union(Outline(merged)).pieces
            if piece.stroke >= proportions.sliver * em
            for contour in piece.contours
            for scan in (
                accumulate(
                    pairwise((*contour, contour[0])),
                    lambda before, edge: (
                        before
                        if edge[0].on
                        and before.on == edge[1].on
                        and abs(math.degrees(cmath.phase(complex(edge[0].x - before.x, before.y - edge[0].y) * complex(edge[1].x - edge[0].x, edge[1].y - edge[0].y)))) < proportions.smooth_angle
                        else edge[0]
                    ),
                    initial=contour[-1],
                ),
            )
            for kept in (tuple(point for before, point in pairwise(scan) if point is not before),)
            if len(kept) > 2
        )
    )


def _levels(values: Iterable[float], tolerance: float, /) -> frozendict[float, float]:
    """Maps each of one or more values to the mean of its run, a run holding sorted values within `tolerance` of its first."""
    ordered = sorted(set(values))
    starts = dict(zip(ordered, accumulate(ordered[1:], lambda start, value: start if value - start <= tolerance else value, initial=ordered[0]), strict=True))
    return frozendict({value: centre for _, run in groupby(ordered, key=starts.__getitem__) for held in (tuple(run),) for centre in (fmean(held),) for value in held})


def _cut(join: tuple[float, float, float] | None, glyph: Glyph, whole: Outline, /) -> Outline:
    """Cuts the needle spurs a letter drops under the join on its joining side, pieces under half the join wide, the join given by its line, foot and top."""
    match join, glyph:
        case (line, foot, top), Glyph(role=Role.LETTER, name=GlyphName(form=Form(left=True))):
            low = foot + measures.joint(glyph, line, after=True)[1] - line
            under = whole & copy.replace(ink, ymax=low).outline if (ink := whole.bounds) and ink.ymin < low else Outline()
            spurs = tuple(copy.replace(extent.grown(1.0), ymax=low).outline for piece in under.pieces if (extent := piece.bounds) and extent.width < (top - foot) / 2)
            return Outline.union(whole) - Outline.union(*spurs) if spurs else Outline.union(whole)
        case _:
            return whole


# --- [DOTS]


def _redrawn(proportions: Proportions, nuqta: Outline, dots: tuple[Outline, ...], /) -> tuple[Outline, ...]:
    """Draws the nuqta in place of each dot of its size and shape and spreads the dots until they keep the gaps they had."""
    model, held = nuqta.bounds, sum(dots, start=Outline()).bounds
    if model is None or held is None:
        return dots
    (least, most), factor, (x, y) = proportions.dot_sizes, proportions.dot_elongation, held.middle
    rows = tuple(
        (nuqta, model.middle, box.middle, dot.area)
        if least < dot.area / nuqta.area < most and max(dot.elongation, nuqta.elongation) < factor * min(dot.elongation, nuqta.elongation)
        else (dot, box.middle, box.middle, dot.area)
        for dot in dots
        if (box := dot.bounds)
    )
    sizes = tuple(size for shape, *_, size in rows if shape is nuqta)
    growth = math.sqrt(nuqta.area / fmean(sizes)) if sizes else 1.0
    widest = proportions.dot_spread * growth
    parted = growth * min(starmap(Outline.gap, combinations(dots, 2)), default=0.0)

    def spaced(spread: float, /) -> tuple[Outline, ...]:
        return tuple(shape.shifted(x + spread * (across - x) - dx, y + spread * (up - y) - dy) for shape, (dx, dy), (across, up), _ in rows)

    def apart(spread: float, /) -> float:
        return min(starmap(Outline.gap, combinations(spaced(spread), 2)), default=math.inf) - parted

    return spaced(growth if apart(growth) >= 0 else widest if apart(widest) < 0 else root_scalar(apart, bracket=(growth, widest)).root)


def _raised(floor: float, body: Outline, dots: tuple[Outline, ...], /) -> tuple[Outline, ...]:
    """Moves the dots over a body and the dots under it, each side as one, to at least a gap off it."""
    frame = body.bounds
    if frame is None:
        return dots
    return tuple(
        group.shifted(0.0, sign * root_scalar(lambda rise: body.gap(group.shifted(0.0, sign * rise)) - floor, bracket=(0.0, bound)).root) if body.gap(group) < floor else group
        for sign, side in zip((1.0, -1.0), Block(dots).partition(lambda dot: dot.centroid[1] > frame.middle[1]), strict=True)
        for group in (Outline.union(*side),)
        if (moving := group.bounds)
        for bound in (abs(frame.ymax - moving.ymin if sign > 0 else moving.ymax - frame.ymin) + frame.height + moving.height + floor,)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
