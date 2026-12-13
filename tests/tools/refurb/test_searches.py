"""RASM111 distinguishes resolved search owners, absence tests, and first-item reads."""

from textwrap import dedent

import pytest

from rasm.refurb.searches import ErrorCollectedSearch
from rasm.refurb.statements import ErrorStatementForm

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorCollectedSearch, ErrorStatementForm)
CASES = frozendict(
    matches=dedent("""\
        from re import compile, findall, finditer

        def selected(text: str) -> tuple[object, ...]:
            pattern = compile(r"([a-z]+)=([0-9]+)")
            return (
                findall("word", text)[0],  # expect: RASM111 `finditer` "capture shape" "no-match"
                findall("(word)", text)[0],  # expect: RASM111 `finditer` "capture shape" "no-match"
                pattern.findall(text)[0],  # expect: RASM111 `finditer` "capture shape" "no-match"
                list(pattern.finditer(text))[0],  # expect: RASM111 `search` "no-match"
                bool(pattern.findall(text)),  # expect: RASM111 `search` "existence"
                0 < len(findall("word", text)),  # expect: RASM111 `search` "existence"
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
                glob_paths("*.log", root_dir=folder)[0],  # expect: RASM111 "filesystem order"
                next(iglob("*.log", root_dir=folder), None),  # expect: RASM111 "filesystem order"
                next(folder.rglob("entry.log"), None),  # expect: RASM111 "filesystem order"
                next(folder.glob("Entry.log", case_sensitive=False), None),  # expect: RASM111 "filesystem order"
                next(folder.iterdir(), None),  # expect: RASM111 "filesystem order"
                listdir(folder)[0],  # expect: RASM111 "filesystem order"
                next(scandir(folder), None),  # expect: RASM111 "filesystem order"
                list(folder.glob("*.log")).pop(),  # expect: RASM111 "filesystem order"
                glob_paths(pathname="entry.log", root_dir=folder)[0],
                next(folder.glob(pattern="entry.log"), None),
                sorted(folder.glob("*.log"))[-1],
                catalog.glob("*.log")[0],
            )
    """),
    materialization=dedent("""\
        def queried(rows: list[int], needle: int) -> tuple[bool, ...]:
            return (
                bool([row for row in rows if row > 0]),  # expect: RASM111 `any(<test> for <item> in <source>)`
                len([row for row in rows if row > 0]) == 0,  # expect: RASM111 `any(<test> for <item> in <source>)`
                needle in [row + 1 for row in rows],  # expect: RASM111 `any(<test> for <item> in <source>)`
                any(row > 0 for row in rows),
                len([row for row in rows if row > 0]) == 2,
            )
    """),
    decisions=dedent("""\
        import os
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
            if path.exists():  # expect: RASM114 "Existence test" "races"
                return path.read_text()
            return ""

        def file_mode(path: Path) -> None:
            if path.is_file():
                path.unlink()

        def checked(path: Path) -> str:
            if not os.path.exists(path):  # expect: RASM114 "Existence test" "races"
                return ""
            return path.read_text()
    """),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("case", tuple(CASES))
def test_search_reports_match_an_observable_cost_or_unspecified_order(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A finding identifies an allocation, a capture contract, or an unspecified order."""
    assert unmatched[case] == ((), ())
