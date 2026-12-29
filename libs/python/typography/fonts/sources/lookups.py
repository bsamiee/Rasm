"""OpenType GSUB and GPOS lookups of a font source, by glyph name."""

from functools import cache, reduce
from typing import Annotated
lazy from collections import Counter
lazy from collections.abc import Callable, Container, Iterable, Iterator, Mapping, Sequence
lazy import copy
lazy from itertools import combinations

import msgspec
lazy from fontTools.misc.roundTools import otRound
lazy from fontTools.ttLib.tables.otBase import BaseTable, BaseTTXConverter

lazy from rasm.records.iterables import grouped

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

    @property
    def classes(self) -> tuple[tuple[tuple[str, ...], ...], ...]:
        """Classes of the backtrack, input and lookahead in text order."""
        return self.backtrack, tuple(glyphs for glyphs, _ in self.input), self.lookahead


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
        case BaseTTXConverter(table=BaseTable(ScriptList=scripts, FeatureList=features, LookupList=lookups) as layout):
            match layout:
                case BaseTable(ScriptList2=large_scripts, FeatureList2=large_features, LookupList2=large_lookups):
                    scripts, features, lookups = large_scripts or scripts, large_features or features, large_lookups or lookups
            return (scripts.ScriptRecord if scripts is not None else (), features.FeatureRecord if features is not None else (), lookups.Lookup if lookups is not None else ())
        case _:
            return (), (), ()


def subtables(lookup: BaseTable, /) -> Iterator[BaseTable]:
    """Unwraps native extension subtables without changing their priority."""
    return (getattr(entry.value, "ExtSubTable", None) or entry.value for entry in lookup.iterSubTables())


def gathered(lookups: Iterable[Lookup], /, *, minimum_bytes: int = 256) -> tuple[Lookup, ...]:
    """Returns lookups that shape text as they did, with the changes many rules in context apply together gathered into one, so each of those rules names one where it named several. Each new lookup must save at least `minimum_bytes` bytes."""
    held = tuple(lookups)
    chained = tuple(dict.fromkeys(*(*lookup.contextual, lookup) for lookup in held if isinstance(lookup, ChainedSubstitution)))
    uses = Counter(applied for lookup in chained for rule in lookup.rules for _, applied in rule.input)
    depend = cache(_depend)
    parted = {applied: _parted(applied, depend) for applied in uses}
    counts = grouped((part, uses[applied]) for applied, parts in parted.items() for part in parts if not isinstance(part, ChainedSubstitution))
    joined = _joined({part: sum(held) for part, held in counts.items()}, minimum_bytes)
    done: dict[Lookup, ChainedSubstitution] = {}

    @cache
    def applies(applied: Applied, /) -> Applied:
        return tuple(*((done[part],) if isinstance(part, ChainedSubstitution) else joined[part]) for part in parted[applied])

    for lookup in chained:
        done[lookup] = copy.replace(lookup, rules=tuple(copy.replace(rule, input=tuple((glyphs, applies(applied)) for glyphs, applied in rule.input)) for rule in lookup.rules))
    return tuple(done.get(lookup, lookup) for lookup in held)


def _parted(applied: Applied, depend: Callable[[Substitution, Substitution], bool], /) -> tuple[tuple[Substitution, ...] | ChainedSubstitution, ...]:
    """Parts what a rule applies at a glyph into its changes in context and, between them, those that could happen at once and so in any order, each part after the ones its changes depend on."""

    def added(parts: tuple[tuple[Substitution, ...] | ChainedSubstitution, ...], change: Substitution | ChainedSubstitution, /) -> tuple[tuple[Substitution, ...] | ChainedSubstitution, ...]:
        if isinstance(change, ChainedSubstitution):
            return (*parts, change)
        at = max((place for place, part in enumerate(parts, 1) if isinstance(part, ChainedSubstitution) or any(depend(other, change) for other in part)), default=0)
        return (*parts[:at], (*(change for part in parts[at : at + 1] if not isinstance(part, ChainedSubstitution) for change in part), change), *parts[at + 1 :])

    start: tuple[tuple[Substitution, ...] | ChainedSubstitution, ...] = ()
    return reduce(added, applied, start)


def _depend(first: Substitution, second: Substitution, /) -> bool:
    """Whether the order of two changes of a glyph matters: one reads what the other sets, both read one glyph, or they are no plain changes of one glyph by another under the same flags."""
    one, two = first.rules, second.rules
    plain = not first.alternates and copy.replace(first, rules=two) == second and all(len(parts) == len(targets) == 1 for rules in (one, two) for parts, targets in rules.items())
    return not (plain and two.keys().isdisjoint((*one, *one.values())) and one.keys().isdisjoint(two.values()))


def _joined(together: Mapping[tuple[Substitution, ...], int], minimum_bytes: int, /) -> Mapping[tuple[Substitution, ...], tuple[Substitution, ...]]:
    """Changes that happen at once, by how many rules apply them, with those often together made one, first the pairs that save the most, until none is worth one of the few thousand lookups a table reaches. A rule names a change in 4 bytes, and a lookup holds a glyph's in as many."""
    counts = tuple(together.values())

    def paired(rows: tuple[tuple[int, ...], ...], changes: tuple[Substitution, ...], /) -> tuple[tuple[Substitution, ...], ...]:
        uses = grouped((pair, count) for row, count in zip(rows, counts, strict=True) for pair in combinations(row, 2))
        saved = {pair: 4 * (sum(held) - sum(len(changes[at].rules) for at in pair)) for pair, held in uses.items()}
        least = max(minimum_bytes, max(saved.values(), default=0) // 2)
        taken: dict[int, int] = {}
        for one, two in sorted((pair for pair, saving in saved.items() if saving >= least), key=lambda pair: (-saved[pair], pair)):
            taken |= {} if one in taken or two in taken else dict.fromkeys((one, two), len(changes) + len(taken) // 2)
        if not taken:
            return tuple(tuple(changes[at] for at in row) for row in rows)

        def replaced(row: tuple[int, ...], /) -> tuple[int, ...]:
            whole = {pair for pair, held in grouped((taken[at], at) for at in row if at in taken).items() if len(held) > 1}
            return (*(at for at in row if taken.get(at) not in whole), *sorted(whole))

        merged = (copy.replace(changes[one], rules=changes[one].rules | changes[two].rules) for one, two in grouped((pair, at) for at, pair in taken.items()).values())
        return paired(tuple(map(replaced, rows)), (*changes, *merged))

    numbers = {change: number for number, change in enumerate(dict.fromkeys(*part for part in together))}
    return dict(zip(together, paired(tuple(tuple(sorted(numbers[change] for change in part)) for part in together), tuple(numbers)), strict=True))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Adjustment", "Applied", "ChainedAdjustment", "ChainedSubstitution", "Context", "Group", "Substitution", "ValueRecord", "gathered"]
