"""TRZ112, TRZ122, and TRZ124: mutable record fields, properties forwarding another object's state, and partials bound as methods."""

from textwrap import dedent

import pytest

from refurb_taraz.forwarding import ErrorForwardingProperty
from refurb_taraz.partials import ErrorPartialAttribute
from refurb_taraz.structs import ErrorMutableStruct

# --- [VALUES] ---------------------------------------------------------------------------

RULES = (ErrorForwardingProperty, ErrorMutableStruct, ErrorPartialAttribute)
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
        from pathlib import Path

        class State:
            number = 9

        class Holder:
            def __init__(self, state: State, path: Path) -> None:
                self.state = state
                self.path = path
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
            def key(self) -> str:
                return self.path.stem

            @property
            def suffix(self) -> str:  # expect: TRZ122 `suffix` `self.path.suffix`
                return self.path.suffix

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

        class Counted:
            def __init__(self, state: State) -> None:
                self.state = state

            @property
            def number(self) -> int:
                return self.state.number

        def total(rows: tuple[Counted | State, ...]) -> int:
            return sum(row.number for row in rows)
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
REPAIRS = frozendict(
    bound=(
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
    )
)

# --- [TESTS] ----------------------------------------------------------------------------


def test_only_mutable_fields_forwarding_properties_and_bound_partials_report(unmatched: tuple[tuple[str, ...], tuple[str, ...]]) -> None:
    """A record lacking `frozen=True` or holding a mutable field, a property returning another object's attribute, and a class attribute holding a `partial` report.

    A nontrivial accessor, a property that names a library value or shares its name with a class a function takes beside its own, and a static or local partial pass.
    """
    assert unmatched == ((), ())


@pytest.mark.parametrize("version", ["3.13"], scope="module")
def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """A class attribute holding a `partial` stays unbound below Python 3.14, where `partial` is no method descriptor."""
    assert repaired[repair] == REPAIRS[repair][1]
