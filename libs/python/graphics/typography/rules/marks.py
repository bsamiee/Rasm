"""Marks on one pen and glyphs set from the face's own text: recipe marks from its letters and nuqta, small letter marks as miniatures, word signs stacked into a block, and tanwin before the iqlab meem composed to its vowel."""

lazy from collections.abc import Callable, Collection
lazy import copy
lazy from itertools import accumulate
lazy import math
lazy import re
lazy import unicodedata

lazy from expression import Error, Ok, Result
lazy from expression.extra.result import catch
lazy from fontTools.misc.transform import Offset, Scale, Transform
lazy import pathops

lazy from rasm.records.faults import Outcome

from ..faces.declaration import Em, Ratio, Recipe, Script
from . import measures
lazy from ..faces.glyphs import Glyph, Mark, Point, Side, Source, traced
lazy from ..faces.joining import Joinings
lazy from ..faces.layout import Chain, Contextual, Ligatures, Single
lazy from ..faces.names import Form, GlyphName
lazy from ..outlines import measure, paths
lazy from ..shaping.runs import Binary

# --- [MODELS] ---------------------------------------------------------------------------


class Marks(measures.Rule, frozen=True, kw_only=True):
    """Marks on one pen, the vowel stroke over the stem stroke held to a band and floor: own marks straying past a tolerance offset to it, recipe marks the face lacks drawn from its stem, head, teeth, and nuqta, small marks at a share of the mark box, rings holding `open` counters."""

    script: Script
    band: tuple[Ratio, Ratio]
    ratio: Ratio | None
    floor: Ratio | None
    drawn: bool
    angle: float | None
    length: Em | None
    stack: Em
    open: Ratio | None
    small: Ratio = 0.75
    tolerance: Ratio = 0.08

    def applied(self, source: Source, /, *, joinings: Joinings, **_: object) -> Outcome[Source]:
        """Offsets or draws each recipe mark at the pen the stem stroke, the band, the stated ratio, and the floor give, `ABSENT` naming the stem outline a face lacks."""
        match measures.bounded_glyph(source, self.script.stem):
            case Ok((stem, frame)):
                script, (low, high), stack, width = self.script, self.band, self.stack * source.upm, measure.stroke(stem.contours)
                vowel, head, teeth = (source.drawn(key).contours if key in source.named else () for key in (source.key(script.vowels[0]), source.key(script.head), source.key(script.teeth, Form.MEDI)))
                dot = measures.nuqta(source, script.dotted)
                share = min(max(measure.stroke(vowel) / width, low), high) if self.ratio is None else self.ratio
                pen = min(max(share * width, (self.floor or 0.0) * frame.height), max(high, share) * width)
                slant = measure.moments(vowel).angle if self.angle is None else self.angle
                span = 0.3 * frame.height if self.length is None else self.length * source.upm

                def rebuilt(code: int, recipe: Recipe, /) -> tuple[tuple[Point, ...], ...]:
                    size = (self.small if " SMALL " in unicodedata.name(chr(code)) else 1.0) * span
                    match recipe:
                        case Recipe.BAR:
                            turn = Offset(0.0, size / 4).rotate(math.radians(slant - measure.moments(stem.contours).angle)).translate(0.0, -size / 4)
                            return measure.restroked(paths.transformed(_fit(stem.contours, lambda own: (math.hypot(size, size / 2) - pen) / own.height), turn), pen)
                        case Recipe.DOUBLED:
                            bar = rebuilt(code, Recipe.BAR)
                            return paths.union(bar, paths.transformed(bar, Offset(*Transform().rotate(math.radians(slant)).transformVector((0.0, pen + stack)))))
                        case Recipe.HEAD:
                            return measure.restroked(_fit(head, lambda own: size / 2 / own.height), pen)
                        case Recipe.HEADS:
                            damma = rebuilt(code, Recipe.HEAD)
                            return paths.union(damma, paths.transformed(damma, Offset(-size / 2 - stack, 0.35 * size / 2).scale(0.75).translate(-size / 2, 0.0)))
                        case Recipe.TEETH:
                            return measure.restroked(_fit(teeth, lambda own: size / own.width), pen)
                        case Recipe.RING:
                            radius, path = (size / 2 - pen) / 2, pathops.Path()
                            path.moveTo(radius, size / 4)
                            path.arcTo(radius, radius, 0, pathops.ArcSize.SMALL, pathops.Direction.CCW, -radius, size / 4)
                            path.arcTo(radius, radius, 0, pathops.ArcSize.SMALL, pathops.Direction.CCW, radius, size / 4)
                            path.close()
                            path.stroke(pen, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 1.0)
                            path.convertConicsToQuads()
                            return paths.union(traced(path.draw))
                        case Recipe.STEM:
                            return measure.restroked(_fit(stem.contours, lambda own: size / 2 / own.height), pen)
                        case Recipe.DOTS:
                            return paths.union(
                                *(
                                    paths.transformed(dot, Offset(x - own.middle[0], y - own.ymin))
                                    for own in filter(None, (paths.bounds(dot),))
                                    for unit in (own.width + stack,)
                                    for x, y in ((-unit / 2, 0.0), (unit / 2, 0.0), (0.0, unit))
                                )
                            )

                def changed(glyph: Glyph, code: int, /) -> Glyph:
                    recipe = script.recipes[code]
                    match glyph.contours:
                        case ():
                            held = rebuilt(code, recipe)
                        case drawn if self.drawn or abs(measure.stroke(drawn) / pen - 1) <= self.tolerance:
                            return copy.replace(source.named[glyph.name.text], codes=glyph.codes | {code}, advance=0.0)
                        case drawn:
                            held = measure.restroked(drawn, pen)
                    opened = tuple(
                        paths.offset(void, (least - across) / 2)
                        for share in (self.open,)
                        if share is not None and recipe is Recipe.RING
                        for voids in filter(None, (measure.counters(held),))
                        for least in (2 * share * measure.inradius(paths.union(held, *voids)),)
                        for void in voids
                        if (across := 2 * measure.inradius(void)) < least
                    )
                    return copy.replace(glyph, codes=glyph.codes | {code}, advance=0.0, contours=paths.combined(held, paths.union(*opened), pathops.PathOp.DIFFERENCE) if opened else held)

                return Ok(
                    source.replaced(
                        *(copy.replace(glyph, advance=0.0) for glyph in source.by_role(Mark)),
                        *(
                            changed(glyph, code) if glyph.name.text in source.named else copy.replace(glyph, contours=rebuilt(code, script.recipes[code]))
                            for glyph, code in _targets(source, joinings, script.recipes)
                            if isinstance(glyph.role, Mark)
                        ),
                    )
                )
            case Error() as refused:
                return refused


class QuranicMarks(measures.Rule, frozen=True, kw_only=True):
    """Small letter marks the face lacks as miniatures of the face's own text within a mark box, hairline signs at the vowel pen, and tanwin before the script's iqlab meems composed in `ccmp` to its vowel."""

    codes: frozenset[int]
    script: Script
    width: Em = 0.42
    height: Ratio = 0.45

    def applied(self, source: Source, /, *, original: Binary, joinings: Joinings, **_: object) -> Outcome[Source]:
        """Shapes each spelled small mark on the original, maps it into the source, holds it to the mark box at the vowel pen, and adds the iqlab composition, `ABSENT` naming the stem outline a face lacks."""

        def spell(code: int, /) -> Result[str, KeyError]:
            """Text a small high or low mark's Unicode name spells in letters of its script, a ligature's joined and an initial form open to the next, `KeyError` where Unicode lacks a letter it names."""
            script, *rest = re.split(r" SMALL (?:HIGH|LOW) ", unicodedata.name(chr(code)), maxsplit=1)

            @catch(exception=KeyError)
            def letters(joiner: str, /, *names: str) -> str:
                return joiner.join(unicodedata.lookup(f"{script} LETTER {name}") for name in names)

            match " ".join(rest).split():
                case ["LIGATURE", *words]:
                    return letters("\N{ZERO WIDTH JOINER}", *" ".join(words).split(" WITH "))
                case [first, second]:
                    return letters("", f"{first} {second}").or_else_with(lambda _: letters("", first, second))
                case [*words, "INITIAL", "FORM"]:
                    return letters("", " ".join(words)).map(lambda letter: f"{letter}\N{ZERO WIDTH JOINER}")
                case [*words, "ISOLATED", "FORM"] | words:
                    return letters("", " ".join(words))

        script, fatha = self.script, source.key(self.script.vowels[0])
        pen = measure.stroke(source.drawn(fatha).contours) if fatha in source.named else 0.0
        match measures.placement(source, original, script.stem):
            case Ok((_, stem, move)):
                rules = tuple(
                    Chain[tuple[Single | Ligatures, ...]](
                        input=(((source.key(code),), (Single(features=frozendict(), mapping=frozendict({source.key(code): source.key(ord(vowel))})),)),), lookahead=((source.key(meem),),)
                    )
                    for code in sorted({code for glyph in source.by_role(Mark) for code in glyph.name.codes if code in glyph.codes})
                    for name in (unicodedata.name(chr(code)),)
                    if name.endswith("TAN")
                    for vowel in catch(unicodedata.lookup, exception=KeyError)(name.removesuffix("TAN")).to_option().to_list()
                    for meem in script.iqlab
                    if Side.of(meem) is Side.of(code) and source.encoded.keys() >= {meem, ord(vowel)}
                )
                return Ok(
                    copy.replace(
                        source.replaced(
                            *(
                                copy.replace(
                                    glyph, codes=glyph.codes | {code}, advance=0.0, contours=measure.restroked(paths.transformed(letters, Scale(factor).translate(-box.middle[0], -foot)), pen)
                                )
                                for glyph, code in _targets(source, joinings, self.codes)
                                if pen and not glyph.contours
                                for text in spell(code).to_option().to_list()
                                for letters in (paths.transformed(measures.text_outline(original, text), move),)
                                if (box := paths.bounds(letters))
                                for foot in (box.ymin if Side.of(code) is Side.ABOVE else box.ymax,)
                                for factor in (min(self.width * source.upm / box.width, self.height * stem.height / box.height),)
                            ),
                            *(
                                copy.replace(glyph, codes=glyph.codes | {code}, contours=measure.restroked(glyph.contours, pen))
                                for glyph, code in _targets(source, joinings, script.hairlines)
                                if glyph.contours and measure.stroke(glyph.contours) < 0.85 * pen
                            ),
                        ),
                        lookups=(*source.lookups, *((Contextual(features=frozendict(ccmp=frozendict()), order=-2, rules=rules),) if rules else ())),
                    )
                )
            case Error() as refused:
                return refused


class WordSigns(measures.Rule, frozen=True, kw_only=True):
    """Word signs of the script the face lacks, set from rows of the face's own shaped text, a sign of several rows stacked the gap apart within a block of stem heights."""

    script: Script
    stack: Em
    block: tuple[Ratio, Ratio] = (1.5, 1.6)

    def applied(self, source: Source, /, *, original: Binary, joinings: Joinings, **_: object) -> Outcome[Source]:
        """Shapes each sign's rows on the original, maps them into the source, stacks them top to bottom the gap apart, each centered on the first, and places the outline at the stem's bearings, `ABSENT` naming the stem outline a face lacks."""
        (wide, tall), gap = self.block, self.stack * source.upm
        match measures.placement(source, original, self.script.stem):
            case Ok((model, stem, move)):
                bearing = (model.advance - stem.width) / 2
                return Ok(
                    source.replaced(
                        *(
                            copy.replace(
                                glyph,
                                codes=glyph.codes | {code},
                                advance=factor * extent.width + 2 * bearing,
                                contours=paths.transformed(drawn, (factor, 0.0, 0.0, factor, bearing - factor * extent.xmin, stem.middle[1] - factor * extent.middle[1] if factor != 1.0 else 0.0)),
                            )
                            for glyph, code in _targets(source, joinings, self.script.signs)
                            if not glyph.contours
                            for rows in (tuple(paths.transformed(measures.text_outline(original, row), move) for row in self.script.signs[code]),)
                            for boxes in (tuple(paths.bounds(row) or paths.Box(xmin=0.0, ymin=0.0, xmax=0.0, ymax=0.0) for row in rows),)
                            for seats in (accumulate(boxes, lambda above, box: box.shifted(above.middle[0] - box.middle[0], above.ymin - gap - box.ymax)),)
                            for drawn in (paths.union(*(paths.transformed(row, Offset(seat.xmin - box.xmin, seat.ymax - box.ymax)) for row, box, seat in zip(rows, boxes, seats, strict=True))),)
                            if (extent := paths.bounds(drawn))
                            for factor in (min(1.0, wide * stem.height / extent.width, tall * stem.height / extent.height) if len(rows) > 1 else 1.0,)
                        )
                    )
                )
            case Error() as refused:
                return refused


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TARGETS]


def _targets(source: Source, joinings: Joinings, codes: Collection[int], /) -> tuple[tuple[Glyph, int], ...]:
    """Drawn glyph of each requested code point once, blank where the face lacks it, with its canonical code over the lowest requested alias."""
    lowest = {source.key(code): code for code in sorted(codes, reverse=True)}
    return tuple(
        (glyph, next((part for part in glyph.name.codes if part in glyph.codes and part in codes), code))
        for key, code in sorted(lowest.items(), key=lambda row: row[1])
        for glyph in (source.drawn(key) if key in source.named else measures.made(joinings, GlyphName(stem=(code,)), 0.0),)
    )


# --- [SHAPES]


def _fit(contours: tuple[tuple[Point, ...], ...], scale: Callable[[paths.Box], float], /) -> tuple[tuple[Point, ...], ...]:
    """Contours scaled by a factor of their extent, the middle of their foot at the origin."""
    match paths.bounds(contours):
        case None:
            return contours
        case own:
            return paths.transformed(contours, Scale(scale(own)).translate(-own.middle[0], -own.ymin))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Marks", "QuranicMarks", "WordSigns"]
