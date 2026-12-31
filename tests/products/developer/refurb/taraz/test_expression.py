"""TRZ101 and TRZ117: `Result` error types other than the package fault, and values iterated while they can hold `Nothing` or `Error`."""

from textwrap import dedent

from refurb_taraz.faults import ErrorUntypedFault
from refurb_taraz.iterated_absence import ErrorIteratedAbsence

# --- [VALUES] ---------------------------------------------------------------------------

RULES = (ErrorUntypedFault, ErrorIteratedAbsence)

CASES = frozendict(
    error_types=dedent("""\
        from collections.abc import AsyncGenerator
        from typing import overload
        import msgspec
        from expression import Error, Result

        class Fault(msgspec.Struct, frozen=True, kw_only=True):
            subject: str

        type Faults = tuple[Fault, *tuple[Fault, ...]]
        type Outcome[T] = Result[T, Faults]
        type Nested = Fault | tuple[Nested, ...]
        type Checked = Result[int, Exception]  # expect: TRZ101 `Checked` `Exception`
        type Mixed = Result[int, tuple[Fault, str, *tuple[str | BaseException, ...]]]  # expect: TRZ101 `Mixed` `str`; TRZ101 `Mixed` `BaseException`
        type Generic[E] = Result[int, E]
        type Partial[E] = Result[int, str | E]  # expect: TRZ101 `Partial` `str`
        type Fixed = Partial[Exception]  # expect: TRZ101 `Fixed` `Exception`
        type Optional = Result[int, str] | None  # expect: TRZ101 `Optional` `str`

        def parsed(text: str) -> Outcome[int]:
            return Error((Fault(subject=text),))

        def counted(text: str) -> Result[int, Faults | Nested]:
            return Error((Fault(subject=text),))

        def described(text: str) -> Result[int, str]:  # expect: TRZ101 `described` `str`
            return Error(text)

        async def awaited(text: str) -> Generic[str]:  # expect: TRZ101 `awaited` `str`
            return Error(text)

        async def streamed(text: str) -> AsyncGenerator[int, str]:
            yield len(text)

        def fixed(text: str) -> Fixed:
            return Error(Exception(text))

        @overload
        def measured(text: str) -> Result[int, Exception]: ...  # expect: TRZ101 `measured` `Exception`

        @overload
        def measured(text: bytes) -> Result[int, Exception]: ...  # expect: TRZ101 `measured` `Exception`

        def measured(text: str | bytes) -> Result[int, Exception]:  # expect: TRZ101 `measured` `Exception`
            return Error(Exception(text))
    """),
    iterated=dedent("""\
        from collections.abc import Callable, Iterable, Iterator
        from expression import EffectError, Option, Result, Some
        import pytest

        def traced[**P, R](function: Callable[P, R]) -> Callable[P, R]:
            return function

        @traced
        def total(values: Iterable[int]) -> int:
            return sum(values)

        def read(found: Option[int], outcome: Result[int, int], origin: tuple[int, ...] | Option[str]) -> None:
            for value in found:  # expect: TRZ117 `found` `Nothing`
                print(value)
            print(*outcome, tuple(found))  # expect: TRZ117 `outcome` `Error`; TRZ117 `found` `Nothing`
            print(str(found), repr(outcome))
            print(sum(found))  # expect: TRZ117 `found` `Nothing`
            print(total(found))  # expect: TRZ117 `found` `Nothing`
            print(1 in found, 2 not in outcome)  # expect: TRZ117 `found` `Nothing`; TRZ117 `outcome` `Error`
            first, second = found  # expect: TRZ117 `found` `Nothing`
            print(first, second)
            if isinstance(origin, tuple):
                first, *rest = origin
                print(first, rest)
            match found:
                case Some() as held:
                    print(*held, *found.to_list())
            with pytest.raises(EffectError):
                print(*found)

        def delegated(found: Option[int]) -> Iterator[int]:
            yield from found  # expect: TRZ117 `found` `Nothing`

        def consumed(found: Option[int]) -> Iterator[int]:
            yield from found.to_list()
    """),
)

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_misused_result_or_option_reports_where_it_is_declared_or_iterated(unmatched: str) -> None:
    """Text and exception errors report where declared, and an `Option` or `Result` reports where iterated.

    Each rejected type reports once at the alias or function stating it, an alias reporting only the types it adds to the alias it specializes, and a function returning a reported alias, the package fault, or a recursive fault union passes.
    A loop, a star unpacking, and an iterable parameter over an `Option` or `Result` report, and a parameter taking the `Option` itself, a value a pattern narrowed, or an iteration expected to raise passes.
    """
    assert not unmatched, unmatched
