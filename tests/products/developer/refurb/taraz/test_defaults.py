"""TRZ102: keyword arguments restating the literal default a same-module function or a `msgspec.Struct` field declares, which a caller can omit with no change to what the call returns or prints."""

from pathlib import Path
from runpy import run_path
from textwrap import dedent

import pytest
from refurb_taraz.defaults import ErrorRestatedDefault

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorRestatedDefault,)
CASES = frozendict(
    declared=dedent("""\
        import textwrap
        import msgspec
        from typing import override

        WIDTH = 80

        def framed(text: str, *, width: int = 80, height: int = WIDTH) -> str:
            return text.center(width + height)

        def counted(width: int = 80, /, **keywords: int) -> int:
            return width + keywords["width"]

        class Frame(msgspec.Struct, frozen=True, kw_only=True):
            width: int = 80

        class Observed(msgspec.StructMeta):
            @override
            def __call__(cls, *args: object, **fields: object) -> object:
                print(fields)
                return super().__call__(*args, **fields)

        class ObservedFrame(msgspec.Struct, metaclass=Observed, kw_only=True):
            width: int = 80

        class Generic[T](msgspec.Struct, kw_only=True):
            value: T
            width: int = 80

        print(framed("title", width=80))  # expect: TRZ102 `width=80` `framed`
        print(Frame(width=80))  # expect: TRZ102 `width=80` `Frame`
        print(Generic[int](value=1, width=80))  # expect: TRZ102 `width=80` `Generic`
        framed("title", width=60, height=WIDTH)
        counted(width=80)
        ObservedFrame(width=80)
        textwrap.shorten("title text", 5, placeholder=" [...]")
    """),
    resolved=dedent("""\
        from typing import final, overload
        import msgspec

        def framed(*, width: int = 80) -> int:
            return width

        class Service:
            def framed(self, *, width: int = 80) -> int:
                return width

            @final
            def fixed(self, *, width: int = 80) -> int:
                return width

        class Frame(msgspec.Struct, kw_only=True):
            width: int = 80
            title: str = msgspec.field(default="Title")

        class Required(Frame, kw_only=True):
            width: int

        class Changed(Frame, kw_only=True):
            width: int = 60

        class Factory(Frame, kw_only=True):
            width: int = msgspec.field(default_factory=int)

        @final
        class Tools:
            @staticmethod
            def static(*, width: int = 80) -> int:
                return width

            @classmethod
            def classed(cls, *, width: int = 80) -> int:
                return width

        @overload
        def sized(value: int, *, width: int = 80) -> int: ...
        @overload
        def sized(value: str, *, width: int = 80) -> str: ...
        def sized(value: int | str, *, width: int = 90) -> int | str:
            return value

        alias = framed
        Other = Frame
        print(alias(width=80))  # expect: TRZ102 `width=80` `framed`
        print(Other(width=80))  # expect: TRZ102 `width=80` `Frame`
        Service().framed(width=80)
        print(Service().fixed(width=80))  # expect: TRZ102 `width=80` `fixed`
        Required(width=80)
        Changed(width=80)
        Factory(width=80)
        print(Tools.static(width=80))  # expect: TRZ102 `width=80` `static`
        print(Tools.classed(width=80))  # expect: TRZ102 `width=80` `classed`
        print(t"{framed(width=80)}".values)  # expect: TRZ102 `width=80` `framed`
        print(Changed(width=60, title="Title"))  # expect: TRZ102 `width=60` `Changed`; TRZ102 `title="Title"` `Changed`
        sized(1, width=80)
        print(sized("title", width=90))  # expect: TRZ102 `width=90` `sized`
    """),
    wrapped=dedent("""\
        from collections.abc import Callable

        def plain(*, width: int = 80) -> int:
            return width

        def observed[**P, R](function: Callable[P, R]) -> Callable[P, R]:
            def wrapped(*args: P.args, **kwargs: P.kwargs) -> R:
                print("width" in kwargs, plain(width=80))  # expect: TRZ102 `width=80` `plain`
                return function(*args, **kwargs)
            return wrapped

        @observed
        def framed(*, width: int = 80) -> int:
            return width

        def observer(**keywords: int) -> int:
            return len(keywords)

        alias = framed
        framed(width=80)
        alias(width=80)

        def reassigned() -> int:
            local = plain
            local = observer
            return local(width=80)

        reassigned()

        def forwarded(options: dict[str, int]) -> int:
            return plain(width=80, **options)
    """),
)
REPAIRS = frozendict(
    restated=(
        dedent("""\
            def scaled(value: int, *, factor: int = 2, offset: int = 0) -> int:
                return value * factor + offset

            print(scaled(3, factor=2), scaled(3, factor=5, offset=0))
            print(
                scaled(
                    4,
                    # Doubles.
                    factor=2,  # restated
                    offset=1,
                )
            )
        """),
        dedent("""\
            def scaled(value: int, *, factor: int = 2, offset: int = 0) -> int:
                return value * factor + offset

            print(scaled(3), scaled(3, factor=5))
            print(
                scaled(
                    4,
                    offset=1,
                )
            )
        """),
    )
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_a_keyword_restating_the_literal_default_its_call_resolves_to_reports(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A function keyword and a struct field equal to their literal default report, through every declaration a call resolves to.

    Aliases, final methods and final classes, overload implementations, struct subclasses, and template interpolations report.
    A changed value, a non-literal or factory default, a keyword a variadic parameter takes, a struct whose metaclass observes its fields, another module's default, an overridable method, a required field, a decorated function, and a rebound name pass.
    """
    assert unmatched[case] == ((), ())


def test_omitting_restatements_preserves_results_and_observable_keywords(sources: frozendict[str, Path], rewritten: frozendict[str, Path], case: str, capsys: pytest.CaptureFixture[str]) -> None:
    """A wrapper or metaclass can observe even an argument equal to its default."""
    assert rewritten[case].read_bytes() != sources[case].read_bytes()
    run_path(str(sources[case]))
    before = capsys.readouterr()
    run_path(str(rewritten[case]))
    assert capsys.readouterr() == before


def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """Each restated keyword goes with its separator, or with its line and the comments on it."""
    assert repaired[repair] == REPAIRS[repair][1]
