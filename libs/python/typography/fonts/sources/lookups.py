"""OpenType GSUB and GPOS lookups of a font source, by glyph name."""

from typing import Annotated
lazy from collections.abc import Container, Iterator, Mapping, Sequence

import msgspec
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.ttLib.tables.otBase import BaseTable, BaseTTXConverter

# --- [TYPES] ----------------------------------------------------------------------------

type Tag = Annotated[str, msgspec.Meta(min_length=4, max_length=4, pattern=r"\A[!-~]+ *\Z")]
type Group = str | tuple[str, ...]
type Applied = tuple[Substitution | ChainedSubstitution, ...]


class ValueRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Change of one glyph's position in font units."""

    x_placement: int = 0
    y_placement: int = 0
    x_advance: int = 0
    y_advance: int = 0

    def scaled(self, across: float, up: float, /) -> ValueRecord:
        """Returns the change in the units of a glyph scaled by a factor each way."""
        return ValueRecord(
            x_placement=otRound(self.x_placement * across), y_placement=otRound(self.y_placement * up), x_advance=otRound(self.x_advance * across), y_advance=otRound(self.y_advance * up)
        )


class Context[T](msgspec.Struct, frozen=True, kw_only=True):
    """Chained context rule: the glyph classes before, at and after its position, each input class with what the rule applies there."""

    backtrack: tuple[tuple[str, ...], ...] = ()
    input: tuple[tuple[tuple[str, ...], T], ...]
    lookahead: tuple[tuple[str, ...], ...] = ()


class _Lookup(msgspec.Struct, frozen=True, kw_only=True, cache_hash=True, tag_field="kind", tag=str.lower):
    """Lookup under its feature tags and, for each, the script and language systems registering it with whether they require it, none for every system. Lookups apply by ascending order."""

    features: frozendict[Tag, frozendict[tuple[Tag, Tag], bool]]
    order: int = 0
    flags: int = 0
    mark_attachment: frozenset[str] | None = None
    mark_filtering: frozenset[str] | None = None


class Substitution(_Lookup, frozen=True, kw_only=True):
    """GSUB replacement of glyph sequences, the first matching one applied: a glyph by one or several others, or several glyphs by a ligature. With `alternates`, a glyph's replacements are the ones a reader picks from."""

    rules: frozendict[tuple[str, ...], tuple[str, ...]]
    alternates: bool = False


class ChainedSubstitution(_Lookup, frozen=True, kw_only=True):
    """GSUB replacement in context, each input class with the substitutions applied at it in order, contextual ones among them, a rule applying none an exception whose match no later rule takes."""

    rules: tuple[Context[Applied], ...]

    @property
    def contextual(self) -> tuple[ChainedSubstitution, ...]:
        """Contextual substitutions the rules apply, each once and after the ones it applies itself."""
        nested = dict.fromkeys(applied for rule in self.rules for _, held in rule.input for applied in held if isinstance(applied, ChainedSubstitution))
        return tuple(dict.fromkeys(*(*held.contextual, held) for held in nested))

    @property
    def substitutions(self) -> tuple[Substitution, ...]:
        """Substitutions the rules apply, those of the contextual ones they nest included, each once."""
        return tuple(dict.fromkeys(applied for held in (*self.contextual, self) for rule in held.rules for _, applies in rule.input for applied in applies if isinstance(applied, Substitution)))


class Adjustment(_Lookup, frozen=True, kw_only=True):
    """GPOS change of a glyph, or of the first glyph of a pair as kerning takes it, by the glyph's name or for a group of glyphs, a pair of two names before one with a group. Groups on one side of a pair are equal or share no glyph.

    Attributes:
        rules: Change of the glyph or of the first of the pair.
        following: Change of the second glyph of the pairs that move it too.
    """

    rules: frozendict[tuple[Group, ...], ValueRecord]
    following: frozendict[tuple[Group, ...], ValueRecord] = frozendict()

    def without(self, names: Container[str], /) -> Adjustment:
        """Returns the changes of the glyphs and pairs that hold none of some glyphs."""

        def left(group: Group, /) -> Group | None:
            """Glyphs of a group apart from the names, `None` where none is left."""
            if isinstance(group, str):
                return None if group in names else group
            return tuple(name for name in group if name not in names) or None

        def kept(rules: Mapping[tuple[Group, ...], ValueRecord], /) -> frozendict[tuple[Group, ...], ValueRecord]:
            rows = ((tuple(held for group in groups if (held := left(group)) is not None), len(groups), change) for groups, change in rules.items())
            return frozendict({groups: change for groups, count, change in rows if len(groups) == count})

        return msgspec.structs.replace(self, rules=kept(self.rules), following=kept(self.following))


class ChainedAdjustment(_Lookup, frozen=True, kw_only=True):
    """GPOS change in context, applied after the mark attachment compiled from anchors unless it changes an advance."""

    rules: tuple[Context[ValueRecord | None], ...]


type Lookup = Substitution | ChainedSubstitution | Adjustment | ChainedAdjustment

# --- [OPERATIONS] -----------------------------------------------------------------------


def members(group: Group, /) -> tuple[str, ...]:
    """Returns the glyphs of a group, a glyph's name a group of one."""
    return (group,) if isinstance(group, str) else group


def native_layout(table: BaseTTXConverter | None, /) -> tuple[Sequence[BaseTable], Sequence[BaseTable], Sequence[BaseTable]]:
    """Returns the native script, feature, and lookup lists, including their OpenType 1.2 layout forms."""
    match table:
        case BaseTTXConverter(table=BaseTable(ScriptList=scripts, FeatureList=features, LookupList=lookups)):
            match table.table:
                case BaseTable(ScriptList2=large_scripts, FeatureList2=large_features, LookupList2=large_lookups):
                    scripts, features, lookups = large_scripts or scripts, large_features or features, large_lookups or lookups
                case _:
                    pass
            return (scripts.ScriptRecord if scripts is not None else (), features.FeatureRecord if features is not None else (), lookups.Lookup if lookups is not None else ())
        case _:
            return (), (), ()


def subtables(lookup: BaseTable, /) -> Iterator[BaseTable]:
    """Unwraps native extension subtables without changing their priority."""
    return (getattr(entry.value, "ExtSubTable", None) or entry.value for entry in lookup.iterSubTables())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Adjustment", "Applied", "ChainedAdjustment", "ChainedSubstitution", "Context", "Group", "Substitution", "ValueRecord"]
