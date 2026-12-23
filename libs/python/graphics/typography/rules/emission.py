"""Feature text from ordered source lookups through native feature statements and compiler compression."""

from functools import reduce
from itertools import starmap
from typing import ClassVar
lazy from collections import Counter
lazy from collections.abc import Collection, Iterable, Iterator, Mapping
lazy import copy

import msgspec
lazy from expression.collections import Map
lazy from fontTools.feaLib import ast
lazy from fontTools.unicodedata import ot_tags_from_script, OTTags
lazy from ufo2ft.featureCompiler import FeatureCompiler
lazy from ufo2ft.featureWriters import CursFeatureWriter, GdefFeatureWriter, MarkFeatureWriter
lazy from ufoLib2 import Font

lazy from rasm.typography.faces.glyphs import Source
lazy from rasm.typography.faces.layout import Adjustment, Chain, Contextual, Lifts, Ligatures, Lookups, Pairs, Positions, Single

# --- [TYPES] ----------------------------------------------------------------------------


class FeatureWriter(msgspec.Struct, frozen=True, kw_only=True):
    """Native feature-writer conformance composing generated attachment handles with scoped source positioning."""

    source: Source
    tableTag: ClassVar[str] = "GPOS"  # ruff: ignore[mixed-case-variable-in-class-scope]
    mode: ClassVar[str] = "append"

    @property
    def substitutions(self) -> str:
        """Language systems of encoded scripts and source associations, then source substitutions, available to native glyph classification before positioning is generated."""
        scripts = (OTTags.DEFAULT_SCRIPT, *sorted({*ot_tags_from_script(held) for held in self.source.scripts}))
        systems = dict.fromkeys((*((tag, "dflt") for tag in scripts), *sorted({*held for lookup in self.source.lookups for held in lookup.features.values()})))
        fea = ast.FeatureFile()
        fea.statements = [*starmap(ast.LanguageSystemStatement, systems), *_statements(self.source, (Single, Ligatures, Contextual), systems, {})]
        return str(fea)

    def write(self, font: Font, feaFile: ast.FeatureFile, compiler: FeatureCompiler | None = None) -> bool:  # ruff: ignore[non-lowercase-parameter-name]
        """Constructs native attachments before custom positioning under the file's language systems, then stores complete executable feature text on its UFO."""
        before = frozenset(feaFile.statements)
        CursFeatureWriter(mode=self.mode).write(font, feaFile, compiler=compiler)
        MarkFeatureWriter(mode=self.mode).write(font, feaFile, compiler=compiler)
        systems = [(held.script, held.language) for held in feaFile.statements if isinstance(held, ast.LanguageSystemStatement)] or [(OTTags.DEFAULT_SCRIPT, "dflt")]
        inherited = {
            block.name: [held if isinstance(held, ast.LookupReferenceStatement) else ast.LookupReferenceStatement(held) for held in block.statements]
            for block in feaFile.statements
            if isinstance(block, ast.FeatureBlock) and block not in before
        }
        positioning = tuple(_statements(self.source, (Positions, Pairs, Lifts), systems, inherited))
        combined = {block.name for block in positioning if isinstance(block, ast.FeatureBlock)}
        feaFile.statements = [
            *(
                tuple(lookup for lookup in block.statements if isinstance(lookup, ast.LookupBlock))
                if isinstance(block, ast.FeatureBlock) and block not in before and block.name in combined
                else (block,)
            )
            for block in feaFile.statements
        ]
        feaFile.statements.extend(positioning)
        classified = GdefFeatureWriter().write(font, feaFile, compiler=compiler)
        font.features.text = feaFile.asFea()
        return classified or len(feaFile.statements) > len(before)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _blocks(name: str, lookup: Lookups, /) -> tuple[ast.LookupBlock, ...]:
    """Returns a lookup's block under its own flags, a chaining lookup's nested lookups first and its chaining block last."""
    nested: tuple[ast.LookupBlock, ...] = ()
    statements: Iterable[ast.Statement]
    match lookup:
        case Single(mapping=mapping):
            statements = (ast.SingleSubstStatement([ast.GlyphClass(list(mapping))], [ast.GlyphClass(list(mapping.values()))], [], [], forceChain=False),) if mapping else ()
        case Ligatures(rules=rules):
            targets = dict(reversed(rules))
            statements = (
                *(*((ast.SubtableStatement(),) if position else ()), ast.LigatureSubstStatement([], list(map(ast.GlyphName, parts)), [], ast.GlyphName(targets[parts]), forceChain=False))
                for position, parts in enumerate(dict.fromkeys(parts for parts, _ in rules))
            )
        case Positions(values=values):
            statements = (ast.SinglePosStatement([(ast.GlyphName(glyph), _value(adjustment))], [], [], forceChain=False) for glyph, adjustment in values.items())
        case Pairs(values=values):
            statements = (ast.PairPosStatement(ast.GlyphName(first), _value(adjustment), ast.GlyphName(second), None) for (first, second), adjustment in values.items())
        case Contextual(rules=rules):
            nested, statements = _chained(name, rules, ast.ChainContextSubstStatement, ast.IgnoreSubstStatement)
        case Lifts(rules=rules):
            still = Positions(features=frozendict(), flags=lookup.flags, mark_attachment=lookup.mark_attachment, mark_filtering=lookup.mark_filtering, values=frozendict())
            lifted = tuple(
                Chain[tuple[Positions, ...]](
                    backtrack=rule.backtrack,
                    input=tuple((glyphs, () if change is None else (copy.replace(still, values=frozendict.fromkeys(glyphs, change)),)) for glyphs, change in rule.input),
                    lookahead=rule.lookahead,
                )
                for rule in rules
            )
            nested, statements = _chained(name, lifted, ast.ChainContextPosStatement, ast.IgnorePosStatement)
    marks = (None if held is None else ast.GlyphClass(sorted(held)) for held in (lookup.mark_attachment, lookup.mark_filtering))
    block = ast.LookupBlock(name)
    block.statements = [ast.LookupFlagStatement(lookup.flags, *marks), *statements]
    return (*nested, block)


def _value(adjustment: Adjustment, /) -> ast.ValueRecord:
    return ast.ValueRecord(xPlacement=adjustment.dx, yPlacement=adjustment.dy, xAdvance=adjustment.advance, yAdvance=adjustment.vertical_advance or None)


def _chained[L: Single | Ligatures | Positions](
    name: str,
    rules: tuple[Chain[tuple[L, ...]], ...],
    statement: type[ast.ChainContextSubstStatement | ast.ChainContextPosStatement],
    ignore: type[ast.IgnoreSubstStatement | ast.IgnorePosStatement],
    /,
) -> tuple[tuple[ast.LookupBlock, ...], tuple[ast.Statement, ...]]:
    """Returns the nested lookups the rules apply, each single change packed into the first nested lookup of its kind and flags agreeing on its glyphs, then the chaining statements in subtables of 64 rules a 16-bit offset reaches, each repeated class named once, a rule applying none an exception."""

    def pack(state: tuple[Map[int, Single | Ligatures | Positions], Map[int, int]], entry: tuple[int, L], /) -> tuple[Map[int, Single | Ligatures | Positions], Map[int, int]]:
        slots, placed = state
        at, applied = entry

        def merge(held: Single | Ligatures | Positions, /) -> Single | Positions | None:
            """Returns one nested lookup holding the changes of two of the same kind and flags that disagree on no glyph, `None` for any other pair."""
            match (held.flags, held.mark_attachment, held.mark_filtering) == (applied.flags, applied.mark_attachment, applied.mark_filtering), held, applied:
                case True, Single(mapping=one), Single(mapping=two) if all(one.get(glyph, change) == change for glyph, change in two.items()):
                    return copy.replace(held, mapping=one | two)
                case True, Positions(values=one), Positions(values=two) if all(one.get(glyph, change) == change for glyph, change in two.items()):
                    return copy.replace(held, values=one | two)
                case _:
                    return None

        slot, merged = next(((index, combined) for index, held in slots.to_seq() if applied not in isolated and held not in isolated and (combined := merge(held)) is not None), (len(slots), applied))
        return slots.add(slot, merged), placed.add(at, slot)

    uses = tuple((glyphs, held, applied) for rule in rules for glyphs, held in rule.input for applied in held)
    lookups = tuple(dict.fromkeys(applied for _, _, applied in uses))
    isolated = frozenset(
        applied
        for glyphs, held, applied in uses
        if len(held) > 1
        or (isinstance(applied, Single) and not all(glyph in applied.mapping for glyph in glyphs))
        or (isinstance(applied, Positions) and not all(glyph in applied.values for glyph in glyphs))
    )
    slots, indexes = reduce(pack, enumerate(lookups), (Map[int, Single | Ligatures | Positions].empty(), Map[int, int].empty()))
    placed = {lookup: indexes[index] for index, lookup in enumerate(lookups)}
    nested = tuple(*_blocks(f"{name}_{index}", lookup) for index, lookup in slots.to_seq())
    counted = Counter(*(*rule.backtrack, *(glyphs for glyphs, _ in rule.input), *rule.lookahead) for rule in rules)
    shared = {
        glyphs: ast.GlyphClassDefinition(f"{name}_{index}", ast.GlyphClass(list(glyphs))) for index, glyphs in enumerate(glyphs for glyphs, count in counted.items() if count > 1 and len(glyphs) > 1)
    }
    classes = {glyphs: ast.GlyphClassName(shared[glyphs]) if glyphs in shared else ast.GlyphClass(list(glyphs)) for glyphs in counted}
    return nested, (
        *shared.values(),
        *(
            *(
                *((ast.SubtableStatement(),) if index and not index % 64 else ()),
                statement(before, within, after, [[nested[placed[applied]] for applied in held] or None for _, held in rule.input])
                if any(held for _, held in rule.input)
                else ignore([(before, within, after)]),
            )
            for index, rule in enumerate(rules)
            for before, within, after in (([classes[held] for held in rule.backtrack], [classes[held] for held, _ in rule.input], [classes[held] for held in rule.lookahead]),)
        ),
    )


def _statements(source: Source, kinds: tuple[type[Lookups], ...], systems: Collection[tuple[str, str]], inherited: Mapping[str, Iterable[ast.LookupReferenceStatement]], /) -> Iterator[ast.Statement]:
    """Native lookup definitions and exact feature/system references, including generated positioning dependencies."""
    entries = sorted(((index, lookup) for index, lookup in enumerate(source.lookups) if isinstance(lookup, kinds)), key=lambda entry: entry[1].order)
    blocks = [(lookup.features, _blocks(f"lookup{index}", lookup)) for index, lookup in entries]

    def declared(feature: str, /) -> ast.FeatureBlock:
        block = ast.FeatureBlock(feature)
        members = [(features[feature], held[-1]) for features, held in blocks if feature in features]
        attachments = tuple(inherited.get(feature, ()))
        block.statements = [
            *(
                ast.ScriptStatement(script),
                ast.LanguageStatement(language, include_default=False, required=any(registered.get((script, language), False) for registered, _ in active)),
                *attachments,
                *(ast.LookupReferenceStatement(held) for _, held in active),
            )
            for script, language in systems
            if (active := [(registered, held) for registered, held in members if not registered or (script, language) in registered]) or attachments
        ]
        return block

    yield from (*held for _, held in blocks)
    yield from map(declared, dict.fromkeys(*features for features, _ in blocks))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FeatureWriter"]
