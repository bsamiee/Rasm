"""Module binding diagnostics follow resolved declarations and preserved ownership."""

from textwrap import dedent

from refurb_taraz.aliases import ErrorAliasedBinding

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorAliasedBinding,)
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

        def counted(rows: Counts, pairs: Pairs[str, int], where: Location) -> int:
            return len(rows) + len(pairs)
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
    )
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_only_bindings_relaying_an_existing_declaration_report(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Reports each relay, renaming import, and renaming `type` statement, and accepts ownership, deferred types, domains, shared instantiations, and snapshots."""
    assert unmatched[case] == ((), ())


def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """Each read of a private relay names the declaration it relays."""
    assert repaired[repair] == REPAIRS[repair][1]
