"""Programs built on `application`: what a command returns, where its lines go, its exit status, its options, its span, and its log."""

from collections.abc import AsyncIterator, Callable, Iterator, Mapping
from contextlib import ExitStack
from datetime import timedelta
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
from opentelemetry import trace
from opentelemetry.sdk.trace import ReadableSpan
import pytest
import sysexits

from rasm.cli.application import application
from rasm.cli.folders import Folders
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("quiet_telemetry")
_ELSEWHERE = Folders.of("elsewhere")

# --- [TYPES] ----------------------------------------------------------------------------


class _Report(msgspec.Struct, frozen=True, kw_only=True):
    face: str
    took: timedelta = timedelta(milliseconds=17)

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
    return application("probe")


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
    "returned,status,results,faults",
    [
        (None, 0, [], []),
        (Ok(0), 0, [], []),
        (Ok(42), 42, [], []),
        (Ok(()), 0, [], []),
        (Ok(_Report(face="Solo")), 0, ['{"face":"Solo","took":"PT0.017S"}'], []),
        (
            Ok((_Report(face="First", took=timedelta(microseconds=1)), _Report(face="Second", took=timedelta(milliseconds=2)))),
            0,
            ['{"face":"First","took":"PT0.000001S"}', '{"face":"Second","took":"PT0.002S"}'],
            [],
        ),
        (Ok(Path(os.fsdecode(b"\xff.png"))), 0, ['"\\udcff.png"'], []),
        (Error(Fault.of(Reason.OUTSIDE, "target", 9, member="field")), sysexits.EX_DATAERR, [], ["target accepts field, not 9"]),
        (Error(Fault.of(Reason.INVALID, "target")), sysexits.EX_DATAERR, [], ["target is invalid"]),
        (Error(Fault.of(Reason.ABSENT, "target", member="field")), sysexits.EX_DATAERR, [], ["target holds no field"]),
        (Error(Fault.of(Reason.UNMET, "target", member="field")), 1, [], ["target misses field"]),
        (Error(Fault.of(Reason.UNREADABLE, "target")), sysexits.EX_NOINPUT, [], ["target is unreadable"]),
        (Error(Fault.of(Reason.UNWRITABLE, "target")), sysexits.EX_CANTCREAT, [], ["target is unwritable"]),
        (Error(Fault.of(Reason.FAILED, "target")), sysexits.EX_SOFTWARE, [], ["target failed"]),
        (
            Error((*Fault.of(Reason.UNREADABLE, "font", "missing"), *Fault.of(Reason.FAILED, "compile", "rejected"), *Fault.of(Reason.UNREADABLE, "font", "missing"))),
            sysexits.EX_NOINPUT,
            [],
            ["font is unreadable. missing", "compile failed. rejected"],
        ),
    ],
)
def test_results_and_distinct_faults_go_to_their_streams_and_decide_the_status(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], returned: object, status: int, results: list[str], faults: list[str]
) -> None:
    """Success prints one JSON line per result, a file name that is no UTF-8 among them, and an integer is the status. Refusal prints distinct faults in first-seen order and ends with the first reason's status."""
    app.default(lambda: returned)
    assert ran() == status
    captured = capsys.readouterr()
    assert (captured.out.splitlines(), captured.err.splitlines()) == (results, faults)


def test_text_escapes_what_the_terminal_has_no_code_for(app: App, ran: Callable[..., object], monkeypatch: pytest.MonkeyPatch) -> None:
    """`--format text` writes `str` of each record, and one the terminal cannot show costs no later one."""
    written = io.BytesIO()
    monkeypatch.setattr(sys, "stdout", io.TextIOWrapper(written, encoding="ascii"))
    app.default(lambda: (_Report(face="سنگ"), _Report(face="Duo")))
    assert ran("--format", "text") == 0
    assert written.getvalue() == b"\\u0633\\u0646\\u06af built\nDuo built\n"


# --- [STATUSES]


def test_a_step_that_raises_beside_others_is_the_error_reported(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch, logged: Callable[[], list[_Line]]
) -> None:
    """A command yielding from inside its task group keeps the result it had and ends with the traceback of the step that raised, which the log holds and closes with its status."""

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
    _started, raised, ended = logged()
    assert "LookupError: no frame" in str(raised.attributes["exception.stacktrace"])
    assert (ended.body, ended.attributes["status"], ended.attributes["results"], ended.attributes["stopped_by"]) == ("Command ended", sysexits.EX_SOFTWARE, 1, "ExceptionGroup")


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
@pytest.mark.parametrize("command", ["app.default(itertools.count)", "@app.default\nasync def draw(): return 'x' * 2**20"], ids=["between-results", "blocked-in-an-event-loop"])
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
def test_results_that_no_longer_fit_end_the_command_with_a_fault(script: Callable[..., subprocess.Popen[bytes]], tmp_path: Path) -> None:
    """Standard output going to a drive that fills up keeps the results it took and counts the whole ones, and the refusal is one line and the status of an unwritable file."""
    limited = "import resource, sys\nsys.dont_write_bytecode = True\nresource.setrlimit(resource.RLIMIT_FSIZE, (6, 6))\napp.default(lambda: ('a', 'b'))"
    with (tmp_path / "results.jsonl").open("wb") as output:
        program = script(limited, "--log-target", "stderr", stdout=output.fileno())
        assert program.stderr is not None
        _started, refused, _fault, ended = program.stderr.read().splitlines()
    assert (program.wait(), refused.startswith(b"standard output is unwritable. ")) == (sysexits.EX_CANTCREAT, True)
    assert (msgspec.json.decode(ended, type=_Line).attributes["results"], (tmp_path / "results.jsonl").read_bytes()) == (1, b'"a"\n"b')


# --- [OPTIONS]


@pytest.mark.parametrize("command,label,relative", [("emit", "alpha", "cache"), ("fetch", "beta", "out/image")])
def test_a_command_runs_in_its_own_span_with_the_folders_the_options_choose(
    app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], logged: Callable[[], list[_Line]], tmp_path: Path, command: str, label: str, relative: str
) -> None:
    """Both sync and async commands receive their folders, one behind a positional argument left out as well, write JSON results, and record their lifecycle and span."""
    spans = list[trace.Span]()

    @app.command
    def emit(label: str, suffix: str = "", folders: Folders = _ELSEWHERE, /) -> Outcome[dict[str, Path | str]]:
        spans.append(trace.get_current_span())
        return Ok({"label": label + suffix, "folder": folders.cache})

    @app.command
    async def fetch(label: str, *, folders: Folders) -> Outcome[tuple[dict[str, Path | str], ...]]:
        await anyio.lowlevel.checkpoint()
        spans.append(trace.get_current_span())
        return Ok(({"label": label, "folder": folders.image},))

    assert ran(command, label, "--cache-dir", str(tmp_path / "cache")) == 0
    captured = capsys.readouterr()
    assert (msgspec.json.Decoder(dict[str, str]).decode_lines(captured.out), captured.err) == ([{"label": label, "folder": str(tmp_path / relative)}], "")
    (span,) = spans
    assert isinstance(span, ReadableSpan)
    assert (span.name, span.status.status_code) == (f"probe {command}", trace.StatusCode.UNSET)
    assert [(line.scope, line.body, line.attributes.get("status")) for line in logged()] == [("probe", "Command started", None), ("probe", "Command ended", 0)]


def test_a_variable_fills_an_option_of_a_command_and_one_every_command_shares(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch) -> None:
    """`PROBE_<OPTION>` reaches both the app of the shared options and the app of the commands, which are two to cyclopts."""
    monkeypatch.setenv("PROBE_FACE", "granite")
    monkeypatch.setenv("PROBE_FORMAT", "text")
    app.default(lambda *, face="unset": face)
    assert (ran(), capsys.readouterr().out) == (0, "granite\n")


def test_a_refused_command_line_is_one_line_and_leaves_nothing(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """An option nobody declared ends with cyclopts' status 2 before any folder or log exists, its message whole and on one line."""
    app.default(lambda: None)
    unknown = f"--{'long' * 40}[red]"
    with pytest.raises(SystemExit) as ended:
        ran(unknown)
    message = capsys.readouterr().err
    assert (ended.value.code, message.count("\n"), unknown in message) == (2, 1, True)
    assert not (tmp_path / "out").exists()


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


def test_a_refused_command_logs_each_fault_and_marks_its_span_with_the_first(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], logged: Callable[[], list[_Line]]) -> None:
    """A refused command writes faults to standard error, logs each one, marks the span `ERROR` with `error.type`, and ends with the first fault's status."""
    spans = list[trace.Span]()

    def refuse() -> Outcome[int]:
        spans.append(trace.get_current_span())
        return Error((*Fault.of(Reason.UNREADABLE, "input", "missing"), *Fault.of(Reason.FAILED, "stage", "halted")))

    app.default(refuse)
    assert ran() == sysexits.EX_NOINPUT
    captured = capsys.readouterr()
    assert (captured.out, captured.err.splitlines()) == ("", ["input is unreadable. missing", "stage failed. halted"])
    (span,) = spans
    assert isinstance(span, ReadableSpan)
    assert (span.status.status_code, span.status.description, dict(span.attributes or {})["error.type"]) == (trace.StatusCode.ERROR, "input is unreadable. missing", "UNREADABLE")
    assert [(line.scope, line.body, *(line.attributes.get(name) for name in ("reason", "subject", "status"))) for line in logged()] == [
        ("probe", "Command started", None, None, None),
        ("probe", "Fault reported", "UNREADABLE", "input", None),
        ("probe", "Fault reported", "FAILED", "stage", None),
        ("probe", "Command ended", None, None, sysexits.EX_NOINPUT),
    ]


def test_an_unknown_log_level_is_a_warning_in_the_log_and_leaves_the_default(app: App, ran: Callable[..., object], logged: Callable[[], list[_Line]]) -> None:
    """A level nobody knows is named with the levels accepted, and the program's own entries stay in its log."""
    app.default(lambda: None)
    assert ran("--log-level", "bogus") == 0
    warned, started, ended = logged()
    assert (warned.body, *(warned.attributes[name] for name in ("setting", "value", "accepted"))) == ("Log level unknown", "level", "bogus", "critical exception error warn warning info debug notset")
    assert (started.body, ended.body) == ("Command started", "Command ended")


def test_a_log_on_standard_error_makes_no_file(app: App, ran: Callable[..., object], capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    """`--log-target stderr` writes the entries there and creates no folder."""
    app.default(lambda: None)
    assert ran("--log-target", "stderr") == 0
    captured = capsys.readouterr()
    assert not captured.out
    assert [(line.scope, line.body, line.attributes.get("status")) for line in msgspec.json.Decoder(_Line).decode_lines(captured.err)] == [
        ("probe", "Command started", None),
        ("probe", "Command ended", 0),
    ]
    assert not (tmp_path / "out").exists()
