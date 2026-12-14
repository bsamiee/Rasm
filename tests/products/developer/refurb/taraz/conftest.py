"""Findings of the Taraz rules a test module names over its case table, from one refurb build per module and Python version, against the `# expect:` markers each case source carries."""

from collections.abc import Callable, Iterable
from contextlib import redirect_stdout
from functools import reduce
from io import StringIO
from pathlib import Path
import re
import sys
from tokenize import COMMENT, generate_tokens

import pytest
lazy from refurb.error import Error, ErrorCode
lazy from refurb.main import run_refurb
lazy from refurb.settings import load_settings
lazy from refurb_taraz.edits import applied
lazy from refurb_taraz.fixes import main
lazy from refurb_taraz.rules import Rule

# --- [CONSTANTS] ------------------------------------------------------------------------

_MARKER = re.compile(r"#\s*expect:\s*(?P<items>.*)$")
_ITEM = re.compile(r'(?:(?P<version>\d+\.\d+)\s+)?(?P<code>[A-Z]+\d+)(?:\s+@(?P<column>\d+))?(?P<parts>(?:\s+(?:`[^`]+`|"[^"]+"))*)\s*(?:;\s*|$)')
_SPAN = re.compile(r"`([^`]+)`")
_PHRASE = re.compile(r'"([^"]+)"')

# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(folder: Path, name: str, source: str, /) -> Path:
    path = folder / f"{name}.py"
    path.write_text(source, encoding="utf-8")
    return path


def _arguments(version: str, rules: tuple[type[Error], ...], files: Iterable[Path], /) -> list[str]:
    enabled = (arg for rule in rules for arg in ("--enable", str(ErrorCode.from_error(rule))))
    return ["--python-version", version, "--disable-all", *enabled, *map(str, files), "--", "-n0"]


# --- [COMPOSITION] ----------------------------------------------------------------------


def pytest_generate_tests(metafunc: pytest.Metafunc) -> None:
    """Collect each source as its own pytest case."""
    match metafunc.module:
        case module if module is not None and "case" in metafunc.fixturenames:
            metafunc.parametrize("case", tuple(module.CASES))
        case module if module is not None and "repair" in metafunc.fixturenames:
            metafunc.parametrize("repair", tuple(module.REPAIRS))
        case _:
            return


@pytest.fixture(scope="module")
def version() -> str:
    """Python version refurb types the cases against, the running interpreter's unless a test parametrizes it."""
    return ".".join(map(str, sys.version_info[:2]))


@pytest.fixture(scope="module")
def check_sources(version: str) -> Callable[[Path, tuple[Path, ...], tuple[type[Error], ...]], tuple[Error, ...]]:
    """Run the selected installed Refurb checks and surface compiler failures before assertions."""

    def run(folder: Path, files: tuple[Path, ...], rules: tuple[type[Error], ...]) -> tuple[Error, ...]:
        with pytest.MonkeyPatch.context() as patch:
            patch.chdir(folder)
            patch.setattr(sys, "path", sys.path.copy())
            found = run_refurb(load_settings(_arguments(version, rules, files)))
        failures = tuple(error for error in found if isinstance(error, str))
        match failures:
            case ():
                return tuple(error for error in found if isinstance(error, Error))
            case _:
                pytest.fail("\n".join(failures), pytrace=False)

    return run


@pytest.fixture(scope="module")
def sources(request: pytest.FixtureRequest, tmp_path_factory: pytest.TempPathFactory) -> frozendict[str, Path]:
    """Keep the same source files for analysis and execution."""
    folder = tmp_path_factory.mktemp("refurb")
    return frozendict({case: _written(folder, case, source) for case, source in request.module.CASES.items()})


@pytest.fixture(scope="module")
def findings(
    request: pytest.FixtureRequest, sources: frozendict[str, Path], check_sources: Callable[[Path, tuple[Path, ...], tuple[type[Error], ...]], tuple[Error, ...]]
) -> frozendict[str, tuple[Error, ...]]:
    """Build all source cases together so cross-module rules can see their imports."""
    files = tuple(sorted(sources.values()))
    found = check_sources(files[0].parent, files, request.module.RULES)
    paths = frozenset(map(str, files))
    unexpected = tuple(str(error) for error in found if error.filename not in paths)
    assert not unexpected, unexpected
    return frozendict({case: tuple(error for error in found if error.filename == str(path)) for case, path in sources.items()})


@pytest.fixture(scope="module")
def rewritten(request: pytest.FixtureRequest, findings: frozendict[str, tuple[Error, ...]], tmp_path_factory: pytest.TempPathFactory) -> frozendict[str, Path]:
    """Apply each case's proposed edits to a fresh module for execution."""
    folder = tmp_path_factory.mktemp("rewritten")
    return frozendict({case: _written(folder, case, applied(request.module.CASES[case], (error.edits for error in errors if isinstance(error, Rule)))) for case, errors in findings.items() if errors})


@pytest.fixture(scope="module")
def repaired(request: pytest.FixtureRequest, tmp_path_factory: pytest.TempPathFactory, version: str) -> frozendict[str, str]:
    """Sources the fix command leaves of each repair, run until no edit changes a file, with no finding of the module's rules left."""
    folder = tmp_path_factory.mktemp("repairs")
    files = frozendict({repair: _written(folder, repair, source) for repair, (source, _) in request.module.REPAIRS.items()})
    with pytest.MonkeyPatch.context() as patch, redirect_stdout(StringIO()) as printed:
        patch.chdir(folder)
        patch.setattr(sys, "path", sys.path.copy())
        patch.setattr(sys, "argv", ["refurb-taraz", *_arguments(version, request.module.RULES, files.values())])
        left = main()
    assert left == 0, printed.getvalue()
    return frozendict({repair: path.read_text(encoding="utf-8") for repair, path in files.items()})


@pytest.fixture(scope="module")
def unmatched(request: pytest.FixtureRequest, version: str, findings: frozendict[str, tuple[Error, ...]]) -> frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]]:
    """Pairs each `# expect: [<version>] <code> [@<column>] <`span`|"phrase">...` item with an unpaired finding on its line and code, optionally at a one-based column.

    A finding meets an item when its message names the item's backticked spans in the item's order, a subject before the name it moves to, and holds each quoted phrase in its prose, the phrase telling one kind of message of a code from another.
    A marker off that form stays as its own text, which no finding meets.

    Returns:
        Items no finding met, then findings no item states, of each case, `((), ())` where the case states every finding.
    """

    def said(message: str, spans: tuple[str, ...], phrases: tuple[str, ...], /) -> bool:
        named = iter(_SPAN.findall(message))
        return all(span in named for span in spans) and all(phrase in _SPAN.sub("", message) for phrase in phrases)

    def paired(source: str, found: tuple[Error, ...], /) -> tuple[tuple[str, ...], tuple[str, ...]]:
        def met(state: tuple[tuple[Error, ...], tuple[str, ...]], entry: tuple[int, int | None, str, tuple[str, ...], tuple[str, ...]], /) -> tuple[tuple[Error, ...], tuple[str, ...]]:
            pending, missing = state
            line, column, code, spans, phrases = entry
            match tuple(
                error for error in found if (error.line, str(ErrorCode.from_error(type(error)))) == (line, code) and (column is None or error.column + 1 == column) and said(error.msg, spans, phrases)
            ):
                case (error,) if any(held is error for held in pending):
                    return tuple(held for held in pending if held is not error), missing
                case (first, second, *rest):
                    columns = ", ".join(str(error.column + 1) for error in (first, second, *rest))
                    return pending, (*missing, f"{line} {code} matches columns {columns}, specify an @column")
                case _:
                    location = f"{line}:{column}" if column is not None else str(line)
                    return pending, (*missing, "".join((f"{location} {code}", *(f" `{span}`" for span in spans), *(f' "{phrase}"' for phrase in phrases))))

        def expectations(line: int, items: str) -> tuple[tuple[int, int | None, str, tuple[str, ...], tuple[str, ...]], ...]:
            parsed = tuple(_ITEM.finditer(items))
            match parsed:
                case (_, *_) if "".join(item[0] for item in parsed) == items:
                    return tuple(
                        (line, int(column) if (column := item["column"]) is not None else None, item["code"], tuple(_SPAN.findall(item["parts"])), tuple(_PHRASE.findall(_SPAN.sub("", item["parts"]))))
                        for item in parsed
                        if item["version"] in {None, version}
                    )
                case _:
                    pytest.fail(f"{line}: invalid expectation marker {items!r}", pytrace=False)

        pending, missing = reduce(
            met,
            (
                entry
                for token in generate_tokens(StringIO(source).readline)
                if token.type == COMMENT and (marker := _MARKER.match(token.string))
                for entry in expectations(token.start[0], marker["items"].strip())
            ),
            (found, ()),
        )
        return missing, tuple(f"{error.line}:{error.column + 1} {ErrorCode.from_error(type(error))} {error.msg}" for error in pending)

    return frozendict({case: paired(source, findings[case]) for case, source in request.module.CASES.items()})
