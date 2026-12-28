"""A program under `instrument_process`: its log file and levels, the state it restores, the trace context and exceptions it reads, what it exports and where, a drive that refuses its log, the files it prunes, and its bounded shutdown."""

from collections.abc import Callable, Sequence
from contextlib import AbstractContextManager, ExitStack
from datetime import timedelta
import functools
import gzip
import io
import logging
import os
from pathlib import Path
import secrets
import subprocess
import sys
from textwrap import dedent
import threading
from typing import override, Protocol
import warnings

from expression.collections import seq
import msgspec
from opentelemetry import baggage, trace
from opentelemetry.logs import SeverityNumber
from opentelemetry.proto.collector.trace.v1.trace_service_pb2 import ExportTraceServiceRequest
from opentelemetry.sdk.logs import LogRecordProcessor
from opentelemetry.sdk.logs.export import InMemoryLogRecordExporter, SimpleLogRecordProcessor
from opentelemetry.sdk.trace import SpanProcessor
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
import pytest
import structlog

from rasm.telemetry.process import instrument_process
from rasm.telemetry.settings import LogSettings
from rasm.testing.hosting import Answer, Hosted

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("quiet_telemetry", "log_settings")

# --- [TYPES] ----------------------------------------------------------------------------


class Scope(Protocol):
    """Process scope of the test's folder, each option the `instrument_process` argument of its name."""

    def __call__(
        self,
        *,
        settings: LogSettings = ...,
        packages: Sequence[str] = ...,
        export: bool = ...,
        span_processors: Sequence[SpanProcessor] = ...,
        log_record_processors: Sequence[LogRecordProcessor] = ...,
        shutdown_timeout: timedelta = ...,
    ) -> AbstractContextManager[Callable[[LogSettings], None]]:
        """Returns the scope over the options given, every other option its fixture default."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def _bodies(folder: Path, /) -> list[tuple[object, object]]:
    path = folder / "suite.log"
    return [(line["scope"], line["body"]) for line in map(msgspec.json.Decoder(dict[str, object]).decode, path.read_bytes().splitlines())]


# --- [FIXTURES] -------------------------------------------------------------------------


class _Stuck(SpanProcessor):
    """Span processor whose shutdown blocks until released, as an exporter facing a collector that never answers."""

    def __init__(self) -> None:
        """Holds synchronization events tracking shutdown entry, release, and completion."""
        self.started = threading.Event()
        self.released = threading.Event()
        self.finished = threading.Event()

    @override
    def shutdown(self) -> None:
        self.started.set()
        self.released.wait()
        self.finished.set()


@pytest.fixture
def scope(tmp_path: Path, log_settings: LogSettings) -> Scope:
    """Bind the test folder and fixture defaults to process instrumentation."""
    return functools.partial(instrument_process, tmp_path, service="suite", version="1.2.3", settings=log_settings)


# --- [TESTS] ----------------------------------------------------------------------------


def test_entries_and_records_pass_the_levels_their_loggers_take(scope: Scope, tmp_path: Path) -> None:
    """Loggers of the service and of `packages` pass the settings' level, a logger the filter names its own, and every other logger `WARNING`, structured entries and standard library records alike, into `<service>.log`."""
    with scope(settings=LogSettings(level="info", filter="httpx=debug"), packages=("library",)):
        structlog.get_logger("suite.part").info("own info")
        logging.getLogger("library.part").info("package info")
        logging.getLogger("httpx").debug("filtered debug")
        logging.getLogger("anyio").info("other info")
        logging.getLogger("anyio").warning("other warning")
    assert _bodies(tmp_path) == [("suite.part", "own info"), ("library.part", "package info"), ("httpx", "filtered debug"), ("anyio", "other warning")]


def test_the_yielded_call_applies_other_settings_and_exit_restores_levels(scope: Scope, tmp_path: Path, request: pytest.FixtureRequest) -> None:
    """The call the scope yields moves the loggers to another settings record's level, and exit gives each logger the level it held before entry."""
    held = logging.getLogger("suite.reloaded")
    request.addfinalizer(functools.partial(held.setLevel, held.level))
    held.setLevel(logging.CRITICAL)
    with scope(settings=LogSettings(level="warning"), packages=("suite.reloaded",)) as apply:
        held.info("before")
        apply(LogSettings(level="info"))
        held.info("after")
    assert (_bodies(tmp_path), held.level) == ([("suite.reloaded", "after")], logging.CRITICAL)


def test_exit_restores_the_process_state_entry_changed(scope: Scope) -> None:
    """Root handlers, structlog's configuration, the stdlib logger class, and warning capture are what they were before entry."""
    root = logging.getLogger()
    before = (root.handlers.copy(), structlog.is_configured(), logging.getLoggerClass(), warnings.showwarning)
    with scope():
        assert (structlog.is_configured(), len(root.handlers), warnings.showwarning is before[3]) == (True, len(before[0]) + 1, False)
    assert (root.handlers.copy(), structlog.is_configured(), logging.getLoggerClass(), warnings.showwarning) == before


def test_the_trace_context_and_baggage_a_parent_wrote_are_current_inside_the_scope(scope: Scope, monkeypatch: pytest.MonkeyPatch) -> None:
    """`TRACEPARENT` and `BAGGAGE` from the environment are the remote parent and baggage inside the scope, and gone after it."""
    monkeypatch.setenv("TRACEPARENT", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    monkeypatch.setenv("BAGGAGE", "tenant=north,job=7")
    with scope():
        inside = trace.get_current_span().get_span_context()
        carried = (baggage.get_baggage("tenant"), baggage.get_baggage("job"))
    assert (inside.trace_id, inside.span_id, inside.is_remote) == (0x4BF92F3577B34DA6A3CE929D0E0E4736, 0x00F067AA0BA902B7, True)
    assert carried == ("north", "7")
    assert not trace.get_current_span().get_span_context().is_valid
    assert baggage.get_baggage("tenant") is None


def test_an_unhandled_exception_logs_under_the_service(scope: Scope, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """An exception reaching `sys.excepthook` inside the scope is a `FATAL` line of the service's logger."""
    monkeypatch.setattr(sys, "excepthook", lambda *_: None)
    with scope():
        sys.excepthook(LookupError, LookupError("no frame"), None)
    assert _bodies(tmp_path) == [("suite", "no frame")]


def test_warnings_are_captured_under_py_warnings(scope: Scope, tmp_path: Path) -> None:
    """Python warnings emitted inside the scope are routed to the `py.warnings` logger in the JSON log."""
    with warnings.catch_warnings():
        warnings.simplefilter("always", UserWarning)
        with scope():
            warnings.warn("legacy setting ignored", UserWarning, stacklevel=1)
    entries = _bodies(tmp_path)
    assert len(entries) == 1
    assert entries[0][0] == "py.warnings"
    assert "legacy setting ignored" in str(entries[0][1])


def test_entries_are_exported_and_sdk_diagnostics_are_not(scope: Scope, tmp_path: Path) -> None:
    """Both logging sources export their redacted fields, severity, and trace context. SDK diagnostics reach the log once per call site."""
    exported = InMemoryLogRecordExporter()
    with scope(log_record_processors=(SimpleLogRecordProcessor(exported),)), trace.get_tracer("suite").start_as_current_span("render") as span:
        structlog.get_logger("suite.part").warning("frame late", frame=12, password=secrets.token_urlsafe(), **{"otel.event.name": "frame.delayed"})
        logging.getLogger("suite.part").log(logging.WARNING + 2, "schedule adjusted")
        diagnostic = logging.getLogger("opentelemetry.sdk.trace")
        seq.iter(lambda _: diagnostic.warning("exporter down"))(range(3))
    structured, standard = exported.get_finished_logs()
    assert structured.instrumentation_scope is not None
    assert structured.instrumentation_scope.name == "suite.part"
    record = structured.log_record
    assert (record.body, record.severity_text, record.event_name) == ("frame late", "WARN", "frame.delayed")
    assert {"frame": 12, "password": "[redacted]"}.items() <= (record.attributes or {}).items()
    assert (record.trace_id, record.span_id) == (span.get_span_context().trace_id, span.get_span_context().span_id)
    assert (standard.log_record.body, standard.log_record.severity_number) == ("schedule adjusted", SeverityNumber.WARN3)
    assert _bodies(tmp_path) == [("suite.part", "frame late"), ("suite.part", "schedule adjusted"), ("opentelemetry.sdk.trace", "exporter down")]


@pytest.mark.parametrize(
    "variables,path,headers,encoding",
    [
        ({"OTEL_EXPORTER_OTLP_ENDPOINT": "{base}"}, "/v1/traces", {}, None),
        (
            {"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "{base}/env/traces", "OTEL_EXPORTER_OTLP_TRACES_HEADERS": "x-from-env=yes", "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION": "gzip"},
            "/env/traces",
            {"x-from-env": "yes"},
            "gzip",
        ),
    ],
)
def test_an_endpoint_alone_exports_spans(scope: Scope, hosted: Hosted, monkeypatch: pytest.MonkeyPatch, variables: dict[str, str], path: str, headers: dict[str, str], encoding: str | None) -> None:
    """A stated OTLP endpoint receives each span on leaving, with no variable naming an exporter, by the path, headers, and codec its variables state."""
    base, received = hosted(lambda _: Answer())
    monkeypatch.delenv("OTEL_TRACES_EXPORTER")
    for name, template in variables.items():
        monkeypatch.setenv(name, template.format(base=base))
    with scope(shutdown_timeout=timedelta(seconds=5)), trace.get_tracer("probe").start_as_current_span("render.frame", attributes={"frame": 7}) as span:
        context = span.get_span_context()
    (request,) = received
    assert (request.method, request.path, request.headers.get("content-encoding")) == ("POST", path, encoding)
    assert headers.items() <= request.headers.items()
    envelope = ExportTraceServiceRequest.FromString(request.body if encoding is None else gzip.decompress(request.body))
    (wired,) = (sent for resource in envelope.resource_spans for held in resource.scope_spans for sent in held.spans)
    assert (wired.name, int.from_bytes(wired.trace_id, "big"), int.from_bytes(wired.span_id, "big")) == ("render.frame", context.trace_id, context.span_id)
    assert {attribute.key: attribute.value.int_value for attribute in wired.attributes} == {"frame": 7}


def test_a_process_that_may_export_nothing_goes_on_in_the_trace_it_was_started_in(scope: Scope, hosted: Hosted, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """With export off an endpoint the variables state receives nothing, and log lines hold the ids of the parent's trace."""
    base, received = hosted(lambda _: Answer())
    monkeypatch.delenv("OTEL_TRACES_EXPORTER")
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_ENDPOINT", base)
    monkeypatch.setenv("TRACEPARENT", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    with scope(export=False, shutdown_timeout=timedelta(seconds=5)), trace.get_tracer("suite").start_as_current_span("supervise"):
        logging.getLogger("suite").info("joined")
    line = msgspec.json.decode((tmp_path / "suite.log").read_bytes(), type=dict[str, object])
    assert (line["trace_id"], tuple(received)) == ("4bf92f3577b34da6a3ce929d0e0e4736", ())


def test_otel_sdk_disabled_leaves_providers_recording_and_exporting_nothing(scope: Scope, monkeypatch: pytest.MonkeyPatch) -> None:
    """Setting `OTEL_SDK_DISABLED=true` prevents spans from recording or reaching attached span processors."""
    monkeypatch.setenv("OTEL_SDK_DISABLED", "true")
    exported = InMemorySpanExporter()
    with scope(span_processors=(SimpleSpanProcessor(exported),)), trace.get_tracer("suite").start_as_current_span("skipped") as span:
        valid = span.get_span_context().is_valid
    assert not valid
    assert not exported.get_finished_spans()


def test_unwritable_log_folder_raises_oserror(tmp_path: Path) -> None:
    """Passing a sink under a non-directory file raises `OSError` at scope entry."""
    blocker = tmp_path / "occupied"
    blocker.write_text("file", encoding="utf-8")
    with pytest.raises(OSError, match="occupied"), instrument_process(blocker / "logs", service="suite"):
        pass


@pytest.mark.skipif(sys.platform == "win32", reason="Windows limits no file size")
def test_an_entry_a_full_drive_refuses_goes_to_standard_error(tmp_path: Path) -> None:
    """A log whose drive fills up names its file once on standard error and writes each entry there whole, the program runs on, and the file takes entries again once it can."""
    program = dedent(
        """
        import logging
        from pathlib import Path
        import resource
        import sys

        from rasm.telemetry.process import instrument_process

        sys.dont_write_bytecode = True
        folder = Path(sys.argv[1])
        limits = resource.getrlimit(resource.RLIMIT_FSIZE)
        with instrument_process(folder, service="suite"):
            log = logging.getLogger("suite")
            log.info("before")
            resource.setrlimit(resource.RLIMIT_FSIZE, ((folder / "suite.log").stat().st_size + 40, limits[1]))
            log.info("cut")
            log.info("refused")
            resource.setrlimit(resource.RLIMIT_FSIZE, limits)
            log.info("after")
        """
    )
    ended = subprocess.run((sys.executable, "-c", program, str(tmp_path)), capture_output=True, text=True)
    assert ended.returncode == 0, ended.stderr
    named, *refused = ended.stderr.splitlines()
    assert named.startswith(f"{tmp_path / 'suite.log'} is unwritable. ")
    body = msgspec.json.Decoder(dict[str, object]).decode
    assert [body(line)["body"] for line in refused] == ["cut", "refused"]
    first, *_, last = filter(None, (tmp_path / "suite.log").read_bytes().splitlines())
    assert (body(first)["body"], body(last)["body"]) == ("before", "after")


def test_a_stream_without_a_descriptor_takes_the_log(log_settings: LogSettings) -> None:
    """A stream only Python knows, as a notebook has for standard error, receives entries, and crash tracebacks go where they went before."""
    with io.StringIO() as stream:
        with instrument_process(stream, service="suite", settings=log_settings):
            logging.getLogger("suite").info("kept")
        assert '"body":"kept"' in stream.getvalue()


def test_exit_waits_no_longer_than_the_timeout_for_a_stuck_export(scope: Scope) -> None:
    """A span processor whose shutdown blocks is entered on exit, yet exit returns before that shutdown unblocks."""
    stuck = _Stuck()
    with ExitStack() as cleanup:
        cleanup.callback(stuck.released.set)
        with scope(span_processors=(stuck,), shutdown_timeout=timedelta(milliseconds=40)):
            pass
        assert stuck.started.is_set()
        assert not stuck.finished.is_set()
    assert stuck.finished.wait(timeout=2.0)


def test_processes_with_one_id_on_a_shared_folder_have_a_crash_log_each(scope: Scope, tmp_path: Path) -> None:
    """A second holder of a process id, as another container has, takes the next free file at once, and both are gone after a clean exit."""
    with scope(), scope():
        assert sorted(path.name for path in tmp_path.glob("*.crash.log")) == [f"suite.{os.getpid()}.1.crash.log", f"suite.{os.getpid()}.crash.log"]
    assert not tuple(tmp_path.glob("*.crash.log"))


def test_locked_crash_log_and_dump_survive_peer_process_without_sigsegv(tmp_path: Path) -> None:
    """A live process's locked crash log is untouched by a peer, its non-empty dump survives after exit, and the clean peer removes its own empty crash log."""
    program = dedent(
        """
        import faulthandler
        import os
        from pathlib import Path
        import sys

        from rasm.telemetry.process import instrument_process

        root = Path(sys.argv[1])
        with instrument_process(root, service="suite"):
            print(flush=True)
            if sys.stdin.readline():
                with (root / f"suite.{os.getpid()}.crash.log").open("r+b") as held:
                    faulthandler.dump_traceback(file=held)
                os._exit(0)
        """
    )
    command = (sys.executable, "-c", program, str(tmp_path))
    env = {key: value for key, value in os.environ.items() if key != "PYTHONFAULTHANDLER"}
    with subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as worker, ExitStack() as reap:
        reap.callback(worker.kill)
        assert worker.stdout is not None
        worker.stdout.readline()
        clean = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        worker.communicate("\n")
    assert worker.returncode == 0
    assert clean.returncode == 0, clean.stderr
    assert [path.name for path in tmp_path.glob("*.crash.log")] == [f"suite.{worker.pid}.crash.log"]
    assert "Current thread" in (tmp_path / f"suite.{worker.pid}.crash.log").read_text(encoding="utf-8")


def test_entry_prunes_abandoned_empty_and_oldest_crash_logs_past_retention(scope: Scope, tmp_path: Path) -> None:
    """Entering a scope removes abandoned empty crash logs and keeps only the newest `settings.files` non-empty dumps."""
    (tmp_path / "suite.100001.crash.log").touch()
    for offset in range(1, 4):
        path = tmp_path / f"suite.{100001 + offset}.crash.log"
        path.write_text(f"dump {offset}\n", encoding="utf-8")
        timestamp = 1_700_000_000 + offset * 60
        os.utime(path, (timestamp, timestamp))

    with scope(settings=LogSettings(files=2)):
        pass
    assert sorted(path.name for path in tmp_path.glob("*.crash.log")) == ["suite.100003.crash.log", "suite.100004.crash.log"]
