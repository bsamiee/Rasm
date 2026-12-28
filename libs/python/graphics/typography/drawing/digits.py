"""Digits drawn on one pen, shared between two languages where both draw them alike, at proportional and tabular widths."""

lazy import copy
lazy import unicodedata

lazy from fontTools.misc.transform import Identity, Offset

lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.sources.glyphs import Role, Source
lazy from rasm.typography.sources.lookups import Lookup, SingleSubstitution

# --- [OPERATIONS] -----------------------------------------------------------------------


def penned(source: Source, face: Face, /) -> Source:
    """Draws the digits of the face's languages on one pen, a later language's as the first's apart from the values a language localizes, and sets their default widths, `pnum` and `tnum` each reaching its kind from either."""
    languages, proportions = face.coverage.languages, face.proportions
    zeros = tuple(language.zero for language in languages)
    apart = {value for language in languages for code in language.localized if (value := unicodedata.decimal(chr(code), None)) is not None}
    held = {
        drawn.name.text: (drawn, code - value, value)
        for glyph in source.by_role(Role.DIGIT)
        if glyph.codes
        for code in glyph.name.codes
        for value in (unicodedata.decimal(chr(code)),)
        if code - value in zeros
        for drawn in (source.drawn(glyph.name.text),)
        if drawn.outline
    }
    first = {value: name for name, (_, zero, value) in held.items() if zero == zeros[0]}
    models = {name: name if zero == zeros[0] or value in apart else first.get(value, name) for name, (_, zero, value) in held.items()}
    outlines = {name: held[name][0].outline for name in dict.fromkeys(models.values())}
    pen = measures.middle(tuple(outline.stroke for outline in outlines.values()))
    drawings = {name: outline.restroked(pen) if pen and abs(outline.stroke / pen - 1) > proportions.stroke_tolerance else outline for name, outline in outlines.items()}
    zero, stem = first.get(0), source.bounds(source.key(face.script.stem))
    scales = (
        {zero: Offset(*box.middle).scale(proportions.zero_width * stem.height / box.width).translate(-box.middle[0], -box.middle[1])}
        if proportions.zero_width is not None and stem is not None and zero is not None and (box := drawings[zero].bounds)
        else {}
    )
    drawings |= {name: drawings[name].transformed(matrix) for name, matrix in scales.items()}
    boxes = {name: box for name, outline in drawings.items() if (box := outline.bounds)}
    if not boxes:
        return source
    models = {name: model for name, model in models.items() if model in boxes}
    widest = min(boxes, key=lambda name: (-boxes[name].width, held[name][0].name.codes))
    even = (held[widest][0].advance - boxes[widest].width) / 2
    bearing = measures.middle(tuple(side for name, model in models.items() for box in (boxes[model],) for side in (box.xmin, held[name][0].advance - box.xmax) if side >= 0))
    margin = proportions.digit_bearing * source.upem if proportions.digit_bearing is not None else max(bearing, even)
    tabular = boxes[widest].width + 2 * (even if even >= 0 else bearing)
    default, other = ("pnum", "tnum") if proportions.proportional_digits else ("tnum", "pnum")
    aliases = {name: copy.replace(held[name][0].name, suffixes=(*held[name][0].name.suffixes, other)) for name in models}
    glyphs = tuple(
        copy.replace(
            glyph,
            name=alias,
            codes=codes,
            advance=width,
            outline=drawings[model].transformed(shift),
            components=(),
            anchors=tuple(copy.replace(anchor, x=x, y=y) for anchor in held[model][0].anchors for x, y in (matrix.transformPoint((anchor.x, anchor.y)),)),
        )
        for name, model in models.items()
        for glyph in (held[name][0],)
        for alias, feature, codes in ((glyph.name, default, glyph.codes), (aliases[name], other, frozenset()))
        for width in (tabular if feature == "tnum" else boxes[model].width + 2 * margin,)
        for shift in (boxes[model].centered(width),)
        for matrix in (shift.transform(scales.get(model, Identity)),)
    )
    order = max((lookup.order for lookup in source.lookups), default=0) + 1
    mapping = {name: alias.text for name, alias in aliases.items()}
    lookups = (
        SingleSubstitution(features=frozendict({other: frozendict()}), order=order, mapping=frozendict(mapping)),
        SingleSubstitution(features=frozendict({default: frozendict()}), order=order + 1, mapping=frozendict({alias: name for name, alias in mapping.items()})),
    )
    redrawn = frozenset((*mapping, *mapping.values()))
    return copy.replace(source.replaced(*glyphs), lookups=(*(*_retained(lookup, redrawn) for lookup in source.lookups), *lookups))


def _retained(lookup: Lookup, redrawn: frozenset[str], /) -> tuple[Lookup, ...]:
    """Drops the redrawn digits from a lookup's own `pnum` and `tnum`, its other features kept whole."""
    widths = {"pnum", "tnum"}
    match lookup:
        case SingleSubstitution(features=features, mapping=mapping) if widths & features.keys():
            kept, selected = (frozendict({tag: systems for tag, systems in features.items() if (tag in widths) is chosen}) for chosen in (False, True))
            remaining = frozendict({name: target for name, target in mapping.items() if name not in redrawn})
            return (*((copy.replace(lookup, features=kept),) if kept else ()), *((copy.replace(lookup, features=selected, mapping=remaining),) if remaining else ()))
        case _:
            return (lookup,)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
