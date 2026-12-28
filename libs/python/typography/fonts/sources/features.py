"""Feature code of a source's lookups, written through ufo2ft's feature writer protocol beside the attachments it compiles from anchors."""

from functools import partial, reduce
from itertools import accumulate, islice, product, starmap
import math
from typing import ClassVar, override
lazy from collections import Counter
lazy from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
lazy import copy
lazy from io import StringIO

from fontTools.feaLib.builder import Builder
import msgspec
from ufo2ft.featureCompiler import FeatureCompiler
lazy from fontTools.feaLib import ast
lazy from fontTools.otlLib.builder import ChainContextPosBuilder, ChainContextSubstBuilder, ChainContextualRule
lazy from fontTools.ttLib.tables.otBase import BaseTable
lazy from fontTools.unicodedata import ot_tags_from_script, OTTags
lazy from ufo2ft.featureWriters import CursFeatureWriter, GdefFeatureWriter, MarkFeatureWriter
lazy from ufoLib2 import Font

lazy from rasm.fonts.sources.glyphs import Source
lazy from rasm.fonts.sources.lookups import Adjustment, ChainedAdjustment, ChainedSubstitution, Context, Lookup, Substitution, ValueRecord
lazy from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class FeatureWriter(msgspec.Struct, frozen=True, kw_only=True):
    """ufo2ft feature writer placing a source's positioning after the marks ufo2ft attaches to letters and before the ones it attaches to marks."""

    source: Source
    tableTag: ClassVar[str] = "GPOS"  # ruff: ignore[mixed-case-variable-in-class-scope]
    mode: ClassVar[str] = "append"

    @property
    def substitutions(self) -> str:
        """Language systems of encoded scripts and source associations, then source substitutions, available to native glyph classification before positioning is generated."""
        scripts = (OTTags.DEFAULT_SCRIPT, *sorted({*ot_tags_from_script(held) for held in self.source.scripts}))
        systems = dict.fromkeys((*((tag, "dflt") for tag in scripts), *sorted({*held for lookup in self.source.lookups for held in lookup.features.values()})))
        fea = ast.FeatureFile()
        fea.statements = [*starmap(ast.LanguageSystemStatement, systems), *_statements(self.source, (Substitution, ChainedSubstitution), systems, {})]
        return str(fea)

    def write(self, font: Font, feaFile: ast.FeatureFile, compiler: FeatureCompiler | None = None) -> bool:  # ruff: ignore[non-lowercase-parameter-name]
        """Constructs native attachments before custom positioning under the file's language systems, marks set on marks last, as a shaper can leave them where a mark moved later stood, then stores complete executable feature text on its UFO."""
        before = frozenset(feaFile.statements)
        CursFeatureWriter(mode=self.mode).write(font, feaFile, compiler=compiler)
        MarkFeatureWriter(mode=self.mode).write(font, feaFile, compiler=compiler)
        systems = [(held.script, held.language) for held in feaFile.statements if isinstance(held, ast.LanguageSystemStatement)] or [(OTTags.DEFAULT_SCRIPT, "dflt")]
        inherited = {
            block.name: [held if isinstance(held, ast.LookupReferenceStatement) else ast.LookupReferenceStatement(held) for held in block.statements]
            for block in feaFile.statements
            if isinstance(block, ast.FeatureBlock) and block not in before
        }
        positioning = tuple(_statements(self.source, (Adjustment, ChainedAdjustment), systems, inherited))
        combined = {block.name for block in positioning if isinstance(block, ast.FeatureBlock)}
        stacks = tuple(block for block in feaFile.statements if isinstance(block, ast.FeatureBlock) and block not in before and block.name == "mkmk")

        def attached(blocks: Iterable[ast.Statement], /) -> Iterator[ast.Statement]:
            """Attachments ufo2ft wrote, the lookups alone of a feature declared again beside the source's own."""
            return (
                *((held for held in block.statements if isinstance(held, ast.LookupBlock)) if isinstance(block, ast.FeatureBlock) and block not in before and block.name in combined else (block,))
                for block in blocks
            )

        feaFile.statements = [
            *attached(block for block in feaFile.statements if block not in stacks),
            *(block for block in positioning if isinstance(block, ast.LookupBlock)),
            *attached(stacks),
            *(block for block in positioning if not isinstance(block, ast.LookupBlock)),
        ]
        classified = GdefFeatureWriter().write(font, feaFile, compiler=compiler)
        font.features.text = feaFile.asFea()
        return classified or len(feaFile.statements) > len(before)


class LayoutCompiler(FeatureCompiler):
    """ufo2ft's feature compiler over a builder that keeps every contextual rule of a crowded table in reach."""

    @override
    def buildTables(self) -> None:
        _LayoutBuilder(self.ttFont, StringIO(self.features)).build()


class _LayoutBuilder(Builder):
    """fontTools' feature builder, whose contextual rules share subtables where one for each would lie past the 16 bits a layout table reaches."""

    @override
    def buildLookups_(self, tag: str) -> list[BaseTable]:
        """Counts ten bytes for each lookup and subtable and leaves 4 KB to the lookups without rules in context. Rules past that share subtables by their classes, or by the parts of those where they are still too many, as rules whose own classes overlap take one each."""
        lookups = [lookup for lookup in self.lookups_ if lookup.table == tag]
        contextual = [lookup for lookup in lookups if isinstance(lookup, ChainContextSubstBuilder | ChainContextPosBuilder)]

        def crowded(subtables: int, /) -> bool:
            return 10 * (2 * len(lookups) - len(contextual) + subtables) > 0xF000

        if crowded(sum(not rule.is_subtable_break for lookup in contextual for rule in lookup.rules)):
            shared = crowded(sum(1 if ruleset.format2ClassDefs() else len(ruleset.rules) for lookup in contextual for ruleset in lookup.rulesets()))
            for lookup in contextual:
                vars(lookup)["getCompiledSize_"] = partial(_fewest, lookup.getCompiledSize_)
                if shared:
                    groups = tuple(_shared(tuple(rule for rule in lookup.rules if not rule.is_subtable_break), 32))
                    lookup.rules.clear()
                    for group in groups:
                        lookup.rules.extend(group)
                        lookup.add_subtable_break(lookup.location)
        return list(super().buildLookups_(tag))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _fewest(size: Callable[[list[BaseTable]], int], held: list[BaseTable], /) -> tuple[int, int]:
    """Measure fontTools picks the least form of a contextual lookup by: its subtables, then its bytes, which more than one subtable never compete by."""
    return len(held), size(held) if len(held) == 1 else 0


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
    """Largest sets of glyphs that no class divides."""
    members = grouped((glyph, place) for place, held in enumerate(dict.fromkeys(classes)) for glyph in sorted(held))
    return tuple(map(frozenset, grouped((places, glyph) for glyph, places in members.items()).values()))


def _blocks(name: str, lookup: Lookup, /) -> tuple[ast.LookupBlock, ...]:
    """Returns a lookup's block under its own flags, a chaining lookup's nested lookups first and its chaining block last."""
    nested: tuple[ast.LookupBlock, ...] = ()
    statements: Iterable[ast.Statement]
    match lookup:
        case Substitution(rules=rules, alternates=alternates):
            statements = tuple(*_substituted(parts, targets, alternates=alternates, first=not position) for position, (parts, targets) in enumerate(rules.items()))
        case Adjustment(rules=rules, following=following):
            named, classes = _classed(name, (part for parts in rules for part in parts if not isinstance(part, str)))
            held = {parts: tuple(ast.GlyphName(part) if isinstance(part, str) else classes[part] for part in parts) for parts in rules}
            statements = (
                *named,
                *(
                    ast.PairPosStatement(first, _value(change), after[0], _value(following[parts]) if parts in following else None)
                    if after
                    else ast.SinglePosStatement([(first, _value(change))], [], [], forceChain=False)
                    for parts, change in rules.items()
                    for first, *after in (held[parts],)
                ),
            )
        case ChainedSubstitution(rules=rules):
            nested, statements = _chained(name, rules, ast.ChainContextSubstStatement, ast.IgnoreSubstStatement)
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
            nested, statements = _chained(name, lifted, ast.ChainContextPosStatement, ast.IgnorePosStatement)
    marks = (None if held is None else ast.GlyphClass(sorted(held)) for held in (lookup.mark_attachment, lookup.mark_filtering))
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
            return (*(() if first else (ast.SubtableStatement(),)), ast.LigatureSubstStatement([], list(map(ast.GlyphName, parts)), [], ast.GlyphName(targets[0]), forceChain=False))


def _value(adjustment: ValueRecord, /) -> ast.ValueRecord:
    return ast.ValueRecord(xPlacement=adjustment.x_placement, yPlacement=adjustment.y_placement, xAdvance=adjustment.x_advance, yAdvance=adjustment.y_advance or None)


def _classed(name: str, groups: Iterable[tuple[str, ...]], /) -> tuple[tuple[ast.GlyphClassDefinition, ...], Mapping[tuple[str, ...], ast.GlyphClass | ast.GlyphClassName]]:
    """Returns the definitions of the classes of several glyphs a lookup repeats, and what each class is written as."""
    counted = Counter(groups)
    shared = {
        glyphs: ast.GlyphClassDefinition(f"{name}_{index}", ast.GlyphClass(list(glyphs))) for index, glyphs in enumerate(glyphs for glyphs, count in counted.items() if count > 1 and len(glyphs) > 1)
    }
    return tuple(shared.values()), {glyphs: ast.GlyphClassName(shared[glyphs]) if glyphs in shared else ast.GlyphClass(list(glyphs)) for glyphs in counted}


def _chained[L: (Substitution, Adjustment)](
    name: str,
    rules: tuple[Context[tuple[L | ChainedSubstitution, ...]], ...],
    statement: type[ast.ChainContextSubstStatement | ast.ChainContextPosStatement],
    ignore: type[ast.IgnoreSubstStatement | ast.IgnorePosStatement],
    /,
) -> tuple[tuple[ast.LookupBlock, ...], tuple[ast.Statement, ...]]:
    """Returns the nested lookups the rules apply, changes of single glyphs sharing as few as they can, then the chaining statements, each repeated class named once, a rule applying none an exception."""
    uses = tuple((glyphs, held, applied) for rule in rules for glyphs, held in rule.input for applied in held)
    alone = dict.fromkeys(applied for glyphs, held, applied in uses if len(held) > 1 or isinstance(applied, ChainedSubstitution) or not applied.rules.keys() >= {(glyph,) for glyph in glyphs})
    changes = dict.fromkeys(applied for _, _, applied in uses if not isinstance(applied, ChainedSubstitution) and applied not in alone)
    packed: tuple[L, ...] = reduce(_packed, changes, ())
    blocks = tuple(_blocks(f"{name}_{index}", lookup) for index, lookup in enumerate((*packed, *alone)))
    placed = dict(zip(alone, blocks[len(packed) :], strict=True)) | {applied: next(held for held, slot in zip(blocks, packed) if _packed((slot,), applied) == (slot,)) for applied in changes}
    named, classes = _classed(name, (glyphs for rule in rules for glyphs in (*rule.backtrack, *(glyphs for glyphs, _ in rule.input), *rule.lookahead)))
    return tuple(*held for held in blocks), (
        *named,
        *(
            *(
                *((ast.SubtableStatement(),) if splits else ()),
                statement(before, within, after, [[placed[applied][-1] for applied in held] or None for _, held in rule.input])
                if any(held for _, held in rule.input)
                else ignore([(before, within, after)]),
            )
            for splits, rule in zip(_splits(rules), rules, strict=True)
            for before, within, after in (([classes[held] for held in rule.backtrack], [classes[held] for held, _ in rule.input], [classes[held] for held in rule.lookahead]),)
        ),
    )


def _packed[L: (Substitution, Adjustment)](slots: tuple[L, ...], applied: L, /) -> tuple[L, ...]:
    """Adds a change to the first lookup that differs from it in its rules alone and agrees on its glyphs, or as a lookup of its own."""
    blank = msgspec.structs.replace(applied, rules=frozendict())
    at = next(
        (
            index
            for index, held in enumerate(slots)
            if msgspec.structs.replace(held, rules=frozendict()) == blank and all(glyphs not in held.rules or (glyphs, change) in held.rules.items() for glyphs, change in applied.rules.items())
        ),
        len(slots),
    )
    return (*slots[:at], msgspec.structs.replace(slots[at], rules=slots[at].rules | applied.rules) if at < len(slots) else applied, *slots[at + 1 :])


def _splits[A](rules: Iterable[Context[A]], /) -> Iterator[bool]:
    """Yields whether each rule splits a glyph class of the subtable before it and so opens another, as rules naming equal or disjoint classes alone compile to one subtable matching by class."""

    def extended(state: tuple[bool, frozendict[tuple[int, str], tuple[str, ...]]], rule: Context[A], /) -> tuple[bool, frozendict[tuple[int, str], tuple[str, ...]]]:
        _, held = state
        named = frozendict({
            (column, glyph): members for column, classes in enumerate((rule.backtrack, tuple(members for members, _ in rule.input), rule.lookahead)) for members in classes for glyph in members
        })
        splits = any(held.get(key, members) != members for key, members in named.items())
        return splits, named if splits else held | named

    return (splits for splits, _ in islice(accumulate(rules, extended, initial=(False, frozendict())), 1, None))


def _statements(source: Source, kinds: tuple[type[Lookup], ...], systems: Collection[tuple[str, str]], inherited: Mapping[str, Iterable[ast.LookupReferenceStatement]], /) -> Iterator[ast.Statement]:
    """Lookup definitions, then features by language system, one the original registers for `locl` alone or not at all taking those of its script's default system, else of `DFLT`, as a shaper that finds a system reads no other."""
    known = {system for lookup in source.lookups for tag, registered in lookup.features.items() if tag != "locl" for system in registered}
    entries = sorted(((index, lookup) for index, lookup in enumerate(source.lookups) if isinstance(lookup, kinds)), key=lambda entry: entry[1].order)
    blocks = [(lookup.features, _blocks(f"lookup{index}", lookup)) for index, lookup in entries]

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

    yield from (*held for _, held in blocks)
    yield from map(declared, dict.fromkeys(*features for features, _ in blocks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
