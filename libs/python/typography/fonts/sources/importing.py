"""Import of a compiled font into an editable source: glyph names from characters and substitutions, outlines, anchors, records, and substitution lookups."""

from dataclasses import dataclass
lazy from collections import Counter, deque
lazy from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
lazy import copy
lazy from functools import partial
lazy from itertools import accumulate, chain
lazy import unicodedata

import msgspec
lazy from expression import Error, NOTHING, Ok, Option, Some
lazy from expression.collections import Map, Seq
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_USE_MARK_FILTERING_SET
lazy from fontTools.pens.filterPen import DecomposingFilterPen
lazy from fontTools.ttLib import TTLibError
lazy from fontTools.ttLib.tables.otBase import BaseTable
lazy from fontTools.ttLib.tables.otTables import AlternateSubst, Coverage, LigatureSubst, MultipleSubst, SingleSubst
lazy from fontTools.unicodedata import script_extension

lazy from rasm.fonts.faces import Face, OrnamentFace
lazy from rasm.fonts.opentype import OpenTypeFont
lazy from rasm.fonts.sources.glyphs import Anchor, Glyph, Role, Side, Source
lazy from rasm.fonts.sources.lookups import ChainedSubstitution, Context, native_layout, Substitution, subtables
lazy from rasm.fonts.sources.names import Form, GlyphName
lazy from rasm.fonts.sources.outlines import Outline
lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class _Claims:
    """A breadth-first round of naming suggestions and the names assigned so far."""

    named: Map[str, GlyphName]
    taken: Map[str, None]
    pending: tuple[tuple[str, GlyphName], ...]

    def advance(self, claim: tuple[str, GlyphName], /, *, gid: Callable[[str], int], alternatives: Callable[[str, GlyphName, Map[str, GlyphName]], Iterable[tuple[str, GlyphName]]]) -> _Claims:
        """Assigns the first usable name and offers substitutions that the assignment opens."""
        glyph, name = claim
        if glyph not in self.named:
            name = copy.replace(name, suffixes=(*name.suffixes, f"gid{gid(glyph)}")) if name.text in self.taken else name
            if len(name.text) <= GlyphName.LIMIT:
                named = self.named.add(glyph, name)
                return _Claims(named, self.taken.add(name.text, None), tuple(alternatives(glyph, name, named)))
        return copy.replace(self, pending=())


# --- [OPERATIONS] -----------------------------------------------------------------------


def imported(original: OpenTypeFont, face: Face | OrnamentFace, /) -> Outcome[Source]:
    """Reads a TrueType or CFF font into an editable source of a face.

    What the face's coverage excludes is left out, as are `aalt`, which repeats the alternates of other features, and all positioning but mark attachment, which the drawing steps set anew.

    Returns:
        Ok(source), `UNREADABLE` for tables fontTools refuses or that lack a field, `OUTSIDE` naming each GSUB lookup of a kind or format a source holds no record for.
    """
    try:
        return _read(original, face)
    except (TTLibError, msgspec.ValidationError, KeyError) as error:
        return Error(Fault.of(Reason.UNREADABLE, face.postscript, error))


def _read(original: OpenTypeFont, face: Face | OrnamentFace, /) -> Outcome[Source]:
    font = original.tables
    cmap, order, glyphs = font.getBestCmap() or {}, font.getGlyphOrder(), font.getGlyphSet()
    gsub, gpos = (native_layout(font.get(tag) if isinstance(face, Face) else None) for tag in ("GSUB", "GPOS"))
    native, features = gsub[2], _registrations(*gsub)
    held = {index: tuple(subtables(native[index])) for index in features}
    decoded = {index: tuple((sub, _chains(sub, order=order)) for sub in group if _rules(sub) is None) for index, group in held.items()}
    contexts = {index: tuple(*rules for _, rules in found if rules is not None) for index, found in decoded.items() if found}
    inherited = {inner: features[index] for index, rules in contexts.items() for rule in rules for _, references in rule.input for inner in references}
    nested = {index: tuple(subtables(native[index])) for index in inherited.keys() - held.keys()}
    refused = tuple(
        dict.fromkeys(
            f"lookup {index} {type(sub).__name__}"
            for index, sub in (
                *((index, sub) for index, found in decoded.items() for sub, rules in found if rules is None),
                *((index, sub) for index, group in nested.items() for sub in group if _rules(sub) is None),
            )
        )
    )
    if refused:
        return Error(Fault.of(Reason.OUTSIDE, f"{face.postscript} GSUB", ", ".join(refused), member="substitutions of glyphs and contextual ones of formats 1 to 3 nesting them"))
    simple = {index: group for index, group in (held | nested).items() if index not in contexts}
    plain = {index: {parts: targets[0] for parts, targets in grouped(rule for sub in group for rule in _rules(sub) or ()).items()} for index, group in simple.items()}
    match face:
        case Face(coverage=coverage):
            kept = {code: glyph for code, glyph in cmap.items() if coverage.exclusion(code) is None}
            claimed = _text_names(kept, face, plain, inherited | features, gid=font.getGlyphID)
            named = {glyph: claimed[glyph] for glyph in order if glyph in claimed}
        case _:
            kept = cmap
            stems = {glyph: (code,) for code, glyph in sorted(cmap.items(), reverse=True) if unicodedata.category(chr(code)) == "Zs"}
            named = {glyph: GlyphName(stem=stems.get(glyph, glyph)) for glyph in order}

    placed = tuple(*_placed(sub, named=named) for index in _registrations(*gpos) for sub in subtables(gpos[2][index]))
    anchors = grouped((glyph, point) for (glyph, _), point in sorted({(glyph, point.name): point for glyph, point in reversed(placed)}.items()))
    encodings = grouped((glyph, code) for code, glyph in kept.items())
    texts = {glyph: name.text for glyph, name in named.items()}

    def surviving(members: Iterable[str], /) -> tuple[str, ...]:
        return tuple(texts[glyph] for glyph in members if glyph in texts)

    def qualified[L: (Substitution, ChainedSubstitution)](index: int, lookup: L, /) -> L:
        attachment, flags = native[index].LookupFlag.to_bytes(2)
        return msgspec.structs.replace(
            lookup,
            order=index,
            flags=flags & ~LOOKUP_FLAG_USE_MARK_FILTERING_SET,
            mark_attachment=frozenset(surviving(glyph for glyph, klass in font["GDEF"].table.MarkAttachClassDef.classDefs.items() if klass == attachment)) if attachment else None,
            mark_filtering=frozenset(surviving(font["GDEF"].table.MarkGlyphSetsDef.Coverage[native[index].MarkFilteringSet].glyphs)) if flags & LOOKUP_FLAG_USE_MARK_FILTERING_SET else None,
        )

    models = {
        index: qualified(
            index,
            Substitution(
                features=features.get(index, frozendict()),
                rules=frozendict({surviving(parts): surviving(targets) for parts, targets in rules.items() if texts.keys() >= {*parts, *targets}}),
                alternates=any(isinstance(sub, AlternateSubst) for sub in simple[index]),
            ),
        )
        for index, rules in plain.items()
    }
    substitutions = models | {
        index: qualified(
            index,
            ChainedSubstitution(
                features=features[index],
                rules=tuple(
                    Context(backtrack=back, input=tuple((members, tuple(models[inner] for inner in references)) for members, (_, references) in zip(inputs, rule.input)), lookahead=ahead)
                    for rule in found
                    for back, inputs, ahead in ((tuple(map(surviving, rule.backtrack)), tuple(surviving(members) for members, _ in rule.input), tuple(map(surviving, rule.lookahead))),)
                    if all((*back, *inputs, *ahead))
                ),
            ),
        )
        for index, found in contexts.items()
    }
    drawings = (
        Glyph(name=name, advance=own.width, codes=frozenset(encodings.get(glyph, ())), outline=Outline.of(lambda pen: own.draw(DecomposingFilterPen(pen, glyphs))), anchors=anchors.get(glyph, ()))
        for glyph, name in named.items()
        for own in (glyphs[glyph],)
    )
    return Ok(
        Source(
            face=face,
            original=original,
            upem=original.upem,
            glyphs=tuple(glyph for glyph in drawings if glyph.outline or glyph.role is not Role.ORNAMENT),
            info=original.info,
            metrics=original.metrics,
            lookups=tuple(substitutions[index] for index in features),
        )
    )


def _registrations(scripts: Sequence[BaseTable], records: Sequence[BaseTable], native: Sequence[BaseTable], /) -> dict[int, frozendict[str, frozendict[tuple[str, str], bool]]]:
    """Features registering each lookup in native lookup order, by the language systems they hold it for and whether one requires it."""
    rows = sorted(
        (lookup, record.FeatureTag, index == system.ReqFeatureIndex, (script.ScriptTag, language))
        for script in scripts
        for language, system in (("dflt", script.Script.DefaultLangSys), *((held.LangSysTag, held.LangSys) for held in script.Script.LangSysRecord))
        if system is not None
        for index in (*system.FeatureIndex, system.ReqFeatureIndex)
        for record in records[index : index + 1]
        if record.FeatureTag != "aalt"
        for lookup in record.Feature.LookupListIndex
        if lookup < len(native)
    )
    return {
        lookup: frozendict({tag: frozendict(systems) for tag, systems in grouped(held).items()})
        for lookup, held in grouped((lookup, (tag, (system, required))) for lookup, tag, required, system in rows).items()
    }


def _rules(sub: BaseTable, /) -> Iterable[tuple[tuple[str, ...], tuple[str, ...]]] | None:
    """Glyph sequences a subtable replaces with their replacements, `None` for a contextual one."""
    match sub:
        case SingleSubst(mapping=mapping):
            return (((glyph,), (target,)) for glyph, target in mapping.items())
        case MultipleSubst(mapping=mapping) | AlternateSubst(alternates=mapping):
            return (((glyph,), tuple(targets)) for glyph, targets in mapping.items())
        case LigatureSubst(ligatures=sets):
            return (((first, *entry.Component), (entry.LigGlyph,)) for first, entries in sets.items() for entry in entries)
        case _:
            return None


def _chains(sub: BaseTable, /, *, order: list[str]) -> Iterable[Context[tuple[int, ...]]] | None:
    """Decodes each native GSUB context into glyph classes and indexed lookup applications."""

    def decoded(
        before: Iterable[Iterable[str]], inputs: Iterable[Iterable[str]], after: Iterable[Iterable[str]], records: Iterable[BaseTable], /, *, starts: frozenset[str] | None = None
    ) -> Context[tuple[int, ...]]:
        first, *rest = inputs
        eligible = first if starts is None else (glyph for glyph in first if glyph in starts)
        references = grouped((int(record.SequenceIndex), int(record.LookupListIndex)) for record in records)
        return Context(
            backtrack=tuple(map(tuple, before))[::-1], input=tuple((tuple(members), references.get(index, ())) for index, members in enumerate((eligible, *rest))), lookahead=tuple(map(tuple, after))
        )

    match sub:
        case BaseTable(Coverage=Coverage(glyphs=covered), SubRuleSet=sets):
            return (decoded((), zip((first, *rule.Input)), (), rule.SubstLookupRecord) for first, held in zip(covered, sets, strict=True) if held for rule in held.SubRule)
        case BaseTable(Coverage=Coverage(glyphs=covered), ChainSubRuleSet=sets):
            return (
                decoded(zip(rule.Backtrack), zip((first, *rule.Input)), zip(rule.LookAhead), rule.SubstLookupRecord)
                for first, held in zip(covered, sets, strict=True)
                if held
                for rule in held.ChainSubRule
            )
        case BaseTable(Coverage=Coverage(glyphs=covered), ClassDef=definition, SubClassSet=sets):
            within, starts = _classes(order, definition), frozenset(map(str, covered))
            return (decoded((), map(within, (first, *rule.Class)), (), rule.SubstLookupRecord, starts=starts) for first, held in enumerate(sets) if held for rule in held.SubClassRule)
        case BaseTable(Coverage=Coverage(glyphs=covered), BacktrackClassDef=back, InputClassDef=inputs, LookAheadClassDef=ahead, ChainSubClassSet=sets):
            before, within, after = map(partial(_classes, order), (back, inputs, ahead))
            starts = frozenset(map(str, covered))
            return (
                decoded(map(before, rule.Backtrack), map(within, (first, *rule.Input)), map(after, rule.LookAhead), rule.SubstLookupRecord, starts=starts)
                for first, held in enumerate(sets)
                if held
                for rule in held.ChainSubClassRule
            )
        case BaseTable(Coverage=[Coverage(glyphs=covered), *rest], SubstLookupRecord=records):
            return (decoded((), (covered, *(cover.glyphs for cover in rest)), (), records),)
        case BaseTable(BacktrackCoverage=back, InputCoverage=[Coverage(glyphs=covered), *rest], LookAheadCoverage=ahead, SubstLookupRecord=records):
            return (decoded((cover.glyphs for cover in back), (covered, *(cover.glyphs for cover in rest)), (cover.glyphs for cover in ahead), records),)
        case _:
            return None


def _classes(order: list[str], definition: BaseTable | None, /) -> Callable[[int], tuple[str, ...]]:
    """Class membership in glyph order, including implicit class zero."""
    classes = {} if definition is None else definition.classDefs
    members = grouped((classes.get(glyph, 0), glyph) for glyph in order)
    return lambda klass: members.get(klass, ())


def _text_names(
    cmap: dict[int, str], face: Face, rules: Mapping[int, Mapping[tuple[str, ...], tuple[str, ...]]], offered: Mapping[int, Mapping[str, object]], /, *, gid: Callable[[str], int]
) -> Map[str, GlyphName]:
    """Names encoded glyphs, then the glyphs their substitutions reach in breadth-first priority, a positional form before any other alternate."""
    coded = sorted(
        (
            face.script.code not in script_extension(character),
            next((rank for rank, zero in enumerate(language.zero for language in face.coverage.languages) if zero == digit_zero), 0),
            code,
            glyph,
            unicodedata.decomposition(character),
        )
        for code, glyph in cmap.items()
        for character in (chr(code),)
        for digit_zero in (code - unicodedata.decimal(character, 0),)
    )
    ligatures = grouped((part, (parts, targets[0])) for held in rules.values() for parts, targets in held.items() if len(parts) > 1 for part in set(parts))
    alternates = grouped(
        (glyph, (target, form, index))
        for _, index, target, glyph, form in sorted(
            (
                (form is None, index, target, glyph, form)
                for index, held in rules.items()
                for (glyph, *others), targets in held.items()
                if not others
                for target in targets
                for form in dict.fromkeys(Form(tag) if tag in Form and tag != Form.ISOL else None for tag in offered[index])
            ),
            key=lambda row: row[:3],
        )
    )
    claims = (
        (".notdef", GlyphName(stem=".notdef")),
        *((glyph, GlyphName(stem=(code,))) for _, _, code, glyph, parts in coded if not parts.startswith("<")),
        *((glyph, GlyphName(stem=tuple(int(part, 16) for part in parts.split()[1:]), form=Form(parts[1:5]))) for _, _, _, glyph, parts in coded if parts[1:5] in Form),
        *((glyph, GlyphName(stem=(code,))) for _, _, code, glyph, parts in coded if parts.startswith("<")),
    )

    def alternatives(glyph: str, name: GlyphName, claimed: Map[str, GlyphName], /) -> Iterator[tuple[str, GlyphName]]:
        yield from (
            (target, copy.replace(name, form=form) if form is not None and len(name.codes) == 1 else copy.replace(name, suffixes=(*name.suffixes, f"alt{index}")))
            for target, form, index in alternates.get(glyph, ())
        )
        yield from (
            (target, GlyphName(stem=tuple(*part.codes for part in names), form=Form.joined(right=names[0].form.right, left=names[-1].form.left)))
            for parts, target in ligatures.get(glyph, ())
            for names in (tuple(part for part in map(claimed.get, parts) if part is not None and part.codes),)
            if len(names) == len(parts)
        )

    assign = partial(_Claims.advance, gid=gid, alternatives=alternatives)

    def expanded(held: _Claims, /) -> Option[tuple[Map[str, GlyphName], _Claims]]:
        if not held.pending:
            return NOTHING
        steps = tuple(accumulate(held.pending, assign, initial=copy.replace(held, pending=())))
        last = steps[-1]
        return Some((last.named, copy.replace(last, pending=tuple(*step.pending for step in steps))))

    (named,) = deque(Seq.unfold(expanded, _Claims(Map[str, GlyphName].empty(), Map[str, None].empty(), claims)), maxlen=1)
    return named


def _placed(sub: BaseTable, /, *, named: dict[str, GlyphName]) -> Iterator[tuple[str, Anchor]]:
    """Anchors of a mark attachment subtable, with each class on its majority side."""
    match sub:
        case BaseTable(MarkCoverage=Coverage(glyphs=marks), MarkArray=BaseTable(MarkRecord=records), BaseCoverage=Coverage(glyphs=bases), BaseArray=BaseTable(BaseRecord=rows)):
            attached = ((base, "", row.BaseAnchor) for base, row in zip(bases, rows))
        case BaseTable(MarkCoverage=Coverage(glyphs=marks), MarkArray=BaseTable(MarkRecord=records), LigatureCoverage=Coverage(glyphs=bases), LigatureArray=BaseTable(LigatureAttach=rows)):
            attached = ((base, f"_{index}", component.LigatureAnchor) for base, row in zip(bases, rows) for index, component in enumerate(row.ComponentRecord, 1))
        case BaseTable(Mark1Coverage=Coverage(glyphs=marks), Mark1Array=BaseTable(MarkRecord=records), Mark2Coverage=Coverage(glyphs=bases), Mark2Array=BaseTable(Mark2Record=rows)):
            attached = ((base, "", row.Mark2Anchor) for base, row in zip(bases, rows))
        case _:
            return
    voters = tuple(zip(marks, records))
    votes = Counter((record.Class, Side.of(code)) for mark, record in voters if mark in named for code in named[mark].codes[:1])
    sides = {klass: max(Side, key=lambda side: votes[klass, side]) for klass in {record.Class for record in records}}
    yield from (
        (str(glyph), Anchor(name=label, x=point.XCoordinate, y=point.YCoordinate))
        for glyph, label, point in chain(
            ((mark, f"_{sides[record.Class]}", record.MarkAnchor) for mark, record in voters),
            ((base, f"{sides[klass]}{suffix}", point) for base, suffix, points in attached for klass, point in enumerate(points) if point and klass in sides),
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["imported"]
