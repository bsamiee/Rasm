"""Size and vertical metrics: the script scaled to its stem height, and the lines measured on a font's own text."""

lazy from collections.abc import Iterable
lazy import copy
lazy from functools import reduce
lazy import math

lazy from fontTools.misc import transform
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.unicodedata import script_extension

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.opentype import OpenTypeFont, VerticalMetrics
lazy from rasm.fonts.sources.glyphs import Role, Source
lazy from rasm.fonts.sources.names import Form
lazy from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def heights(source: Source, /) -> VerticalMetrics:
    """Reads the metrics a drawing decides before its text is set.

    Returns:
        The source's metrics with the x and cap heights at the tops of `x` and `H` as OS/2 defines them, the face's slant with its caret offset about the middle of the stem, and the lowest
        readable size, one pixel across the median counter of the letters whose counters close first or of every glyph.
    """
    face = source.face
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


def measured(source: Source, font: OpenTypeFont, /) -> VerticalMetrics:
    """Measures the line and Windows metrics of a compiled source on its own text.

    Returns:
        The line a text face's plain texts need, its marked texts fitted within the greatest line height and padded to the least with an odd unit above, or an ornament face's own line, and
        Windows metrics over every glyph and every corpus and matrix run.
    """
    face, vertical, corpus = source.face, source.metrics, source.face.coverage.corpus
    top, foot = _reach(font, corpus.runs(corpus.lines, corpus.matrix))
    boxes = tuple(box for name in source.named if (box := source.bounds(name)))
    ascender, descender = _line(source, face, font) if isinstance(face, Face) else (vertical.ascender, vertical.descender)
    return copy.replace(
        vertical,
        ascender=ascender,
        descender=descender,
        win_ascent=max(math.ceil(max(top, *(box.ymax for box in boxes), 0.0)), ascender),
        win_descent=max(math.ceil(-min(foot, *(box.ymin for box in boxes), 0.0)), -descender),
    )


def scaled(source: Source, face: Face, /) -> Outcome[Source]:
    """Scales the script's glyphs to the stem height, the marked texts spanning at most the greatest line height, and moves every glyph and line metric onto the face's units per em. Digits inside a number sign keep its size.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    script, height, (_, most) = face.script, face.proportions.alef_height, face.proportions.line_height
    span = max((box.height for line in face.coverage.corpus.marked if (box := measures.text_outline(source.original, line).bounds)), default=0.0)
    metrics, unit = source.metrics, face.units_per_em / source.upem
    return measures.placement(source, script.stem).map(
        lambda placed: copy.replace(
            measures.mapped(
                source,
                {
                    glyph.name.text: transform.Scale(
                        factor * unit if glyph.role is not Role.PART and glyph.name.codes and all(script.code in script_extension(chr(code)) for code in glyph.name.codes) else unit
                    )
                    for factor in (min(height * source.upem / placed[1].ymax if height is not None else 1.0, most * source.upem / (placed[2].xx * span) if span else math.inf),)
                    for glyph in source.glyphs
                },
            ),
            upem=face.units_per_em,
            metrics=metrics.scaled(unit),
        )
    )


def _line(source: Source, face: Face, font: OpenTypeFont, /) -> tuple[int, int]:
    corpus, (least, most) = face.coverage.corpus, face.proportions.line_height
    plain = _reach(font, ((text, language) for language, texts in corpus.prose.items() for text in texts))
    marked = _reach(font, corpus.runs(corpus.marked, corpus.quranic, corpus.descending))
    low, high = math.ceil(least * source.upem), math.floor(most * source.upem)
    plain_top, plain_foot, marked_top, marked_foot = math.ceil(plain[0]), math.floor(plain[1]), math.ceil(marked[0]), math.floor(marked[1])
    lowest = min(plain_foot, marked_foot)
    top = max(plain_top, min(marked_top, lowest + high))
    foot = max(lowest, min(plain_foot, top - high))
    pad, extra = divmod(max(low - (top - foot), 0), 2)
    return top + pad + extra, foot - pad


def _reach(font: OpenTypeFont, texts: Iterable[tuple[str, str | None]], /) -> tuple[float, float]:
    """Greatest height over and depth under the baseline of the texts a font holds every character of."""
    return reduce(lambda held, box: (max(held[0], box.ymax), min(held[1], box.ymin)), (box for text, language in texts if (box := font.ink_bounds(text, language))), (0.0, 0.0))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
