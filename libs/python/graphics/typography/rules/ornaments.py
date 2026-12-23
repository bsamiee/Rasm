"""Ornament sets: template text removed, copies of one drawing merged, art keeps its Private Use code point or takes the next from the first at even bearings, overlapping tiles keep theirs, and the word space is set."""

lazy from functools import reduce
lazy import unicodedata

import msgspec
lazy from expression import Ok
lazy from expression.collections import Map
lazy from fontTools.misc.transform import Offset

from rasm.typography.faces.declaration import Em, Ratio
from rasm.typography.rules import measures
lazy from rasm.records.faults import Outcome
lazy from rasm.typography.faces.glyphs import Glyph, Ornament, Point, Source
lazy from rasm.typography.faces.names import GlyphName
lazy from rasm.typography.outlines import paths

# --- [TYPES] ----------------------------------------------------------------------------


class Ornaments(measures.Rule, frozen=True, kw_only=True):
    """Ornament art on Private Use code points from the first: glyphs the original maps at text code points outside the Private Use Area removed, copies of one drawing at `same` overlap merged, bearings evened except on tiles with outlines crossing their advance, and word spaces set to `space`."""

    first: int
    space: Em = 0.217
    same: Ratio = 0.998

    def applied(self, source: Source, /, **_: object) -> Outcome[Source]:
        """Keeps the art of an ornament face on its own Private Use code points or the next ones from the first, tiles at their drawn advance and the rest at even bearings, with the word space set."""

        def even(group: tuple[tuple[Glyph, paths.Box, tuple[tuple[Point, ...], ...]], ...], spare: float, /) -> float:
            slots = tuple((abs(box.xmin - (glyph.advance - box.xmax)), glyph.advance) for glyph, box, _ in group if box.xmin >= 0 and glyph.advance >= box.xmax)
            return min(slots)[1] if slots else group[0][1].width + 2 * spare

        categories = {code: unicodedata.category(chr(code)) for code in source.encoded}
        held = frozenset(name for code, name in source.encoded.items() if categories[code] == "Co")
        text = frozenset(name for code, name in source.encoded.items() if categories[code] not in {"Co", "Zs"}) - held
        art = tuple(
            (glyph, box, paths.transformed(glyph.contours, Offset(-box.xmin, -box.ymin)))
            for own in source.by_role(Ornament)
            for glyph in (source.drawn(own.name.text),)
            if glyph.advance > 1 and glyph.name.text not in text and (box := paths.bounds(glyph.contours))
        )

        def classified(groups: Map[int, tuple[int, ...]], index: int, /) -> Map[int, tuple[int, ...]]:
            _, box, shape = art[index]
            owner, members = next(
                (
                    (at, members)
                    for at, members in groups.to_seq()
                    for _, head, model in (art[at],)
                    if abs(head.width - box.width) <= 1 and abs(head.height - box.height) <= 1 and paths.iou(model, shape) >= self.same
                ),
                (index, ()),
            )
            return groups.add(owner, (*members, index))

        groups = reduce(classified, range(len(art)), Map[int, tuple[int, ...]].empty())
        heads = tuple((art[head], tuple(art[index] for index in members)) for head, members in groups.to_seq())
        owned = {head.name.text: own for (head, _, _), group in heads if (own := tuple(sorted({code for glyph, _, _ in group for code in glyph.codes if categories[code] == "Co"})))}
        reserved = frozenset(*values for values in owned.values())
        fresh = (code for code in range(self.first, 0x110000) if code not in reserved and unicodedata.category(chr(code)) == "Co")
        spare = measures.middle(tuple(side for glyph, box, _ in art for side in (box.xmin, glyph.advance - box.xmax) if side > 0))
        kept = tuple(
            Glyph(
                name=GlyphName(stem=(codes[0],)), role=Ornament(), advance=advance, codes=frozenset(codes), contours=head.contours if tile else paths.transformed(head.contours, box.centered(advance))
            )
            for (head, box, _), group in heads
            for codes in (owned.get(head.name.text) or (next(fresh),),)
            for tile in (box.xmin < 0 or box.xmax > head.advance,)
            for advance in ((head.advance if tile else even(group, spare)),)
        )
        spaces = {glyph.name.text: values for glyph in source.glyphs if (values := frozenset(code for code in glyph.codes if categories[code] == "Zs"))}
        primary = min(spaces, key=lambda name: min(spaces[name])) if spaces else None
        nonbreaking = ord("\N{NO-BREAK SPACE}")
        words = tuple(
            msgspec.structs.replace(source.named[name], advance=self.space * source.upm, codes=values | {nonbreaking} if name == primary and nonbreaking not in categories else values)
            for name, values in spaces.items()
        )
        rest = tuple(glyph for glyph in source.glyphs if not isinstance(glyph.role, Ornament) and glyph.name.text not in spaces)
        return Ok(msgspec.structs.replace(source, glyphs=(*rest, *words, *kept), metrics=msgspec.structs.replace(source.metrics, x_height=0, cap_height=0), lookups=()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ornaments"]
