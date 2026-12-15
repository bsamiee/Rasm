"""TRZ108 and TRZ109: read-only views of literal mappings `frozendict` states on Python 3.15, and runtime subscripts of classes that raise below Python 3.14, typed on each side of both gates."""

from textwrap import dedent

import pytest
from refurb_taraz.frozen_mappings import ErrorLiteralMappingProxy
from refurb_taraz.subscripts import ErrorUnsubscriptableBuiltin

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorLiteralMappingProxy, ErrorUnsubscriptableBuiltin)
CASES = frozendict(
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
REPAIRS = frozendict(subscripted=("View = memoryview[int]\n", "type View = memoryview[int]\n"))

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("version", ["3.13", "3.15"], scope="module")
def test_a_version_gated_finding_reports_on_its_side_of_the_gate_alone(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A literal mapping proxy reports on Python 3.15 alone, and a runtime subscript of a class gaining `__class_getitem__` in Python 3.14 reports below it alone."""
    assert unmatched[case] == ((), ())


@pytest.mark.parametrize("version", ["3.13"], scope="module")
def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """A runtime subscript becomes a `type` statement, which evaluates its value at first read."""
    assert repaired[repair] == REPAIRS[repair][1]
