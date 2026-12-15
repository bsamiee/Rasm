"""TRZ125, TRZ127, TRZ128, and TRZ129 separate discarded iterations, statement control flow, re-exports, and parameter discards from the forms each keeps."""

from textwrap import dedent

from refurb_taraz.control_statements import ErrorControlStatement
from refurb_taraz.discards import ErrorDiscardedIteration
from refurb_taraz.reexports import ErrorReexport
from refurb_taraz.silenced_parameters import ErrorSilencedParameter

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorDiscardedIteration, ErrorControlStatement, ErrorReexport, ErrorSilencedParameter)
CASES = frozendict(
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
    control=dedent("""\
        import sys
        from typing import TYPE_CHECKING, override

        from expression import Error, Ok, Result

        if TYPE_CHECKING:
            from pathlib import Path

        if sys.platform == "win32":
            import msvcrt

        def total(rows: list[int]) -> int:
            found = 0
            for row in rows:  # expect: TRZ127 `for`
                found += row
            return found

        def chosen(flag: bool) -> int:
            if flag:  # expect: TRZ127 `if`
                return 1
            elif not flag:
                return 2
            return 3

        def parsed(text: str) -> Result[int, str]:
            try:
                return Ok(int(text))
            except ValueError as error:
                return Error(str(error))

        class Base:
            def emitted(self, rows: list[int]) -> None: ...

        class Child(Base):
            @override
            def emitted(self, rows: list[int]) -> None:
                for row in rows:
                    print(row)

        if __name__ == "__main__":
            for item in ():
                print(item)
    """),
    exports=dedent("""\
        import json
        from pathlib import Path

        def area() -> int:
            return len(json.dumps(Path()))

        __all__ = ["Path", "area", "json"]  # expect: TRZ128 `Path`; TRZ128 `json`
    """),
    discards=dedent("""\
        def drawn(layout: list[str], context: object) -> None:
            _ = context  # expect: TRZ129 `context`
            layout.append("row")

        def dropped(value: int, extra: int) -> int:
            del extra  # expect: TRZ129 `extra`
            return value

        def used(value: int) -> int:
            _ = value
            return value
    """),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_only_statements_an_expression_or_owner_replaces_report(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Reports discarded iterations, statement control flow, imported exports, and silenced parameters, and accepts copies of held collections, returned iterations, guards, failure handlers, host procedures, and read parameters."""
    assert unmatched[case] == ((), ())
