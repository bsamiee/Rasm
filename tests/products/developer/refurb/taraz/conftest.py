"""Findings of the Taraz rules a test module names over its case table, from one refurb build per module and Python version, against the `# expect:` markers each case source carries."""

from collections.abc import Callable, Generator, Iterable, Iterator
from contextlib import contextmanager, redirect_stdout
from io import StringIO
from itertools import groupby
from pathlib import Path
import re
import sys
from tokenize import COMMENT, generate_tokens

import pytest
lazy from refurb.error import Error, ErrorCode
lazy from refurb.main import get_source_lines, run_refurb
lazy from refurb.settings import load_settings
lazy from refurb_taraz.edits import applied
lazy from refurb_taraz.fixes import main
lazy from refurb_taraz.rules import Rule

# --- [VALUES] ---------------------------------------------------------------------------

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


@contextmanager
def _workspace(folder: Path, /) -> Generator[pytest.MonkeyPatch]:
    with pytest.MonkeyPatch.context() as patch:
        patch.chdir(folder)
        patch.setattr(sys, "path", sys.path.copy())
        yield patch


def _items(line: int, marker: str, version: str, /) -> Iterator[tuple[int, re.Match[str]]]:
    items = tuple(_ITEM.finditer(marker))
    match items:
        case (_, *_) if "".join(item[0] for item in items) == marker:
            return ((line, item) for item in items if item["version"] in {None, version})
        case _:
            pytest.fail(f"{line}: invalid expectation marker {marker!r}", pytrace=False)


def _matches(item: re.Match[str], error: Error, /) -> bool:
    named = iter(_SPAN.findall(error.msg))
    parts = item["parts"]
    prose = _SPAN.sub("", error.msg)
    column = item["column"]
    return (
        item["code"] == str(ErrorCode.from_error(type(error)))
        and (column is None or int(column) == error.column + 1)
        and all(span in named for span in _SPAN.findall(parts))
        and all(phrase in prose for phrase in _PHRASE.findall(_SPAN.sub("", parts)))
    )


def _missing(line: int, item: re.Match[str], matches: tuple[Error, ...], /) -> str:
    code = item["code"]
    match matches:
        case (_, _, *_):
            columns = ", ".join(str(error.column + 1) for error in matches)
            return f"{line} {code} matches columns {columns}, specify an @column"
        case _:
            column, parts = item["column"], item["parts"]
            location = f"{line}:{int(column)}" if column is not None else str(line)
            return "".join((f"{location} {code}", *(f" `{span}`" for span in _SPAN.findall(parts)), *(f' "{phrase}"' for phrase in _PHRASE.findall(_SPAN.sub("", parts)))))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def version() -> str:
    """Python version refurb types the cases against, the running interpreter's unless a test parametrizes it."""
    return ".".join(map(str, sys.version_info[:2]))


@pytest.fixture(scope="module")
def check_sources(request: pytest.FixtureRequest, version: str) -> Callable[[Path, tuple[Path, ...]], tuple[Error, ...]]:
    """Run the selected installed Refurb checks and surface compiler failures before assertions."""

    def run(folder: Path, files: tuple[Path, ...], /) -> tuple[Error, ...]:
        with _workspace(folder):
            get_source_lines.cache_clear()
            found = run_refurb(load_settings(_arguments(version, request.module.RULES, files)))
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
def findings(sources: frozendict[str, Path], check_sources: Callable[[Path, tuple[Path, ...]], tuple[Error, ...]]) -> frozendict[str, tuple[Error, ...]]:
    """Build all source cases together so cross-module rules can see their imports."""
    files = tuple(sorted(sources.values()))
    found = check_sources(files[0].parent, files)
    paths = frozenset(map(str, files))
    unexpected = tuple(str(error) for error in found if error.filename not in paths)
    assert not unexpected, unexpected
    grouped = {filename: tuple(errors) for filename, errors in groupby(found, key=lambda error: error.filename)}
    return frozendict({case: grouped.get(str(path), ()) for case, path in sources.items()})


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
    with _workspace(folder) as patch, redirect_stdout(StringIO()) as printed:
        patch.setattr(sys, "argv", ["refurb-taraz", *_arguments(version, request.module.RULES, files.values())])
        left = main()
    assert left == 0, printed.getvalue()
    return frozendict({repair: path.read_text(encoding="utf-8") for repair, path in files.items()})


@pytest.fixture
def unmatched(request: pytest.FixtureRequest, version: str, findings: frozendict[str, tuple[Error, ...]], case: str) -> tuple[tuple[str, ...], tuple[str, ...]]:
    """Match each case's inline expectations by version, line, code, optional column and message.

    Each expectation must identify a unique finding. The first expectation to identify a finding claims it.
    Backticks match ordered spans and quoted phrases match the surrounding prose.

    Returns:
        Unmatched expectations and unclaimed findings in source order.
    """
    found = findings[case]
    by_line = {line: tuple(errors) for line, errors in groupby(found, key=lambda error: error.line)}
    candidates = tuple(
        (line, item, tuple(error for error in by_line.get(line, ()) if _matches(item, error)))
        for token in generate_tokens(StringIO(request.module.CASES[case]).readline)
        if token.type == COMMENT and (marker := _MARKER.match(token.string))
        for line, item in _items(token.start[0], marker["items"].strip(), version)
    )
    indexed = tuple(enumerate(candidates))
    claimed = {id(matches[0]): index for index, (_, _, matches) in reversed(indexed) if len(matches) == 1}
    missing = tuple(_missing(line, item, matches) for index, (line, item, matches) in indexed if len(matches) != 1 or claimed[id(matches[0])] != index)
    unexpected = tuple(f"{error.line}:{error.column + 1} {ErrorCode.from_error(type(error))} {error.msg}" for error in found if id(error) not in claimed)
    return missing, unexpected


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_generate_tests(metafunc: pytest.Metafunc) -> None:
    """Collect each source as its own pytest case."""
    match metafunc.module:
        case module if module is not None and "case" in metafunc.fixturenames:
            metafunc.parametrize("case", tuple(module.CASES))
        case module if module is not None and "repair" in metafunc.fixturenames:
            metafunc.parametrize("repair", tuple(module.REPAIRS))
        case _:
            return
