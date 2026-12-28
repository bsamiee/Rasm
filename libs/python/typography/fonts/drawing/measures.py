"""Measurements the drawing steps and the checks share: the original's scale in source units, glyph maps, the join, the nuqta, and vowels seated on a base."""

from statistics import median
lazy from collections.abc import Callable, Collection, Mapping
lazy import copy
lazy from functools import cache

lazy from expression import option
lazy from expression.collections import Block
lazy from expression.extra.result import catch, traverse
lazy from fontTools.misc.transform import Transform
lazy from pathops import PathOpsError

lazy from rasm.fonts.opentype import OpenTypeFont
lazy from rasm.fonts.scripts.languages import Script
lazy from rasm.fonts.sources.glyphs import Anchor, Component, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.names import Form, GlyphName
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GLYPHS]


def bounded(source: Source, code: int, /) -> Outcome[tuple[Glyph, Box]]:
    """Returns the drawn glyph of a code point with its extent, `ABSENT` naming the glyph the source lacks or draws blank."""
    name = source.key(code)
    box = source.bounds(name)
    return option.of_optional(None if box is None else (source.drawn(name), box)).to_result_with(lambda: Fault.of(Reason.ABSENT, source.face.postscript, member=f"outline of {name}"))


def requested(source: Source, codes: Collection[int], /) -> tuple[tuple[Glyph, int], ...]:
    """Returns the drawn glyph of each requested code point once, blank where the source lacks it, with its canonical code over the lowest requested alias."""
    lowest = {source.key(code): code for code in sorted(codes, reverse=True)}
    return tuple(
        (glyph, next((part for part in glyph.name.codes if part in glyph.codes and part in codes), code))
        for name, code in sorted(lowest.items(), key=lambda row: row[1])
        for glyph in (source.drawn(name) if name in source.named else Glyph.of(GlyphName(stem=(code,)), 0.0),)
    )


def mapped(source: Source, matrices: Mapping[str, Transform], /) -> Source:
    """Maps glyphs and their references together, keeping components wherever the map of their target can be undone."""
    inverse = cache(catch(Transform.inverse, exception=ZeroDivisionError))

    def changed(glyph: Glyph, /) -> Glyph:
        matrix = matrices[glyph.name.text]
        outline, kept = (
            traverse(lambda part: inverse(matrices[part.name]).map(lambda backward: Component(name=part.name, transform=matrix.transform(part.transform).transform(backward))), Block(glyph.components))
            .map(lambda parts: (glyph.outline, tuple(parts)))
            .default_with(lambda _: (source.drawn(glyph.name.text).outline, ()))
        )
        return copy.replace(
            glyph,
            advance=glyph.advance * matrix.xx,
            outline=outline.transformed(matrix),
            anchors=tuple(Anchor(name=anchor.name, x=x, y=y) for anchor in glyph.anchors for x, y in (matrix.transformPoint((anchor.x, anchor.y)),)),
            components=kept,
        )

    return copy.replace(source, glyphs=tuple(map(changed, source.glyphs)))


def naming[T](change: Callable[[Glyph], T], /) -> Callable[[Glyph], T]:
    """Returns a change of one glyph that names the glyph in the error of an outline skia-pathops refuses."""

    def named(glyph: Glyph, /) -> T:
        try:
            return change(glyph)
        except PathOpsError as error:
            raise PathOpsError(f"{glyph.name}: {error}") from error

    return named


# --- [ORIGINAL]


def placement(source: Source, stem: int, /) -> Outcome[tuple[Glyph, Box, Transform]]:
    """Returns the source's stem letter, its extent, and the map from its original's drawing to its own by the height and foot of that letter."""
    original = source.original
    return combined(
        bounded(source, stem),
        option
        .of_optional(original.encoded.get(stem))
        .bind(lambda name: option.of_optional(original.outline(name).bounds))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, "original", member=f"outline of {source.key(stem)}")),
    ).map(lambda held, extent: (*held, Transform(scale := held[1].height / extent.height, 0, 0, scale, 0, held[1].ymin - scale * extent.ymin)))


def text_outline(original: OpenTypeFont, text: str, /) -> Outline:
    """Returns the drawing of a text set in a font, missing glyphs left out."""
    run = original.shaped(text)
    return Outline.union(*(outline for glyph, outline in zip(run.glyphs, original.outlines(run), strict=True) if glyph.name != original.order[0]))


# --- [OUTLINES]


def join(source: Source, /) -> tuple[float, float] | None:
    """Returns the foot and top of the joining stroke, the medians at the joining edges of the medial forms, `None` for a face without them."""
    edges = tuple(
        box
        for glyph in source.by_role(Role.LETTER)
        if glyph.name.form is Form.MEDI
        for drawn in (source.drawn(glyph.name.text),)
        for low, high in ((drawn.advance - source.upem / 100, drawn.advance), (0.0, source.upem / 100))
        if (box := drawn.outline.strip(low, high).bounds)
    )
    return (middle(tuple(box.ymin for box in edges)), middle(tuple(box.ymax for box in edges))) if edges else None


def dotted(glyph: Glyph, nuqta: float, /, sizes: tuple[float, float] = (0.0, 2.5)) -> tuple[Outline, tuple[Outline, ...]]:
    """Splits a letter into its body and its dots and hamzas, any piece, with the pieces inside it, of a size in nuqtas that does not cross the baseline at a joining edge, none for a zero nuqta."""
    match glyph.outline.groups if nuqta else ():
        case (body, *rest):
            loose, joined = Block(rest).partition(lambda piece: sizes[0] * nuqta <= piece.area <= sizes[1] * nuqta and not joining(glyph.name.form, glyph.advance, piece.bounds))
            return sum(joined, start=body), tuple(loose)
        case _:
            return glyph.outline, ()


def joining(form: Form, advance: float, box: Box | None, /) -> bool:
    """Whether a piece crosses the baseline at an edge where its form joins, a joining stroke of a letter drawn in pieces."""
    return box is not None and box.ymin <= 0 <= box.ymax and ((form.left and box.xmin <= 0) or (form.right and box.xmax >= advance))


def nuqta(source: Source, letter: int | None, /) -> Outline:
    """Returns the source's one nuqta, the smallest piece of a letter with one dot, empty where it draws none or no letter is given."""
    held = source.drawn(name).outline.groups if letter is not None and (name := source.key(letter)) in source.named else ()
    return min(held, key=lambda piece: piece.area) if len(held) > 1 else Outline()


def vowels(source: Source, script: Script, side: Side, /) -> tuple[tuple[str, Outline], ...]:
    """Vowel and reading marks of a side the source draws, the marks of each anchor tier united about their foot, by the base anchor the tier attaches to."""
    return tuple(
        (f"{side}{tier}", outline)
        for tier in ("", "wide")
        for outline in (
            Outline.union(
                *(
                    drawn.outline.shifted(-anchor.x, -anchor.y)
                    for name in (source.key(code) for code in script.marks if Side.of(code) is side)
                    if name in source.named
                    for drawn in (source.drawn(name),)
                    for anchor in drawn.anchor(f"_{side}{tier}").to_list()
                )
            ),
        )
        if outline
    )


def seated(glyph: Glyph, vowels: tuple[tuple[str, Outline], ...], /) -> Outline:
    """Vowel tiers set at a glyph's base anchors of their tier, on every component of a ligature."""
    return Outline.union(*(outline.shifted(anchor.x, anchor.y) for name, outline in vowels for anchor in glyph.anchors if anchor.name.partition("_")[0] == name))


def middle(values: tuple[float, ...], /, default: float = 0.0) -> float:
    """Returns the median of measured values, the default where nothing was measured."""
    return median(values) if values else default


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
