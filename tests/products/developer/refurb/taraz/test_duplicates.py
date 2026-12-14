"""Duplicate definitions keep semantic types and operations in the comparison."""

from textwrap import dedent

from refurb_taraz.duplicates import ErrorDuplicateDefinition

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorDuplicateDefinition,)
CASES = frozendict(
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
)
REPAIRS = frozendict(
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
    )
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_duplicates(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Reports renamed copies while preserving different operations, types, defaults and captures."""
    assert unmatched[case] == ((), ())


def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """Each read of a private copy names the original."""
    assert repaired[repair] == REPAIRS[repair][1]
