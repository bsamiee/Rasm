"""Programs built on `application`: what a command returns, where its lines go, its exit status, its options and where they are read from, and its log."""

from collections.abc import AsyncIterator, Callable, Iterator, Mapping
from contextlib import ExitStack
from datetime import timedelta
from enum import StrEnum
import io
import os
from pathlib import Path
import signal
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
    trace_id: str = ""
    attributes: Mapping[str, object] = msgspec.field(default_factory=dict)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def app() -> App:
    """Returns a program no distribution installs, named `probe` after its module."""
    return application("probe", statuses={_Silence.ENDED: sysexits.EX_TEMPFAIL})


@pytest.fixture
def ran(app: App, tmp_path: Path) -> Callable[..., object]:
    """Runs a command line of the program with its log and settings under the test's folder, and returns its exit status."""
    return lambda *tokens: app.meta((*tokens, "--output-dir", str(tmp_path / "out"), "--config-dir", str(tmp_path)), result_action="return_value")


@pytest.fixture
def logged(tmp_path: Path) -> Callable[[], list[_Line]]:
    """Reads the log of the program the test ran."""
    return lambda: msgspec.json.Decoder(_Line).decode_lines((tmp_path / "out" / "log" / "probe.log").read_bytes())


@pytest.fixture
def script(tmp_path: Path) -> Iterator[Callable[..., subprocess.Popen[bytes]]]:
    """Starts a program of its own named `probe`, from the lines registering its command, and ends it with the test."""
    with ExitStack() as started:

        def start(body: str, *tokens: str, stdout: int = subprocess.PIPE) -> subprocess.Popen[bytes]:
            path = tmp_path / "probe.py"
            path.write_text(f"from rasm.cli.application import application\napp = application(__name__)\n{dedent(body)}\napp.meta()\n", encoding="utf-8")
            program = started.enter_context(subprocess.Popen((sys.executable, str(path), *tokens, "--output-dir", str(tmp_path / "out")), stdout=stdout, stderr=subprocess.PIPE))
            started.callback(program.kill)
            return program

        yield start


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
        (Path(os.fsdecode(b"\xff.png")), 0, ['"\\udcff.png"']),
        (Ok(42), 42, []),
        (42, 42, []),
        (False, 1, []),
    ],
    ids=repr,
)
def test_each_value_returned_is_one_line_and_an_integer_is_the_status(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], returned: object, status: int, lines: list[str]
) -> None:
    """A value, an item of a tuple or an item of an iterator is one JSON line where standard output is no terminal, bare or as an outcome, a file name that is no UTF-8 among them."""
    app.default(lambda: returned)
    assert ran() == status
    captured = capsys.readouterr()
    assert (captured.out.splitlines(), captured.err) == (lines, "")


def test_text_escapes_what_the_terminal_has_no_code_for(app: App, ran: Callable[..., object], monkeypatch: pytest.MonkeyPatch) -> None:
    """`--format text` writes `str` of each record, and one the terminal cannot show costs no later one."""
    written = io.BytesIO()
    monkeypatch.setattr(sys, "stdout", io.TextIOWrapper(written, encoding="ascii"))
    app.default(lambda: (_Report(face="سنگ"), _Report(face="Duo")))
    assert ran("--format", "text") == 0
    assert written.getvalue() == b"\\u0633\\u0646\\u06af built\nDuo built\n"


def test_results_are_written_as_they_arrive_and_the_first_fault_decides(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str]) -> None:
    """A command yielding values and faults has each on its stream before it makes the next, goes on after a fault, repeats one an item repeats, and ends with the first one's status."""
    seen: list[tuple[str, str]] = []
    silent = Fault.of(_Silence.ENDED, "judge")

    async def study() -> AsyncIterator[Outcome[str]]:
        for item in (Ok("first"), Error((*silent, *silent)), Error(silent), Error(Fault.of(Reason.UNREADABLE, "photo")), Ok("last")):
            await anyio.lowlevel.checkpoint()
            yield item
            seen.append(capsys.readouterr())

    app.default(study)
    assert ran() == sysexits.EX_TEMPFAIL
    assert seen == [('"first"\n', ""), ("", "judge never answered\n"), ("", "judge never answered\n"), ("", "photo is unreadable\n"), ('"last"\n', "")]


def test_a_command_can_run_an_event_loop_of_its_own(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str]) -> None:
    """Plain code runs outside every loop, so it can start one."""

    async def fetch() -> str:
        await anyio.lowlevel.checkpoint()
        return "fetched"

    app.default(lambda: anyio.run(fetch))
    assert (ran(), capsys.readouterr().out) == (0, '"fetched"\n')


# --- [STATUSES]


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


def test_a_step_that_raises_beside_others_is_the_error_reported(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch, logged: Callable[[], list[_Line]]
) -> None:
    """A command yielding from inside its task group keeps the result it had and ends with the traceback of the step that raised, which the log ties to the same run and closes with its status."""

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

    monkeypatch.setenv("PYTHON_COLORS", "0")
    app.default(study)
    assert ran() == sysexits.EX_SOFTWARE
    captured = capsys.readouterr()
    assert (captured.out, "LookupError: no frame" in captured.err) == ('"first"\n', True)
    started, raised, ended = logged()
    assert "LookupError: no frame" in str(raised.attributes["exception.stacktrace"])
    assert (ended.body, ended.attributes["status"], ended.attributes["results"], ended.attributes["stopped_by"]) == ("Command ended", sysexits.EX_SOFTWARE, 1, "ExceptionGroup")
    assert started.trace_id
    assert {started.trace_id, raised.trace_id, ended.trace_id} == {started.trace_id}


@pytest.mark.skipif(sys.platform == "win32", reason="Windows ends a process without asking it")
@pytest.mark.parametrize("wait", ["await anyio.sleep_forever()", "threading.Event().wait()"], ids=["event-loop", "plain-code"])
def test_a_signal_stops_the_command_once_it_has_cleaned_up(script: Callable[..., subprocess.Popen[bytes]], logged: Callable[[], list[_Line]], wait: str) -> None:
    """A program told to terminate, twice as schedulers do, releases what its command holds, keeps the results it wrote, and says in its log and status what stopped it."""
    program = script(
        f"""
        import sys, threading, time
        import anyio

        @app.default
        {"async " if wait.startswith("await") else ""}def grade(*subjects: str):
            try:
                yield subjects[0]
                {wait}
            finally:
                print("stopping", file=sys.stderr, flush=True)
                time.sleep(0.2)
                print("released", file=sys.stderr, flush=True)
    """,
        "granite",
        "slate",
    )
    assert program.stdout is not None
    assert program.stderr is not None
    assert program.stdout.readline() == b'"granite"\n'
    program.terminate()
    assert program.stderr.readline() == b"stopping\n"
    program.terminate()
    assert (program.wait(), program.stderr.read()) == (128 + signal.SIGTERM, b"released\n")
    started, ended = logged()
    assert (started.body, started.attributes["arguments"]) == ("Command started", {"subjects": ["granite", "slate"]})
    assert {name: ended.attributes[name] for name in ("status", "results", "faults", "stopped_by")} == {"status": 128 + signal.SIGTERM, "results": 1, "faults": 0, "stopped_by": "SIGTERM"}


@pytest.mark.skipif(sys.platform == "win32", reason="Windows ends a process without asking it")
@pytest.mark.parametrize(
    "command",
    ["app.default(itertools.count)", "app.default(lambda: 'x' * 2**20)", "@app.default\nasync def draw(): return 'x' * 2**20"],
    ids=["between-results", "blocked-in-plain-code", "blocked-in-an-event-loop"],
)
def test_a_stopped_command_counts_the_results_its_reader_has(script: Callable[..., subprocess.Popen[bytes]], logged: Callable[[], list[_Line]], command: str) -> None:
    """Wherever a signal lands, the log counts the whole lines that went out, and a reader that has stopped reading keeps nobody from stopping the program."""
    program = script(f"import itertools\n{command}")
    assert program.stdout is not None
    taken = program.stdout.read(1)
    program.terminate()
    assert program.wait() == 128 + signal.SIGTERM
    taken += program.stdout.read()
    assert logged()[-1].attributes["results"] == taken.count(b"\n")


@pytest.mark.skipif(sys.platform == "win32", reason="Windows ends a process without asking it")
def test_a_stopped_command_logs_every_fault_it_counts(script: Callable[..., subprocess.Popen[bytes]], logged: Callable[[], list[_Line]]) -> None:
    """Wherever a signal lands, each fault counted is an entry of the log, and only the line being written can be missing from standard error."""
    program = script("""
        import itertools
        from expression import Error
        from rasm.records.faults import Fault, Reason

        app.default(lambda: itertools.repeat(Error(Fault.of(Reason.FAILED, "judge"))))
    """)
    assert program.stderr is not None
    shown = program.stderr.readline()
    program.terminate()
    shown += program.stderr.read()
    assert program.wait() == 128 + signal.SIGTERM
    entries = logged()
    counted = sum(entry.body == "Fault reported" for entry in entries)
    assert entries[-1].attributes["faults"] == counted
    assert counted - shown.count(b"\n") in {0, 1}


def test_a_reader_that_leaves_ends_the_command_quietly(script: Callable[..., subprocess.Popen[bytes]], logged: Callable[[], list[_Line]]) -> None:
    """A program whose standard output closes stops its iterator, prints nothing, and ends with the status of a closed pipe, which its log names."""
    program = script("import itertools\napp.default(itertools.count)")
    assert program.stdout is not None
    assert program.stderr is not None
    assert program.stdout.readline() == b"0\n"
    program.stdout.close()
    assert (program.stderr.read(), program.wait()) == (b"", 141)
    assert (logged()[-1].attributes["status"], logged()[-1].attributes["stopped_by"]) == (141, "BrokenPipeError")


@pytest.mark.skipif(sys.platform == "win32", reason="Windows has no pipe a program can share without blocking")
def test_a_slow_reader_that_shares_its_pipe_without_blocking_gets_every_result(script: Callable[..., subprocess.Popen[bytes]]) -> None:
    """Standard output a parent opened to never block, as Node does, takes what the command printed itself and each result once its reader has caught up, and the program waits until then."""
    program = script("""
        import os, sys

        @app.default
        def draw():
            os.set_blocking(1, False)
            try:
                while os.write(1, b"-" * 4096):
                    pass
            except BlockingIOError:
                print("full", file=sys.stderr, flush=True)
            print("\\nnote")
            return "x" * 2**20, "last"
    """)
    assert program.stdout is not None
    assert program.stderr is not None
    assert program.stderr.readline() == b"full\n"
    with pytest.raises(subprocess.TimeoutExpired):
        program.wait(timeout=0.5)
    assert program.stdout.read().splitlines()[1:] == [b"note", b'"' + b"x" * 2**20 + b'"', b'"last"']
    assert program.wait() == 0


@pytest.mark.skipif(sys.platform == "win32", reason="Windows limits no file size")
@pytest.mark.parametrize("command,limit,kept,results", [("itertools.count", 4, b"0\n1\n", 2), ("lambda: ('a', 'b')", 6, b'"a"\n"b', 1)], ids=["as-they-arrive", "all-at-once"])
def test_results_that_no_longer_fit_end_the_command_with_a_fault(script: Callable[..., subprocess.Popen[bytes]], tmp_path: Path, command: str, limit: int, kept: bytes, results: int) -> None:
    """Standard output going to a drive that fills up keeps the results it took and counts the whole ones, and the refusal is one line and the status of an unwritable file."""
    limited = f"import itertools, resource, sys\nsys.dont_write_bytecode = True\nresource.setrlimit(resource.RLIMIT_FSIZE, ({limit}, {limit}))\napp.default({command})"
    with (tmp_path / "results.jsonl").open("wb") as output:
        program = script(limited, "--log-target", "stderr", stdout=output.fileno())
        assert program.stderr is not None
        _started, refused, _fault, ended = program.stderr.read().splitlines()
    assert (program.wait(), refused.startswith(b"standard output is unwritable. ")) == (sysexits.EX_CANTCREAT, True)
    assert (msgspec.json.decode(ended, type=_Line).attributes["results"], (tmp_path / "results.jsonl").read_bytes()) == (results, kept)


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


def test_the_command_line_then_a_variable_then_the_settings_file_fills_an_option(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """Options of a command and those every command shares read the same three places, and a variable named like an argument of the shared options stays with the command."""
    (tmp_path / "config.toml").write_text('format = "text"\nface = "file"\nweight = "file"\ntokens = 3\n\n[emit]\nface = "table"\n', encoding="utf-8")
    monkeypatch.setenv("PROBE_FACE", "variable")
    monkeypatch.setenv("PROBE_WEIGHT", "variable")
    app.default(lambda *, face="unset", weight="unset", tokens=0: f"{face} {weight} {tokens}")
    app.command(lambda *, face="unset": face, name="emit")
    assert (ran("--face", "option"), capsys.readouterr().out) == (0, "option variable 3\n")
    monkeypatch.delenv("PROBE_FACE")
    monkeypatch.setenv("PROBE_TOKENS", "4")
    assert (ran(), capsys.readouterr().out) == (0, "file variable 4\n")
    assert (ran("emit"), capsys.readouterr().out) == (0, "table\n")


def test_a_refused_command_line_is_one_line_and_leaves_nothing(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """An option nobody declared ends with cyclopts' status 2 before any folder or log exists, its message whole and on one line."""
    app.default(lambda: None)
    unknown = f"--{'long' * 40}[red]"
    with pytest.raises(SystemExit) as ended:
        ran(unknown)
    message = capsys.readouterr().err
    assert (ended.value.code, message.count("\n"), unknown in message) == (2, 1, True)
    assert not (tmp_path / "out").exists()


def test_a_shell_completes_the_commands_of_every_program(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """`--install-completion` writes the script of the shell stated, which offers the program's commands, and prints its path."""
    app.command(lambda: None, name="grade")
    assert ran("--install-completion", "--shell", "fish", "--output", str(tmp_path / "probe.fish")) == 0
    assert capsys.readouterr().out == f'"{tmp_path / "probe.fish"}"\n'
    assert "grade" in (tmp_path / "probe.fish").read_text(encoding="utf-8")


@pytest.mark.parametrize("module,name", [("probe", "probe"), ("studio.render", "render"), ("studio.grader.cli", "grader")])
def test_a_module_nothing_installs_names_its_program(module: str, name: str) -> None:
    """The entry module of a package names the program after the package."""
    assert application(module).name == (name,)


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


def test_the_log_holds_each_fault_and_what_the_command_came_to(app: App, ran: Callable[..., object], logged: Callable[[], list[_Line]]) -> None:
    """Refusals are entries of the program's log file, and its last entry counts results and faults beside the status."""
    app.default(lambda: ("done", Error((*Fault.of(Reason.UNREADABLE, "input", "missing"), *Fault.of(Reason.FAILED, "stage", "halted")))))
    assert ran() == sysexits.EX_NOINPUT
    names = ("reason", "subject", "status", "results", "faults")
    assert [(line.scope, line.body, *(line.attributes.get(name) for name in names)) for line in logged()] == [
        ("probe", "Command started", None, None, None, None, None),
        ("probe", "Fault reported", "UNREADABLE", "input", None, None, None),
        ("probe", "Fault reported", "FAILED", "stage", None, None, None),
        ("probe", "Command ended", None, None, sysexits.EX_NOINPUT, 1, 2),
    ]


def test_a_log_on_standard_error_makes_no_file(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """`--log-target stderr` writes the entries there and creates no folder."""
    app.default(lambda: None)
    assert ran("--log-target", "stderr") == 0
    assert [line.body for line in msgspec.json.Decoder(_Line).decode_lines(capsys.readouterr().err)] == ["Command started", "Command ended"]
    assert not (tmp_path / "out").exists()
