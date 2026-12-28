"""Programs built on `application`: what a command returns, where its lines go, its exit status, its options and variables, and its log."""

from collections.abc import AsyncIterator, Callable, Mapping
from datetime import timedelta
from enum import StrEnum
from pathlib import Path
import subprocess
import sys
from textwrap import dedent
from typing import override

import anyio
from cyclopts import App
from expression import Error, Ok
import msgspec
import pytest
import sysexits

from rasm.cli.application import application
from rasm.cli.folders import Folders
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("quiet_telemetry")

# --- [TYPES] ----------------------------------------------------------------------------


class _Silence(StrEnum):
    ENDED = "{subject} never answered"


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    face: str
    took: timedelta = timedelta(milliseconds=17)
    folder: Path | None = None

    @override
    def __str__(self) -> str:
        return f"{self.face} built"


class _Line(msgspec.Struct, frozen=True, kw_only=True):
    scope: str
    body: str
    attributes: Mapping[str, object] = msgspec.field(default_factory=dict)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def app() -> App:
    """Returns a program no distribution installs, named `probe` after its module."""
    return application("probe", statuses={_Silence.ENDED: sysexits.EX_TEMPFAIL})


@pytest.fixture
def ran(app: App, tmp_path: Path) -> Callable[..., object]:
    """Runs a command line of the program with its log under the test's folder, and returns its exit status."""
    return lambda *tokens: app.meta((*tokens, "--output-dir", str(tmp_path / "out")), result_action="return_value")


# --- [TESTS] ----------------------------------------------------------------------------

# --- [RESULTS]


@pytest.mark.parametrize(
    "returned,status,lines",
    [
        (None, 0, []),
        ("done", 0, ['"done"']),
        (Ok(None), 0, []),
        (Ok(_Report(face="Solo", folder=Path("/srv"))), 0, ['{"face":"Solo","took":"PT0.017S","folder":"/srv"}']),
        (Ok(("a", "b")), 0, ['"a"', '"b"']),
        (iter((1, Ok(2))), 0, ["1", "2"]),
        (Ok(42), 42, []),
        (42, 42, []),
        (False, 1, []),
    ],
    ids=repr,
)
def test_each_value_returned_is_one_line_and_an_integer_is_the_status(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], returned: object, status: int, lines: list[str]
) -> None:
    """A value, an item of a tuple or an item of an iterator is one JSON line where standard output is no terminal, bare or as an outcome."""
    app.default(lambda: returned)
    assert ran() == status
    captured = capsys.readouterr()
    assert (captured.out.splitlines(), captured.err) == (lines, "")


def test_text_is_the_record_as_it_reads(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str]) -> None:
    """`--format text` writes `str` of each record."""
    app.default(lambda: (_Report(face="Solo"), _Report(face="Duo")))
    assert ran("--format", "text") == 0
    assert capsys.readouterr().out == "Solo built\nDuo built\n"


def test_results_are_written_as_they_arrive_and_the_first_fault_decides(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str]) -> None:
    """A command yielding values and faults has each on its stream before it makes the next, goes on after a fault, repeats none, and ends with the first one's status."""
    seen: list[tuple[str, str]] = []

    async def study() -> AsyncIterator[Outcome[str]]:
        for item in (Ok("first"), Error(Fault.of(_Silence.ENDED, "judge")), Error(Fault.of(_Silence.ENDED, "judge")), Error(Fault.of(Reason.UNREADABLE, "photo")), Ok("last")):
            await anyio.lowlevel.checkpoint()
            yield item
            seen.append(capsys.readouterr())

    app.default(study)
    assert ran() == sysexits.EX_TEMPFAIL
    assert seen == [('"first"\n', ""), ("", "judge never answered\n"), ("", ""), ("", "photo is unreadable\n"), ('"last"\n', "")]


@pytest.mark.parametrize(
    "reason,status",
    [
        (Reason.OUTSIDE, sysexits.EX_DATAERR),
        (Reason.INVALID, sysexits.EX_DATAERR),
        (Reason.ABSENT, sysexits.EX_DATAERR),
        (Reason.UNMET, 1),
        (Reason.UNREADABLE, sysexits.EX_NOINPUT),
        (Reason.UNWRITABLE, sysexits.EX_CANTCREAT),
        (Reason.FAILED, sysexits.EX_SOFTWARE),
        (_Silence.ENDED, sysexits.EX_TEMPFAIL),
    ],
)
def test_a_reason_has_the_status_the_program_or_the_library_gives_it(app: App, ran: Callable[..., object], reason: StrEnum, status: int) -> None:
    """A refused input, a missed requirement and work that never finished end with different statuses."""
    app.default(lambda: Error(Fault.of(reason, "target", member="field")))
    assert ran() == status


def test_an_exception_prints_its_traceback_and_ends_with_its_own_status(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """An exception a command raises is told apart from a missed requirement, and its log entry holds it too."""

    def crash() -> None:
        raise LookupError("no frame")

    app.default(crash)
    with pytest.raises(SystemExit) as ended:
        ran()
    assert (ended.value.code, type(ended.value.__cause__)) == (sysexits.EX_SOFTWARE, LookupError)
    assert "LookupError: no frame" in capsys.readouterr().err
    assert [line.body for line in msgspec.json.Decoder(_Line).decode_lines((tmp_path / "out" / "log" / "probe.log").read_bytes())] == ["no frame"]


def test_a_step_that_raises_beside_others_is_the_error_reported(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str]) -> None:
    """A command yielding from inside its task group keeps the result it had, and the program ends with the error a sibling step raised."""

    async def fail(started: anyio.Event) -> None:
        await started.wait()
        raise LookupError("no frame")

    async def study() -> AsyncIterator[str]:
        written = anyio.Event()
        async with anyio.create_task_group() as steps:
            steps.start_soon(fail, written)
            yield "first"  # ruff: ignore[yield-in-context-manager-in-async-generator]
            written.set()
            await anyio.sleep_forever()

    app.default(study)
    with pytest.raises(SystemExit) as ended:
        ran()
    assert ended.value.code == sysexits.EX_SOFTWARE
    assert pytest.RaisesGroup(LookupError).matches(ended.value.__cause__)
    captured = capsys.readouterr()
    assert (captured.out, "LookupError: no frame" in captured.err) == ('"first"\n', True)


def test_a_reader_that_leaves_ends_the_command_quietly(tmp_path: Path) -> None:
    """A program whose standard output closes stops its iterator, prints no traceback, and ends with zero."""
    script = tmp_path / "endless.py"
    script.write_text(
        dedent(
            """
            from itertools import count
            from rasm.cli.application import application

            app = application(__name__)
            app.default(count)
            app.meta(("--log-target", "stderr", "--log-level", "error"))
            """
        ),
        encoding="utf-8",
    )
    with subprocess.Popen((sys.executable, str(script)), stdout=subprocess.PIPE, stderr=subprocess.PIPE) as program:
        assert program.stdout is not None
        assert program.stderr is not None
        assert program.stdout.readline() == b"0\n"
        program.stdout.close()
        errors = program.stderr.read()
    assert (program.returncode, errors) == (0, b"")


# --- [OPTIONS]


def test_a_command_receives_the_folders_the_options_choose(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """A `Folders` parameter is supplied to sync and async commands and stays out of the options."""

    @app.command
    def emit(*, folders: Folders) -> Path:
        return folders.cache

    @app.command
    async def fetch(*, folders: Folders) -> Path:
        await anyio.lowlevel.checkpoint()
        return folders.state

    assert (ran("emit", "--cache-dir", str(tmp_path / "c")), ran("fetch", "--state-dir", str(tmp_path / "s"))) == (0, 0)
    assert capsys.readouterr().out.splitlines() == [f'"{tmp_path / "c"}"', f'"{tmp_path / "s"}"']
    with pytest.raises(SystemExit):
        ran("emit", "--folders", "x")


def test_variables_fill_the_options_of_a_command_and_the_shared_ones(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch) -> None:
    """`PROBE_<OPTION>` reaches both, and the command line wins."""
    app.default(lambda *, output="unset", face="unset": f"{output} {face}")
    for name, value in {"OUTPUT": "variable", "FACE": "variable", "FORMAT": "text"}.items():
        monkeypatch.setenv(f"PROBE_{name}", value)
    assert ran("--face", "option") == 0
    assert capsys.readouterr().out == "variable option\n"


def test_a_refused_command_line_is_one_line_and_leaves_nothing(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """An option nobody declared ends with cyclopts' status 2 before any folder or log exists, its message whole and on one line."""
    app.default(lambda: None)
    unknown = f"--{'long' * 40}[red]"
    with pytest.raises(SystemExit) as ended:
        ran(unknown)
    message = capsys.readouterr().err
    assert (ended.value.code, message.count("\n"), unknown in message) == (2, 1, True)
    assert not (tmp_path / "out").exists()


def test_the_distribution_names_describes_and_versions_its_program(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """The console script loading the module gives the name, and its distribution the summary and version."""
    installed = tmp_path / "studio_grader-3.1.0.dist-info"
    installed.mkdir()
    (installed / "METADATA").write_text("Metadata-Version: 2.4\nName: studio-grader\nVersion: 3.1.0\nSummary: Grades pictures\n", encoding="utf-8")
    (installed / "entry_points.txt").write_text("[console_scripts]\nstudio-grade = studio.grader.cli:app.meta\n", encoding="utf-8")
    monkeypatch.syspath_prepend(tmp_path)
    found = application("studio.grader.cli")
    assert (found.name, found.help, found.version) == (("studio-grade",), "Grades pictures", "3.1.0")


# --- [LOG]


@pytest.mark.parametrize(
    "folder,variables,status,prefix",
    [
        ("occupied", {}, sysexits.EX_CANTCREAT, "{folder}/log is unwritable."),
        ("out", {"OTEL_TRACES_EXPORTER": "nonexistent"}, sysexits.EX_DATAERR, "telemetry configuration is invalid."),
        ("out", {"OTEL_CONFIG_FILE": "occupied"}, sysexits.EX_DATAERR, "telemetry configuration is invalid."),
    ],
)
def test_a_log_that_cannot_open_ends_the_program_before_its_command(
    app: App, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], folder: str, variables: dict[str, str], status: int, prefix: str
) -> None:
    """An occupied log folder, an exporter nobody installed, and a configuration file OpenTelemetry refuses each end in one line."""
    (tmp_path / "occupied").write_text("file_format: '0.0'\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    for name, value in variables.items():
        monkeypatch.setenv(name, value)
    app.default(lambda: "never")
    assert app.meta(("--output-dir", str(tmp_path / folder)), result_action="return_value") == status
    captured = capsys.readouterr()
    assert (captured.out, captured.err.startswith(prefix.format(folder=tmp_path / folder)), captured.err.count("\n")) == ("", True, 1)


def test_the_log_holds_each_fault_and_the_status(app: App, ran: Callable[..., object], tmp_path: Path) -> None:
    """Refusals and the end of the command are entries of the program's log file."""
    app.default(lambda: Error((*Fault.of(Reason.UNREADABLE, "input", "missing"), *Fault.of(Reason.FAILED, "stage", "halted"))))
    assert ran() == sysexits.EX_NOINPUT
    entries = msgspec.json.Decoder(_Line).decode_lines((tmp_path / "out" / "log" / "probe.log").read_bytes())
    assert [(line.scope, line.body, line.attributes.get("reason"), line.attributes.get("subject"), line.attributes.get("status")) for line in entries] == [
        ("probe", "Command refused", "UNREADABLE", "input", None),
        ("probe", "Command refused", "FAILED", "stage", None),
        ("probe", "Command ended", None, None, sysexits.EX_NOINPUT),
    ]


def test_a_log_on_standard_error_makes_no_file(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """`--log-target stderr` writes the entries there and creates no folder."""
    app.default(lambda: None)
    assert ran("--log-target", "stderr") == 0
    assert [line.body for line in msgspec.json.Decoder(_Line).decode_lines(capsys.readouterr().err)] == ["Command ended"]
    assert not (tmp_path / "out").exists()
