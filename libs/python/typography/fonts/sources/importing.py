"""Import of a compiled font into an editable source: glyph names from characters and substitutions, outlines, anchors, records, substitutions, and kerning."""

lazy from collections import Counter, deque
lazy from collections.abc import Callable, Container, Iterable, Iterator, Mapping, Sequence
lazy import copy
lazy from functools import cache, partial, reduce
lazy from graphlib import CycleError, TopologicalSorter
lazy from itertools import pairwise, product
lazy import unicodedata

import msgspec
lazy from expression import Error, Ok
lazy from fontTools.otlLib.builder import LOOKUP_FLAG_USE_MARK_FILTERING_SET
lazy from fontTools.pens.filterPen import DecomposingFilterPen
lazy from fontTools.ttLib import TTLibError
lazy from fontTools.ttLib.tables.otBase import BaseTable
lazy from fontTools.ttLib.tables.otTables import AlternateSubst, Coverage, LigatureSubst, MultipleSubst, SingleSubst
lazy from fontTools.unicodedata import script_extension
lazy import numpy
lazy from ufo2ft.featureWriters.markFeatureWriter import LIGA_SEPARATOR, MARK_PREFIX

lazy from rasm.fonts.faces import Face, OrnamentFace
lazy from rasm.fonts.opentype import OpenTypeFont
lazy from rasm.fonts.sources.glyphs import Anchor, Glyph, Role, SEAT_ANCHOR, Side, Source
lazy from rasm.fonts.sources.lookups import Adjustment, ChainedSubstitution, Context, Group, native_layout, Substitution, subtables, ValueRecord
lazy from rasm.fonts.sources.names import Form, GlyphName
lazy from rasm.fonts.sources.outlines import Outline
lazy from rasm.records.faults import Fault, Outcome, Reason
lazy from rasm.records.iterables import grouped, reachable

# --- [TYPES] ----------------------------------------------------------------------------


class _Attachment(msgspec.Struct, frozen=True, kw_only=True):
    """Class of marks with the point of each, and the point on every letter they sit on, by the letter and the suffix of a ligature's component."""

    marks: frozendict[str, tuple[int, int]] = frozendict()
    letters: frozendict[tuple[str, str], tuple[int, int]] = frozendict()

    def differs(self, other: _Attachment, /) -> bool:
        """Whether another class holds another point for one of its marks or letters."""
        return any(other.marks.get(mark, point) != point for mark, point in self.marks.items()) or any(other.letters.get(letter, point) != point for letter, point in self.letters.items())

    def meets(self, other: _Attachment, /) -> bool:
        """Whether another class sets one of its marks on one of its letters."""
        return not self.marks.keys().isdisjoint(other.marks) and not self.letters.keys().isdisjoint(other.letters)


# --- [OPERATIONS] -----------------------------------------------------------------------


def imported(original: OpenTypeFont, face: Face | OrnamentFace, /) -> Outcome[Source]:
    """Reads a TrueType or CFF font into an editable source of a face.

    What the face's coverage excludes is left out, as is `aalt`, which repeats the alternates of other features. A letter mapped to a blank glyph takes the drawing `isol` sets for it.
    Of the positioning come the anchors marks attach at, the points letters join at (`entry` and `exit`) and the kerning of pairs. The rest, contextual positioning among it, is left to the drawing steps.

    Returns:
        Ok(source), `UNREADABLE` for tables fontTools refuses or that lack a field, `OUTSIDE` naming each GSUB lookup of a kind or format a source holds no record for, or the ones that nest each other in a circle.
    """
    try:
        return _read(original, face)
    except (TTLibError, msgspec.ValidationError, KeyError) as error:
        return Error(Fault.of(Reason.UNREADABLE, face.postscript, error))


def _read(original: OpenTypeFont, face: Face | OrnamentFace, /) -> Outcome[Source]:
    font = original.tables
    cmap, order, glyphs = font.getBestCmap() or {}, font.getGlyphOrder(), font.getGlyphSet()
    gsub, gpos = map(native_layout, (font.get("GSUB"), font.get("GPOS")) if isinstance(face, Face) else (None, None))
    native, features = gsub[2], _registrations(*gsub)

    @cache
    def decoded(index: int, /) -> tuple[tuple[BaseTable, tuple[Context[tuple[int, ...]], ...] | None], ...]:
        """Contextual subtables of a lookup with their rules, `None` for one of a kind no rule holds."""
        return tuple((sub, None if (rules := _chains(sub, order=order)) is None else tuple(rules)) for sub in subtables(native[index]) if _rules(sub) is None)

    def nests(index: int, /) -> tuple[int, ...]:
        return tuple(inner for _, rules in decoded(index) for rule in rules or () for _, references in rule.input for inner in references)

    inherited = {inner: features[index] for index in features for inner in tuple(reachable((index,), nests))[1:]}
    held = {index: tuple(subtables(native[index])) for index in (*features, *(inherited.keys() - features.keys()))}
    refused = tuple(dict.fromkeys(f"lookup {index} {type(sub).__name__} of {' '.join((inherited | features)[index])}" for index in held for sub, rules in decoded(index) if rules is None))
    if refused:
        return Error(Fault.of(Reason.OUTSIDE, f"{face.postscript} GSUB", ", ".join(refused), member="substitutions of glyphs and contextual ones of formats 1 to 3 nesting them"))
    try:
        ranked = tuple(TopologicalSorter({index: nests(index) for index in held}).static_order())
    except CycleError as error:
        return Error(Fault.of(Reason.OUTSIDE, f"{face.postscript} GSUB", f"lookups {' '.join(map(str, error.args[1]))}", member="contextual substitutions that end"))
    contexts = {index: tuple(*rules for _, rules in found if rules is not None) for index in ranked if (found := decoded(index))}
    simple = {index: group for index, group in held.items() if index not in contexts}
    plain = {index: {parts: targets[0] for parts, targets in grouped(rule for sub in group for rule in _rules(sub) or ()).items()} for index, group in simple.items()}
    marks = frozenset(glyph for shaped, glyph in zip(original.order, order, strict=True) if shaped in original.marks)
    match face:
        case Face(coverage=coverage):
            kept = {code: glyph for code, glyph in cmap.items() if coverage.exclusion(code) is None}
            claimed = _text_names(kept, face, plain, inherited | features, marks - {*cmap.values()}, gid=font.getGlyphID)
            named = {glyph: claimed[glyph] for glyph in order if glyph in claimed}
        case _:
            kept = cmap
            stems = {glyph: (code,) for code, glyph in sorted(cmap.items(), reverse=True) if unicodedata.category(chr(code)) == "Zs"}
            named = {glyph: GlyphName(stem=stems.get(glyph, glyph)) for glyph in order}

    positioned = _registrations(*gpos)
    shaped = dict(zip(original.order, order, strict=True))
    placed = {(glyph, point.name): point for glyph, point in _placed(tuple(*reversed(tuple(subtables(gpos[2][index]))) for index in positioned), named)} | {
        (shaped[glyph], point.name): point for glyph, point in (_enclosed(original, kept) if positioned else ())
    }
    anchors = grouped((glyph, point) for (glyph, _), point in sorted(placed.items()))
    encodings = grouped((glyph, code) for code, glyph in kept.items())
    texts = {glyph: name.text for glyph, name in named.items()}

    def surviving(members: Iterable[str], /) -> tuple[str, ...]:
        return tuple(texts[glyph] for glyph in members if glyph in texts)

    def qualified[L: (Substitution, ChainedSubstitution, Adjustment)](table: BaseTable, index: int, lookup: L, /) -> L:
        attachment, flags = table.LookupFlag.to_bytes(2)
        return msgspec.structs.replace(
            lookup,
            order=index,
            flags=flags & ~LOOKUP_FLAG_USE_MARK_FILTERING_SET,
            mark_attachment=frozenset(surviving(glyph for glyph, klass in font["GDEF"].table.MarkAttachClassDef.classDefs.items() if klass == attachment)) if attachment else None,
            mark_filtering=frozenset(surviving(font["GDEF"].table.MarkGlyphSetsDef.Coverage[table.MarkFilteringSet].glyphs)) if flags & LOOKUP_FLAG_USE_MARK_FILTERING_SET else None,
        )

    models: dict[int, Substitution | ChainedSubstitution] = {
        index: qualified(
            native[index],
            index,
            Substitution(
                features=features.get(index, frozendict()),
                rules=frozendict({surviving(parts): surviving(targets) for parts, targets in rules.items() if texts.keys() >= {*parts, *targets}}),
                alternates=any(isinstance(sub, AlternateSubst) for sub in simple[index]),
            ),
        )
        for index, rules in plain.items()
    }
    for index, found in contexts.items():
        models[index] = qualified(
            native[index],
            index,
            ChainedSubstitution(
                features=features.get(index, frozendict()),
                rules=tuple(
                    Context(backtrack=back, input=tuple((members, tuple(models[inner] for inner in references)) for members, (_, references) in zip(inputs, rule.input)), lookahead=ahead)
                    for rule in found
                    for back, inputs, ahead in ((tuple(map(surviving, rule.backtrack)), tuple(surviving(members) for members, _ in rule.input), tuple(map(surviving, rule.lookahead))),)
                    if all((*back, *inputs, *ahead))
                ),
            ),
        )
    alone = {parts[0]: targets[0] for index, rules in plain.items() if "isol" in features.get(index, {}) for parts, targets in rules.items() if len(parts) == len(targets) == 1}

    @cache
    def outline(glyph: str, /) -> Outline:
        return Outline.of(lambda pen: glyphs[glyph].draw(DecomposingFilterPen(pen, glyphs)))

    drawings = tuple(
        glyph
        for native_name, name in named.items()
        for shown in (native_name if outline(native_name) else alone.get(native_name, native_name),)
        for glyph in (
            Glyph(name=name, advance=glyphs[shown].width, codes=frozenset(encodings.get(native_name, ())), outline=outline(shown), anchors=anchors.get(shown, ()), attached=native_name in marks),
        )
        if glyph.outline or glyph.role is not Role.ORNAMENT
    )
    drawn = {glyph.name.text for glyph in drawings}
    kerning = tuple(
        qualified(table, index, Adjustment(features=frozendict(kern=registered["kern"]), rules=rules, following=following))
        for index, registered in positioned.items()
        if "kern" in registered
        for table in (gpos[2][index],)
        for rules, following in (_kerned(tuple(sub for sub in subtables(table) if sub.LookupType == 2), {glyph: name for glyph, name in texts.items() if name in drawn}),)
        if rules
    )
    return Ok(Source(face=face, original=original, upem=original.upem, glyphs=drawings, info=original.info, metrics=original.metrics, lookups=(*(models[index] for index in features), *kerning)))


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


# --- [SUBSTITUTIONS]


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
    cmap: dict[int, str],
    face: Face,
    rules: Mapping[int, Mapping[tuple[str, ...], tuple[str, ...]]],
    offered: Mapping[int, Mapping[str, object]],
    parts: Container[str],
    /,
    *,
    gid: Callable[[str], int],
) -> dict[str, GlyphName]:
    """Names encoded glyphs, then the glyphs their substitutions reach in breadth-first priority, a positional form before any other alternate, and a mark no character names that a letter is parted into by the name it has."""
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
        (glyph, (target, form, index, split))
        for _, index, target, glyph, form, split in sorted(
            (
                (form is None, index, target, glyph, form, len(targets) > 1)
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

    named: dict[str, GlyphName] = {}
    taken, pending = set[str](), deque(claims)

    def alternatives(glyph: str, name: GlyphName, /) -> Iterator[tuple[str, GlyphName]]:
        yield from (
            (
                target,
                GlyphName(stem=target)
                if split and target in parts and Glyph(name=name, advance=0.0).role is not Role.MARK and name.codes
                else copy.replace(name, form=form)
                if form is not None and len(name.codes) == 1
                else copy.replace(name, suffixes=(*name.suffixes, f"alt{index}")),
            )
            for target, form, index, split in alternates.get(glyph, ())
        )
        yield from (
            (target, GlyphName(stem=tuple(*part.codes for part in names), form=Form.joined(right=names[0].form.right, left=names[-1].form.left)))
            for parts, target in ligatures.get(glyph, ())
            for names in (tuple(named[part] for part in parts if part in named and named[part].codes),)
            if len(names) == len(parts)
        )

    while pending:
        glyph, name = pending.popleft()
        unique = copy.replace(name, suffixes=(*name.suffixes, f"gid{gid(glyph)}")) if name.text in taken else name
        if glyph not in named and len(unique.text) <= GlyphName.LIMIT:
            named[glyph] = unique
            taken.add(unique.text)
            pending.extend(alternatives(glyph, unique))
    return named


# --- [POSITIONING]


def _kerned(subs: tuple[BaseTable, ...], texts: Mapping[str, str], /) -> tuple[frozendict[tuple[Group, ...], ValueRecord], ...]:
    """Changes of the first and of the second glyph of each pair a lookup moves, the first subtable that holds a pair deciding it as a shaper reads them, glyphs with the same changes beside every other in one group."""
    firsts = tuple(dict.fromkeys(glyph for sub in subs for glyph in sub.Coverage.glyphs if glyph in texts))
    named = dict.fromkeys(glyph for sub in subs for glyph in (sub.ClassDef2.classDefs if sub.Format == 2 else (record.SecondGlyph for held in sub.PairSet for record in held.PairValueRecord)))
    seconds = tuple(glyph for glyph in named if glyph in texts)
    rows, columns = ({glyph: place for place, glyph in enumerate(glyphs)} for glyphs in (firsts, seconds))
    still = (ValueRecord(), ValueRecord())
    changes = {still: 0}
    table = numpy.full((len(firsts), len(seconds) + 1), -1, dtype=numpy.intp)

    def change(record: BaseTable, /) -> int:
        """Place of the two changes a record holds among those of the lookup."""
        first, second = (
            ValueRecord(**{field: getattr(value, name, 0) for field, name in (("x_placement", "XPlacement"), ("y_placement", "YPlacement"), ("x_advance", "XAdvance"), ("y_advance", "YAdvance"))})
            for value in (record.Value1, record.Value2)
        )
        return changes.setdefault((first, second), len(changes))

    for sub in subs:
        starts = tuple((rows[glyph], place, glyph) for place, glyph in enumerate(sub.Coverage.glyphs) if glyph in rows)
        if sub.Format == 2:
            classes = numpy.array([sub.ClassDef2.classDefs.get(glyph, 0) for glyph in (*seconds, None)], dtype=numpy.intp)
            held = {klass: numpy.array(list(map(change, record.Class2Record)), dtype=numpy.intp)[classes] for klass, record in enumerate(sub.Class1Record)}
            for row, _, glyph in starts:
                table[row] = numpy.where(table[row] < 0, held[sub.ClassDef1.classDefs.get(glyph, 0)], table[row])
        else:
            for row, place, _ in starts:
                for record in sub.PairSet[place].PairValueRecord:
                    if (column := columns.get(record.SecondGlyph)) is not None and table[row, column] < 0:
                        table[row, column] = change(record)

    table = numpy.maximum(table, 0)
    alike = grouped((table[row].tobytes(), glyph) for glyph, row in rows.items())
    kinds = table[[rows[glyphs[0]] for glyphs in alike.values()]]
    rest = tuple(name for glyph, name in texts.items() if glyph not in columns)
    beside = grouped((kinds[:, place].tobytes(), (place, glyph)) for place, glyph in enumerate((*seconds, None)))

    def group(names: tuple[str, ...], /) -> Group:
        return names[0] if len(names) == 1 else names

    records = tuple(changes)
    moved = {
        (group(tuple(texts[glyph] for glyph in glyphs)), group(names)): records[place]
        for row, glyphs in enumerate(alike.values())
        for held in beside.values()
        if (place := int(kinds[row, held[0][0]])) and (names := tuple(*(rest if glyph is None else (texts[glyph],)) for _, glyph in held))
    }
    return frozendict({pair: first for pair, (first, _) in moved.items()}), frozendict({pair: second for pair, (_, second) in moved.items() if second != still[1]})


def _placed(subs: Sequence[BaseTable], named: Mapping[str, GlyphName], /) -> Iterator[tuple[str, Anchor]]:
    """Names the anchors of glyphs: classes of marks of one side that agree on every point `top` or `bottom` for the marks a character names, any other by a name of its own, as every class for the marks no character names.

    Yields:
        A glyph with the point it meets the next letter at, or one a class of marks attaches at, in the order subtables take effect.
    """
    for sub in subs:
        match sub:
            case BaseTable(Coverage=Coverage(glyphs=letters), EntryExitRecord=joints):
                yield from (
                    (str(letter), Anchor(name=label, x=point.XCoordinate, y=point.YCoordinate))
                    for letter, joint in zip(letters, joints, strict=True)
                    for label, point in (("entry", joint.EntryAnchor), ("exit", joint.ExitAnchor))
                    if point
                )
            case _:
                pass
    coded, classes = {glyph: Side.of(name.codes[0]) for glyph, name in named.items() if name.codes}, tuple(_mark_classes(subs))
    sides = tuple(next((side for side, _ in Counter(coded[mark] for mark in held.marks if mark in coded).most_common(1)), None) for held in classes)

    def agreeing(side: Side, /) -> frozenset[int]:
        """Classes of a side that hold one point for each mark and letter, from the last to take effect, where no class that holds another sets one of those marks on one of those letters."""

        def joined(held: tuple[frozenset[int], _Attachment], place: int, /) -> tuple[frozenset[int], _Attachment]:
            places, whole = held
            one = classes[place]
            grown = _Attachment(marks=whole.marks | {mark: point for mark, point in one.marks.items() if mark in coded}, letters=whole.letters | one.letters)
            return held if one.differs(whole) or any(other.meets(grown) and other.differs(grown) for other in classes) else (places | {place}, grown)

        places, _ = reduce(joined, (place for place in reversed(range(len(classes))) if sides[place] is side), (frozenset[int](), _Attachment()))
        return places

    shared = {place: side for side in Side for place in agreeing(side)}
    for place, held in enumerate(classes):
        own = f"{SEAT_ANCHOR}{place:04}{'' if (side := sides[place]) is None else side}"
        labels = {mark: shared.get(place, own) if mark in coded else own for mark in held.marks if mark in named}
        yield from ((mark, Anchor(name=f"{MARK_PREFIX}{label}", x=x, y=y)) for mark, label in labels.items() for x, y in (held.marks[mark],))
        yield from ((letter, Anchor(name=f"{label}{part}", x=x, y=y)) for (letter, part), (x, y) in held.letters.items() for label in dict.fromkeys(labels.values()))


def _enclosed(original: OpenTypeFont, codes: Iterable[int], /) -> Iterator[tuple[str, Anchor]]:
    """Measures where a font sets the digits it draws into the number sign before them, as rules in context attach those.

    Yields:
        A sign with the point of its first digit, or a digit with its own point and the one of the digit after it.
    """
    categories = {chr(code): unicodedata.category(chr(code)) for code in codes}
    digits = tuple(character for character, category in categories.items() if category == "Nd")
    for sign in (character for character, category in categories.items() if category == "Cf" and unicodedata.bidirectional(character) == "AN"):
        for digit, count in product(digits, range(1, 5)):
            head, *held = sorted(original.shaped(sign + digit * count).glyphs, key=lambda glyph: glyph.cluster)
            if len(held) == count and all(glyph.name in original.marks for glyph in held):
                yield head.name, Anchor(name="number", x=held[0].x - head.x, y=held[0].y - head.y)
                yield from ((glyph.name, Anchor(name=f"{MARK_PREFIX}number", x=0.0, y=0.0)) for glyph in held)
                yield from ((glyph.name, Anchor(name="number", x=after.x - glyph.x, y=after.y - glyph.y)) for glyph, after in pairwise(held))


def _mark_classes(subs: Iterable[BaseTable], /) -> Iterator[_Attachment]:
    """Classes of marks subtables attach."""
    for sub in subs:
        match sub:
            case BaseTable(MarkCoverage=Coverage(glyphs=marks), MarkArray=BaseTable(MarkRecord=records), BaseCoverage=Coverage(glyphs=letters), BaseArray=BaseTable(BaseRecord=rows)):
                held = tuple((letter, "", row.BaseAnchor) for letter, row in zip(letters, rows, strict=True))
            case BaseTable(MarkCoverage=Coverage(glyphs=marks), MarkArray=BaseTable(MarkRecord=records), LigatureCoverage=Coverage(glyphs=letters), LigatureArray=BaseTable(LigatureAttach=rows)):
                held = tuple(
                    (letter, f"{LIGA_SEPARATOR}{place}", component.LigatureAnchor) for letter, row in zip(letters, rows, strict=True) for place, component in enumerate(row.ComponentRecord, 1)
                )
            case BaseTable(Mark1Coverage=Coverage(glyphs=marks), Mark1Array=BaseTable(MarkRecord=records), Mark2Coverage=Coverage(glyphs=letters), Mark2Array=BaseTable(Mark2Record=rows)):
                held = tuple((letter, "", row.Mark2Anchor) for letter, row in zip(letters, rows, strict=True))
            case _:
                continue
        yield from (
            _Attachment(
                marks=frozendict({str(mark): (record.MarkAnchor.XCoordinate, record.MarkAnchor.YCoordinate) for mark, record in zip(marks, records, strict=True) if record.Class == klass}),
                letters=frozendict({(str(letter), part): (point.XCoordinate, point.YCoordinate) for letter, part, points in held if (point := points[klass])}),
            )
            for klass in sorted({record.Class for record in records})
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["imported"]
