"""Measurements the drawing steps and the checks share: the original's scale in source units, glyph maps, the join, the nuqta, and vowels seated on a base."""

from statistics import median
lazy from collections.abc import Callable, Collection, Mapping
lazy import copy
lazy from functools import cache
lazy from itertools import product

lazy from expression.collections import Block
lazy from expression.extra.result import catch, traverse
lazy from fontTools.misc.transform import Transform
lazy from pathops import PathOpsError

from rasm.records.faults import combined, Outcome, present
lazy from rasm.fonts.opentype import OpenTypeFont
lazy from rasm.fonts.scripts.languages import Script
lazy from rasm.fonts.sources.glyphs import Anchor, Component, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Adjustment, Group, Lookup, members
lazy from rasm.fonts.sources.names import Form, GlyphName
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.iterables import grouped

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GLYPHS]


def bounded(source: Source, code: int, /) -> Outcome[tuple[Glyph, Box]]:
    """Returns the drawn glyph of a code point with its extent, `ABSENT` naming the glyph the source lacks or draws blank."""
    name = source.key(code)
    box = source.bounds(name)
    return present(source.face.postscript, f"outline of {name}", None if box is None else (source.drawn(name), box))


def requested(source: Source, codes: Collection[int], /) -> tuple[tuple[Glyph, int], ...]:
    """Returns the drawn glyph of each requested code point once, blank where the source lacks it, with its canonical code over the lowest requested alias."""
    lowest = {source.key(code): code for code in sorted(codes, reverse=True)}
    return tuple(
        (glyph, next((part for part in glyph.name.codes if part in glyph.codes and part in codes), code))
        for name, code in sorted(lowest.items(), key=lambda row: row[1])
        for glyph in (source.drawn(name) if name in source.named else Glyph.of(GlyphName(stem=(code,)), 0.0),)
    )


def mapped(source: Source, matrices: Mapping[str, Transform], /) -> Source:
    """Maps glyphs, their references and their kerning together, keeping components wherever the map of their target can be undone."""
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

    def moved(lookup: Lookup, /) -> Lookup:
        """Kerning in the units of the glyphs it moves, each group parted by their scale."""
        if not isinstance(lookup, Adjustment) or all((matrices[name].xx, matrices[name].yy) == (1.0, 1.0) for parts in lookup.rules for part in parts for name in members(part)):
            return lookup

        def scales(part: Group, /) -> dict[tuple[float, float], tuple[str, ...]]:
            return grouped(((matrices[name].xx, matrices[name].yy), name) for name in members(part))

        rows = tuple(
            (tuple(names[0] if len(names) == 1 else names for _, names in chosen), tuple(scale for scale, _ in chosen), parts)
            for parts in lookup.rules
            for chosen in product(*(scales(part).items() for part in parts))
        )
        return copy.replace(
            lookup,
            rules=frozendict({key: lookup.rules[parts].scaled(*first) for key, (first, *_), parts in rows}),
            following=frozendict({key: lookup.following[parts].scaled(*last) for key, (*_, last), parts in rows if parts in lookup.following}),
        )

    return copy.replace(source, glyphs=tuple(map(changed, source.glyphs)), lookups=tuple(map(moved, source.lookups)))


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
    return combined(bounded(source, stem), present("original", f"outline of {source.key(stem)}", isolated(original, stem).bounds)).map(
        lambda held, extent: (*held, Transform(scale := held[1].height / extent.height, 0, 0, scale, 0, held[1].ymin - scale * extent.ymin))
    )


def isolated(original: OpenTypeFont, code: int, /) -> Outline:
    """Returns the drawing of a letter alone in a font, as `isol` sets it where the glyph it is mapped to is blank."""
    name = original.encoded.get(code)
    return Outline() if name is None else original.outline(name) or text_outline(original, chr(code))


def text_outline(original: OpenTypeFont, text: str, /) -> Outline:
    """Returns the drawing of a text set in a font, missing glyphs left out."""
    run = original.shaped(text)
    return Outline.union(*(outline for glyph, outline in zip(run.glyphs, original.outlines(run), strict=True) if glyph.name != original.order[0]))


# --- [OUTLINES]


def line(source: Source, /) -> float | None:
    """Returns the height letters join at, `None` where most medial forms leave their neighbors at different heights, as the letters of a Nastaliq word climb."""
    medial = tuple((joint(glyph, 0.0, after=False)[1], joint(glyph, 0.0, after=True)[1]) for glyph in source.by_role(Role.LETTER) if glyph.name.form is Form.MEDI)
    return middle(tuple(y for pair in medial for y in pair)) if abs(middle(tuple(before - after for before, after in medial))) <= source.upem / 100 else None


def joint(glyph: Glyph, line: float, /, *, after: bool) -> tuple[float, float]:
    """Returns the point a glyph joins the letter before or after it at, its own where it has one, else the edge of its advance on the line."""
    return next(((anchor.x, anchor.y) for anchor in glyph.joints if anchor.name == ("exit" if after else "entry")), (0.0 if after else glyph.advance, line))


def join(source: Source, /) -> tuple[float, float] | None:
    """Returns the foot and top of the joining stroke of letters that join on one line, the medians at the joints of the medial forms over how far each lies off that line, `None` for a face without them."""
    level, reach = line(source), source.upem / 100
    edges = tuple(
        (box.ymin - rise, box.ymax - rise)
        for glyph in source.by_role(Role.LETTER)
        if level is not None and glyph.name.form is Form.MEDI
        for drawn in (source.drawn(glyph.name.text),)
        for after in (False, True)
        for x, y in (joint(drawn, level, after=after),)
        for rise in (y - level,)
        if (box := (drawn.outline.strip(x, x + reach) if after else drawn.outline.strip(x - reach, x)).bounds)
    )
    return (middle(tuple(low for low, _ in edges)), middle(tuple(high for _, high in edges))) if edges else None


def dotted(glyph: Glyph, nuqta: float, /, sizes: tuple[float, float] = (0.0, 2.5)) -> tuple[Outline, tuple[Outline, ...]]:
    """Splits a letter into its body and its dots and hamzas, any piece, with the pieces inside it, of a size in nuqtas that does not cross a joint, none for a zero nuqta."""
    match glyph.outline.groups if nuqta else ():
        case (body, *rest):
            loose, joined = Block(rest).partition(lambda piece: sizes[0] * nuqta <= piece.area <= sizes[1] * nuqta and not joining(glyph, piece.bounds))
            return sum(joined, start=body), tuple(loose)
        case _:
            return glyph.outline, ()


def joining(glyph: Glyph, box: Box | None, /) -> bool:
    """Whether a piece of a glyph crosses the height it joins a neighbor at past the joint, a joining stroke of a letter drawn in pieces."""
    if box is None:
        return False
    (left, exits), (right, enters) = (joint(glyph, 0.0, after=after) for after in (True, False))
    return (glyph.name.form.left and box.ymin <= exits <= box.ymax and box.xmin <= left) or (glyph.name.form.right and box.ymin <= enters <= box.ymax and box.xmax >= right)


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
