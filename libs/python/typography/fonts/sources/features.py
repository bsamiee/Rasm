"""Feature code of a source's lookups, written through ufo2ft's feature writer protocol beside the attachments it compiles from anchors."""

from functools import cached_property, partial, reduce
from itertools import accumulate, groupby, islice, product, starmap
import math
from typing import ClassVar, override
lazy from collections import Counter
lazy from collections.abc import Collection, Container, Iterable, Iterator, Mapping
lazy import copy
lazy from io import StringIO

from fontTools.feaLib.builder import Builder
from fontTools.otlLib.builder import ChainContextualRuleset
import msgspec
from ufo2ft.featureCompiler import FeatureCompiler
lazy from fontTools.feaLib import ast
lazy from fontTools.feaLib.parser import Parser
lazy from fontTools.otlLib.builder import ChainContextPosBuilder, ChainContextSubstBuilder, ChainContextualRule, ClassDefBuilder
lazy from fontTools.ttLib.tables.otBase import BaseTable
lazy from fontTools.unicodedata import ot_tags_from_script, OTTags
lazy from ufo2ft.featureWriters import CursFeatureWriter, GdefFeatureWriter, MarkFeatureWriter
lazy from ufo2ft.util import compileGSUB
lazy from ufoLib2 import Font

lazy from rasm.fonts.sources.glyphs import Source
lazy from rasm.fonts.sources.lookups import Adjustment, ChainedAdjustment, ChainedSubstitution, Context, Lookup, Substitution, ValueRecord
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class FeatureWriter(msgspec.Struct, frozen=True, kw_only=True):
    """ufo2ft feature writer placing the positioning of a source that spaces glyphs before the marks ufo2ft attaches to letters, and the rest after them and before the ones it attaches to marks."""

    source: Source
    tableTag: ClassVar[str] = "GPOS"  # ruff: ignore[mixed-case-variable-in-class-scope]
    mode: ClassVar[str] = "append"

    @property
    def _substitutions(self) -> tuple[ast.Statement, ...]:
        """Language systems of encoded scripts and source associations, then source substitutions, available to native glyph classification before positioning is generated."""
        scripts = (OTTags.DEFAULT_SCRIPT, *sorted({*ot_tags_from_script(held) for held in self.source.scripts}))
        systems = tuple(dict.fromkeys((*((tag, "dflt") for tag in scripts), *sorted({*held for lookup in self.source.lookups for held in lookup.features.values()}))))
        return *starmap(ast.LanguageSystemStatement, systems), *_statements(self.source, (Substitution, ChainedSubstitution), systems, {})

    @property
    def _reach(self) -> ast.FeatureFile:
        """Every glyph a substitution can turn each into, without the contexts, which is all ufo2ft's writers read from a compiled table."""
        rules = tuple(
            *held.rules.items()
            for lookup in self.source.lookups
            for held in ((lookup,) if isinstance(lookup, Substitution) else lookup.substitutions if isinstance(lookup, ChainedSubstitution) else ())
        )
        single = grouped((parts, target) for parts, targets in rules if len(parts) == 1 for target in targets)
        reached = tuple(
            Substitution(features=frozendict(ccmp=frozendict()), rules=frozendict(held), alternates=alternates)
            for held, alternates in (({parts: tuple(dict.fromkeys(targets)) for parts, targets in single.items()}, True), ({parts: targets for parts, targets in rules if len(parts) > 1}, False))
            if held
        )
        fea = ast.FeatureFile()
        fea.statements = list(_statements(copy.replace(self.source, lookups=reached), (Substitution,), [(OTTags.DEFAULT_SCRIPT, "dflt")], {}))
        return fea

    def write(self, font: Font, feaFile: ast.FeatureFile, compiler: FeatureCompiler | None = None) -> bool:  # ruff: ignore[non-lowercase-parameter-name]
        """States the source's substitutions, constructs native attachments under their language systems, and stores complete executable feature text on its UFO.

        Positioning that spaces glyphs comes before them, as CoreText leaves a mark where its letter's advance ended before a later lookup changed it. Positioning that moves glyphs comes after them, and marks set on marks last, as a shaper can leave them where a mark moved later stood.

        Returns:
            Whether the file states anything it did not before.
        """
        if compiler is not None:
            vars(compiler)["_gsub"] = compileGSUB(self._reach, compiler.ttFont.getGlyphOrder())
        given = len(feaFile.statements)
        feaFile.statements = [*self._substitutions, *feaFile.statements]
        before = frozenset(feaFile.statements)
        CursFeatureWriter(mode=self.mode).write(font, feaFile, compiler=compiler)
        MarkFeatureWriter(mode=self.mode).write(font, feaFile, compiler=compiler)
        feaFile.statements = _read_back(font, feaFile.statements, before)
        systems = [(held.script, held.language) for held in feaFile.statements if isinstance(held, ast.LanguageSystemStatement)] or [(OTTags.DEFAULT_SCRIPT, "dflt")]
        inherited = {
            block.name: [held if isinstance(held, ast.LookupReferenceStatement) else ast.LookupReferenceStatement(held) for held in block.statements]
            for block in feaFile.statements
            if isinstance(block, ast.FeatureBlock) and block not in before
        }
        positioning = tuple(_statements(self.source, (Adjustment, ChainedAdjustment), systems, inherited))
        spacing = {f"lookup{index}" for index, lookup in enumerate(self.source.lookups) if _spacing(lookup)}
        spaced, moved = (tuple(block for block in positioning if isinstance(block, ast.LookupBlock) and (block.name.partition("_")[0] in spacing) is held) for held in (True, False))
        combined = {block.name for block in positioning if isinstance(block, ast.FeatureBlock)}
        stacks = tuple(block for block in feaFile.statements if isinstance(block, ast.FeatureBlock) and block not in before and block.name == "mkmk")

        def attached(blocks: Iterable[ast.Statement], /) -> Iterator[ast.Statement]:
            """Attachments ufo2ft wrote, the lookups alone of a feature declared again beside the source's own."""
            return (
                *((held for held in block.statements if isinstance(held, ast.LookupBlock)) if isinstance(block, ast.FeatureBlock) and block not in before and block.name in combined else (block,))
                for block in blocks
            )

        feaFile.statements = [
            *(block for block in feaFile.statements if block in before),
            *spaced,
            *attached(block for block in feaFile.statements if block not in before and block not in stacks),
            *moved,
            *attached(stacks),
            *(block for block in positioning if not isinstance(block, ast.LookupBlock)),
        ]
        placed = frozenset(feaFile.statements)
        classified = GdefFeatureWriter().write(font, feaFile, compiler=compiler)
        feaFile.statements = _read_back(font, feaFile.statements, placed)
        font.features.text = feaFile.asFea()
        return classified or len(feaFile.statements) > given


class LayoutCompiler(FeatureCompiler):
    """ufo2ft's feature compiler over a builder that keeps every contextual rule of a crowded table in reach. The builder takes the statements of a source's writer as they are, as reading them back from text costs more than building them."""

    _stated: ast.FeatureFile | None = None

    @override
    def setupFeatures(self) -> None:
        match self.featureWriters:
            case [FeatureWriter() as writer]:
                self._stated = ast.FeatureFile()
                writer.write(self.ufo, self._stated, compiler=self)
                self.features = self.ufo.features.text
            case _:
                super().setupFeatures()

    @override
    def buildTables(self) -> None:
        text = StringIO(self.features)
        if not self.featureWriters:
            vars(text)["name"] = self.ufo.path
        builder = _LayoutBuilder(self.ttFont, text)
        builder.parseTree = self._stated
        builder.build()


class _Ruleset(ChainContextualRuleset):
    """Rules of one subtable, whose classes are each read once however many rules name them."""

    @override
    def _classBuilderForContext(self, context: Iterable[Iterable[Iterable[str]]]) -> object:
        classes = dict.fromkeys(tuple(held) for classes in context for held in classes)
        return super()._classBuilderForContext([classes])

    @property
    def classes(self) -> tuple[ClassDefBuilder, ...]:
        """Classes before, at and after the glyphs the rules match, none where some of them overlap."""
        held = self.format2ClassDefs()
        return () if held is None else tuple(held)


class _LayoutBuilder(Builder):
    """fontTools' feature builder, whose contextual rules take the class table their glyphs allow, and share one where a table for each would lie past the 16 bits a layout table reaches."""

    @cached_property
    def _classes(self) -> dict[tuple[str, ...], tuple[str, ...]]:
        return {}

    @override
    def _add_contextual_rule(self, chain: object, prefix: Iterable[Iterable[str]], glyphs: Iterable[Iterable[str]], suffix: Iterable[Iterable[str]], lookups: object) -> None:
        """Holds one copy of each class of glyphs, which every rule spells out anew."""
        columns = ([self._classes.setdefault(held, held) for held in map(tuple, classes)] for classes in (prefix, glyphs, suffix))
        super()._add_contextual_rule(chain, *columns, lookups)

    @override
    def buildLookups_(self, tag: str) -> list[BaseTable]:
        """Counts ten bytes for each lookup and subtable and leaves 4 KB to the lookups without rules in context. Rules past that share subtables by the parts of their classes, as rules whose own classes overlap take one each."""
        lookups = [lookup for lookup in self.lookups_ if lookup.table == tag]
        contextual = {lookup: tuple(tuple(ruleset.rules) for ruleset in lookup.rulesets()) for lookup in lookups if isinstance(lookup, ChainContextSubstBuilder | ChainContextPosBuilder)}
        classed = {lookup: tuple(bool(_ruleset(rules).classes) for rules in held) for lookup, held in contextual.items()}
        subtables = sum(1 if whole else len(rules) for lookup, held in contextual.items() for rules, whole in zip(held, classed[lookup], strict=True))
        crowded = 10 * (2 * len(lookups) - len(contextual) + subtables) > 0xF000
        for lookup, held in contextual.items():
            parts = groupby(zip(held, classed[lookup], strict=True), lambda entry: entry[1] and len(entry[0]) > 32)
            groups = (
                (*(rules if whole else _shared(tuple(*one for one in rules), 32) for whole, rules in ((whole, tuple(rules for rules, _ in entries)) for whole, entries in parts)),)
                if crowded
                else (held,)
            )
            vars(lookup)["build"] = partial(_built, lookup, tuple(*group for group in groups))
        return list(super().buildLookups_(tag))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _read_back(font: Font, statements: Iterable[ast.Statement], own: Container[ast.Statement], /) -> list[ast.Statement]:
    """Statements with those ufo2ft added read back from their text, as it spells their glyphs in a form fontTools prints and does not build. They follow the ones that stood before."""
    held = tuple(statements)
    added = ast.FeatureFile()
    added.statements = [statement for statement in held if statement not in own]
    return [*(statement for statement in held if statement in own), *Parser(StringIO(added.asFea()), font.keys()).parse().statements]


def _ruleset(rules: Iterable[ChainContextualRule], /) -> _Ruleset:
    held = _Ruleset()
    held.rules.extend(rules)
    return held


def _built(lookup: ChainContextSubstBuilder | ChainContextPosBuilder, groups: tuple[tuple[ChainContextualRule, ...], ...], /) -> object:
    """Lookup of groups of rules, each group matched by class in tables of 40 KB at most, or a rule at a time where its classes overlap."""
    chaining = lookup.subtable_type == "Pos" or any(rule.prefix or rule.suffix for rules in groups for rule in rules)

    def tables(rules: tuple[ChainContextualRule, ...], /) -> Iterator[object]:
        if len(rules) == 1 or not _ruleset(rules).classes:
            yield from (lookup.buildFormat3Subtable(rule, chaining) for rule in rules)
            return
        ends = accumulate(
            10 + 2 * (len(rule.prefix) + len(rule.glyphs) + len(rule.suffix)) + 4 * sum(len(held or ()) if isinstance(held, list | tuple) else held is not None for held in rule.lookups)
            for rule in rules
        )
        for part in grouped((end // 40000, rule) for end, rule in zip(ends, rules, strict=True)).values():
            held = _ruleset(part)
            yield lookup.buildFormat2Subtable(held, held.classes, chaining)

    return lookup.buildLookup_([table for rules in groups for table in tables(rules)])


def _shared(rules: tuple[ChainContextualRule, ...], most: int, /) -> Iterator[tuple[ChainContextualRule, ...]]:
    """Parts consecutive rules into groups one subtable matches by class, each class spelled by the parts it shares with the others of its group, as long as that makes no more rules of a group than asked. A rule alone keeps its classes."""
    if len(rules) == 1:
        yield rules
        return
    if len(rules) <= most:
        parts = tuple(_parts(frozenset(held) for rule in rules for held in rule[column]) for column in range(3))
        spelled = tuple(tuple(tuple(tuple(part for part in shares if part <= frozenset(held)) for held in classes) for shares, classes in zip(parts, rule[:3], strict=True)) for rule in rules)
        if sum(math.prod(len(choices) for classes in rule for choices in classes) for rule in spelled) <= most:
            yield tuple(rule._replace(prefix=prefix, glyphs=glyphs, suffix=suffix) for rule, held in zip(rules, spelled, strict=True) for prefix, glyphs, suffix in product(*starmap(product, held)))
            return
    half = len(rules) // 2
    yield from (*_shared(rules[:half], most), *_shared(rules[half:], most))


def _parts(classes: Iterable[frozenset[str]], /) -> tuple[frozenset[str], ...]:
    """Largest sets of glyphs that no class divides, by the places of the classes that hold each glyph, a bit for each."""
    places: dict[str, int] = {}
    for place, held in enumerate(dict.fromkeys(classes)):
        places.update({glyph: places.get(glyph, 0) | 1 << place for glyph in held})
    return tuple(map(frozenset, grouped((held, glyph) for glyph, held in sorted(places.items())).values()))


def _spacing(lookup: Lookup, /) -> bool:
    """Whether a lookup changes an advance."""
    match lookup:
        case Adjustment(rules=rules, following=following):
            changes: Iterable[ValueRecord | None] = (*rules.values(), *following.values())
        case ChainedAdjustment(rules=contexts):
            changes = (change for rule in contexts for _, change in rule.input)
        case _:
            changes = ()
    return any(change is not None and (change.x_advance or change.y_advance) for change in changes)


def _blocks(name: str, lookup: Lookup, written: Mapping[Lookup, ast.LookupBlock], classes: Mapping[tuple[str, ...], ast.GlyphClassDefinition], /) -> tuple[ast.LookupBlock, ...]:
    """Returns a lookup's block under its own flags, the changes a chaining lookup applies first and its chaining block last, apart from those written already. Classes with a definition go by its name."""
    nested: tuple[ast.LookupBlock, ...] = ()
    statements: Iterable[ast.Statement]
    match lookup:
        case Substitution(rules=rules, alternates=False) if all(len(parts) == len(targets) == 1 for parts, targets in rules.items()):
            statements = (
                (ast.SingleSubstStatement([ast.GlyphClass([glyph for (glyph,) in rules])], [ast.GlyphClass([target for (target,) in rules.values()])], [], [], forceChain=False),) if rules else ()
            )
        case Substitution(rules=rules, alternates=alternates):
            statements = tuple(*_substituted(parts, targets, alternates=alternates, first=not position) for position, (parts, targets) in enumerate(rules.items()))
        case Adjustment(rules=rules, following=following):
            groups = _classes(name, (part for parts in rules for part in parts if not isinstance(part, str)))
            held = {parts: tuple(ast.GlyphName(part) if isinstance(part, str) else _spelled(part, groups) for part in parts) for parts in rules}
            statements = (
                *groups.values(),
                *(
                    ast.PairPosStatement(first, _value(change), after[0], _value(following[parts]) if parts in following else None)
                    if after
                    else ast.SinglePosStatement([(first, _value(change))], [], [], forceChain=False)
                    for parts, change in rules.items()
                    for first, *after in (held[parts],)
                ),
            )
        case ChainedSubstitution(rules=rules):
            nested, statements = _chained(name, rules, ast.ChainContextSubstStatement, ast.IgnoreSubstStatement, written, classes)
        case ChainedAdjustment(rules=rules):
            still = Adjustment(features=frozendict(), flags=lookup.flags, mark_attachment=lookup.mark_attachment, mark_filtering=lookup.mark_filtering, rules=frozendict())
            lifted = tuple(
                Context[tuple[Adjustment | ChainedSubstitution, ...]](
                    backtrack=rule.backtrack,
                    input=tuple((glyphs, () if change is None else (copy.replace(still, rules=frozendict({(glyph,): change for glyph in glyphs})),)) for glyphs, change in rule.input),
                    lookahead=rule.lookahead,
                )
                for rule in rules
            )
            nested, statements = _chained(name, lifted, ast.ChainContextPosStatement, ast.IgnorePosStatement, written, classes)
    marks = (None if held is None else _spelled(tuple(sorted(held)), classes) for held in (lookup.mark_attachment, lookup.mark_filtering))
    block = ast.LookupBlock(name)
    block.statements = [ast.LookupFlagStatement(lookup.flags, *marks), *statements]
    return (*nested, block)


def _substituted(parts: tuple[str, ...], targets: tuple[str, ...], /, *, alternates: bool, first: bool) -> tuple[ast.Statement, ...]:
    """Statement of one substitution, each ligature after the first in a subtable of its own, as fontTools orders the ligatures of one subtable by length."""
    match parts, targets:
        case (glyph,), _ if alternates:
            return (ast.AlternateSubstStatement([], ast.GlyphName(glyph), [], ast.GlyphClass(list(targets))),)
        case (glyph,), (target,):
            return (ast.SingleSubstStatement([ast.GlyphName(glyph)], [ast.GlyphName(target)], [], [], forceChain=False),)
        case (glyph,), _:
            return (ast.MultipleSubstStatement([], ast.GlyphName(glyph), [], list(map(ast.GlyphName, targets))),)
        case _:
            return (*(() if first else (ast.SubtableStatement(),)), ast.LigatureSubstStatement([], list(map(ast.GlyphName, parts)), [], targets[0], forceChain=False))


def _value(adjustment: ValueRecord, /) -> ast.ValueRecord:
    return ast.ValueRecord(xPlacement=adjustment.x_placement, yPlacement=adjustment.y_placement, xAdvance=adjustment.x_advance, yAdvance=adjustment.y_advance or None)


def _classes(name: str, groups: Iterable[tuple[str, ...]], /) -> Mapping[tuple[str, ...], ast.GlyphClassDefinition]:
    """Definitions of the classes of several glyphs named more than once."""
    return {glyphs: ast.GlyphClassDefinition(f"{name}_{index}", ast.GlyphClass(list(glyphs))) for index, (glyphs, count) in enumerate(Counter(groups).items()) if count > 1 and len(glyphs) > 1}


def _spelled(glyphs: tuple[str, ...], classes: Mapping[tuple[str, ...], ast.GlyphClassDefinition], /) -> ast.GlyphClass | ast.GlyphClassName:
    return ast.GlyphClassName(classes[glyphs]) if glyphs in classes else ast.GlyphClass(list(glyphs))


def _named[A](rules: Iterable[Context[A]], /) -> Iterator[tuple[str, ...]]:
    """Every class of glyphs some rules name."""
    return (glyphs for rule in rules for glyphs in (*rule.backtrack, *(glyphs for glyphs, _ in rule.input), *rule.lookahead))


def _applied[L: (Substitution, Adjustment)](rules: Iterable[Context[tuple[L | ChainedSubstitution, ...]]], /) -> tuple[L, ...]:
    """Changes some rules apply themselves."""
    return tuple(dict.fromkeys(applied for rule in rules for _, held in rule.input for applied in held if not isinstance(applied, ChainedSubstitution)))


def _alone[L: (Substitution, Adjustment)](rules: Iterable[Context[tuple[L | ChainedSubstitution, ...]]], /) -> tuple[L, ...]:
    """Changes some rules apply beside others or to some glyphs of a class alone, which no lookup of another change can hold."""
    uses = ((glyphs, held, applied) for rule in rules for glyphs, held in rule.input for applied in held if not isinstance(applied, ChainedSubstitution))
    return tuple(dict.fromkeys(applied for glyphs, held, applied in uses if len(held) > 1 or not applied.rules.keys() >= {(glyph,) for glyph in glyphs}))


def _chained[L: (Substitution, Adjustment)](
    name: str,
    rules: tuple[Context[tuple[L | ChainedSubstitution, ...]], ...],
    statement: type[ast.ChainContextSubstStatement | ast.ChainContextPosStatement],
    ignore: type[ast.IgnoreSubstStatement | ast.IgnorePosStatement],
    written: Mapping[Lookup, ast.LookupBlock],
    classes: Mapping[tuple[str, ...], ast.GlyphClassDefinition],
    /,
) -> tuple[tuple[ast.LookupBlock, ...], tuple[ast.Statement, ...]]:
    """Returns the nested lookups the rules apply and none has written, changes of single glyphs sharing as few as they can, then the chaining statements, a rule applying none an exception."""
    alone = tuple(applied for applied in _alone(rules) if applied not in written)
    shared = _packed(applied for applied in _applied(rules) if applied not in written and applied not in alone)
    blocks = tuple(_blocks(f"{name}_{index}", lookup, written, classes)[-1] for index, lookup in enumerate((*shared, *alone)))
    placed: dict[Lookup, ast.LookupBlock] = {
        **written,
        **dict(zip(alone, blocks[len(shared) :], strict=True)),
        **{applied: held for held, changes in zip(blocks, shared.values()) for applied in changes},
    }

    def stated(rule: Context[tuple[L | ChainedSubstitution, ...]], /) -> ast.Statement:
        before, within, after = ([_spelled(glyphs, classes) for glyphs in held] for held in (rule.backtrack, tuple(glyphs for glyphs, _ in rule.input), rule.lookahead))
        applied = [[placed[change] for change in held] or None for _, held in rule.input]
        return statement(before, within, after, applied) if any(applied) else ignore([(before, within, after)])

    return blocks, tuple(held for splits, rule in zip(_splits(rules), rules, strict=True) for held in (*((ast.SubtableStatement(),) if splits else ()), stated(rule)))


def _packed[L: (Substitution, Adjustment)](changes: Iterable[L], /) -> Mapping[L, tuple[L, ...]]:
    """Lookups that hold some changes, each with the ones it holds, a change in the first that differs from it in its rules alone and agrees on its glyphs."""

    def added(slots: tuple[tuple[L, tuple[L, ...]], ...], applied: L, /) -> tuple[tuple[L, tuple[L, ...]], ...]:
        at: int = next(
            (index for index, (held, _) in enumerate(slots) if all(glyphs not in held.rules or (glyphs, change) in held.rules.items() for glyphs, change in applied.rules.items())), len(slots)
        )
        held, members = slots[at] if at < len(slots) else (applied, ())
        return (*slots[:at], (msgspec.structs.replace(held, rules=held.rules | applied.rules), (*members, applied)), *slots[at + 1 :])

    start: tuple[tuple[L, tuple[L, ...]], ...] = ()
    kinds = grouped((msgspec.structs.replace(change, rules=frozendict()), change) for change in dict.fromkeys(changes))
    return dict(tuple(*reduce(added, held, start) for held in kinds.values()))


def _splits[A](rules: Iterable[Context[A]], /) -> Iterator[bool]:
    """Yields whether each rule splits a glyph class of the subtable before it and so opens another, as rules naming equal or disjoint classes alone compile to one subtable matching by class."""

    def extended(
        state: tuple[bool, frozenset[tuple[int, tuple[str, ...]]], frozenset[tuple[int, str]]], rule: Context[A], /
    ) -> tuple[bool, frozenset[tuple[int, tuple[str, ...]]], frozenset[tuple[int, str]]]:
        _, classes, glyphs = state
        named = {(column, members) for column, held in enumerate((rule.backtrack, tuple(members for members, _ in rule.input), rule.lookahead)) for members in held}
        fresh = named - classes
        added = {(column, glyph) for column, members in fresh for glyph in members}
        if glyphs.isdisjoint(added):
            return False, classes | fresh, glyphs | added
        return True, frozenset(named), frozenset((column, glyph) for column, members in named for glyph in members)

    return (splits for splits, _, _ in islice(accumulate(rules, extended, initial=(False, frozenset(), frozenset())), 1, None))


def _statements(source: Source, kinds: tuple[type[Lookup], ...], systems: Collection[tuple[str, str]], inherited: Mapping[str, Iterable[ast.LookupReferenceStatement]], /) -> Iterator[ast.Statement]:
    """Lookup definitions, then features by language system, one the original registers for `locl` alone or not at all taking those of its script's default system, else of `DFLT`, as a shaper that finds a system reads no other."""
    known = {system for lookup in source.lookups for tag, registered in lookup.features.items() if tag != "locl" for system in registered}
    entries = sorted(((index, lookup) for index, lookup in enumerate(source.lookups) if isinstance(lookup, kinds)), key=lambda entry: entry[1].order)
    chained = dict.fromkeys(held for _, lookup in entries if isinstance(lookup, ChainedSubstitution) for held in (*lookup.contextual, lookup))
    applied = dict.fromkeys(change for lookup in chained for change in _alone(lookup.rules))
    shared = _packed(change for lookup in chained for change in _applied(lookup.rules) if change not in applied)
    contextual = dict.fromkeys(nested for lookup in chained for nested in lookup.contextual)
    marks = (tuple(sorted(held)) for lookup in (*chained, *applied, *(lookup for _, lookup in entries)) for held in (lookup.mark_attachment, lookup.mark_filtering) if held is not None)
    classes = _classes(kinds[0].__name__, (*(glyphs for lookup in chained for glyphs in _named(lookup.rules)), *marks))
    written: dict[Lookup, ast.LookupBlock] = {}
    parts: list[ast.LookupBlock] = []
    for index, nested in enumerate((*applied, *shared, *contextual)):
        held = _blocks(f"nested{index}", nested, written, classes)
        parts.extend(held)
        written |= dict.fromkeys(shared.get(nested, (nested,)), held[-1])
    blocks = [(lookup.features, _blocks(f"lookup{index}", lookup, written, classes)) for index, lookup in entries]

    def declared(feature: str, /) -> ast.FeatureBlock:
        block = ast.FeatureBlock(feature)
        members = [(features[feature], held[-1]) for features, held in blocks if feature in features]
        attachments = tuple(inherited.get(feature, ()))
        block.statements = [
            *(
                ast.ScriptStatement(script),
                ast.LanguageStatement(language, include_default=False, required=any(registered.get(system, False) for registered, _ in active for system in reached)),
                *attachments,
                *(ast.LookupReferenceStatement(held) for _, held in active),
            )
            for script, language in systems
            for reached in ({(script, language), next((system for system in ((script, language), (script, "dflt")) if system in known), (OTTags.DEFAULT_SCRIPT, "dflt"))},)
            if (active := [(registered, held) for registered, held in members if not registered or not reached.isdisjoint(registered)]) or attachments
        ]
        return block

    yield from (*classes.values(), *parts, *(*held for _, held in blocks))
    yield from map(declared, dict.fromkeys(*features for features, _ in blocks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
