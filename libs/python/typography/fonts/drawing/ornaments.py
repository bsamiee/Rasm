"""Ornament sets: drawings on Private Use code points at even bearings, copies merged, text glyphs dropped."""

import sys
lazy import copy
lazy from functools import reduce
lazy import unicodedata

lazy from expression import Ok
lazy from expression.collections import Map

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import OrnamentFace
lazy from rasm.fonts.sources.glyphs import Glyph, Role, Source
lazy from rasm.fonts.sources.names import GlyphName
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def encoded(source: Source, face: OrnamentFace, /) -> Outcome[Source]:
    """Keeps each ornament on its own Private Use code points or the next free one from the face's first, tiles at their drawn advance and the rest at even bearings, with the word space set."""
    categories = {code: unicodedata.category(chr(code)) for code in source.encoded}
    held = frozenset(name for code, name in source.encoded.items() if categories[code] == "Co")
    text = frozenset(name for code, name in source.encoded.items() if categories[code] not in {"Co", "Zs"}) - held
    art = tuple(
        (glyph, box, glyph.outline.shifted(-box.xmin, -box.ymin))
        for own in source.by_role(Role.ORNAMENT)
        for glyph in (source.drawn(own.name.text),)
        if glyph.advance > 1 and glyph.name.text not in text and (box := glyph.outline.bounds)
    )

    def classified(groups: Map[int, tuple[int, ...]], index: int, /) -> Map[int, tuple[int, ...]]:
        _, box, shape = art[index]
        owner, members = next(
            (
                (at, members)
                for at, members in groups.to_seq()
                for _, head, model in (art[at],)
                if abs(head.width - box.width) <= 1 and abs(head.height - box.height) <= 1 and model.overlap(shape) >= face.duplicate_overlap
            ),
            (index, ()),
        )
        return groups.add(owner, (*members, index))

    groups = tuple((art[head], tuple(art[index] for index in members)) for head, members in reduce(classified, range(len(art)), Map[int, tuple[int, ...]].empty()).to_seq())
    owned = {head.name.text: own for (head, _, _), group in groups if (own := tuple(sorted({code for glyph, _, _ in group for code in glyph.codes if categories[code] == "Co"})))}
    reserved = frozenset(*values for values in owned.values())
    fresh = (code for code in range(face.first, sys.maxunicode + 1) if code not in reserved and unicodedata.category(chr(code)) == "Co")
    spare = measures.middle(tuple(side for glyph, box, _ in art for side in (box.xmin, glyph.advance - box.xmax) if side > 0))
    kept = tuple(
        Glyph(name=GlyphName(stem=(codes[0],)), advance=advance, codes=frozenset(codes), outline=head.outline if tile else head.outline.transformed(box.centered(advance)))
        for (head, box, _), group in groups
        for codes in (owned.get(head.name.text) or (next(fresh),),)
        for tile in (box.xmin < 0 or box.xmax > head.advance,)
        for advance in (head.advance if tile else _advance(group, spare),)
    )
    spaces = {glyph.name.text: values for glyph in source.glyphs if (values := frozenset(code for code in glyph.codes if categories[code] == "Zs"))}
    primary = min(spaces, key=lambda name: min(spaces[name]), default=None)
    nonbreaking = ord("\N{NO-BREAK SPACE}")
    words = tuple(
        copy.replace(source.named[name], advance=face.word_space * source.upem, codes=values | {nonbreaking} if name == primary and nonbreaking not in categories else values)
        for name, values in spaces.items()
    )
    rest = tuple(glyph for glyph in source.glyphs if glyph.role is not Role.ORNAMENT and glyph.name.text not in spaces)
    return Ok(copy.replace(source, glyphs=(*rest, *words, *kept), metrics=copy.replace(source.metrics, x_height=0, cap_height=0), lookups=()))


def _advance(copies: tuple[tuple[Glyph, Box, Outline], ...], spare: float, /) -> float:
    """Advance of the copy with the evenest bearings, or the drawing's width with spare bearings where none keeps it within its advance."""
    slots = tuple((abs(box.xmin - (glyph.advance - box.xmax)), glyph.advance) for glyph, box, _ in copies if box.xmin >= 0 and glyph.advance >= box.xmax)
    return min(slots)[1] if slots else copies[0][1].width + 2 * spare


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
