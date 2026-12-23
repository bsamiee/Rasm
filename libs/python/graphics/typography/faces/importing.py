"""Binary original import into a face source: glyph names, roles, outlines, anchors, records, and substitution lookups."""

from dataclasses import dataclass, replace
lazy from collections import ChainMap, Counter, deque
lazy from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
lazy from contextlib import nullcontext
lazy from datetime import datetime, UTC
lazy from functools import partial
lazy from io import BytesIO
lazy from itertools import accumulate, chain, groupby
lazy import unicodedata

import msgspec
lazy from expression import Error, NOTHING, Ok, Option, Some
lazy from expression.collections import Map, Seq
lazy from fontTools.misc.timeTools import epoch_diff
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_USE_MARK_FILTERING_SET
lazy from fontTools.pens.filterPen import DecomposingFilterPen
lazy from fontTools.ttLib import TTFont, TTLibError
lazy from fontTools.ttLib.tables.otBase import BaseTable
lazy from fontTools.ttLib.tables.otTables import Coverage, LigatureSubst, SingleSubst
lazy from fontTools.unicodedata import script_extension
lazy from uharfbuzz import OTNameIdPredefined

lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.typography.faces.declaration import Face, Faces, Genre
lazy from rasm.typography.faces.glyphs import Anchor, Glyph, Info, Ornament, role, Side, Source, traced, VerticalMetrics
lazy from rasm.typography.faces.joining import Joinings
lazy from rasm.typography.faces.layout import Chain, Contextual, Ligatures, native_layout, Single, subtables
lazy from rasm.typography.faces.names import Form, GlyphName
lazy from rasm.typography.faces.tables import Header
lazy from rasm.typography.shaping.runs import Binary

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
            name = msgspec.structs.replace(name, suffixes=(*name.suffixes, f"gid{gid(glyph)}")) if name.text in self.taken else name
            if len(name.text) <= GlyphName.LIMIT:
                named = self.named.add(glyph, name)
                return _Claims(named, self.taken.add(name.text, None), tuple(alternatives(glyph, name, named)))
        return replace(self, pending=())


# --- [OPERATIONS] -----------------------------------------------------------------------


def imported[T: bytes | TTFont](original: bytes | Binary[T], face: Faces, joinings: Joinings, /) -> Outcome[Source]:
    """Reads a TrueType or CFF original into a source under a face's design record.

    Args:
        original: Font bytes or an open binary reader with the original face.
        face: Design record the source carries.
        joinings: Unicode joining type and group of each code point `fetched` read.

    Returns:
        Ok(source), `UNREADABLE` for bytes fontTools refuses or header tables lacking a field, `OUTSIDE` naming each GSUB lookup of a kind or format the source holds no record for.
    """
    try:
        with nullcontext(original.tables) if isinstance(original, Binary) else TTFont(BytesIO(original), lazy=True, recalcBBoxes=False, recalcTimestamp=False) as font:
            return _read(font, face, joinings)
    except (TTLibError, msgspec.ValidationError, KeyError) as error:
        return Error(Fault.of(Reason.UNREADABLE, face.postscript, error))


def _read(font: TTFont, face: Faces, joinings: Joinings, /) -> Outcome[Source]:
    cmap, order, glyphs = font.getBestCmap() or {}, font.getGlyphOrder(), font.getGlyphSet()
    gsub, gpos = (font.get("GSUB"), font.get("GPOS")) if isinstance(face, Face) else (None, None)
    scripts, records, native = native_layout(gsub)
    pos_scripts, pos_records, positioning = native_layout(gpos)
    features = (
        {
            index: frozendict({feature: frozendict({system: required for _, _, required, system in rows}) for feature, rows in groupby(held, key=lambda row: row[1])})
            for index, held in groupby(_registrations(scripts, records), key=lambda row: row[0])
        }
        if native
        else {}
    )
    grouped = {index: tuple(subtables(native[index])) for index in features}
    decoded = {index: tuple((sub, _chains(sub, order=order)) for sub in group if not isinstance(sub, SingleSubst | LigatureSubst)) for index, group in grouped.items()}
    contexts = {index: tuple(*rules for _, rules in found if rules is not None) for index, found in decoded.items() if found}
    inherited = {inner: features[index] for index, rules in contexts.items() for rule in rules for _, references in rule.input for inner in references}
    nested = {index: tuple(subtables(native[index])) for index in inherited.keys() - grouped.keys()}
    every = grouped | nested
    singles = {index: dict(ChainMap(*held)) for index, group in every.items() if (held := tuple(sub.mapping for sub in group if isinstance(sub, SingleSubst)))}
    ligatures = {
        index: tuple(
            ((str(first), *map(str, entry.Component)), str(entry.LigGlyph)) for sub in group if isinstance(sub, LigatureSubst) for first, entries in sub.ligatures.items() for entry in entries
        )
        for index, group in every.items()
        if any(isinstance(sub, LigatureSubst) for sub in group)
    }
    refused = tuple(
        dict.fromkeys(
            f"lookup {index} {type(sub).__name__}"
            for index, sub in (
                *((index, sub) for index, found in decoded.items() for sub, rules in found if rules is None),
                *((index, sub) for index, group in nested.items() for sub in group if not isinstance(sub, SingleSubst | LigatureSubst)),
            )
        )
    )
    if refused:
        return Error(Fault.of(Reason.OUTSIDE, f"{face.postscript} GSUB", ", ".join(refused), member="single and ligature substitutions and contextual ones of formats 1 to 3 nesting them"))
    match face:
        case Face(genre=genre):
            kept = {code: glyph for code, glyph in cmap.items() if genre.coverage.exclusion(code).is_none()}
            claimed = _text_names(kept, genre, singles, ligatures, inherited | features, gid=font.getGlyphID)
            named = {glyph: claimed[glyph] for glyph in order if glyph in claimed}
        case _:
            kept = cmap
            stems = {glyph: (code,) for code, glyph in sorted(cmap.items(), reverse=True) if unicodedata.category(chr(code)) == "Zs"}
            named = {glyph: GlyphName(stem=stems.get(glyph, glyph)) for glyph in order}

    placed = tuple(*_placed(sub, named=named) for index, _ in groupby(_registrations(pos_scripts, pos_records) if positioning else (), key=lambda row: row[0]) for sub in subtables(positioning[index]))
    anchors = {owner: tuple(point for _, point in rows) for owner, rows in groupby(sorted({(glyph, point.name): point for glyph, point in reversed(placed)}.items()), key=lambda row: row[0][0])}
    encodings = {glyph: frozenset(code for _, code in rows) for glyph, rows in groupby(sorted((glyph, code) for code, glyph in kept.items()), key=lambda row: row[0])}
    texts = {glyph: name.text for glyph, name in named.items()}

    def qualified[L: (Single, Ligatures, Contextual)](index: int, lookup: L, /) -> L:
        attached, flags = native[index].LookupFlag.to_bytes(2)
        return msgspec.structs.replace(
            lookup,
            order=index,
            flags=flags & ~LOOKUP_FLAG_USE_MARK_FILTERING_SET,
            mark_attachment=frozenset(texts[glyph] for glyph, klass in font["GDEF"].table.MarkAttachClassDef.classDefs.items() if klass == attached and glyph in texts) if attached else None,
            mark_filtering=frozenset(texts[glyph] for glyph in font["GDEF"].table.MarkGlyphSetsDef.Coverage[native[index].MarkFilteringSet].glyphs if glyph in texts)
            if flags & LOOKUP_FLAG_USE_MARK_FILTERING_SET
            else None,
        )

    models = {
        index: qualified(
            index, Single(features=features.get(index, frozendict()), mapping=frozendict({texts[source]: texts[target] for source, target in mapping.items() if source in texts and target in texts}))
        )
        for index, mapping in singles.items()
    } | {
        index: qualified(
            index,
            Ligatures(features=features.get(index, frozendict()), rules=tuple((tuple(map(texts.__getitem__, parts)), texts[target]) for parts, target in entries if texts.keys() >= {target, *parts})),
        )
        for index, entries in ligatures.items()
    }

    def surviving(lane: tuple[str, ...], /) -> tuple[str, ...]:
        return tuple(texts[glyph] for glyph in lane if glyph in texts)

    substitutions = models | {
        index: qualified(
            index,
            Contextual(
                features=features[index],
                rules=tuple(
                    Chain(backtrack=back, input=tuple((lane, tuple(models[inner] for inner in references)) for lane, (_, references) in zip(inputs, rule.input)), lookahead=ahead)
                    for rule in found
                    for back, inputs, ahead in ((tuple(map(surviving, rule.backtrack)), tuple(surviving(lane) for lane, _ in rule.input), tuple(map(surviving, rule.lookahead))),)
                    if all((*back, *inputs, *ahead))
                ),
            ),
        )
        for index, found in contexts.items()
    }
    components = {target: parts for model in models.values() if isinstance(model, Ligatures) for parts, target in model.rules}
    header = Header.read(font)
    notice, designer, vendor = ((text or "").strip() or None for text in (*map(font["name"].getDebugName, (OTNameIdPredefined.COPYRIGHT, OTNameIdPredefined.DESIGNER)), header.ach_vend_id))
    return Ok(
        Source(
            face=face,
            upm=header.units_per_em,
            glyphs=tuple(
                Glyph(name=name, role=part, advance=own.width, codes=encodings.get(glyph, frozenset()), contours=contours, anchors=anchors.get(glyph, ()))
                for glyph, name in named.items()
                for own in (glyphs[glyph],)
                for part in (Ornament() if isinstance(name.stem, str) and name.stem != ".notdef" else role(joinings, name, components=components.get(name.text, ())),)
                if (contours := traced(lambda pen: own.draw(DecomposingFilterPen(pen, glyphs)))) or not isinstance(part, Ornament)
            ),
            info=Info(created=datetime.fromtimestamp(header.created + epoch_diff, UTC), version=divmod(round(header.font_revision * 1000), 1000), copyright=notice, designer=designer, vendor=vendor),
            metrics=VerticalMetrics(
                ascender=header.ascent,
                descender=header.descent,
                win_ascent=header.us_win_ascent,
                win_descent=header.us_win_descent,
                caret_offset=header.caret_offset,
                italic_angle=header.italic_angle,
                lowest_ppem=header.lowest_rec_ppem,
            ),
            lookups=tuple(substitutions[index] for index in features if index in substitutions),
        )
    )


def _registrations(scripts: Sequence[BaseTable], records: Sequence[BaseTable], /) -> Iterator[tuple[int, str, bool, tuple[str, str]]]:
    """Language-system feature registrations in native lookup order, with required registrations last within each feature."""
    yield from sorted(
        (lookup, record.FeatureTag, index == system.ReqFeatureIndex, (script.ScriptTag, language))
        for script in scripts
        for language, system in (("dflt", script.Script.DefaultLangSys), *((held.LangSysTag, held.LangSys) for held in script.Script.LangSysRecord))
        if system is not None
        for index in (*system.FeatureIndex, system.ReqFeatureIndex)
        for record in records[index : index + 1]
        for lookup in record.Feature.LookupListIndex
    )


def _chains(sub: BaseTable, /, *, order: list[str]) -> Iterable[Chain[tuple[int, ...]]] | None:
    """Decodes each native GSUB context into glyph classes and indexed lookup applications."""

    def decoded(
        before: Iterable[Iterable[str]], inputs: Iterable[Iterable[str]], after: Iterable[Iterable[str]], records: Iterable[BaseTable], /, *, starts: frozenset[str] | None = None
    ) -> Chain[tuple[int, ...]]:
        first, *rest = inputs
        eligible = first if starts is None else (glyph for glyph in first if glyph in starts)
        references = {
            index: tuple(inner for _, inner in held)
            for index, held in groupby(sorted(((int(record.SequenceIndex), int(record.LookupListIndex)) for record in records), key=lambda row: row[0]), key=lambda row: row[0])
        }
        return Chain(
            backtrack=tuple(map(tuple, before))[::-1], input=tuple((tuple(lane), references.get(index, ())) for index, lane in enumerate((eligible, *rest))), lookahead=tuple(map(tuple, after))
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
    held = {} if definition is None else definition.classDefs
    members = {klass: tuple(glyph for _, glyph in rows) for klass, rows in groupby(sorted(((held.get(glyph, 0), glyph) for glyph in order), key=lambda row: row[0]), key=lambda row: row[0])}
    return lambda klass: members.get(klass, ())


def _text_names(
    cmap: dict[int, str],
    genre: Genre,
    singles: dict[int, dict[str, str]],
    ligatures: Mapping[int, tuple[tuple[tuple[str, ...], str], ...]],
    offered: dict[int, frozendict[str, frozendict[tuple[str, str], bool]]],
    /,
    *,
    gid: Callable[[str], int],
) -> Map[str, GlyphName]:
    """Names encoded glyphs and discovers their substitutions in breadth-first priority."""
    coded = sorted(
        (
            script_extension(character).isdisjoint(genre.script.scripts),
            next((rank for rank, zero in enumerate(genre.script.digits) if zero == digit_zero), 0),
            code,
            glyph,
            unicodedata.decomposition(character),
        )
        for code, glyph in cmap.items()
        for character in (chr(code),)
        for digit_zero in (code - unicodedata.decimal(character, 0),)
    )
    joined = {
        part: tuple(rule for _, rule in rows)
        for part, rows in groupby(sorted(((part, rule) for rule in chain.from_iterable(ligatures.values()) for part in set(rule[0])), key=lambda row: row[0]), key=lambda row: row[0])
    }
    alternates = {
        glyph: tuple((index, target) for _, index, target in rows)
        for glyph, rows in groupby(sorted(((glyph, index, target) for index, mapping in singles.items() for glyph, target in mapping.items()), key=lambda row: row[0]), key=lambda row: row[0])
    }
    forms = {index: tuple(dict.fromkeys(Form(tag) if tag in Form and tag != Form.ISOL else None for tag in offered[index])) for index in singles}
    claims = (
        (".notdef", GlyphName(stem=".notdef")),
        *((glyph, GlyphName(stem=(code,))) for _, _, code, glyph, parts in coded if not parts.startswith("<")),
        *((glyph, GlyphName(stem=tuple(int(part, 16) for part in parts.split()[1:]), form=Form(parts[1:5]))) for _, _, _, glyph, parts in coded if parts[1:5] in Form),
        *((glyph, GlyphName(stem=(code,))) for _, _, code, glyph, parts in coded if parts.startswith("<")),
    )

    def alternatives(glyph: str, name: GlyphName, claimed: Map[str, GlyphName], /) -> Iterator[tuple[str, GlyphName]]:
        yield from (
            (target, msgspec.structs.replace(name, form=form) if form is not None and len(name.codes) == 1 else msgspec.structs.replace(name, suffixes=(*name.suffixes, f"alt{index}")))
            for index, target in alternates.get(glyph, ())
            for form in forms[index]
        )
        yield from (
            (target, GlyphName(stem=tuple(*part.codes for part in names), form=Form.joined(right=names[0].form.right, left=names[-1].form.left)))
            for parts, target in joined.get(glyph, ())
            for names in (tuple(part for part in map(claimed.get, parts) if part is not None and part.codes),)
            if len(names) == len(parts)
        )

    assign = partial(_Claims.advance, gid=gid, alternatives=alternatives)

    def expanded(held: _Claims, /) -> Option[tuple[Map[str, GlyphName], _Claims]]:
        if not held.pending:
            return NOTHING
        steps = tuple(accumulate(held.pending, assign, initial=replace(held, pending=())))
        last = steps[-1]
        return Some((last.named, replace(last, pending=tuple(*step.pending for step in steps))))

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
