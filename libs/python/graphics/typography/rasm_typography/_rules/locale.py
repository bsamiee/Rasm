"""Locale and cmap: every required and kept-block code point composed from the face's own glyphs, blank format controls, derived signs, language `locl` forms, and required ligatures under `rlig`."""

import sys
lazy import copy
lazy from functools import partial, reduce
lazy from heapq import nsmallest
lazy from itertools import islice, pairwise
lazy import math
lazy import unicodedata

lazy from expression import Ok
lazy from fontTools.misc.transform import Offset, Scale
lazy from fontTools.unicodedata import Blocks
lazy import msgspec
lazy import numpy as np
lazy from scipy.special import cosdg, sindg

from rasm_typography._faces.coverage import Coverage
from rasm_typography._faces.declaration import Arrangement, Code, Foot, Script
from rasm_typography._rules import measures
lazy from rasm_records import Outcome
lazy from rasm_typography._faces.glyphs import Component, Joining, Joinings, Mark, Point, Side, Source
lazy from rasm_typography._faces.layout import Ligatures, Single
lazy from rasm_typography._faces.names import Form, GlyphName
lazy from rasm_typography._outlines import measure, paths

# --- [MODELS] ---------------------------------------------------------------------------


class Locale(measures.Rule, frozen=True, kw_only=True):
    """Code points the coverage requires or keeps by block composed from the script's own glyphs, its derived signs, language forms, and required ligatures, a form a letter lacks modeled on its joining group without the dots the `dot` letter carries apart."""

    script: Script
    coverage: Coverage
    dot: Code | None = None

    def applied(self, source: Source, /, *, joinings: Joinings, **_: object) -> Outcome[Source]:
        """Draws the derived signs, seats a stem letter's drawn above mark over the stem where it strays, composes every required and kept-block code point the face lacks from its own glyphs, blanks the format controls at zero advance, and lays out their lookups."""
        script, coverage = self.script, self.coverage
        boxes: dict[Code | None, paths.Box] = {
            code: paths.Box.of(rect) for code in {script.stem, *(sign.reference for sign in script.derived)} if code is not None and (rect := source.bounds(source.key(code))) is not None
        }
        derived = tuple(
            measures.made(joinings, name, advance, contours=(*body, *(*paths.transformed(piece, Offset(x, y)) for piece, *_ in ring for x, y in spots)))
            for sign in script.derived
            if sign.reference in boxes or (sign.height is None and sign.foot in {Foot.OWN, Foot.BASE})
            for name in (GlyphName(stem=(sign.code,), suffixes=() if sign.variant is None else (sign.variant,)),)
            if not (sign.kept and (held := source.named.get(name.text)) and held.contours)
            for key, *parts in ((source.key(sign.model) if isinstance(sign.model, int) else sign.model, *map(source.key, sign.parts)),)
            if source.named.keys() >= {key, *parts} and (box := paths.bounds(source.drawn(key).contours))
            for reference in (boxes.get(sign.reference, box),)
            for factor in (1.0 if sign.height is None or sign.around else sign.height * reference.height / box.height,)
            for scaled in (paths.transformed(source.drawn(key).contours, Scale(factor)),)
            for pieces in (paths.pieces(scaled) if sign.around or sign.repeats else (),)
            for ring in (
                sorted(
                    ((piece, cell, 1.25 * cell.width) for piece in (nsmallest(2, pieces, key=paths.area) if len(pieces) > 2 else ()) for cell in (paths.bounds(piece),) if cell),
                    key=lambda row: row[1].ymin,
                )[:1],
            )
            for advance, body, spots in (
                (
                    (2 * (radius + step), (), tuple(zip(radius + step - x + radius * cosdg(turns), reference.middle[1] - y + radius * sindg(turns), strict=True)))
                    for _, cell, step in ring
                    if sign.height is not None
                    for radius, turns, (x, y) in ((sign.height * reference.height / 2, np.linspace(0.0, 360.0, sign.around, endpoint=False), cell.middle),)
                )
                if sign.around
                else (
                    (
                        source.drawn(key).advance * factor + extent.width - factor * box.width + shift,
                        paths.transformed(leaned, Offset(factor * box.xmin + shift + extent.width / 2, level).rotate(math.pi * sign.turned).translate(-extent.middle[0], -extent.middle[1])),
                        tuple((index * step, 0.0) for *_, step in ring for index in range(sign.repeats)),
                    )
                    for shift in (sign.repeats * sum(step for *_, step in ring),)
                    for joined in (
                        reduce(partial(_arranged, sign.arrangement, sign.gap * measure.stroke(scaled)), (paths.transformed(source.drawn(part).contours, Scale(factor)) for part in parts), scaled),
                    )
                    for x, y in ((paths.bounds(joined) or box).middle,)
                    for leaned in (paths.transformed(joined, Offset(x, y).skew(math.radians(sign.slant)).translate(-x, -y)),)
                    for extent in (paths.bounds(leaned) or box,)
                    for level in ({Foot.OWN: extent.middle[1], Foot.BASE: extent.height / 2, Foot.MIDDLE: reference.middle[1] + extent.height / 2, Foot.CENTER: reference.middle[1]}[sign.foot],)
                )
            )
        )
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
            and (under := paths.bounds(paths.strip(base, whole.ymax - stem.width, whole.ymax, axis="y")))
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
        groups = {code: joinings[code][1] for code in drawn.encoded if code in joinings}
        nuqta = paths.area(measures.nuqta(drawn, self.dot))
        based = drawn.replaced(
            *(
                measures.made(joinings, GlyphName(stem=(code,), form=form), model.advance, contours=measures.dotted(model, nuqta)[0])
                for code in sorted({*drawn.encoded, *bases} & joinings.keys())
                if not unicodedata.decomposition(chr(code)) and joinings[code][1] != "No_Joining_Group"
                for form in _forms(joinings, code)
                if drawn.key(code, form) not in drawn.named
                for model in islice(
                    (held for other, group in groups.items() if other != code and group == joinings[code][1] for held in drawn.glyph(drawn.key(other, form)).to_list() if held.contours), 1
                )
            )
        )
        composed = tuple(
            copy.replace(parts[0], codes=parts[0].codes | {code}) if keys == (name.text,) else measures.made(joinings, name, parts[0].advance, components=tuple(Component(name=key) for key in keys))
            for code in wanted
            for form in _forms(joinings, code)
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
        relaid = tuple(
            laid
            for lookup in source.lookups
            for features in (frozendict({tag: systems for tag, systems in lookup.features.items() if tag != "locl"}),)
            if features
            for laid in (
                (
                    copy.replace(lookup, features=frozendict({tag: features[tag] for tag, own in mappings.items() if own == mapping}), mapping=mapping)
                    for mappings in ({tag: lookup.mapping | forms.get(tag, {}) for tag in features},)
                    for mapping in dict.fromkeys(mappings.values())
                )
                if isinstance(lookup, Single)
                else (
                    copy.replace(
                        lookup,
                        features=frozendict(rlig=frozendict(sorted((*scope.items() for scope in features.values()), key=lambda row: row[1]) if all(features.values()) else ())) if needed else features,
                        rules=tuple(rule for own, rule in rows if own is needed),
                    )
                    for rows in (tuple(("rlig" not in features and source.named[rule[1]].name.codes[:2] in required, rule) for rule in lookup.rules),)
                    for needed in dict.fromkeys(own for own, _ in rows)
                )
                if isinstance(lookup, Ligatures)
                else (msgspec.structs.replace(lookup, features=features),)
            )
        )
        return Ok(copy.replace(done, lookups=(*((Single(features=frozendict(locl=frozendict({script.language: False})), order=-1, mapping=local),) if local else ()), *relaid)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _forms(joinings: Joinings, code: int, /) -> tuple[Form, ...]:
    """Forms a letter's joining type takes, each side a form joins one the type joins on."""
    kind = Joining.of(joinings, code)
    return tuple(form for form in Form if (not form.right or kind in {Joining.DUAL, Joining.RIGHT}) and (not form.left or kind in {Joining.DUAL, Joining.LEFT}))


def _resolved(joinings: Joinings, source: Source, code: int, form: Form, /) -> tuple[str, ...]:
    """Keys of the glyphs drawing a code point in a form: its own glyph, else the parts its canonical, positional, or no-break decomposition names resolved alike, empty where a part has none."""
    if (own := source.key(code, form if form in _forms(joinings, code)[1:] else None)) in source.named:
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
    match arrangement, paths.bounds(drawing), paths.bounds(part):
        case Arrangement.STACKED, paths.Box(middle=(x, _), ymin=ymin), paths.Box(middle=(own, _), ymax=ymax):
            return paths.union(drawing, paths.transformed(part, Offset(x - own, ymin - gap - ymax)))
        case Arrangement.OVERLAID, paths.Box(middle=(x, y), ymin=ymin, ymax=ymax), paths.Box(middle=(own, level)):
            return paths.union(drawing, paths.strip(paths.transformed(part, Offset(x - own, y - level)), ymin - gap, ymax + gap, axis="y"))
        case Arrangement.ROW, paths.Box(xmax=xmax), paths.Box(xmin=xmin):
            return paths.union(drawing, paths.transformed(part, Offset(xmax + gap - xmin, 0.0)))
        case _:
            return drawing


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Locale"]
