"""Apparent size: the script's glyphs scaled to the stem height and every glyph moved onto the face's units per em."""

lazy import copy
lazy import math

lazy from fontTools.misc import transform
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.unicodedata import script_extension

lazy from rasm.records.faults import Outcome
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.sources.glyphs import Source

# --- [OPERATIONS] -----------------------------------------------------------------------


def scaled(source: Source, face: Face, original: CompiledFont, corpus: Corpus, /) -> Outcome[Source]:
    """Scales the script's glyphs to the stem height, the marked texts spanning at most the greatest line pitch, and moves every glyph and line metric onto the face's units per em.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    script, height, (_, pitch) = face.script, face.proportions.alef_height, face.proportions.line_pitch
    span = max((box.height for line in corpus.marked if (box := measures.text_outline(original, line).bounds)), default=0.0)
    metrics, unit = source.metrics, face.units_per_em / source.upem
    return measures.placement(source, original, script.stem).map(
        lambda placed: copy.replace(
            source,
            upem=face.units_per_em,
            glyphs=measures.mapped(
                source,
                {
                    glyph.name.text: transform.Scale(factor * unit if glyph.name.codes and all(script.code in script_extension(chr(code)) for code in glyph.name.codes) else unit)
                    for factor in (min(height * source.upem / placed[1].ymax if height is not None else 1.0, pitch * source.upem / (placed[2].xx * span) if span else math.inf),)
                    for glyph in source.glyphs
                },
            ).glyphs,
            metrics=copy.replace(
                metrics,
                ascender=otRound(metrics.ascender * unit),
                descender=otRound(metrics.descender * unit),
                line_gap=otRound(metrics.line_gap * unit),
                win_ascent=otRound(metrics.win_ascent * unit),
                win_descent=otRound(metrics.win_descent * unit),
                x_height=otRound(metrics.x_height * unit),
                cap_height=otRound(metrics.cap_height * unit),
                caret_offset=otRound(metrics.caret_offset * unit),
            ),
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
