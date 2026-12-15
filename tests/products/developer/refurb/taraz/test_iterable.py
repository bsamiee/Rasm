"""TRZ107, TRZ111, TRZ120, and TRZ121: flattening an owner or Python 3.15 unpacking states, searches collecting every match, first entries of an unordered listing, and existence tests over a built collection, typed on each side of the 3.15 gate."""

from collections.abc import Iterable
from itertools import chain
from pathlib import Path
from runpy import run_path
from textwrap import dedent

from hypothesis import example, given, strategies
import pytest
from refurb_taraz.existence_tests import ErrorMaterializedTest
from refurb_taraz.flattening import ErrorChainFlattening
from refurb_taraz.listings import ErrorUnorderedEntry
from refurb_taraz.searches import ErrorCollectedSearch

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorChainFlattening, ErrorCollectedSearch, ErrorMaterializedTest, ErrorUnorderedEntry)
CASES = frozendict(
    matches=dedent("""\
        from re import compile, findall, finditer

        def selected(text: str) -> tuple[object, ...]:
            pattern = compile(r"([a-z]+)=([0-9]+)")
            return (
                findall("word", text)[0],  # expect: TRZ111 `finditer` "capture shape" "no-match"
                findall("(word)", text)[0],  # expect: TRZ111 `finditer` "capture shape" "no-match"
                pattern.findall(text)[0],  # expect: TRZ111 `finditer` "capture shape" "no-match"
                list(pattern.finditer(text))[0],  # expect: TRZ111 `search` "no-match"
                bool(pattern.findall(text)),  # expect: TRZ111 `search` "existence"
                0 < len(findall("word", text)),  # expect: TRZ111 `search` "existence"
                next(pattern.finditer(text), None),
                any(finditer("word", text)),
                any(findall("()", text)),
            )

        def pair(text: str) -> bool:
            match findall("word", text):
                case [first, second]:
                    return first == second
                case _:
                    return False

        def split(text: str) -> tuple[str, list[str]]:
            first, *rest = findall("word", text)
            return first, rest
    """),
    paths=dedent("""\
        from glob import glob as glob_paths, iglob
        from os import listdir, scandir
        from pathlib import Path

        class Catalog:
            def glob(self, pattern: str) -> tuple[str, ...]:
                return (pattern,)

        def selected(folder: Path, catalog: Catalog) -> tuple[object, ...]:
            return (
                glob_paths("*.log", root_dir=folder)[0],  # expect: TRZ120 "filesystem order"
                next(iglob("*.log", root_dir=folder), None),  # expect: TRZ120 "filesystem order"
                next(folder.rglob("entry.log"), None),  # expect: TRZ120 "filesystem order"
                next(folder.glob("Entry.log", case_sensitive=False), None),  # expect: TRZ120 "filesystem order"
                next(folder.iterdir(), None),  # expect: TRZ120 "filesystem order"
                listdir(folder)[0],  # expect: TRZ120 "filesystem order"
                next(scandir(folder), None),  # expect: TRZ120 "filesystem order"
                list(folder.glob("*.log")).pop(),  # expect: TRZ120 "filesystem order"
                glob_paths(pathname="entry.log", root_dir=folder)[0],
                next(folder.glob(pattern="entry.log"), None),
                sorted(folder.glob("*.log"))[-1],
                catalog.glob("*.log")[0],
            )
    """),
    materialization=dedent("""\
        def queried(rows: list[int], needle: int) -> tuple[bool, ...]:
            return (
                bool([row for row in rows if row > 0]),  # expect: TRZ121 `any(<test> for <item> in <source>)`
                len([row for row in rows if row > 0]) == 0,  # expect: TRZ121 `any(<test> for <item> in <source>)`
                needle in [row + 1 for row in rows],  # expect: TRZ121 `any(<test> for <item> in <source>)`
                any(row > 0 for row in rows),
                len([row for row in rows if row > 0]) == 2,
            )

        def kept(rows: list[int], names: frozenset[str], wanted: list[str]) -> tuple[str, ...]:
            return (
                *(name for name in wanted if name in set(names)),  # expect: TRZ121 "once before the loop"
                *(name for name in wanted for row in rows if name in {str(other) for other in rows if other > row}),  # expect: TRZ121 `any(<test> for <item> in <source>)`
            )
    """),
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
)
REPAIRS = frozendict(
    tested=(
        dedent("""\
            import re

            def found(text: str, rows: list[str]) -> tuple[bool, ...]:
                return (
                    bool(re.findall("a", text)),
                    len(re.findall("b", text)) == 0,
                    bool([row for row in rows if row.strip()]),
                    len([row for row in rows if row or text]) == 0,
                )
        """),
        dedent("""\
            import re

            def found(text: str, rows: list[str]) -> tuple[bool, ...]:
                return (
                    bool(re.search("a", text)),
                    re.search("b", text) is None,
                    any(row.strip() for row in rows),
                    not any(row or text for row in rows),
                )
        """),
    ),
    flat=(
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
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("version", ["3.13", "3.15"], scope="module")
def test_only_flattening_searches_listings_and_existence_tests_an_owner_states_report(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A finding names an allocation, a capture contract, an unspecified order, or the flattening its target interpreter states, and each rewrite keeps the source expression's evaluation policy."""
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
    """An existence test stops at its first match, and a spread chain flattens through its owner on the version it is typed against."""
    assert repaired[repair] == REPAIRS[repair][1]
