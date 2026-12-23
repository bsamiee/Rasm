"""Lookup records layout rules return and the feature emitter writes."""

from typing import Annotated
lazy from collections.abc import Iterator, Sequence

import msgspec
lazy from fontTools.ttLib.tables.otBase import BaseTable, BaseTTXConverter

# --- [TYPES] ----------------------------------------------------------------------------

type Tag = Annotated[str, msgspec.Meta(min_length=4, max_length=4, pattern=r"\A[!-~]+ *\Z")]


class Adjustment(msgspec.Struct, frozen=True, kw_only=True):
    """GPOS value record in font units."""

    dx: int = 0
    dy: int = 0
    advance: int = 0
    vertical_advance: int = 0


class Chain[T](msgspec.Struct, frozen=True, kw_only=True):
    """Chaining context with each input glyph class paired with what it applies: the nested substitutions of a substitution context, or the adjustment of a positioning one."""

    backtrack: tuple[tuple[str, ...], ...] = ()
    input: tuple[tuple[tuple[str, ...], T], ...]
    lookahead: tuple[tuple[str, ...], ...] = ()


class _Lookup(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=str.lower):
    """Lookup shared by feature tags and their language systems, with native order and mark qualifiers."""

    features: frozendict[Tag, frozendict[tuple[Tag, Tag], bool]]
    order: int = 0
    flags: int = 0
    mark_attachment: frozenset[str] | None = None
    mark_filtering: frozenset[str] | None = None


class Single(_Lookup, frozen=True, kw_only=True):
    """GSUB single substitution, a variant feature tag (`ss01`) making it an alternate set."""

    mapping: frozendict[str, str]


class Ligatures(_Lookup, frozen=True, kw_only=True):
    """Ordered GSUB ligature substitutions, first matching component sequence applied."""

    rules: tuple[tuple[tuple[str, ...], str], ...]


class Contextual(_Lookup, frozen=True, kw_only=True):
    """GSUB contextual and chaining contextual substitution, each input class with the single and ligature substitutions applied at it in order, a rule applying none an exception whose match no later rule takes."""

    rules: tuple[Chain[tuple[Single | Ligatures, ...]], ...]


class Positions(_Lookup, frozen=True, kw_only=True):
    """GPOS single adjustment per glyph."""

    values: frozendict[str, Adjustment]


class Pairs(_Lookup, frozen=True, kw_only=True):
    """Native GPOS pair placement and advance, retaining independent coordinates and lookup stages."""

    values: frozendict[tuple[str, str], Adjustment]


class Lifts(_Lookup, frozen=True, kw_only=True):
    """GPOS chaining contextual positioning, emitted in `mark` after generated attachment lookups."""

    rules: tuple[Chain[Adjustment | None], ...]


type Lookups = Single | Ligatures | Contextual | Positions | Pairs | Lifts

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

__all__ = ["Adjustment", "Chain", "Contextual", "Lifts", "Ligatures", "Lookups", "Pairs", "Positions", "Single", "Tag"]
