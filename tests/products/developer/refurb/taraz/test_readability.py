"""TRZ113, TRZ115, TRZ116, TRZ123, TRZ125, TRZ126, and TRZ128: module cells, relayed names, duplicate definitions, identity sentinels, discarded iterations and outcomes, racing existence tests, and re-exports."""

from textwrap import dedent

from refurb_taraz.aliases import ErrorAliasedBinding
from refurb_taraz.discards import ErrorDiscardedIteration
from refurb_taraz.duplicates import ErrorDuplicateDefinition
from refurb_taraz.module_cells import ErrorModuleCell
from refurb_taraz.races import ErrorRacingTest
from refurb_taraz.reexports import ErrorReexport
from refurb_taraz.sentinels import ErrorIdentitySentinel

# --- [VALUES] ---------------------------------------------------------------------------

RULES = (ErrorAliasedBinding, ErrorDiscardedIteration, ErrorDuplicateDefinition, ErrorIdentitySentinel, ErrorModuleCell, ErrorRacingTest, ErrorReexport)
CASES = frozendict(
    relays=dedent("""
        import math
        from pathlib import Path
        from typing import Final

        Filename = Path  # expect: TRZ115 `Filename` `Path`
        down = math.floor  # expect: TRZ115 `down` `math.floor`
        first = second = math.ceil  # expect: TRZ115 `first` `math.ceil`; TRZ115 `second` `math.ceil`
        round_down, [rounded] = (math.floor, [math.trunc])  # expect: TRZ115 `round_down` `math.floor`; TRZ115 `rounded` `math.trunc`

        LEVEL: Final = 4
        LIMIT = LEVEL  # expect: TRZ115 `LIMIT` `LEVEL`
    """),
    owner=dedent("""
        from pathlib import Path
        from typing import Annotated

        class Reader:
            def read(self) -> str:
                return "result"

        reader = Reader()
        read = reader.read
        filename = Path("in.txt")

        def original(value: str) -> str:
            return value.strip()

        def replacement(value: str) -> str:
            return value.lower()

        operation = original
        operation = replacement

        arrivals = (replacement, replacement)
        signalled = original
        signalled, _ = arrivals

        def before_move(value: Path) -> tuple[Path, Path]:
            copy = value
            value = value.with_suffix(".old")
            return copy, value

        type Fields = Annotated[tuple[str, int], "wire"]
        type Input = str | bytes
        type Tree = tuple[str, tuple[Tree, ...]]
        type Scores = dict[str, float]

        def best(scores: Scores, tree: Tree) -> Scores:
            return scores
    """),
    renames=dedent("""
        from pathlib import Path as File  # expect: TRZ115 `File` `Path`

        type Location = File  # expect: TRZ115 `Location` `File`
        type Pairs[K, V] = dict[K, V]  # expect: TRZ115 `Pairs` `dict[K, V]`
        type Counts = dict[str, int]  # expect: TRZ115 `Counts` `dict[str, int]`

        type Quoted = dict[str, bytes]

        def counted(rows: Counts, pairs: Pairs[str, int], where: Location) -> int:
            return len(rows) + len(pairs)

        def joined(first: "Quoted", second: "Quoted | None") -> int:
            return len(first)
    """),
    computations=dedent("""
        def size(label: str, scale: int, /) -> int:
            trimmed = label.strip()
            return len(trimmed) * scale

        def extent(text: str, factor: int, /) -> int:  # expect: TRZ116 `extent` `size`
            "Public description."
            normalized = text.strip()
            return len(normalized) * factor

        def extent_with_padding(text: str, factor: int, /) -> int:
            normalized = text.strip()
            return len(normalized) + factor

        def extent_bytes(data: bytes, factor: int, /) -> int:
            normalized = data.strip()
            return len(normalized) * factor

        def extent_default(text: str, factor: int = 2, /) -> int:
            normalized = text.strip()
            return len(normalized) * factor

        def scale_label(label: str, scale: int, /) -> int:
            trimmed = label.strip()
            return len(label) * scale
    """),
    queries=dedent("""
        from expression import Option, option

        class Ledger:
            def matching(self, items: tuple[tuple[int, str], ...], minimum: int) -> tuple[str, ...]:
                return tuple(name for score, name in items if score >= minimum)

            def first(self, pairs: tuple[tuple[int, str], ...], bound: int) -> Option[str]:  # expect: TRZ116 `first` `matching` "repeats the traversal"
                return option.of_optional(next((label for rank, label in pairs if rank >= bound), None))

            def first_above(self, pairs: tuple[tuple[int, str], ...], bound: int) -> Option[str]:
                return option.of_optional(next((label for rank, label in pairs if rank > bound), None))

            def shown(self, pairs: tuple[tuple[int, str], ...], bound: int) -> str:  # expect: TRZ116 `shown` `matching` "repeats the traversal"
                return str(next((label for rank, label in pairs if rank >= bound), None))

            def independent(self, pairs: tuple[tuple[int, str], ...], bound: int) -> tuple[str, ...]:
                return tuple(label.lower() for rank, label in pairs if rank >= bound)
    """),
    declarations=dedent("""
        import math

        def rounded(number: float, scale: float, /) -> int:
            return math.floor(number * scale)

        def rounded_up(value: float, scale: float, /) -> int:
            return math.ceil(value * scale)

        def repeated(value: float, scale: float, /) -> int:  # expect: TRZ116 `repeated` `rounded`
            return math.floor(value * scale)

        def fields_one(first: int) -> dict[str, object]:
            return locals()

        def fields_two(second: int) -> dict[str, object]:
            return locals()

        def scope_one(incoming: int) -> dict[str, object]:
            read_scope = locals
            return read_scope()

        def scope_two(outgoing: int) -> dict[str, object]:
            read_scope = locals
            return read_scope()
    """),
    contracts=dedent("""
        class Dialect:
            def normalize_key(self, value: str) -> str:
                return value

            def normalize_display(self, value: str) -> str:
                return value

        class CaseInsensitive(Dialect):
            def normalize_key(self, value: str) -> str:
                return value.strip().casefold()

            def normalize_display(self, value: str) -> str:
                return value.strip().casefold()

        def position(amount: int, /) -> int:
            return amount * 2

        def accepts_keyword(amount: int) -> int:
            return amount * 2
    """),
    comprehensions=dedent("""
        def indexed(rows: tuple[tuple[str, tuple[int, ...]], ...], minimum: int, /) -> dict[str, int]:
            return {name.strip(): value * 2 for name, values in rows for value in values if value >= minimum}

        def keyed(records: tuple[tuple[str, tuple[int, ...]], ...], threshold: int, /) -> dict[str, int]:  # expect: TRZ116 `keyed` `indexed`
            return {label.strip(): item * 2 for label, group in records for item in group if item >= threshold}

        def higher(records: tuple[tuple[str, tuple[int, ...]], ...], threshold: int, /) -> dict[str, int]:
            return {label.strip(): item * 2 for label, group in records for item in group if item > threshold}

        def shadowed(rows: list[list[int]], reserve: list[list[int]], count: int, /) -> list[int]:
            return [value for rows in rows for value in rows[:count]]

        def sliced(groups: list[list[int]], spare: list[list[int]], limit: int, /) -> list[int]:  # expect: TRZ116 `sliced` `shadowed`
            return [item for group in groups for item in group[:limit]]

        def backup(groups: list[list[int]], spare: list[list[int]], limit: int, /) -> list[int]:
            return [item for group in spare for item in group[:limit]]

        def expanded(rows: tuple[tuple[str, tuple[int, int]], ...], /) -> list[int]:
            return [sum(rest) for _, (first, *rest) in rows]

        def totals(records: tuple[tuple[str, tuple[int, int]], ...], /) -> list[int]:  # expect: TRZ116 `totals` `expanded`
            return [sum(tail) for key, (start, *tail) in records]
    """),
    expressions=dedent("""
        def increased(options: dict[str, int], /) -> dict[str, int]:
            return {**options, "offset": options["offset"] + 1}

        def adjusted(settings: dict[str, int], /) -> dict[str, int]:  # expect: TRZ116 `adjusted` `increased`
            return {**settings, "offset": settings["offset"] + 1}

        def overwritten(settings: dict[str, int], /) -> dict[str, int]:
            return {"offset": settings["offset"] + 1, **settings}

        def middle(items: tuple[int, ...], offset: int, /) -> list[int]:
            return [0, *items[offset:]]

        def padded(values: tuple[int, ...], begin: int, /) -> list[int]:  # expect: TRZ116 `padded` `middle`
            return [0, *values[begin:]]

        def limited(values: tuple[int, ...], end: int, /) -> list[int]:
            return [0, *values[:end]]

        def floored(measurement: float, /) -> int:
            lower: int = round(measurement)
            return round(lower)

        def rounded(amount: float, /) -> int:  # expect: TRZ116 `rounded` `floored`
            baseline: int = round(amount)
            return round(baseline)

        def stored(amount: float, /) -> int:
            baseline: float = round(amount)
            return round(baseline)
    """),
    lexical_scopes=dedent("""
        from collections.abc import Awaitable, Callable

        def offsets(first: int, second: int) -> tuple[int, ...]:
            def lower(size: int, /) -> int:
                return size * 2 + first

            def repeated(width: int, /) -> int:  # expect: TRZ116 `repeated` `lower`
                return width * 2 + first

            def upper(width: int, /) -> int:
                return width * 2 + second

            return lower(2), repeated(2), upper(2)

        async def read(fetch: Callable[[str], Awaitable[str]], path: str, /) -> str:
            return (await fetch(path)).strip()

        async def retrieve(load: Callable[[str], Awaitable[str]], filename: str, /) -> str:  # expect: TRZ116 `retrieve` `read`
            return (await load(filename)).strip()

        async def read_exact(fetch: Callable[[str], Awaitable[str]], path: str, /) -> str:
            return await fetch(path)
    """),
    scope=dedent("""\
        import os
        from collections import deque as queue  # expect: TRZ115 `queue` `deque`

        if os.name == "posix":
            pending: queue[int] = queue()  # expect: TRZ113 "module cell"

        missing = object()  # expect: TRZ123 `missing` `Nothing`

        def absent(value: object) -> bool:
            return value is missing

        class Item:
            def __init__(self) -> None:
                self.pending: list[int] = []

        def owned() -> tuple[list[int], object]:
            pending: list[int] = []
            return pending, object()
    """),
    decisions=dedent("""\
        import os
        from collections.abc import Callable
        from pathlib import Path

        class Registry:
            def exists(self) -> bool:
                return True

            def read_text(self) -> str:
                return ""

        def local(registry: Registry) -> str:
            if registry.exists():
                return registry.read_text()
            return ""

        def cached(path: Path) -> str:
            if path.exists():  # expect: TRZ126 "Existence test" "races"
                return path.read_text()
            return ""

        def file_mode(path: Path) -> None:
            if path.is_file():
                path.unlink()

        def checked(path: Path) -> str:
            if not os.path.exists(path):  # expect: TRZ126 "Existence test" "races"
                return ""
            return path.read_text()

        def deferred(path: Path) -> Callable[[], str]:
            if path.exists():
                return lambda: path.read_text()
            return str

        def redirected(path: Path, replacement: Path) -> str:
            if path.exists():
                path = replacement
                return path.read_text()
            return ""

        def fallback(path: Path, replacement: Path) -> str:
            if not path.exists():
                return ""
            path = replacement
            return path.read_text()

        def captured(path: Path) -> Callable[[], str]:
            if path.exists():  # expect: TRZ126 "Existence test" "races"
                return lambda text=path.read_text(): text
            return str
    """),
    iterations=dedent("""\
        from collections import deque
        from collections.abc import Iterator
        from itertools import accumulate, chain, islice, starmap

        def send(row: int) -> int:
            return row

        def emitted(rows: list[int]) -> Iterator[int]:
            yield from rows

        def sent(rows: list[int], pairs: list[tuple[int, int]], lines: Iterator[int]) -> None:
            [send(row) for row in rows]  # expect: TRZ125
            _ = {send(row) for row in rows}  # expect: TRZ125
            send(rows[0]) if rows else None  # expect: TRZ125
            rows and send(rows[0])  # expect: TRZ125
            list(send(row) for row in rows)  # expect: TRZ125
            tuple(filter(send, rows))  # expect: TRZ125
            deque(map(send, rows), maxlen=0)  # expect: TRZ125
            deque(starmap(divmod, pairs), maxlen=0)  # expect: TRZ125
            set(zip(rows, map(send, rows)))  # expect: TRZ125
            [*accumulate(rows, lambda total, row: total + send(row))]  # expect: TRZ125
            frozenset(chain.from_iterable(pairs))  # expect: TRZ125
            (*islice(map(send, rows), 2),)  # expect: TRZ125
            deque(emitted(rows), maxlen=0)  # expect: TRZ125
            deque(lines)  # expect: TRZ125

        def kept(rows: list[int]) -> tuple[int, ...]:
            list(rows)
            deque(rows, maxlen=0)
            return tuple(map(send, rows))
    """),
    outcomes=dedent("""\
        from expression import Nothing, NOTHING, Ok, option, Result, Some

        def effect(value: int) -> None:
            print(value)

        def checked(value: int) -> Result[int, str]:
            return Ok(value)

        def cleared() -> Nothing:
            return NOTHING

        def run(item: int, found: int | None) -> Result[int, str]:
            Some(item).filter(lambda value: value > 0).map(effect)  # expect: TRZ125 `Option` `Result`
            option.of_optional(found).map(effect)  # expect: TRZ125 `Option` `Result`
            checked(item)  # expect: TRZ125 `Option` `Result`
            _ = checked(item)  # expect: TRZ125 `Option` `Result`
            cleared()
            effect(item)
            match option.of_optional(found):
                case Some(value):
                    effect(value)
                case _:
                    pass
            return checked(item)
    """),
    exports=dedent("""\
        import json
        from pathlib import Path
        from warnings import catch_warnings

        with catch_warnings(action="ignore"):
            import colorsys

        def area() -> int:
            return len(json.dumps(Path()))

        __all__ = ["Path", "area", "colorsys", "json"]  # expect: TRZ128 `Path`; TRZ128 `json`
    """),
)
REPAIRS = frozendict(
    relayed=(
        dedent("""\
            from math import floor

            _down = floor

            print(_down(1.5), _down(2.5))
        """),
        dedent("""\
            from math import floor

            print(floor(1.5), floor(2.5))
        """),
    ),
    copied=(
        dedent("""\
            def widened(value: int) -> int:
                total = value * 2
                return total + 1

            def _grown(size: int) -> int:
                count = size * 2
                return count + 1

            print(widened(1), _grown(2), _grown(3))
        """),
        dedent("""\
            def widened(value: int) -> int:
                total = value * 2
                return total + 1

            print(widened(1), widened(2), widened(3))
        """),
    ),
)

# --- [TESTS] ----------------------------------------------------------------------------


def test_only_relays_copies_cells_sentinels_discards_races_and_reexports_report(unmatched: tuple[tuple[str, ...], tuple[str, ...]]) -> None:
    """Reports each definition that relays, renames, or copies another, and each value nothing reads.

    Reported are relays, renaming imports, and renaming `type` statements, each renamed copy of a definition, a conditional module cell, an `object()` sentinel, a discarded iteration, `Option`, or `Result`, an existence test before a read of the same path, and an imported `__all__` name.

    Ownership, deferred types, domains, shared instantiations, snapshots, copies differing in an operation, type, default, or capture,
    local and instance state, copies of held collections, returned iterations and results, a `Nothing`-typed call, a test whose read is deferred or redirected, a declared export, and one imported in a `with` block pass.
    """
    assert unmatched == ((), ())


def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """Each read of a private relay or copy names the declaration it repeats."""
    assert repaired[repair] == REPAIRS[repair][1]
