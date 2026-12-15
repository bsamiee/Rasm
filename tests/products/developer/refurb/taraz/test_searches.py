"""TRZ111 distinguishes resolved search owners, absence tests, and first-item reads."""

from textwrap import dedent

from refurb_taraz.blocking_calls import ErrorBlockingCall
from refurb_taraz.existence_tests import ErrorMaterializedTest
from refurb_taraz.listings import ErrorUnorderedEntry
from refurb_taraz.races import ErrorRacingTest
from refurb_taraz.removals import ErrorDiscardedRemovalFailure
from refurb_taraz.searches import ErrorCollectedSearch

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorBlockingCall, ErrorCollectedSearch, ErrorDiscardedRemovalFailure, ErrorMaterializedTest, ErrorRacingTest, ErrorUnorderedEntry)
CASES = frozendict(
    matches=dedent("""\
        from re import compile, findall, finditer

        def selected(text: str) -> tuple[object, ...]:
            pattern = compile(r"([a-z]+)=([0-9]+)")
            return (
                findall("word", text)[0],  # expect: TRZ111 `finditer` "capture shape" "no-match"
                findall("(word)", text)[0],  # expect: TRZ111 `finditer` "capture shape" "no-match"
                pattern.findall(text)[0],  # expect: TRZ111 `finditer` "capture shape" "no-match"
                list(pattern.finditer(text))[0],  # expect: TRZ111 `search` "no-match"
                bool(pattern.findall(text)),  # expect: TRZ111 `search` "existence"
                0 < len(findall("word", text)),  # expect: TRZ111 `search` "existence"
                next(pattern.finditer(text), None),
                any(finditer("word", text)),
                any(findall("()", text)),
            )

        def pair(text: str) -> bool:
            match findall("word", text):
                case [first, second]:
                    return first == second
                case _:
                    return False

        def split(text: str) -> tuple[str, list[str]]:
            first, *rest = findall("word", text)
            return first, rest
    """),
    paths=dedent("""\
        from glob import glob as glob_paths, iglob
        from os import listdir, scandir
        from pathlib import Path

        class Catalog:
            def glob(self, pattern: str) -> tuple[str, ...]:
                return (pattern,)

        def selected(folder: Path, catalog: Catalog) -> tuple[object, ...]:
            return (
                glob_paths("*.log", root_dir=folder)[0],  # expect: TRZ120 "filesystem order"
                next(iglob("*.log", root_dir=folder), None),  # expect: TRZ120 "filesystem order"
                next(folder.rglob("entry.log"), None),  # expect: TRZ120 "filesystem order"
                next(folder.glob("Entry.log", case_sensitive=False), None),  # expect: TRZ120 "filesystem order"
                next(folder.iterdir(), None),  # expect: TRZ120 "filesystem order"
                listdir(folder)[0],  # expect: TRZ120 "filesystem order"
                next(scandir(folder), None),  # expect: TRZ120 "filesystem order"
                list(folder.glob("*.log")).pop(),  # expect: TRZ120 "filesystem order"
                glob_paths(pathname="entry.log", root_dir=folder)[0],
                next(folder.glob(pattern="entry.log"), None),
                sorted(folder.glob("*.log"))[-1],
                catalog.glob("*.log")[0],
            )
    """),
    materialization=dedent("""\
        def queried(rows: list[int], needle: int) -> tuple[bool, ...]:
            return (
                bool([row for row in rows if row > 0]),  # expect: TRZ121 `any(<test> for <item> in <source>)`
                len([row for row in rows if row > 0]) == 0,  # expect: TRZ121 `any(<test> for <item> in <source>)`
                needle in [row + 1 for row in rows],  # expect: TRZ121 `any(<test> for <item> in <source>)`
                any(row > 0 for row in rows),
                len([row for row in rows if row > 0]) == 2,
            )

        def kept(rows: list[int], names: frozenset[str], wanted: list[str]) -> tuple[str, ...]:
            return (
                *(name for name in wanted if name in set(names)),  # expect: TRZ121 "once before the loop"
                *(name for name in wanted for row in rows if name in {str(other) for other in rows if other > row}),  # expect: TRZ121 `any(<test> for <item> in <source>)`
            )
    """),
    decisions=dedent("""\
        import os
        from collections.abc import Callable
        from pathlib import Path

        class Registry:
            def exists(self) -> bool:
                return True

            def read_text(self) -> str:
                return ""

        def local(registry: Registry) -> str:
            if registry.exists():
                return registry.read_text()
            return ""

        def cached(path: Path) -> str:
            if path.exists():  # expect: TRZ126 "Existence test" "races"
                return path.read_text()
            return ""

        def file_mode(path: Path) -> None:
            if path.is_file():
                path.unlink()

        def checked(path: Path) -> str:
            if not os.path.exists(path):  # expect: TRZ126 "Existence test" "races"
                return ""
            return path.read_text()

        def deferred(path: Path) -> Callable[[], str]:
            if path.exists():
                return lambda: path.read_text()
            return str

        def redirected(path: Path, replacement: Path) -> str:
            if path.exists():
                path = replacement
                return path.read_text()
            return ""

        def fallback(path: Path, replacement: Path) -> str:
            if not path.exists():
                return ""
            path = replacement
            return path.read_text()

        def captured(path: Path) -> Callable[[], str]:
            if path.exists():  # expect: TRZ126 "Existence test" "races"
                return lambda text=path.read_text(): text
            return str
    """),
    filesystem_effects=dedent("""\
        from collections.abc import Callable
        from pathlib import Path
        from shutil import rmtree
        from tempfile import gettempdir

        def clear(folder: Path) -> None:
            rmtree(folder, True)  # expect: TRZ110 `ignore_errors=True` "discards every removal failure"
            rmtree(folder, ignore_errors=True)  # expect: TRZ110 `ignore_errors=True` "discards every removal failure"
            rmtree(folder, ignore_errors=False)

        async def ambient() -> str:
            return gettempdir()  # expect: TRZ119 `anyio.gettempdir` "blocks the event loop"

        async def deferred() -> Callable[[], str]:
            return lambda: gettempdir()

        async def eager() -> list[str]:
            return [gettempdir() for _ in range(2)]  # expect: TRZ119 `anyio.gettempdir`

        async def captured() -> Callable[[], str]:
            return lambda folder=gettempdir(): folder  # expect: TRZ119 `anyio.gettempdir`
    """),
)
REPAIRS = frozendict(
    tested=(
        dedent("""\
            import re

            def found(text: str, rows: list[str]) -> tuple[bool, ...]:
                return (
                    bool(re.findall("a", text)),
                    len(re.findall("b", text)) == 0,
                    bool([row for row in rows if row.strip()]),
                    len([row for row in rows if row or text]) == 0,
                )
        """),
        dedent("""\
            import re

            def found(text: str, rows: list[str]) -> tuple[bool, ...]:
                return (
                    bool(re.search("a", text)),
                    re.search("b", text) is None,
                    any(row.strip() for row in rows),
                    not any(row or text for row in rows),
                )
        """),
    ),
    awaited=(
        dedent("""\
            from tempfile import gettempdir

            import anyio

            async def waited() -> str:
                await anyio.sleep(0)
                return gettempdir()
        """),
        dedent("""\
            import anyio

            async def waited() -> str:
                await anyio.sleep(0)
                return await anyio.gettempdir()
        """),
    ),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_search_reports_match_an_observable_cost_or_unspecified_order(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A finding identifies an allocation, a capture contract, or an unspecified order."""
    assert unmatched[case] == ((), ())


def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """An existence test stops at its first match, and a blocking call awaits its event loop's own member."""
    assert repaired[repair] == REPAIRS[repair][1]
