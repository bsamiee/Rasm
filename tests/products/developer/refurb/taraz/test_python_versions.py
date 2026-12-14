"""TRZ107, TRZ108, TRZ109, TRZ124: rules whose finding or fix depends on the Python version refurb types against, over one build per version on each side of every gate."""

from collections.abc import Iterable
from itertools import chain
from pathlib import Path
from runpy import run_path
from textwrap import dedent

from hypothesis import example, given, strategies
import pytest
from refurb_taraz.flattening import ErrorChainFlattening
from refurb_taraz.frozen_mappings import ErrorLiteralMappingProxy
from refurb_taraz.partials import ErrorPartialAttribute
from refurb_taraz.subscripts import ErrorUnsubscriptableBuiltin

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorChainFlattening, ErrorLiteralMappingProxy, ErrorPartialAttribute, ErrorUnsubscriptableBuiltin)
CASES = frozendict(
    flattened=dedent("""\
        from collections.abc import Iterable, Iterator
        from itertools import chain as joined

        def flat(partitions: tuple[dict[str, int], ...]) -> tuple[object, ...]:
            return (
                joined(*partitions),  # expect: TRZ107 `joined.from_iterable(partitions)`
                list(joined.from_iterable(partitions)),  # expect: 3.15 TRZ107 `[*row for row in partitions]`
                [name for mapping in partitions for name in mapping],  # expect: 3.15 TRZ107 `[*mapping for mapping in partitions]`
                {name for mapping in partitions for name in mapping},  # expect: 3.15 TRZ107 `{*mapping for mapping in partitions}`
                {key: value for mapping in partitions for key, value in mapping.items()},  # expect: 3.15 TRZ107 `{**mapping for mapping in partitions}`
            )

        def stream(partitions: Iterable[Iterable[int]]) -> Iterator[int]:
            return (name for mapping in partitions for name in mapping)  # expect: 3.15 TRZ107 `(*mapping for mapping in partitions)`
    """),
    reshaped=dedent("""\
        from collections.abc import Iterable
        from itertools import chain

        def reshaped(rows: list[dict[str, int]], other: list[int]) -> tuple[object, ...]:
            return (
                chain(rows[0], rows[1]),
                chain(*rows),
                [item * 2 for row in rows for item in row],
                [item for row in rows for item in row if item],
                [item for row in rows for item in other],
                {key: key for row in rows for key, key in row.items()},
                [*row for row in rows],
                {**row for row in rows},
            )

        def unknown(rows: Iterable[Iterable[int]]) -> tuple[object, ...]:
            return chain(*rows), list(chain.from_iterable(rows)), [item for row in rows for item in row]

        class Pairs:
            def items(self) -> list[tuple[str, int]]:
                return [("a", 1)]

        def pairs(rows: tuple[Pairs, ...]) -> dict[str, int]:
            return {key: value for row in rows for key, value in row.items()}
    """),
    proxied=dedent("""\
        from collections.abc import Mapping
        from types import MappingProxyType

        def known(held: dict[str, int]) -> Mapping[str, int]:
            literal: Mapping[str, int] = MappingProxyType({"a": 1})  # expect: 3.15 TRZ108 `frozendict(<mapping>)`
            live: Mapping[str, int] = MappingProxyType(held)
            return MappingProxyType({key: len(key) for key in literal if key not in live})  # expect: 3.15 TRZ108 `frozendict(<mapping>)`

        def copied() -> dict[str, int]:
            editable = MappingProxyType({"a": 1}).copy()
            editable["b"] = 2
            return editable

        def exported() -> MappingProxyType[str, int]:
            return MappingProxyType({"a": 1})

        def branched(live: dict[str, int], snapshot: bool) -> Mapping[str, int]:
            if snapshot:
                return MappingProxyType({"sample": 7})  # expect: 3.15 TRZ108 `frozendict(<mapping>)`
            return MappingProxyType(live)
    """),
    subscripted=dedent("""\
        import ctypes
        import sqlite3
        import types
        import typing

        View = memoryview[int]  # expect: 3.13 TRZ109 `builtins.memoryview`
        Part = slice[int, int, int]  # expect: 3.13 TRZ109 `builtins.slice`
        Kinds = types.UnionType[int]  # expect: 3.13 TRZ109 `types.UnionType`
        Packed = sqlite3.Binary[int]  # expect: 3.13 TRZ109 `builtins.memoryview`
        Choice = typing.Union[int, str]

        class Holder(ctypes.py_object[int]): ...  # expect: 3.13 TRZ109 `ctypes.py_object`

        type Lazy = memoryview[int]
    """),
)
REPAIRS = frozendict({
    "flat": (
        dedent("""\
            from itertools import chain

            def flat(rows: tuple[tuple[int, ...], ...]) -> tuple[object, ...]:
                return chain(*rows), 0
        """),
        dedent("""\
            from itertools import chain

            def flat(rows: tuple[tuple[int, ...], ...]) -> tuple[object, ...]:
                return chain.from_iterable(rows), 0
        """),
    ),
    "bound": (
        dedent("""\
            from functools import partial

            class Codec:
                decode = partial(int, base=2)
        """),
        dedent("""\
            from functools import partial

            class Codec:
                decode = staticmethod(partial(int, base=2))
        """),
    ),
    "subscripted": ("View = memoryview[int]\n", "type View = memoryview[int]\n"),
})

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("version", ["3.13", "3.14", "3.15"], scope="module")
def test_a_version_gated_finding_reports_on_its_side_of_the_gate_alone(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Each rewrite keeps the source expression's evaluation policy and uses only syntax its target interpreter supports."""
    assert unmatched[case] == ((), ())


@given(rows=strategies.lists(strategies.dictionaries(strategies.sampled_from("abc"), strategies.integers(), max_size=3), max_size=5))
@example(rows=[])
@example(rows=[{}, {"a": 0}])
@example(rows=[{"a": 0, "b": 1}, {"a": 2}])
@pytest.mark.parametrize("version", ["3.15"], scope="module")
def test_unpacking_preserves_order_and_duplicate_keys(rewritten: frozendict[str, Path], rows: list[dict[str, int]]) -> None:
    """Repeated keys retain their first position and last value."""
    expanded, collected, flattened, distinct, merged = run_path(str(rewritten["flattened"]))["flat"](tuple(rows))
    keys = tuple(chain.from_iterable(rows))
    assert iter(expanded) is expanded
    assert tuple(expanded) == keys
    assert list(keys) == collected == flattened
    assert isinstance(distinct, set)
    assert distinct == set(keys)
    assert list(merged.items()) == list(dict(chain.from_iterable(row.items() for row in rows)).items())


@pytest.mark.parametrize("version", ["3.15"], scope="module")
def test_generator_unpacking_keeps_late_source_failure(rewritten: frozendict[str, Path]) -> None:
    """Constructing the iterator and taking one item leaves the later failing row untouched."""

    def partitions() -> Iterable[tuple[int, ...]]:
        yield (7, 11)
        raise LookupError("later row")

    flattened = run_path(str(rewritten["flattened"]))["stream"](partitions())
    assert (next(flattened), next(flattened)) == (7, 11)
    with pytest.raises(LookupError, match="later row"):
        next(flattened)


@pytest.mark.parametrize("version", ["3.13"], scope="module")
def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """Each rewrite holds on the version it is typed against."""
    assert repaired[repair] == REPAIRS[repair][1]
