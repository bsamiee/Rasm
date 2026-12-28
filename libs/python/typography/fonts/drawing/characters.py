"""Characters a face needs and its original lacks: composed from its own glyphs, digits on one pen, and words Unicode encodes as one sign."""

import sys
lazy from collections.abc import Callable, Collection, Mapping
lazy import copy
lazy from functools import reduce
lazy from heapq import nsmallest
lazy from itertools import accumulate, pairwise, repeat, starmap
lazy import math
lazy from typing import Literal
lazy import unicodedata

lazy from expression import Ok
lazy from fontTools.misc.transform import Identity, Offset, Scale, Transform
lazy from fontTools.unicodedata import Blocks, ot_tags_from_script
lazy import msgspec
lazy import numpy
lazy from scipy.special import cosdg, sindg

lazy from rasm.fonts.drawing import measures
lazy from rasm.fonts.faces import Face
lazy from rasm.fonts.scripts.joining import joining_group
lazy from rasm.fonts.scripts.languages import Composite, Language
lazy from rasm.fonts.sources.glyphs import Component, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import Adjustment, Lookup, Substitution
lazy from rasm.fonts.sources.names import Form, GlyphName
lazy from rasm.fonts.sources.outlines import Box, Outline
lazy from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def completed(source: Source, face: Face, /) -> Outcome[Source]:
    """Draws the signs the coverage composes, seats a stem letter's drawn above mark over the stem where it strays, composes every required and kept-block character the source lacks, blanks the format controls at zero advance, and lays out their lookups."""
    script, coverage = face.script, face.coverage
    systems = frozendict({_suffix(language): language for language in coverage.languages})
    rows = tuple(
        (GlyphName(stem=(sign.code,), suffixes=(suffix,) * sign.local), sign)
        for suffix, sign in (*((suffix, sign) for suffix, language in systems.items() for sign in language.composites), *zip(repeat(""), coverage.composites))
    )
    first = dict(reversed(rows))
    signs = {name: first[name] for name, _ in rows}
    boxes = {code: box for code in {script.stem, *(sign.reference for sign in signs.values())} if code is not None and (box := source.bounds(source.key(code))) is not None}
    composites = tuple(glyph for name, sign in signs.items() if (glyph := _composite(source, name, sign, boxes.get(sign.reference))) is not None)
    drawn = source.replaced(*composites, *(_recentered(source, boxes[script.stem], script.stem) if script.stem in boxes else ()))
    kept = (code for span, block in zip(pairwise((*Blocks.RANGES, sys.maxunicode + 1)), Blocks.VALUES, strict=True) if block in coverage.blocks for code in range(*span))
    wanted = tuple(
        code
        for code in sorted({*coverage.required, *kept} - drawn.encoded.keys())
        if (code in script.spaces or unicodedata.category(chr(code)) not in {"Cn", "Zs"}) and coverage.exclusion(code) is None
    )
    based = _bodied(drawn, face, frozenset(ord(spelled[0]) for code in wanted if (spelled := unicodedata.normalize("NFD", chr(code))) != chr(code)))
    substituted = _substituted(based)
    composed = tuple(
        copy.replace(parts[0], codes=parts[0].codes | {code}) if keys == (name.text,) else Glyph.of(name, parts[0].advance, components=tuple(Component(name=key) for key in keys))
        for code in wanted
        for form in Form.of(code)
        for name in (GlyphName(stem=(code,), form=form),)
        for keys in (_resolved(based, substituted, code, form),)
        for parts in (tuple(based.named[key] for key in keys),)
        if len(parts) in {1, 2} and all(part.role is Role.MARK for part in parts[1:]) and (form is Form.ISOL or keys != (name.text,))
    )
    controls = tuple(
        Glyph.of(name, 0.0)
        for code in wanted
        for name in (GlyphName(stem=(code,)),)
        if name.text not in based.named and unicodedata.category(chr(code)) == "Cf" and unicodedata.bidirectional(chr(code)) != "AN"
    )
    done = based.replaced(*composed, *controls)
    added = tuple(glyph.name for glyph in done.glyphs if glyph.name.text not in source.named)
    forms = {form.value: {source.key(name.codes[0]): name.text for name in added if len(name.codes) == 1 and name.form is form} for form in Form if form is not Form.ISOL}
    (tag, *_) = ot_tags_from_script(script.code)
    localized = {
        (tag, language.system): _renaming({
            **{key: target for default, other in language.localized.items() for form in Form if (key := source.key(default, form)) in done.named and (target := source.key(other, form)) in done.named},
            **{copy.replace(name, suffixes=()).text: name.text for name in added if name.suffixes == (suffix,)},
        })
        for suffix, language in systems.items()
    }
    written = frozenset(system for system, rules in localized.items() if rules)
    required = {(lead, *tail) for lead, tails in script.required_ligatures.items() for tail in ((), *zip(tails))}
    return Ok(
        copy.replace(
            done,
            lookups=(
                *(Substitution(features=frozendict(locl=frozendict({system: False})), order=-1, rules=localized[system]) for system in localized if system in written),
                *(*_relaid(lookup, source, forms, required, written) for lookup in source.lookups),
            ),
        )
    )


# --- [COMPOSITES]


def _suffix(language: Language, /) -> str:
    return language.system.strip().lower()


def _composite(source: Source, name: GlyphName, sign: Composite, reference: Box | None, /) -> Glyph | None:
    """Draws a sign from the source's glyphs, `None` where the source holds the sign or lacks a glyph it is drawn from."""
    held = source.named.get(name.text)
    key = source.key(sign.base) if isinstance(sign.base, int) else sign.base
    parts = tuple(map(source.key, (*sign.below, *sign.over, *sign.after)))
    if (
        (reference is None and (sign.height is not None or sign.aligned in {"raised", "centered"}))
        or (not sign.redrawn and held is not None and held.outline)
        or not source.named.keys() >= {key, *parts}
    ):
        return None
    base = source.drawn(key)
    box = base.outline.bounds
    if box is None:
        return None
    reference = reference or box
    factor = sign.height * reference.height / box.height if sign.height is not None and not sign.circle else 1.0
    scaled = base.outline.transformed(Scale(factor))
    pieces = scaled.pieces if sign.circle or sign.repeats else ()
    dot = min(((piece, cell) for piece in nsmallest(2, pieces, key=lambda piece: piece.area) if (cell := piece.bounds)), key=lambda row: row[1].ymin, default=None) if len(pieces) > 2 else None
    step = 1.25 * dot[1].width if dot else 0.0
    if sign.circle:
        return None if dot is None or sign.height is None else _circled(name, dot[0], dot[1], sign.circle, sign.height * reference.height / 2, step, reference.middle[1])
    shift, below, over = sign.repeats * step, len(sign.below), len(sign.below) + len(sign.over)
    joined = reduce(
        lambda drawing, row: _joined(drawing, "below" if row[0] < below else "over" if row[0] < over else "after", source.drawn(row[1]).outline.transformed(Scale(factor)), sign.gap * scaled.stroke),
        enumerate(parts),
        scaled,
    )
    x, y = (joined.bounds or box).middle
    leaned = joined.transformed(Offset(x, y).skew(math.radians(sign.slant)).translate(-x, -y))
    extent = leaned.bounds or box
    level = {None: extent.middle[1], "baseline": extent.height / 2, "raised": reference.middle[1] + extent.height / 2, "centered": reference.middle[1]}[sign.aligned]
    advance = base.advance * factor + extent.width - factor * box.width + shift
    body = leaned.transformed(Offset(factor * box.xmin + shift + extent.width / 2, level).rotate(math.pi * sign.turned).translate(-extent.middle[0], -extent.middle[1]))
    return Glyph.of(name, advance, outline=sum((dot[0].shifted(index * step) for index in range(sign.repeats)), start=body) if dot else body)


def _circled(name: GlyphName, piece: Outline, box: Box, count: int, radius: float, step: float, middle: float, /) -> Glyph:
    """Sets copies of a piece around a circle centered on a height, a step free at each side."""
    turns, (x, y) = numpy.linspace(0.0, 360.0, count, endpoint=False), box.middle
    spots = zip(radius + step - x + radius * cosdg(turns), middle - y + radius * sindg(turns), strict=True)
    return Glyph.of(name, 2 * (radius + step), outline=sum(starmap(piece.shifted, spots), start=Outline()))


def _joined(drawing: Outline, placement: Literal["below", "over", "after"], part: Outline, gap: float, /) -> Outline:
    """Joins a part to a drawing: centered a gap under it, centered over it within its height grown by the gap, or a gap after it on its own height."""
    frame, piece = drawing.bounds, part.bounds
    if frame is None or piece is None:
        return drawing
    x, y = frame.middle
    own_x, own_y = piece.middle
    match placement:
        case "below":
            return drawing | part.shifted(x - own_x, frame.ymin - gap - piece.ymax)
        case "over":
            return drawing | part.shifted(x - own_x, y - own_y).strip(frame.ymin - gap, frame.ymax + gap, axis=1)
        case "after":
            return drawing | part.shifted(frame.xmax + gap - piece.xmin)


def _recentered(source: Source, stem: Box, code: int, /) -> tuple[Glyph, ...]:
    """Precomposed stem letters whose above mark is drawn aside from the stem, the mark moved over the stem's top."""
    return tuple(
        copy.replace(glyph, outline=base + mark.shifted(under.middle[0] - over.middle[0]), components=())
        for glyph in source.glyphs
        if len(glyph.name.codes) == 1
        and glyph.name.codes[0] in source.encoded
        and len(spelled := unicodedata.normalize("NFD", chr(glyph.name.codes[0]))) > 1
        and spelled.startswith(chr(code))
        and Side.of(ord(spelled[-1])) is Side.ABOVE
        for pieces in (tuple((piece, piece.bounds) for piece in source.drawn(glyph.name.text).outline.pieces),)
        for base, mark in ((sum((piece for piece, box in pieces if box and (box.ymin < stem.ymax - 0.05 * stem.height) is below), start=Outline()) for below in (True, False)),)
        if (whole := base.bounds) and (over := mark.bounds) and (under := base.strip(whole.ymax - stem.width, whole.ymax, axis=1).bounds) and abs(over.middle[0] - under.middle[0]) > stem.width / 2
    )


# --- [LETTERS]


def _bodied(source: Source, face: Face, bases: frozenset[int], /) -> Source:
    """Gives each letter the source maps or a wanted character decomposes to the forms no glyph of its own and no substitution sets for it, each the body of its joining group's form without its dots."""
    donors = {
        (group, form): held
        for code in reversed(tuple(source.encoded))
        if (group := joining_group(code)) is not None
        for form in Form
        if (held := source.named.get(source.key(code, form))) is not None and held.outline
    }
    nuqta, substituted = measures.nuqta(source, face.dotted).area, _substituted(source)
    return source.replaced(
        *(
            copy.replace(Glyph.of(GlyphName(stem=(code,), form=form), model.advance, outline=measures.dotted(model, nuqta)[0]), anchors=model.joints)
            for code in sorted({*source.encoded, *bases})
            if not unicodedata.decomposition(chr(code)) and (group := joining_group(code)) is not None
            for form in Form.of(code)
            if source.key(code, form) not in source.named and not substituted(source.key(code), form) and (model := donors.get((group, form))) is not None
        )
    )


def _substituted(source: Source, /) -> Callable[[str, Form], tuple[str, ...]]:
    """Glyphs the substitutions of a source set for a glyph in a form, past the ones `ccmp` splits it into first, empty where they set none."""
    rules = tuple((tag, parts[0], targets) for lookup in source.lookups if isinstance(lookup, Substitution) for tag in lookup.features for parts, targets in lookup.rules.items() if len(parts) == 1)
    composed = {glyph: targets for tag, glyph, targets in rules if tag == "ccmp"}
    formed = {(glyph, tag): targets for tag, glyph, targets in rules if tag in Form}

    def targets(glyph: str, form: Form, /) -> tuple[str, ...]:
        head, *rest = composed.get(glyph, (glyph,))
        return (*held, *rest) if (held := formed.get((head, form.value), ())) else ()

    return targets


def _resolved(source: Source, substituted: Callable[[str, Form], tuple[str, ...]], code: int, form: Form, /) -> tuple[str, ...]:
    """Names of the glyphs drawing a character in a form: its own glyph, else the ones substituted for it, else the parts its canonical, positional, or no-break decomposition names resolved alike, empty where a part has none."""
    shaped = form if form in Form.of(code)[1:] else None
    own = source.key(code, shaped)
    if own in source.named:
        return (own,)
    if shaped is not None and (held := substituted(source.key(code), shaped)):
        return held
    match unicodedata.decomposition(chr(code)).split():
        case [tag, head, *rest] if tag[1:5] in Form:
            shape = Form(tag[1:5])
        case ["<noBreak>", head, *rest] | [head, *rest] if not head.startswith("<"):
            shape = form
        case _:
            return ()
    parts = (_resolved(source, substituted, int(head, 16), shape), *(_resolved(source, substituted, int(part, 16), Form.ISOL) for part in rest))
    return tuple(*keys for keys in parts) if all(parts) else ()


# --- [LOOKUPS]


def _relaid(lookup: Lookup, source: Source, forms: Mapping[str, Mapping[str, str]], required: Collection[tuple[int, ...]], localized: Collection[tuple[str, str]], /) -> tuple[Lookup, ...]:
    """Leaves a lookup's `locl` to the languages the face localizes no letter for, adds the drawn forms under their features, and moves the required ligatures of an optional feature to `rlig`."""
    own: frozendict[tuple[str, str], bool] = frozendict({system: needed for system, needed in lookup.features.get("locl", frozendict()).items() if system not in localized and system[1] != "dflt"})
    features = frozendict({tag: own if tag == "locl" else systems for tag, systems in lookup.features.items() if tag != "locl" or own})
    match lookup:
        case _ if not features:
            return ()
        case Substitution(rules=rules) if all(len(parts) == 1 for parts in rules):
            grown = {tag: rules | _renaming(forms.get(tag, {})) for tag in features}
            return tuple(copy.replace(lookup, features=frozendict({tag: features[tag] for tag, held in grown.items() if held == kept}), rules=kept) for kept in dict.fromkeys(grown.values()) if kept)
        case Substitution(rules=rules):
            promote = "rlig" not in features
            rows = {parts: promote and source.named[target].name.codes[:2] in required for parts, (target, *_) in rules.items()}
            scopes = frozendict(rlig=frozendict(sorted((*scope.items() for scope in features.values()), key=lambda row: row[1]) if all(features.values()) else ()))
            return tuple(
                copy.replace(lookup, features=scopes if needed else features, rules=frozendict({parts: rules[parts] for parts, held in rows.items() if held is needed}))
                for needed in dict.fromkeys(rows.values())
            )
        case _:
            return (msgspec.structs.replace(lookup, features=features),)


def _renaming(names: Mapping[str, str], /) -> frozendict[tuple[str, ...], tuple[str, ...]]:
    """Substitution rules setting one glyph for another."""
    return frozendict({(name,): (target,) for name, target in names.items()})


# --- [DIGITS]


def penned(source: Source, face: Face, /) -> Outcome[Source]:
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
        return Ok(source)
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
        Substitution(features=frozendict({other: frozendict()}), order=order, rules=_renaming(mapping)),
        Substitution(features=frozendict({default: frozendict()}), order=order + 1, rules=_renaming({alias: name for name, alias in mapping.items()})),
    )
    redrawn = frozenset((*mapping, *mapping.values()))
    return Ok(copy.replace(source.replaced(*glyphs), lookups=(*(*_retained(lookup, redrawn) for lookup in source.lookups), *lookups)))


def _retained(lookup: Lookup, redrawn: frozenset[str], /) -> tuple[Lookup, ...]:
    """Drops the redrawn digits from a lookup's own `pnum` and `tnum`, its other features kept whole, and from kerning."""
    widths = {"pnum", "tnum"}
    match lookup:
        case Substitution(features=features, rules=rules) if widths & features.keys():
            kept, selected = (frozendict({tag: systems for tag, systems in features.items() if (tag in widths) is chosen}) for chosen in (False, True))
            remaining = frozendict({parts: targets for parts, targets in rules.items() if redrawn.isdisjoint(parts)})
            return (*((copy.replace(lookup, features=kept),) if kept else ()), *((copy.replace(lookup, features=selected, rules=remaining),) if remaining else ()))
        case Adjustment():
            return (changed,) if (changed := lookup.without(redrawn)).rules else ()
        case _:
            return (lookup,)


# --- [WORDS]


def worded(source: Source, face: Face, /) -> Outcome[Source]:
    """Sets each word ligature of the face's languages the source lacks from its rows of text, each row centered under the first a mark gap apart, several rows held to a size in stem heights, at the stem's bearings.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    signs = {code: rows for language in face.coverage.languages for code, rows in language.word_ligatures.items()}

    def set_rows(model: Glyph, stem: Box, scale: Transform, /) -> Source:
        (wide, tall), gap, bearing = face.proportions.word_ligature_size, face.proportions.mark_gap * source.upem, (model.advance - stem.width) / 2
        return source.replaced(
            *(
                copy.replace(
                    glyph,
                    codes=glyph.codes | {code},
                    advance=factor * extent.width + 2 * bearing,
                    outline=drawn.transformed((factor, 0.0, 0.0, factor, bearing - factor * extent.xmin, stem.middle[1] - factor * extent.middle[1] if factor != 1.0 else 0.0)),
                )
                for glyph, code in measures.requested(source, signs)
                if not glyph.outline
                for rows in (tuple(measures.text_outline(source.original, row).transformed(scale) for row in signs[code]),)
                for boxes in (tuple(row.bounds or Box(xmin=0.0, ymin=0.0, xmax=0.0, ymax=0.0) for row in rows),)
                for seats in (accumulate(boxes, lambda above, box: box.shifted(above.middle[0] - box.middle[0], above.ymin - gap - box.ymax)),)
                for drawn in (Outline.union(*(row.shifted(seat.xmin - box.xmin, seat.ymax - box.ymax) for row, box, seat in zip(rows, boxes, seats, strict=True))),)
                if (extent := drawn.bounds)
                for factor in (min(1.0, wide * stem.height / extent.width, tall * stem.height / extent.height) if len(rows) > 1 else 1.0,)
            )
        )

    return measures.placement(source, face.script.stem).map(lambda placed: set_rows(*placed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
