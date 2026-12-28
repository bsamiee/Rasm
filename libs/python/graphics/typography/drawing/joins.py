"""Joining strokes on one band at the baseline, each reaching into its neighbor, and the kashida drawn as the band."""

lazy import copy
lazy from functools import cache
lazy from graphlib import TopologicalSorter
lazy import math

lazy from expression import Error, Ok
lazy from fontTools.misc.transform import Identity, Offset, Transform

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.sources.glyphs import Glyph, Role, Source
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [OPERATIONS] -----------------------------------------------------------------------


def joined(source: Source, face: Face, /) -> Outcome[Source]:
    """Sets the foot of the joining stroke on the baseline, bridges every joining edge into its neighbor from the ink nearest it, and draws the kashida as that stroke.

    Returns:
        Ok(source), `ABSENT` for a face without medial forms to read the stroke from.
    """
    match measures.join(source):
        case (low, high):
            return Ok(_bridged(source, face, low, high - low))
        case _:
            return Error(Fault.of(Reason.ABSENT, source.face.postscript, member="medial forms to read the joining stroke from"))


def _bridged(source: Source, face: Face, foot: float, thickness: float, /) -> Source:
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
    placed = measures.mapped(source, {name: translated(name) for name in order})

    def bridged(glyph: Glyph, /) -> Glyph:
        bridges = tuple(
            Box(xmin=min(inner, edge) - reach, ymin=0.0, xmax=max(inner, edge) + reach, ymax=thickness).outline
            for joins, edge, low in ((glyph.name.form.right, glyph.advance, glyph.advance - thickness), (glyph.name.form.left, 0.0, 0.0))
            if joins
            for ink in (glyph.outline.strip(low, low + thickness).bounds,)
            if ink
            for inner in (min(ink.xmin, ink.xmax, key=lambda x: abs(x - edge)),)
        )
        return copy.replace(glyph, outline=Outline.union(glyph.outline, *bridges)) if bridges else glyph

    bar = Box(xmin=-reach, ymin=0.0, xmax=length + reach, ymax=thickness).outline
    return placed.replaced(
        *(bridged(glyph) for glyph in placed.glyphs if glyph.role in {Role.LETTER, Role.LIGATURE} and glyph.name.codes != kashida),
        *(copy.replace(glyph, advance=length, outline=bar) for glyph in placed.glyphs if glyph.name.codes == kashida),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
