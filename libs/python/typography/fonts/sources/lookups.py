"""OpenType GSUB and GPOS lookups of a font source, by glyph name."""

from typing import Annotated
lazy from collections.abc import Iterator, Sequence

import msgspec
lazy from fontTools.ttLib.tables.otBase import BaseTable, BaseTTXConverter

# --- [TYPES] ----------------------------------------------------------------------------

type Tag = Annotated[str, msgspec.Meta(min_length=4, max_length=4, pattern=r"\A[!-~]+ *\Z")]


class ValueRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Change of one glyph's position in font units."""

    x_placement: int = 0
    y_placement: int = 0
    x_advance: int = 0
    y_advance: int = 0


class Context[T](msgspec.Struct, frozen=True, kw_only=True):
    """Chained context rule: the glyph classes before, at and after its position, each input class with what the rule applies there."""

    backtrack: tuple[tuple[str, ...], ...] = ()
    input: tuple[tuple[tuple[str, ...], T], ...]
    lookahead: tuple[tuple[str, ...], ...] = ()


class _Lookup(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower):
    """Lookup under its feature tags and, for each, the script and language systems registering it with whether they require it, none for every system. Lookups apply by ascending order."""

    features: frozendict[Tag, frozendict[tuple[Tag, Tag], bool]]
    order: int = 0
    flags: int = 0
    mark_attachment: frozenset[str] | None = None
    mark_filtering: frozenset[str] | None = None


class SingleSubstitution(_Lookup, frozen=True, kw_only=True):
    """GSUB replacement of single glyphs."""

    mapping: frozendict[str, str]


class LigatureSubstitution(_Lookup, frozen=True, kw_only=True):
    """GSUB replacement of glyph sequences by ligatures, the first matching sequence applied."""

    rules: tuple[tuple[tuple[str, ...], str], ...]


class ChainedSubstitution(_Lookup, frozen=True, kw_only=True):
    """GSUB replacement in context, each input class with the substitutions applied at it in order, a rule applying none an exception whose match no later rule takes."""

    rules: tuple[Context[tuple[SingleSubstitution | LigatureSubstitution, ...]], ...]


class SingleAdjustment(_Lookup, frozen=True, kw_only=True):
    """GPOS change of single glyphs."""

    values: frozendict[str, ValueRecord]


class PairAdjustment(_Lookup, frozen=True, kw_only=True):
    """GPOS change of the first glyph of each pair, as kerning takes."""

    values: frozendict[tuple[str, str], ValueRecord]


class ChainedAdjustment(_Lookup, frozen=True, kw_only=True):
    """GPOS change in context, applied after the mark attachment compiled from anchors."""

    rules: tuple[Context[ValueRecord | None], ...]


type Lookup = SingleSubstitution | LigatureSubstitution | ChainedSubstitution | SingleAdjustment | PairAdjustment | ChainedAdjustment

# --- [OPERATIONS] -----------------------------------------------------------------------


def native_layout(table: BaseTTXConverter | None, /) -> tuple[Sequence[BaseTable], Sequence[BaseTable], Sequence[BaseTable]]:
    """Returns the native script, feature, and lookup lists, including their OpenType 1.2 layout forms."""
    match table:
        case BaseTTXConverter(table=BaseTable(ScriptList=scripts, FeatureList=features, LookupList=lookups)):
            match table.table:
                case BaseTable(ScriptList2=large_scripts, FeatureList2=large_features, LookupList2=large_lookups):
                    selected = large_scripts or scripts, large_features or features, large_lookups or lookups
                case _:
                    selected = scripts, features, lookups
            scripts, features, lookups = selected
            return (scripts.ScriptRecord if scripts is not None else (), features.FeatureRecord if features is not None else (), lookups.Lookup if lookups is not None else ())
        case _:
            return (), (), ()


def subtables(lookup: BaseTable, /) -> Iterator[BaseTable]:
    """Unwraps native extension subtables without changing their priority."""
    return (getattr(entry.value, "ExtSubTable", None) or entry.value for entry in lookup.iterSubTables())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChainedAdjustment", "ChainedSubstitution", "Context", "LigatureSubstitution", "PairAdjustment", "SingleAdjustment", "SingleSubstitution", "ValueRecord"]
