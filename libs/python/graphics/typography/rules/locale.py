"""Locale and cmap: every required and kept-block code point composed from the face's own glyphs, blank format controls, derived signs, language `locl` forms, and required ligatures under `rlig`."""

import sys
lazy import copy
lazy from functools import cache, partial, reduce
lazy from heapq import nsmallest
lazy from itertools import pairwise
lazy import math
lazy import unicodedata

lazy from expression import Ok
lazy from fontTools.misc.transform import Offset, Scale
lazy from fontTools.unicodedata import Blocks
lazy import msgspec
lazy import numpy
lazy from scipy.special import cosdg, sindg

from rasm.typography.faces.coverage import Coverage
from rasm.typography.faces.declaration import Arrangement, Code, Derived, Foot, Script
from rasm.typography.rules import measures
lazy from rasm.records.faults import Outcome
lazy from rasm.typography.faces.glyphs import Component, Glyph, Mark, Point, Side, Source
lazy from rasm.typography.faces.joining import Joining, Joinings
lazy from rasm.typography.faces.layout import Ligatures, Lookups, Single
lazy from rasm.typography.faces.names import Form, GlyphName
lazy from rasm.typography.outlines import measure, paths

# --- [TYPES] ----------------------------------------------------------------------------


class Locale(measures.Rule, frozen=True, kw_only=True):
    """Code points the coverage requires or keeps by block composed from the script's own glyphs, its derived signs, language forms, and required ligatures, a form a letter lacks modeled on its joining group without the dots the `dot` letter carries apart."""

    script: Script
    coverage: Coverage
    dot: Code | None = None

    def applied(self, source: Source, /, *, joinings: Joinings, **_: object) -> Outcome[Source]:
        """Draws the derived signs, seats a stem letter's drawn above mark over the stem where it strays, composes every required and kept-block code point the face lacks from its own glyphs, blanks the format controls at zero advance, and lays out their lookups."""
        script, coverage = self.script, self.coverage
        boxes: dict[Code | None, paths.Box] = {
            code: paths.Box(*rect) for code in {script.stem, *(sign.reference for sign in script.derived)} if code is not None and (rect := source.bounds(source.key(code))) is not None
        }
        derived = tuple(glyph for sign in script.derived if (glyph := _derived(source, sign, boxes.get(sign.reference), joinings)) is not None)
        seated = tuple(
            copy.replace(glyph, contours=(*base, *paths.transformed(marks, Offset(under.middle[0] - over.middle[0], 0.0))), components=())
            for stem in (boxes.get(script.stem),)
            if stem
            for glyph in source.glyphs
            if len(glyph.name.codes) == 1
            and glyph.name.codes[0] in source.encoded
            and len(spelled := unicodedata.normalize("NFD", chr(glyph.name.codes[0]))) > 1
            and spelled.startswith(chr(script.stem))
            and Side.of(ord(spelled[-1])) is Side.ABOVE
            for split in (tuple((paths.bounds(piece), piece) for piece in paths.pieces(source.drawn(glyph.name.text).contours)),)
            for base, marks in ((tuple(*piece for box, piece in split if box and (box.ymin < stem.ymax - 0.05 * stem.height) is below) for below in (True, False)),)
            if (whole := paths.bounds(base))
            and (over := paths.bounds(marks))
            and (under := paths.bounds(paths.strip(base, whole.ymax - stem.width, whole.ymax, axis=1)))
            and abs(over.middle[0] - under.middle[0]) > stem.width / 2
        )
        drawn = source.replaced(*derived, *seated)
        kept = (code for span, block in zip(pairwise((*Blocks.RANGES, sys.maxunicode + 1)), Blocks.VALUES, strict=True) if block in coverage.blocks for code in range(*span))
        wanted = tuple(
            code
            for code in sorted({*coverage.required, *kept} - drawn.encoded.keys())
            if (code in script.spaces or unicodedata.category(chr(code)) not in {"Cn", "Zs"}) and coverage.exclusion(code).is_none()
        )
        bases = {ord(spelled[0]) for code in wanted if (spelled := unicodedata.normalize("NFD", chr(code))) != chr(code)}
        forms_of = cache(partial(_forms, joinings))
        donors = {
            (joinings[code][1], form): held
            for code in reversed(tuple(drawn.encoded))
            if code in joinings
            for form in Form
            if (held := drawn.named.get(drawn.key(code, form))) is not None and held.contours
        }
        nuqta = paths.area(measures.nuqta(drawn, self.dot))
        based = drawn.replaced(
            *(
                measures.made(joinings, GlyphName(stem=(code,), form=form), model.advance, contours=measures.dotted(model, nuqta)[0])
                for code in sorted({*drawn.encoded, *bases} & joinings.keys())
                if not unicodedata.decomposition(chr(code)) and joinings[code][1] != "No_Joining_Group"
                for form in forms_of(code)
                if drawn.key(code, form) not in drawn.named and (model := donors.get((joinings[code][1], form))) is not None
            )
        )
        composed = tuple(
            copy.replace(parts[0], codes=parts[0].codes | {code}) if keys == (name.text,) else measures.made(joinings, name, parts[0].advance, components=tuple(Component(name=key) for key in keys))
            for code in wanted
            for form in forms_of(code)
            for name in (GlyphName(stem=(code,), form=form),)
            for keys in (_resolved(joinings, based, code, form),)
            for parts in (tuple(based.named[key] for key in keys),)
            if len(parts) in {1, 2} and all(isinstance(part.role, Mark) for part in parts[1:]) and (form is Form.ISOL or keys != (name.text,))
        )
        controls = tuple(
            measures.made(joinings, name, 0.0)
            for code in wanted
            for name in (GlyphName(stem=(code,)),)
            if name.text not in based.named and unicodedata.category(chr(code)) == "Cf" and unicodedata.bidirectional(chr(code)) != "AN"
        )
        done = based.replaced(*composed, *controls)
        added = tuple(glyph.name for glyph in done.glyphs if glyph.name.text not in source.named)
        forms = {form.value: {source.key(name.codes[0]): name.text for name in added if len(name.codes) == 1 and name.form is form} for form in Form if form is not Form.ISOL}
        language = script.language[1].strip().lower()
        local = frozendict({
            **{key: target for default, other in script.locl.items() for form in Form if (key := source.key(default, form)) in done.named and (target := source.key(other, form)) in done.named},
            **{copy.replace(name, suffixes=()).text: name.text for name in added if name.suffixes == (language,)},
        })
        required = {(lead, *tail) for lead, tails in script.rlig.items() for tail in ((), *zip(tails))}

        def relaid(lookup: Lookups, /) -> tuple[Lookups, ...]:
            features = frozendict({tag: systems for tag, systems in lookup.features.items() if tag != "locl"})
            match lookup:
                case _ if not features:
                    return ()
                case Single(mapping=held):
                    mappings = {tag: held | forms.get(tag, {}) for tag in features}
                    return tuple(
                        copy.replace(lookup, features=frozendict({tag: features[tag] for tag, own in mappings.items() if own == mapping}), mapping=mapping)
                        for mapping in dict.fromkeys(mappings.values())
                    )
                case Ligatures(rules=rules):
                    promote = "rlig" not in features
                    rows = tuple((promote and source.named[target].name.codes[:2] in required, (parts, target)) for parts, target in rules)
                    scopes = frozendict(rlig=frozendict(sorted((*scope.items() for scope in features.values()), key=lambda row: row[1]) if all(features.values()) else ()))
                    return tuple(
                        copy.replace(lookup, features=scopes if needed else features, rules=tuple(rule for own, rule in rows if own is needed)) for needed in dict.fromkeys(own for own, _ in rows)
                    )
                case _:
                    return (msgspec.structs.replace(lookup, features=features),)

        return Ok(
            copy.replace(
                done, lookups=(*((Single(features=frozendict(locl=frozendict({script.language: False})), order=-1, mapping=local),) if local else ()), *(*relaid(lookup) for lookup in source.lookups))
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _derived(source: Source, sign: Derived, reference: paths.Box | None, joinings: Joinings, /) -> Glyph | None:
    """Draws a derived sign from available glyphs under its layout and repetition values."""
    name = GlyphName(stem=(sign.code,), suffixes=() if sign.variant is None else (sign.variant,))
    held = source.named.get(name.text)
    key = source.key(sign.model) if isinstance(sign.model, int) else sign.model
    parts = tuple(map(source.key, sign.parts))
    if (reference is None and (sign.height is not None or sign.foot not in {Foot.OWN, Foot.BASE})) or (sign.kept and held is not None and held.contours) or not source.named.keys() >= {key, *parts}:
        return None
    model = source.drawn(key)
    box = paths.bounds(model.contours)
    if box is None:
        return None
    reference = reference or box
    factor = sign.height * reference.height / box.height if sign.height is not None and not sign.around else 1.0
    scaled = paths.transformed(model.contours, Scale(factor))
    pieces = paths.pieces(scaled) if sign.around or sign.repeats else ()
    ring = min(((piece, cell) for piece in nsmallest(2, pieces, key=paths.area) if (cell := paths.bounds(piece))), key=lambda row: row[1].ymin, default=None) if len(pieces) > 2 else None
    step = 1.25 * ring[1].width if ring else 0.0
    if sign.around:
        if ring is None or sign.height is None:
            return None
        piece, cell = ring
        radius, (x, y) = sign.height * reference.height / 2, cell.middle
        turns = numpy.linspace(0.0, 360.0, sign.around, endpoint=False)
        spots = zip(radius + step - x + radius * cosdg(turns), reference.middle[1] - y + radius * sindg(turns), strict=True)
        return measures.made(joinings, name, 2 * (radius + step), contours=tuple(*paths.transformed(piece, Offset(dx, dy)) for dx, dy in spots))
    shift = sign.repeats * step
    joined = reduce(partial(_arranged, sign.arrangement, sign.gap * measure.stroke(scaled)), (paths.transformed(source.drawn(part).contours, Scale(factor)) for part in parts), scaled)
    x, y = (paths.bounds(joined) or box).middle
    leaned = paths.transformed(joined, Offset(x, y).skew(math.radians(sign.slant)).translate(-x, -y))
    extent = paths.bounds(leaned) or box
    level = {Foot.OWN: extent.middle[1], Foot.BASE: extent.height / 2, Foot.MIDDLE: reference.middle[1] + extent.height / 2, Foot.CENTER: reference.middle[1]}[sign.foot]
    advance = model.advance * factor + extent.width - factor * box.width + shift
    body = paths.transformed(leaned, Offset(factor * box.xmin + shift + extent.width / 2, level).rotate(math.pi * sign.turned).translate(-extent.middle[0], -extent.middle[1]))
    repeated = tuple(*paths.transformed(ring[0], Offset(index * step, 0.0)) for index in range(sign.repeats)) if ring else ()
    return measures.made(joinings, name, advance, contours=(*body, *repeated))


def _forms(joinings: Joinings, code: int, /) -> tuple[Form, ...]:
    """Forms a letter's joining type takes, each side a form joins one the type joins on."""
    kind = Joining.of(joinings, code)
    return tuple(form for form in Form if (not form.right or kind in {Joining.DUAL, Joining.RIGHT}) and (not form.left or kind in {Joining.DUAL, Joining.LEFT}))


def _resolved(joinings: Joinings, source: Source, code: int, form: Form, /) -> tuple[str, ...]:
    """Keys of the glyphs drawing a code point in a form: its own glyph, else the parts its canonical, positional, or no-break decomposition names resolved alike, empty where a part has none."""
    own = source.key(code, form if form in _forms(joinings, code)[1:] else None)
    if own in source.named:
        return (own,)
    match unicodedata.decomposition(chr(code)).split():
        case [tag, head, *rest] if tag[1:5] in Form:
            shape = Form(tag[1:5])
        case ["<noBreak>", head, *rest] | [head, *rest] if not head.startswith("<"):
            shape = form
        case _:
            return ()
    held = (_resolved(joinings, source, int(head, 16), shape), *(_resolved(joinings, source, int(part, 16), Form.ISOL) for part in rest))
    return tuple(*keys for keys in held) if all(held) else ()


def _arranged(arrangement: Arrangement, gap: float, drawing: tuple[tuple[Point, ...], ...], part: tuple[tuple[Point, ...], ...], /) -> tuple[tuple[Point, ...], ...]:
    """Joins a part to a drawing: centered a gap under it, centered over it within its height grown by the gap, or a gap after it on its own height."""
    frame, piece = paths.bounds(drawing), paths.bounds(part)
    if frame is None or piece is None:
        return drawing
    x, y = frame.middle
    own_x, own_y = piece.middle
    match arrangement:
        case Arrangement.STACKED:
            placed = paths.transformed(part, Offset(x - own_x, frame.ymin - gap - piece.ymax))
        case Arrangement.OVERLAID:
            placed = paths.strip(paths.transformed(part, Offset(x - own_x, y - own_y)), frame.ymin - gap, frame.ymax + gap, axis=1)
        case Arrangement.ROW:
            placed = paths.transformed(part, Offset(frame.xmax + gap - piece.xmin, 0.0))
    return paths.union(drawing, placed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Locale"]
