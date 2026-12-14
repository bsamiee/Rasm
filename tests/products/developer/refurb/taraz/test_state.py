"""TRZ112, TRZ113, TRZ122, TRZ123, and TRZ124 distinguish record fields, owned state, and descriptor bindings."""

from textwrap import dedent

from refurb_taraz.forwarding import ErrorForwardingProperty
from refurb_taraz.module_cells import ErrorModuleCell
from refurb_taraz.partials import ErrorPartialAttribute
from refurb_taraz.sentinels import ErrorIdentitySentinel
from refurb_taraz.structs import ErrorMutableStruct

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorForwardingProperty, ErrorIdentitySentinel, ErrorModuleCell, ErrorMutableStruct, ErrorPartialAttribute)
CASES = frozendict(
    record=dedent("""\
        from collections.abc import Mapping
        from functools import partial
        import msgspec

        class Mutable(msgspec.Struct):  # expect: TRZ112 `Mutable` `frozen=True`
            rows: tuple[int, ...]

        class Frozen(msgspec.Struct, frozen=True):
            rows: Mapping[str, int]
            make: partial[set[str]]

        class Shallow(Frozen):
            pending: dict[str, int] | None = None  # expect: TRZ112 `pending: dict[str, int] | None = None` `Mapping`
            nested: tuple[list[int], ...] = ()  # expect: TRZ112 `nested: tuple[list[int], ...] = ()` `tuple`
    """),
    properties=dedent("""\
        from functools import cached_property
        from operator import attrgetter

        class State:
            number = 9

        class Holder:
            def __init__(self, state: State) -> None:
                self.state = state
                self._count = 1

            @property
            def count(self) -> int:
                return self._count

            @property
            def number(self) -> int:  # expect: TRZ122 `number` `self.state.number`
                return self.state.number

            @number.setter
            def number(self, value: int) -> None:
                self.state.number = value

            @property
            def checked(self) -> int:
                return self.state.number

            @checked.setter
            def checked(self, value: int) -> None:
                self.state.number = abs(value)

            def computed(self) -> int:
                return self.state.number + self._count

            @cached_property
            def snapshot(self) -> int:
                return self.computed()

            relay = property(attrgetter("state.number"))  # expect: TRZ122 `relay`
    """),
    scope=dedent("""\
        import os
        from collections import deque as queue

        if os.name == "posix":
            pending: queue[int] = queue()  # expect: TRZ113 "module cell"

        missing = object()  # expect: TRZ123 `missing` `Nothing`

        class Item:
            def __init__(self) -> None:
                self.pending: list[int] = []

        def owned() -> tuple[list[int], object]:
            pending: list[int] = []
            return pending, object()
    """),
    descriptors=dedent("""\
        from functools import partial

        def render(prefix: str, count: int) -> str:
            return prefix * count

        class Codec:
            encode = partial(render, "prefix")  # expect: TRZ124 `partial(render, "prefix")` `staticmethod`
            raw = staticmethod(partial(render, "raw"))
            encode_more = staticmethod(render)

        def attach() -> None:
            Codec.encode_more, local = (render, partial(render, "local"))
            local(2)

        def replace() -> None:
            Codec.encode_more, local = (partial(render, "replacement"), render)  # expect: TRZ124 `partial(render, "replacement")` `staticmethod`
            local("local", 2)
    """),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_state_and_behavior_report_at_the_binding_that_owns_them(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Distinguishes immutable records, nontrivial accessors, local state, and explicitly unbound descriptors."""
    assert unmatched[case] == ((), ())
