"""Words Unicode encodes as one sign, set from the original's shaped text."""

lazy import copy
lazy from itertools import accumulate

lazy from fontTools.misc.transform import Transform

lazy from rasm.records.faults import Outcome
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.sources.glyphs import Glyph, Source
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [OPERATIONS] -----------------------------------------------------------------------


def worded(source: Source, face: Face, original: CompiledFont, /) -> Outcome[Source]:
    """Sets each word ligature of the face's languages the source lacks from its rows of text, each row centered under the first a mark gap apart, several rows held to a size in stem heights, at the stem's bearings.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    signs = {code: rows for language in face.coverage.languages for code, rows in language.word_ligatures.items()}

    def set_rows(model: Glyph, stem: Box, scale: Transform, /) -> Source:
        (wide, tall), gap, bearing = face.proportions.word_ligature_size, face.proportions.mark_gap * source.upem, (model.advance - stem.width) / 2
        return source.replaced(
            *(
                copy.replace(
                    glyph,
                    codes=glyph.codes | {code},
                    advance=factor * extent.width + 2 * bearing,
                    outline=drawn.transformed((factor, 0.0, 0.0, factor, bearing - factor * extent.xmin, stem.middle[1] - factor * extent.middle[1] if factor != 1.0 else 0.0)),
                )
                for glyph, code in measures.requested(source, signs)
                if not glyph.outline
                for rows in (tuple(measures.text_outline(original, row).transformed(scale) for row in signs[code]),)
                for boxes in (tuple(row.bounds or Box(xmin=0.0, ymin=0.0, xmax=0.0, ymax=0.0) for row in rows),)
                for seats in (accumulate(boxes, lambda above, box: box.shifted(above.middle[0] - box.middle[0], above.ymin - gap - box.ymax)),)
                for drawn in (Outline.union(*(row.shifted(seat.xmin - box.xmin, seat.ymax - box.ymax) for row, box, seat in zip(rows, boxes, seats, strict=True))),)
                if (extent := drawn.bounds)
                for factor in (min(1.0, wide * stem.height / extent.width, tall * stem.height / extent.height) if len(rows) > 1 else 1.0,)
            )
        )

    return measures.placement(source, original, face.script.stem).map(lambda placed: set_rows(*placed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
