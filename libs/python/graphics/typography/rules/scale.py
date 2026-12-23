"""Apparent size: script glyphs scaled to the stem height within the marked span cap, every glyph moved onto the new units per em."""

lazy import math

import msgspec
lazy from fontTools.misc import transform
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.unicodedata import script_extension

from rasm.typography.faces.declaration import Em, Script
from rasm.typography.rules import measures
lazy from rasm.records.faults import Outcome
lazy from rasm.typography.faces.glyphs import Source
lazy from rasm.typography.outlines import paths
lazy from rasm.typography.shaping.corpus import Corpus
lazy from rasm.typography.shaping.runs import Binary

# --- [TYPES] ----------------------------------------------------------------------------


class Scale(measures.Rule, frozen=True, kw_only=True):
    """Apparent size: script glyphs held to the stem height with the factor capped at a marked corpus span of `cap`, every glyph moved onto `upm`."""

    script: Script
    height: Em | None
    cap: Em
    upm: int = 2048

    def applied(self, source: Source, /, *, original: Binary, corpus: Corpus, **_: object) -> Outcome[Source]:
        """Scales script glyphs to the stem height, the marked corpus spanning at most the cap, and moves every glyph onto the new units per em.

        Returns:
            Ok(scaled source), `ABSENT` for a face without a drawn stem.
        """
        span = max((box.height for line in corpus.marked if (box := paths.bounds(measures.text_outline(original, line)))), default=0.0)
        metrics, unit = source.metrics, self.upm / source.upm
        return measures.placement(source, original, self.script.stem).map(
            lambda held: msgspec.structs.replace(
                source,
                upm=self.upm,
                glyphs=measures.mapped(
                    source,
                    {
                        glyph.name.text: transform.Scale(factor * unit if glyph.name.codes and all(self.script.scripts & set(script_extension(chr(code))) for code in glyph.name.codes) else unit)
                        for factor in (min(self.height * source.upm / held[1].ymax if self.height is not None else 1.0, self.cap * source.upm / (held[2].xx * span) if span else math.inf),)
                        for glyph in source.glyphs
                    },
                ).glyphs,
                metrics=msgspec.structs.replace(
                    metrics,
                    ascender=otRound(metrics.ascender * unit),
                    descender=otRound(metrics.descender * unit),
                    win_ascent=otRound(metrics.win_ascent * unit),
                    win_descent=otRound(metrics.win_descent * unit),
                    x_height=otRound(metrics.x_height * unit),
                    cap_height=otRound(metrics.cap_height * unit),
                    caret_offset=otRound(metrics.caret_offset * unit),
                ),
            )
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Scale"]
