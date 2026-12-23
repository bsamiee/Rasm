"""Digits: a second script's digits sharing the first's drawings, one digit pen, a held zero, a default advance kind, and both `pnum` and `tnum`."""

lazy import unicodedata

import msgspec
lazy from expression import Ok
lazy from fontTools.misc.transform import Identity, Offset

from rasm.typography.faces.declaration import Advance, Em, Ratio, Script
from rasm.typography.rules import measures
lazy from rasm.records.faults import Outcome
lazy from rasm.typography.faces.glyphs import Digit, Source
lazy from rasm.typography.faces.layout import Lookups, Single
lazy from rasm.typography.outlines import measure, paths

# --- [TYPES] ----------------------------------------------------------------------------


class Digits(measures.Rule, frozen=True, kw_only=True):
    """Digits of the script's lead and second digit scripts sharing drawings for the shared decimal values, on one pen, the zero width held to a share of the stem height, and the default advance kind."""

    script: Script
    zero: Ratio | None
    advance: Advance
    bearing: Em | None
    tolerance: Ratio = 0.08

    def applied(self, source: Source, /, **_: object) -> Outcome[Source]:
        """Draws the digits of two scripts on one pen and sets their default advances, `pnum` and `tnum` each reaching its kind from either."""
        (lead, second), shared = self.script.digits, self.script.shared
        own = {
            drawn.name.text: drawn
            for glyph in source.glyphs
            if glyph.codes and isinstance(glyph.role, Digit) and glyph.role.zero in {lead, second}
            for drawn in (source.drawn(glyph.name.text),)
            if drawn.contours
        }
        values = {name: unicodedata.decimal(chr(glyph.name.codes[0])) for name, glyph in own.items()}
        primary = {values[name]: name for name, glyph in own.items() if glyph.role == Digit(zero=lead)}
        models = {name: primary.get(value, name) if glyph.role == Digit(zero=second) and value in shared else name for name, glyph in own.items() for value in (values[name],)}
        strokes = {name: measure.stroke(own[name].contours) for name in dict.fromkeys(models.values())}
        pen = measures.middle(tuple(strokes.values()))
        penned = {name: measure.restroked(contours, pen) if pen and abs(stroke / pen - 1) > self.tolerance else contours for name, stroke in strokes.items() for contours in (own[name].contours,)}
        zero, stem = primary.get(0), source.bounds(source.key(self.script.stem))
        matrices = (
            {zero: Offset(*box.middle).scale(self.zero * (stem[3] - stem[1]) / box.width).translate(-box.middle[0], -box.middle[1])}
            if self.zero is not None and stem is not None and zero is not None and (box := paths.bounds(penned[zero]))
            else {}
        )
        penned |= {name: paths.transformed(penned[name], matrix) for name, matrix in matrices.items()}
        boxes = {model: box for model, contours in penned.items() if (box := paths.bounds(contours))}
        if not boxes:
            return Ok(source)
        widest = min(boxes, key=lambda name: (-boxes[name].width, own[name].name.codes))
        models = {name: model for name, model in models.items() if model in boxes}
        sides = tuple(side for name, model in models.items() for box in (boxes[model],) for side in (box.xmin, own[name].advance - box.xmax) if side >= 0)
        even = (own[widest].advance - boxes[widest].width) / 2
        bearing = measures.middle(sides)
        margin = self.bearing * source.upm if self.bearing is not None else max(bearing, even)
        tabular = boxes[widest].width + 2 * (even if even >= 0 else bearing)
        other = self.advance.other
        aliases = {name: msgspec.structs.replace(own[name].name, suffixes=(*own[name].name.suffixes, other.feature)) for name in models}
        glyphs = tuple(
            msgspec.structs.replace(
                glyph,
                name=alias,
                codes=codes,
                advance=width,
                contours=paths.transformed(penned[model], shift),
                components=(),
                anchors=tuple(msgspec.structs.replace(anchor, x=x, y=y) for anchor in own[model].anchors for x, y in (matrix.transformPoint((anchor.x, anchor.y)),)),
            )
            for name, model in models.items()
            for glyph in (own[name],)
            for alias, kind, codes in ((glyph.name, self.advance, glyph.codes), (aliases[name], other, frozenset()))
            for width in (tabular if kind is Advance.TABULAR else boxes[model].width + 2 * margin,)
            for shift in (boxes[model].centered(width),)
            for matrix in (shift.transform(matrices.get(model, Identity)),)
        )
        order = max((lookup.order for lookup in source.lookups), default=0) + 1
        mapping = {name: alias.text for name, alias in aliases.items()}
        lookups = (
            Single(features=frozendict({other.feature: frozendict()}), order=order, mapping=frozendict(mapping)),
            Single(features=frozendict({self.advance.feature: frozendict()}), order=order + 1, mapping=frozendict({held: default for default, held in mapping.items()})),
        )
        affected = frozenset((*aliases, *(alias.text for alias in aliases.values())))
        features = frozenset(*lookup.features for lookup in lookups)

        def retained(lookup: Lookups, /) -> tuple[Lookups, ...]:
            match lookup:
                case Single(mapping=values) if features & lookup.features.keys():
                    untouched = frozendict({tag: systems for tag, systems in lookup.features.items() if tag not in features})
                    selected = frozendict({tag: systems for tag, systems in lookup.features.items() if tag in features})
                    remaining = frozendict({name: target for name, target in values.items() if name not in affected})
                    return (
                        *((msgspec.structs.replace(lookup, features=untouched),) if untouched else ()),
                        *((msgspec.structs.replace(lookup, features=selected, mapping=remaining),) if remaining else ()),
                    )
                case _:
                    return (lookup,)

        return Ok(msgspec.structs.replace(source.replaced(*glyphs), lookups=(*(*retained(lookup) for lookup in source.lookups), *lookups)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Digits"]
