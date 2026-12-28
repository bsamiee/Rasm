"""Size and vertical metrics: the script scaled to its stem height, and the lines measured on a font's own text."""

lazy import copy
lazy from functools import reduce
lazy import math

lazy from fontTools.misc import transform
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.unicodedata import script_extension

lazy from rasm.records.faults import Outcome
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.corpora import Corpus
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face, OrnamentFace
lazy from rasm.typography.metrics import VerticalMetrics
lazy from rasm.typography.sources.glyphs import Source
lazy from rasm.typography.sources.names import Form

# --- [OPERATIONS] -----------------------------------------------------------------------


def heights(source: Source, face: Face | OrnamentFace, /) -> VerticalMetrics:
    """Reads the metrics a drawing decides before its text is set.

    Returns:
        The source's metrics with the x and cap heights at the tops of `x` and `H` as OS/2 defines them, the face's slant with its caret offset about the middle of the stem, and the lowest
        readable size, one pixel across the median counter of the letters whose counters close first or of every glyph.
    """
    letters, stem, slant, lowest = (face.script.counters, face.script.stem, face.italic_angle, face.lowest_ppem) if isinstance(face, Face) else ((), None, 0.0, None)
    names = frozenset(source.key(code, form) for code in letters for form in Form)
    counters = tuple(
        width
        for glyph in source.glyphs
        if (not letters or glyph.name.text in names) and (width := min((2 * void.inradius for void in source.drawn(glyph.name.text).outline.counters), default=0.0)) > 0
    )
    x_height, cap_height = (otRound(box.ymax) if (box := source.bounds(source.key(code))) else 0 for code in map(ord, "xH"))
    about = box.middle[1] if stem is not None and (box := source.bounds(source.key(stem))) else 0.0
    return copy.replace(
        source.metrics,
        line_gap=0,
        lowest_ppem=lowest or (math.ceil(source.upem / measures.middle(counters)) if counters else source.metrics.lowest_ppem),
        x_height=x_height,
        cap_height=cap_height,
        italic_angle=slant,
        caret_offset=otRound(math.tan(math.radians(slant)) * about),
    )


def measured(source: Source, face: Face | OrnamentFace, font: CompiledFont, corpus: Corpus, /) -> VerticalMetrics:
    """Measures the line and Windows metrics of a compiled source on its own text.

    Returns:
        The line a text face's plain texts need, its marked texts fitted within the greatest line pitch and padded to the least with an odd unit above, or an ornament face's own line, and
        Windows metrics over every glyph and every corpus and matrix run.
    """
    vertical, languages = source.metrics, corpus.languages
    top, foot = _reach(font, tuple((text, language) for text in (*corpus.lines, *corpus.matrix) for language in languages))
    boxes = tuple(box for name in source.named if (box := source.bounds(name)))
    ascender, descender = _line(source, face, font, corpus) if isinstance(face, Face) else (vertical.ascender, vertical.descender)
    return copy.replace(
        vertical,
        ascender=ascender,
        descender=descender,
        win_ascent=max(math.ceil(max(top, *(box.ymax for box in boxes), 0.0)), ascender),
        win_descent=max(math.ceil(-min(foot, *(box.ymin for box in boxes), 0.0)), -descender),
    )


def _line(source: Source, face: Face, font: CompiledFont, corpus: Corpus, /) -> tuple[int, int]:
    least, most = face.proportions.line_pitch
    plain = _reach(font, tuple((text, language) for language, texts in corpus.prose.items() for text in texts))
    marked = _reach(font, tuple((text, language) for text in (*corpus.marked, *corpus.quranic, *corpus.descending) for language in corpus.languages))
    low, high = math.ceil(least * source.upem), math.floor(most * source.upem)
    plain_top, plain_foot, marked_top, marked_foot = math.ceil(plain[0]), math.floor(plain[1]), math.ceil(marked[0]), math.floor(marked[1])
    top = max(plain_top, min(max(plain_top, marked_top), min(plain_foot, marked_foot) + high))
    foot = max(min(plain_foot, marked_foot), min(plain_foot, top - high))
    pad, extra = divmod(max(low - (top - foot), 0), 2)
    return top + pad + extra, foot - pad


def _reach(font: CompiledFont, texts: tuple[tuple[str, str | None], ...], /) -> tuple[float, float]:
    """Greatest height over and depth under the baseline of the texts a font holds every character of."""
    return reduce(lambda held, box: (max(held[0], box.ymax), min(held[1], box.ymin)), (box for text, language in texts if (box := font.extent(text, language))), (0.0, 0.0))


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
