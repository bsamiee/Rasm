"""Returning tails of final and isolated letters shortened toward a share of the stem height."""

lazy import copy
lazy from functools import partial
lazy from itertools import accumulate, groupby, pairwise

lazy from fontTools.misc.bezierTools import segmentSegmentIntersections
lazy from fontTools.misc.transform import Transform

lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face, Proportions
lazy from rasm.typography.scripts.joining import joining_group
lazy from rasm.typography.sources.glyphs import Glyph, Role, Source
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [OPERATIONS] -----------------------------------------------------------------------


def shortened(source: Source, face: Face, /) -> Source:
    """Shortens each final and isolated letter of a tailed joining group past the tail length, none where the face sets no length."""
    stem, length = source.bounds(source.key(face.script.stem)), face.proportions.tail_length
    if stem is None or length is None:
        return source
    shorten = partial(_shortened, face.proportions, source.upem, measures.nuqta(source, face.dotted).area, length * stem.height)
    letters = (glyph for glyph in source.by_role(Role.LETTER) if not glyph.name.form.left and joining_group(glyph.name.codes[0]) in face.script.tails)
    return source.replaced(*(shorten(source.drawn(glyph.name.text)) or glyph for glyph in letters))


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
