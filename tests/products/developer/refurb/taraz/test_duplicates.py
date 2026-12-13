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
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_duplicates(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Reports renamed copies while preserving different operations, types, defaults and captures."""
    assert unmatched[case] == ((), ())
