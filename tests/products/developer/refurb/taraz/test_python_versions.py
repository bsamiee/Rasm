"""TRZ107, TRZ108, TRZ109: rules whose finding depends on the Python version refurb types against, over one build per version on each side of every gate."""

import ast
from collections.abc import Iterable
from itertools import chain
from textwrap import dedent

from hypothesis import example, given, strategies
import pytest
from refurb_taraz.flattening import ErrorChainFlattening
from refurb_taraz.frozen_mappings import ErrorLiteralMappingProxy
from refurb_taraz.subscripts import ErrorUnsubscriptableBuiltin
lazy from refurb.error import Error

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.parametrize("version", ["3.13", "3.14", "3.15"], scope="module")

RULES = (ErrorChainFlattening, ErrorLiteralMappingProxy, ErrorUnsubscriptableBuiltin)
CASES = frozendict(
    flattened=dedent("""\
        from itertools import chain

        def flat(rows: tuple[dict[str, int], ...]) -> tuple[object, ...]:
            return (
                chain.from_iterable(rows),
                chain(*rows),  # expect: TRZ107 `chain.from_iterable(rows)`
                list(chain.from_iterable(rows)),  # expect: 3.15 TRZ107 `[*row for row in rows]`
                [item for row in rows for item in row],  # expect: 3.15 TRZ107 `[*row for row in rows]`
                {item for row in rows for item in row},  # expect: 3.15 TRZ107 `{*row for row in rows}`
                (item for row in rows for item in row),  # expect: 3.15 TRZ107 `(*row for row in rows)`
                {key: value for row in rows for key, value in row.items()},  # expect: 3.15 TRZ107 `{**row for row in rows}`
            )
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

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("case", ["flattened", "reshaped", "proxied", "subscripted"])
def test_a_version_gated_finding_reports_on_its_side_of_the_gate_alone(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Each rewrite keeps the source expression's evaluation policy and uses only syntax its target interpreter supports."""
    assert unmatched[case] == ((), ())


@given(rows=strategies.lists(strategies.dictionaries(strategies.sampled_from("abc"), strategies.integers(), max_size=3), max_size=5))
@example(rows=[])
@example(rows=[{}, {"a": 0}])
@example(rows=[{"a": 0, "b": 1}, {"a": 2}])
def test_a_proposed_flattening_yields_what_the_expression_it_replaces_yields(findings: frozendict[str, tuple[Error, ...]], rows: list[dict[str, int]]) -> None:
    """Comprehensions retain their container, values, order, and duplicate handling."""
    expressions = {case: {(node.lineno, node.col_offset): ast.unparse(node) for node in reversed(tuple(ast.walk(ast.parse(source)))) if isinstance(node, ast.expr)} for case, source in CASES.items()}
    flagged = tuple((expressions[case][error.line, error.column], error.msg) for case, errors in findings.items() for error in errors if isinstance(error, ErrorChainFlattening))
    assert flagged, "no flattening reports to compare"

    def agreed(before: Iterable[object], after: Iterable[object]) -> bool:
        match before:
            case dict() | list():
                return (type(after), after, [*after]) == (type(before), before, [*before])
            case set():
                return isinstance(after, set) and after == before
            case _:
                return iter(after) is after and [*after] == [*before]

    assert [
        f"{expression} against {message}"
        for expression, message in flagged
        if not agreed(eval(expression, {"chain": chain, "rows": tuple(rows)}), eval(message.split("`")[1], {"chain": chain, "rows": tuple(rows)}))
    ] == []


def test_generator_unpacking_keeps_late_source_failure(findings: frozendict[str, tuple[Error, ...]], version: str) -> None:
    """Constructing the iterator and taking one item leaves the later failing row untouched."""
    def rows() -> Iterable[tuple[int, ...]]:
        yield (7, 11)
        raise LookupError("later row")

    match version:
        case "3.15":
            message = next(error.msg for error in findings["flattened"] if "(*row for row in rows)" in error.msg)
            flattened = eval(message.split("`")[1], {"rows": rows()})
            assert (next(flattened), next(flattened)) == (7, 11)
            with pytest.raises(LookupError, match="later row"):
                next(flattened)
        case _:
            pytest.skip("generator unpacking starts in Python 3.15")
