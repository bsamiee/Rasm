"""Joining strokes on one band at the baseline, the kashida drawn as the band, and the returning tails of letters that end a part."""

lazy import copy
lazy from functools import cache, partial
lazy from graphlib import TopologicalSorter
lazy from itertools import accumulate, groupby, pairwise
lazy import math

lazy from expression import Error, Ok
lazy from fontTools.misc.bezierTools import segmentSegmentIntersections
lazy from fontTools.misc.transform import Identity, Offset, Transform

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face, Proportions
lazy from rasm.fonts.scripts.joining import joining_group
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Source
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def joined(source: Source, face: Face, /) -> Outcome[Source]:
    """Sets the foot of the joining stroke on the baseline, bridges every joint into its neighbor from the ink nearest it, and draws the kashida as that stroke. Letters that join on several lines keep the joints they are drawn with.

    Returns:
        Ok(source), `ABSENT` for a face without medial forms to read the stroke from.
    """
    match measures.line(source), measures.join(source):
        case None, _:
            return Ok(source)
        case line, (low, high):
            return Ok(_bridged(source, face, line, low, high - low))
        case _:
            return Error(Fault.of(Reason.ABSENT, source.face.postscript, member="medial forms to read the joining stroke from"))


def _bridged(source: Source, face: Face, line: float, foot: float, thickness: float, /) -> Source:
    reach, length, kashida = math.ceil(face.proportions.join_overlap * source.upem), face.proportions.kashida_length * source.upem, (face.script.kashida,)
    named, shift = source.named, Offset(0.0, -foot)

    @cache
    def translated(name: str, /) -> Transform:
        match named[name]:
            case Glyph(role=Role.LETTER | Role.LIGATURE):
                return shift
            case Glyph(components=(part,)) as glyph if not glyph.outline:
                target = translated(part.name)
                return Offset(*Transform(*part.transform).transformVector((target.dx, target.dy)))
            case _:
                return Identity

    order = TopologicalSorter({name: tuple(part.name for part in glyph.components) for name, glyph in named.items()}).static_order()
    placed, level = measures.mapped(source, {name: translated(name) for name in order}), line - foot

    @measures.naming
    def bridged(glyph: Glyph, /) -> Glyph:
        bridges = tuple(
            Box(xmin=min(inner, edge) - reach, ymin=height - level, xmax=max(inner, edge) + reach, ymax=height - level + thickness).outline
            for joins, after in ((glyph.name.form.right, False), (glyph.name.form.left, True))
            if joins
            for edge, height in (measures.joint(glyph, level, after=after),)
            for low in (edge if after else edge - thickness,)
            for ink in (glyph.outline.strip(low, low + thickness).bounds,)
            if ink
            for inner in (min(ink.xmin, ink.xmax, key=lambda x: abs(x - edge)),)
        )
        return copy.replace(glyph, outline=Outline.union(glyph.outline, *bridges)) if bridges else glyph

    bar = Box(xmin=-reach, ymin=0.0, xmax=length + reach, ymax=thickness).outline
    return placed.replaced(
        *(bridged(glyph) for glyph in placed.glyphs if glyph.role in {Role.LETTER, Role.LIGATURE} and glyph.name.codes != kashida),
        *(
            copy.replace(
                glyph,
                advance=length,
                outline=bar,
                anchors=tuple(copy.replace(anchor, x=0.0 if anchor.name == "exit" else length, y=level) if anchor in glyph.joints else anchor for anchor in glyph.anchors),
            )
            for glyph in placed.glyphs
            if glyph.name.codes == kashida
        ),
    )


def shortened(source: Source, face: Face, /) -> Outcome[Source]:
    """Shortens each final and isolated letter of a tailed joining group past the tail length, none where the face sets no length."""
    stem, length = source.bounds(source.key(face.script.stem)), face.proportions.tail_length
    if stem is None or length is None:
        return Ok(source)
    shorten = measures.naming(partial(_shortened, face.proportions, source.upem, measures.nuqta(source, face.dotted).area, length * stem.height))
    letters = (glyph for glyph in source.by_role(Role.LETTER) if not glyph.name.form.left and joining_group(glyph.name.codes[0]) in face.script.tails)
    return Ok(source.replaced(*(shorten(source.drawn(glyph.name.text)) or glyph for glyph in letters)))


def _shortened(proportions: Proportions, em: float, nuqta: float, length: float, glyph: Glyph, /) -> Glyph | None:
    """Compresses a letter by its excess along its longest run of single-stroke columns, everything right of the run moved left with the advance, dots and anchors moved with the outline under them, `None` for a letter within the length or without such a run."""
    match glyph.outline.bounds:
        case Box() as box if (excess := box.width - length) > 0:
            pass
        case _:
            return None
    step, margin = proportions.tail_step * em, proportions.tail_margin * em
    body, dots = measures.dotted(glyph, nuqta)
    edges = body.segments()
    columns = {
        index: (ys[0] + ys[1]) / 2
        for index in range(int((box.width - 2 * margin) / step) + 1)
        for x in (box.xmin + margin + index * step,)
        for ys in (sorted(hit.pt[1] for edge in edges for hit in segmentSegmentIntersections(edge, ((x, box.ymin - 1), (x, box.ymax + 1))) if 0 <= hit.t1 < 1),)
        if len(ys) == 2
    }
    breaks = accumulate((after != before + 1 or abs(high - low) > proportions.tail_slope * step for (before, low), (after, high) in pairwise(columns.items())), initial=0)
    run = max((tuple(index for index, _ in group) for _, group in groupby(zip(columns, breaks, strict=False), key=lambda pair: pair[1])), key=len, default=(0,))
    x0, x1 = box.xmin + margin + run[0] * step, box.xmin + margin + run[-1] * step
    width = x1 - x0
    cut = min(excess, (1 - proportions.tail_least) * width)
    if cut <= 0:
        return None

    def displacement(x: float, /) -> float:
        return -cut * min(max((x - x0) / width, 0.0), 1.0)

    middle = (sum(dots, start=Outline()).bounds or box).middle[0]
    return copy.replace(
        glyph,
        advance=glyph.advance - cut,
        outline=Outline.union(
            body.strip(box.xmin - 1, x0 + 1),
            body.strip(x0, x1).transformed(Transform().translate(x0, 0).scale(1 - cut / width, 1).translate(-x0, 0)),
            body.strip(x1 - 1, box.xmax + 1).shifted(-cut),
            *(dot.shifted(displacement(middle)) for dot in dots),
        ),
        anchors=tuple(copy.replace(anchor, x=anchor.x + displacement(anchor.x)) for anchor in glyph.anchors),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
