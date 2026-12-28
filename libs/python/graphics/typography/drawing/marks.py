"""Vowel and reading marks on one pen, the missing ones drawn from the face's own letters, and the small letters and signs of Quranic text."""

lazy from collections.abc import Callable
lazy import copy
lazy import math
lazy import re
lazy import unicodedata

lazy from expression import Result
lazy from expression.extra.result import catch
lazy from fontTools.misc.transform import Offset, Scale, Transform
lazy import pathops

lazy from rasm.records.faults import Outcome
lazy from rasm.typography.compiled import CompiledFont
lazy from rasm.typography.drawing import measures
lazy from rasm.typography.faces import Face
lazy from rasm.typography.scripts.languages import Tashkil
lazy from rasm.typography.sources.glyphs import Glyph, Role, Side, Source
lazy from rasm.typography.sources.lookups import ChainedSubstitution, Context, LigatureSubstitution, SingleSubstitution
lazy from rasm.typography.sources.names import Form
lazy from rasm.typography.sources.outlines import Box, Outline

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VOWELS]


def marked(source: Source, face: Face, /) -> Outcome[Source]:
    """Redraws or draws each vowel and reading mark the coverage requires at one pen, the drawn vowel's stroke over the stem's held to the face's mark weights and floor, and sets every mark at zero advance.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    return measures.bounded(source, face.script.stem).map(lambda held: _marked(source, face, held[0].outline, held[1]))


def _marked(source: Source, face: Face, stem: Outline, frame: Box, /) -> Source:
    script, proportions, stack, width = face.script, face.proportions, face.proportions.mark_gap * source.upem, stem.stroke
    vowel, head, teeth = (source.drawn(name).outline if name in source.named else Outline() for name in (source.key(script.vowels[0]), source.key(script.head), source.key(script.teeth, Form.MEDI)))
    nuqta, (low, high) = measures.nuqta(source, script.dotted), proportions.mark_weights
    share = min(max(vowel.stroke / width, low), high) if proportions.mark_weight is None else proportions.mark_weight
    pen = min(max(share * width, (proportions.least_mark_weight or 0.0) * frame.height), max(high, share) * width)
    slant = (vowel.angle if vowel else 0.0) if proportions.fatha_angle is None else proportions.fatha_angle
    length = 0.3 * frame.height if proportions.fatha_length is None else proportions.fatha_length * source.upem

    def drawn(shape: Tashkil, size: float, /) -> Outline:
        match shape:
            case Tashkil.FATHA:
                turn = Offset(0.0, size / 4).rotate(math.radians(slant - stem.angle)).translate(0.0, -size / 4)
                return _fitted(stem, lambda own: (math.hypot(size, size / 2) - pen) / own.height).transformed(turn).restroked(pen)
            case Tashkil.FATHATAN:
                fatha = drawn(Tashkil.FATHA, size)
                return fatha | fatha.shifted(*Transform().rotate(math.radians(slant)).transformVector((0.0, pen + stack)))
            case Tashkil.DAMMA:
                return _fitted(head, lambda own: size / 2 / own.height).restroked(pen)
            case Tashkil.DAMMATAN:
                damma = drawn(Tashkil.DAMMA, size)
                return damma | damma.transformed(Offset(-size / 2 - stack, 0.35 * size / 2).scale(0.75).translate(-size / 2, 0.0))
            case Tashkil.SHADDA:
                return _fitted(teeth, lambda own: size / own.width).restroked(pen)
            case Tashkil.SUKUN:
                return _ring((size / 2 - pen) / 2, size / 4, pen)
            case Tashkil.DAGGER_ALEF:
                return _fitted(stem, lambda own: size / 2 / own.height).restroked(pen)
            case Tashkil.THREE_DOTS:
                own = nuqta.bounds
                unit = own.width + stack if own else 0.0
                return Outline.union(*(nuqta.shifted(x - own.middle[0], y - own.ymin) for x, y in ((-unit / 2, 0.0), (unit / 2, 0.0), (0.0, unit)))) if own else Outline()

    def changed(glyph: Glyph, code: int, /) -> Glyph:
        shape, codes = script.marks[code], glyph.codes | {code}
        if glyph.outline and (proportions.marks_kept or abs(glyph.outline.stroke / pen - 1) <= proportions.stroke_tolerance):
            return copy.replace(source.named[glyph.name.text], codes=codes, advance=0.0)
        outline = glyph.outline.restroked(pen) if glyph.outline else drawn(shape, (proportions.small_marks if " SMALL " in unicodedata.name(chr(code)) else 1.0) * length)
        counters = outline.counters if proportions.sukun_counter is not None and shape is Tashkil.SUKUN else ()
        least = 2 * (proportions.sukun_counter or 0.0) * Outline.union(outline, *counters).inradius if counters else 0.0
        opened = tuple(void.offset((least - across) / 2) for void in counters if (across := 2 * void.inradius) < least)
        return copy.replace(glyph, codes=codes, advance=0.0, outline=outline - Outline.union(*opened) if opened else outline)

    codes = script.marks.keys() & face.coverage.required
    return source.replaced(
        *(copy.replace(glyph, advance=0.0) for glyph in source.by_role(Role.MARK)), *(changed(glyph, code) for glyph, code in measures.requested(source, codes) if glyph.role is Role.MARK)
    )


def _ring(radius: float, middle: float, pen: float, /) -> Outline:
    """Circle stroked with a round pen, its center a height over the baseline."""
    path = pathops.Path()
    path.moveTo(radius, middle)
    path.arcTo(radius, radius, 0, pathops.ArcSize.SMALL, pathops.Direction.CCW, -radius, middle)
    path.arcTo(radius, radius, 0, pathops.ArcSize.SMALL, pathops.Direction.CCW, radius, middle)
    path.close()
    path.stroke(pen, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 1.0)
    path.convertConicsToQuads()
    return Outline.union(Outline.of(path.draw))


def _fitted(outline: Outline, scale: Callable[[Box], float], /) -> Outline:
    """Outline scaled by a factor of its extent, the middle of its foot at the origin."""
    match outline.bounds:
        case None:
            return outline
        case own:
            return outline.transformed(Scale(scale(own)).translate(-own.middle[0], -own.ymin))


# --- [QURANIC]


def annotated(source: Source, face: Face, original: CompiledFont, /) -> Outcome[Source]:
    """Draws each required small letter mark the source lacks as a miniature of the original's text at the vowel pen, thickens hairline signs to it, and reduces a tanwin before an iqlab meem to its vowel under `ccmp`.

    Returns:
        Ok(source), `ABSENT` for a face without a drawn stem.
    """
    return measures.placement(source, original, face.script.stem).map(lambda placed: _annotated(source, face, original, placed[1], placed[2]))


def _annotated(source: Source, face: Face, original: CompiledFont, stem: Box, scale: Transform, /) -> Source:
    script, proportions, fatha = face.script, face.proportions, source.key(face.script.vowels[0])
    pen = source.drawn(fatha).outline.stroke if fatha in source.named else 0.0
    letters = frozenset(code for code in face.coverage.required if unicodedata.category(chr(code)) == "Mn" and code not in script.marks)
    width, height = proportions.letter_mark_width * source.upem, proportions.letter_mark_height * stem.height
    miniatures = (
        copy.replace(glyph, codes=glyph.codes | {code}, advance=0.0, outline=drawn.transformed(Scale(factor).translate(-box.middle[0], -foot)).restroked(pen))
        for glyph, code in measures.requested(source, letters)
        if pen and not glyph.outline
        for text in _spelled(code).to_option().to_list()
        for drawn in (measures.text_outline(original, text).transformed(scale),)
        if (box := drawn.bounds)
        for foot in (box.ymin if Side.of(code) is Side.ABOVE else box.ymax,)
        for factor in (min(width / box.width, height / box.height),)
    )
    thickened = (
        copy.replace(glyph, codes=glyph.codes | {code}, outline=glyph.outline.restroked(pen))
        for glyph, code in measures.requested(source, script.hairlines)
        if glyph.outline and glyph.outline.stroke < 0.85 * pen
    )
    rules = tuple(
        Context[tuple[SingleSubstitution | LigatureSubstitution, ...]](
            input=(((source.key(code),), (SingleSubstitution(features=frozendict(), mapping=frozendict({source.key(code): source.key(ord(vowel))})),)),), lookahead=((source.key(meem),),)
        )
        for code in sorted({code for glyph in source.by_role(Role.MARK) for code in glyph.name.codes if code in glyph.codes})
        for name in (unicodedata.name(chr(code)),)
        if name.endswith("TAN")
        for vowel in catch(unicodedata.lookup, exception=KeyError)(name.removesuffix("TAN")).to_option().to_list()
        for meem in script.iqlab
        if Side.of(meem) is Side.of(code) and source.encoded.keys() >= {meem, ord(vowel)}
    )
    return copy.replace(source.replaced(*miniatures, *thickened), lookups=(*source.lookups, *((ChainedSubstitution(features=frozendict(ccmp=frozendict()), order=-2, rules=rules),) if rules else ())))


def _spelled(code: int, /) -> Result[str, KeyError]:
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
