"""Binary original import into a face source: glyph names, roles, outlines, anchors, records, and substitution lookups."""

from dataclasses import dataclass
from typing import Literal
lazy from collections import ChainMap, Counter, deque
lazy from collections.abc import Callable, Iterable, Iterator
lazy import copy
lazy from datetime import datetime, UTC
lazy from io import BytesIO
lazy from itertools import accumulate, groupby
lazy import unicodedata

import msgspec
lazy from expression import Error, NOTHING, Ok, Option, option, Some
lazy from expression.collections import Map, Seq
lazy from fontTools.misc.timeTools import epoch_diff
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_USE_MARK_FILTERING_SET
lazy from fontTools.pens.filterPen import DecomposingFilterPen
lazy from fontTools.ttLib import TTFont, TTLibError
lazy from fontTools.ttLib.tables.otBase import BaseTable, BaseTTXConverter
lazy from fontTools.ttLib.tables.otTables import Coverage, LigatureSubst, SingleSubst
lazy from fontTools.unicodedata import script_extension
lazy from uharfbuzz import OTNameIdPredefined

lazy from rasm.records import Fault, Outcome, Reason

lazy from ..shaping.runs import Header
lazy from .declaration import Face, Faces, OrnamentFace
lazy from .glyphs import Anchor, Glyph, Info, Joinings, Ornament, role, Side, Source, traced, VerticalMetrics
lazy from .layout import Chain, Contextual, Ligatures, Single
lazy from .names import Form, GlyphName

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class _Claims:
    """A breadth-first round of naming suggestions and the names assigned so far."""

    named: Map[str, GlyphName]
    taken: Map[str, None]
    pending: tuple[tuple[str, GlyphName], ...]

    def advance(self, claim: tuple[str, GlyphName], /, *, font: TTFont, alternatives: Callable[[str, GlyphName, Map[str, GlyphName]], Iterable[tuple[str, GlyphName]]]) -> _Claims:
        """Assigns the first usable name and offers substitutions that the assignment opens."""
        glyph, suggestion = claim
        name = copy.replace(suggestion, suffixes=(*suggestion.suffixes, f"gid{font.getGlyphID(glyph)}")) if suggestion.text in self.taken else suggestion
        match glyph not in self.named and len(name.text) <= GlyphName.LIMIT:
            case True:
                named = self.named.add(glyph, name)
                return _Claims(named, self.taken.add(name.text, None), tuple(alternatives(glyph, name, named)))
            case False:
                return copy.replace(self, pending=())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def subtables(lookup: BaseTable, /) -> Iterator[BaseTable]:
    """Unwraps native extension subtables without changing their priority."""

    def unwrapped(table: BaseTable, /) -> BaseTable:
        match table:
            case BaseTable(ExtSubTable=BaseTable() as held):
                return held
            case _:
                return table

    yield from (unwrapped(entry.value) for entry in lookup.iterSubTables())


# --- [SOURCES]


def imported(original: bytes, face: Faces, joinings: Joinings, /) -> Outcome[Source]:
    """Reads a TrueType or CFF original into a source under a face's design record.

    Args:
        original: Font file contents the face is rebuilt from.
        face: Design record the source carries.
        joinings: Unicode joining type and group of each code point `fetched` read.

    Returns:
        Ok(source), `UNREADABLE` for bytes fontTools refuses or header tables lacking a field, `OUTSIDE` naming each GSUB lookup of a kind or format the source holds no record for.
    """

    def read() -> Outcome[Source]:
        font = TTFont(BytesIO(original), lazy=True, recalcBBoxes=False, recalcTimestamp=False)
        cmap, advances, order = font.getBestCmap() or {}, font["hmtx"].metrics, font.getGlyphOrder()
        glyphs = font.getGlyphSet()

        def lookups(tag: Literal["GSUB", "GPOS"], /) -> tuple[tuple[int, frozendict[str, frozendict[tuple[str, str], bool]], BaseTable], ...]:
            """Joins native feature records to their language systems and shared lookup identities, a system requiring a feature where any of its records does, empty for a table lacking scripts, features, or lookups."""
            match font.get(tag):
                case BaseTTXConverter(table=BaseTable(ScriptList=BaseTable(ScriptRecord=scripts), FeatureList=BaseTable(FeatureRecord=records), LookupList=BaseTable(Lookup=lookups))):
                    registrations = sorted(
                        (lookup, record.FeatureTag, index == system.ReqFeatureIndex, (script.ScriptTag, language))
                        for script in scripts
                        for language, system in (("dflt", script.Script.DefaultLangSys), *((held.LangSysTag, held.LangSys) for held in script.Script.LangSysRecord))
                        if system is not None
                        for index in (*system.FeatureIndex, system.ReqFeatureIndex)
                        for record in records[index : index + 1]
                        for lookup in record.Feature.LookupListIndex
                    )
                    return tuple(
                        (index, frozendict({feature: frozendict({system: required for *_, required, system in rows}) for feature, rows in groupby(held, key=lambda row: row[1])}), lookups[index])
                        for index, held in groupby(registrations, key=lambda row: row[0])
                    )
                case _:
                    return ()

        substitutions, positions = map(lookups, ("GSUB", "GPOS")) if isinstance(face, Face) else ((), ())

        def classes(definition: BaseTable | None, /) -> Callable[[int], tuple[str, ...]]:
            """Glyphs of each class a definition states in glyph order, class 0 holding every glyph it leaves out."""
            held = option.of_optional(definition).map(lambda table: table.classDefs).default_value({})
            members = {klass: tuple(glyph for *_, glyph in rows) for klass, rows in groupby(sorted((held.get(glyph, 0), index, glyph) for index, glyph in enumerate(order)), key=lambda row: row[0])}
            return lambda klass: members.get(klass, ())

        def chains(sub: BaseTable, /) -> tuple[Iterable[str], Iterable[tuple[Iterable[Iterable[str]], Iterable[Iterable[str]], Iterable[Iterable[str]], BaseTable]]] | None:
            """Covered glyphs of a contextual or chaining substitution of any format with each rule's backtrack nearest first, input, and lookahead classes and the table of its nested substitutions, `None` for any other kind."""
            match sub:
                case BaseTable(Coverage=Coverage(glyphs=covered), SubRuleSet=sets):
                    return covered, (((), zip((first, *rule.Input)), (), rule) for first, held in zip(covered, sets, strict=True) if held for rule in held.SubRule)
                case BaseTable(Coverage=Coverage(glyphs=covered), ChainSubRuleSet=sets):
                    return covered, (
                        (zip(rule.Backtrack), zip((first, *rule.Input)), zip(rule.LookAhead), rule) for first, held in zip(covered, sets, strict=True) if held for rule in held.ChainSubRule
                    )
                case BaseTable(Coverage=Coverage(glyphs=covered), ClassDef=definition, SubClassSet=sets):
                    within = classes(definition)
                    return covered, (((), map(within, (first, *rule.Class)), (), rule) for first, held in enumerate(sets) if held for rule in held.SubClassRule)
                case BaseTable(Coverage=Coverage(glyphs=covered), BacktrackClassDef=back, InputClassDef=inputs, LookAheadClassDef=ahead, ChainSubClassSet=sets):
                    before, within, after = map(classes, (back, inputs, ahead))
                    return covered, (
                        (map(before, rule.Backtrack), map(within, (first, *rule.Input)), map(after, rule.LookAhead), rule) for first, held in enumerate(sets) if held for rule in held.ChainSubClassRule
                    )
                case BaseTable(Coverage=[Coverage(glyphs=covered), *_] as inputs, SubstLookupRecord=_):
                    return covered, (((), (cover.glyphs for cover in inputs), (), sub),)
                case BaseTable(BacktrackCoverage=back, InputCoverage=[Coverage(glyphs=covered), *_] as inputs, LookAheadCoverage=ahead, SubstLookupRecord=_):
                    return covered, (((cover.glyphs for cover in back), (cover.glyphs for cover in inputs), (cover.glyphs for cover in ahead), sub),)
                case _:
                    return None

        features = {index: features for index, features, _ in substitutions}
        grouped = {index: tuple(subtables(lookup)) for index, _, lookup in substitutions}
        decoded = {index: tuple((sub, chains(sub)) for sub in group if not isinstance(sub, SingleSubst | LigatureSubst)) for index, group in grouped.items()}
        contexts = {
            index: tuple(
                (
                    (tuple(map(tuple, back))[::-1], (tuple(glyph for glyph in first if glyph in starts), *map(tuple, rest)), tuple(map(tuple, ahead))),
                    tuple((record.SequenceIndex, record.LookupListIndex) for record in rule.SubstLookupRecord),
                )
                for _, held in found
                if held
                for starts in (frozenset(held[0]),)
                for back, (first, *rest), ahead, rule in held[1]
            )
            for index, found in decoded.items()
            if found
        }
        inherited = {inner: features[index] for index, found in contexts.items() for _, records in found for _, inner in records}
        nested = {inner: tuple(subtables(font["GSUB"].table.LookupList.Lookup[inner])) for inner in inherited.keys() - grouped.keys()}
        every = grouped | nested
        offered = inherited | features
        singles = {index: dict(ChainMap(*held)) for index, group in every.items() if (held := tuple(sub.mapping for sub in group if isinstance(sub, SingleSubst)))}
        ligatures = {
            index: tuple(((first, *entry.Component), entry.LigGlyph) for sets in held for first, entries in sets.items() for entry in entries)
            for index, group in every.items()
            if (held := tuple(sub.ligatures for sub in group if isinstance(sub, LigatureSubst)))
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
        match refused, face:
            case (_, *_), _:
                return Error(Fault.of(Reason.OUTSIDE, f"{face.postscript} GSUB", ", ".join(refused), member="single and ligature substitutions and contextual ones of formats 1 to 3 nesting them"))
            case _, Face(genre=genre):
                kept = {code: glyph for code, glyph in cmap.items() if genre.coverage.exclusion(code).is_none()}
                coded = sorted(
                    (
                        script_extension(character).isdisjoint(genre.script.scripts),
                        next((rank for rank, zero in enumerate(genre.script.digits) if zero == code - unicodedata.decimal(character, 0)), 0),
                        code,
                        glyph,
                        unicodedata.decomposition(character),
                    )
                    for code, glyph in kept.items()
                    for character in (chr(code),)
                )
                joined = {
                    part: tuple(rule for *_, rule in rows)
                    for part, rows in groupby(sorted((part, rank, rule) for rank, rule in enumerate(*entries for entries in ligatures.values()) for part in {*rule[0]}), key=lambda row: row[0])
                }
                simple = sorted(((glyph, index, target) for index, mapping in singles.items() for glyph, target in mapping.items()), key=lambda row: row[0])
                alternates_by_name = {glyph: tuple((index, target) for _, index, target in rows) for glyph, rows in groupby(simple, key=lambda row: row[0])}
                claims = (
                    (".notdef", GlyphName(stem=".notdef")),
                    *((glyph, GlyphName(stem=(code,))) for *_, code, glyph, parts in coded if not parts.startswith("<")),
                    *((glyph, GlyphName(stem=tuple(int(part, 16) for part in parts.split()[1:]), form=Form(parts[1:5]))) for *_, glyph, parts in coded if parts[1:5] in Form),
                    *((glyph, GlyphName(stem=(code,))) for *_, code, glyph, _ in coded),
                )

                def alternatives(glyph: str, name: GlyphName, claimed: Map[str, GlyphName], /) -> Iterable[tuple[str, GlyphName]]:
                    yield from (
                        (
                            target,
                            copy.replace(name, form=Form(feature))
                            if feature in Form and feature != Form.ISOL and len(name.codes) == 1
                            else copy.replace(name, suffixes=(*name.suffixes, f"alt{index}")),
                        )
                        for index, target in alternates_by_name.get(glyph, ())
                        for feature in offered[index]
                    )
                    yield from (
                        (target, GlyphName(stem=tuple(*part.codes for part in names), form=Form.joined(right=names[0].form.right, left=names[-1].form.left)))
                        for parts, target in joined.get(glyph, ())
                        if all(part in claimed and claimed[part].codes for part in parts)
                        for names in (tuple(claimed[part] for part in parts),)
                    )

                def expanded(held: _Claims, /) -> Option[tuple[Map[str, GlyphName], _Claims]]:
                    match held.pending:
                        case ():
                            return NOTHING
                        case pending:
                            rounds = tuple(accumulate(pending, lambda previous, claim: previous.advance(claim, font=font, alternatives=alternatives), initial=copy.replace(held, pending=())))
                            last = rounds[-1]
                            return Some((last.named, copy.replace(last, pending=tuple(*step.pending for step in rounds))))

                (claimed,) = deque(Seq.unfold(expanded, _Claims(Map[str, GlyphName].empty(), Map[str, None].empty(), claims)), maxlen=1)
                named = {glyph: claimed[glyph] for glyph in order if glyph in claimed}
            case _, OrnamentFace():
                kept, stems = cmap, {glyph: (code,) for code, glyph in sorted(cmap.items(), reverse=True) if unicodedata.category(chr(code)) == "Zs"}
                named = {glyph: GlyphName(stem=stems.get(glyph, glyph)) for glyph in order}

        def placed(sub: BaseTable, /) -> tuple[tuple[tuple[str, str], BaseTable], ...]:
            """Anchors of a mark attachment subtable by glyph and anchor name, each mark class on the side most of its marks take, empty for any other kind."""
            match sub:
                case BaseTable(MarkCoverage=Coverage(glyphs=marks), MarkArray=BaseTable(MarkRecord=records), BaseCoverage=Coverage(glyphs=bases), BaseArray=BaseTable(BaseRecord=rows)):
                    attached = ((base, "", row.BaseAnchor) for base, row in zip(bases, rows))
                case BaseTable(MarkCoverage=Coverage(glyphs=marks), MarkArray=BaseTable(MarkRecord=records), LigatureCoverage=Coverage(glyphs=bases), LigatureArray=BaseTable(LigatureAttach=rows)):
                    attached = ((base, f"_{index}", component.LigatureAnchor) for base, row in zip(bases, rows) for index, component in enumerate(row.ComponentRecord, 1))
                case BaseTable(Mark1Coverage=Coverage(glyphs=marks), Mark1Array=BaseTable(MarkRecord=records), Mark2Coverage=Coverage(glyphs=bases), Mark2Array=BaseTable(Mark2Record=rows)):
                    attached = ((base, "", row.Mark2Anchor) for base, row in zip(bases, rows))
                case _:
                    return ()
            votes = Counter((record.Class, Side.of(code)) for mark, record in zip(marks, records) if mark in named for code in named[mark].codes[:1])
            sides = {klass: max(Side, key=lambda side: votes[klass, side]) for klass in {record.Class for record in records}}
            return (
                *(((mark, f"_{sides[record.Class]}"), record.MarkAnchor) for mark, record in zip(marks, records)),
                *(((base, f"{sides[klass]}{suffix}"), point) for base, suffix, points in attached for klass, point in enumerate(points) if point and klass in sides),
            )

        anchors = {
            owner: tuple(Anchor(name=label, x=point.XCoordinate, y=point.YCoordinate) for (_, label), point in rows)
            for owner, rows in groupby(sorted(dict(reversed(tuple(*placed(sub) for *_, lookup in positions for sub in subtables(lookup)))).items()), key=lambda row: row[0][0])
        }
        encodings = {glyph: frozenset(code for _, code in rows) for glyph, rows in groupby(sorted((glyph, code) for code, glyph in kept.items()), key=lambda row: row[0])}
        texts = {glyph: name.text for glyph, name in named.items()}

        def qualified[L: (Single, Ligatures, Contextual)](index: int, lookup: L, /) -> L:
            """Record at its native index under the flags and mark glyphs the lookup of that index states."""
            native = font["GSUB"].table.LookupList.Lookup[index]
            attached, flags = native.LookupFlag.to_bytes(2)
            return msgspec.structs.replace(
                lookup,
                order=index,
                flags=flags & ~LOOKUP_FLAG_USE_MARK_FILTERING_SET,
                mark_attachment=frozenset(texts[glyph] for glyph, klass in font["GDEF"].table.MarkAttachClassDef.classDefs.items() if klass == attached and glyph in texts) if attached else None,
                mark_filtering=frozenset(texts[glyph] for glyph in font["GDEF"].table.MarkGlyphSetsDef.Coverage[native.MarkFilteringSet].glyphs if glyph in texts)
                if flags & LOOKUP_FLAG_USE_MARK_FILTERING_SET
                else None,
            )

        models = {
            index: qualified(
                index,
                Single(features=features.get(index, frozendict()), mapping=frozendict({texts[source]: texts[target] for source, target in mapping.items() if source in texts and target in texts})),
            )
            for index, mapping in singles.items()
        } | {
            index: qualified(
                index,
                Ligatures(
                    features=features.get(index, frozendict()), rules=tuple((tuple(texts[part] for part in parts), texts[target]) for parts, target in entries if texts.keys() >= {target, *parts})
                ),
            )
            for index, entries in ligatures.items()
        }
        substitutions_by_index = models | {
            index: qualified(
                index,
                Contextual(
                    features=features[index],
                    rules=tuple(
                        Chain(backtrack=back, input=tuple((klass, tuple(models[inner] for at, inner in records if at == position)) for position, klass in enumerate(inputs)), lookahead=ahead)
                        for lanes, records in found
                        for back, inputs, ahead in (tuple(tuple(tuple(texts[glyph] for glyph in klass if glyph in texts) for klass in lane) for lane in lanes),)
                        if all((*back, *inputs, *ahead))
                    ),
                ),
            )
            for index, found in contexts.items()
        }
        components = {target: parts for model in models.values() if isinstance(model, Ligatures) for parts, target in model.rules}
        header = Header.read(font)
        notice, designer, vendor = (
            option.of_optional(text).map(str.strip).filter(bool).to_optional()
            for text in (*map(font["name"].getDebugName, (OTNameIdPredefined.COPYRIGHT, OTNameIdPredefined.DESIGNER)), header.os2.ach_vend_id)
        )
        return Ok(
            Source(
                face=face,
                upm=header.head.units_per_em,
                glyphs=tuple(
                    Glyph(name=name, role=part, advance=advances[glyph][0], codes=encodings.get(glyph, frozenset()), contours=contours, anchors=anchors.get(glyph, ()))
                    for glyph, name in named.items()
                    for part in (Ornament() if isinstance(name.stem, str) and name.stem != ".notdef" else role(joinings, name, components=components.get(name.text, ())),)
                    if (contours := traced(lambda pen: glyphs[glyph].draw(DecomposingFilterPen(pen, glyphs)))) or not isinstance(part, Ornament)
                ),
                info=Info(
                    created=datetime.fromtimestamp(header.head.created + epoch_diff, UTC),
                    version=divmod(round(header.head.font_revision * 1000), 1000),
                    copyright=notice,
                    designer=designer,
                    vendor=vendor,
                ),
                metrics=VerticalMetrics(
                    ascender=header.hhea.ascent,
                    descender=header.hhea.descent,
                    win_ascent=header.os2.us_win_ascent,
                    win_descent=header.os2.us_win_descent,
                    caret_offset=header.hhea.caret_offset,
                    italic_angle=header.post.italic_angle,
                    lowest_ppem=header.head.lowest_rec_ppem,
                ),
                lookups=tuple(substitutions_by_index[index] for index in features if index in substitutions_by_index),
            )
        )

    try:
        return read()
    except (TTLibError, msgspec.ValidationError, KeyError) as error:
        return Error(Fault.of(Reason.UNREADABLE, face.postscript, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["imported", "subtables"]
