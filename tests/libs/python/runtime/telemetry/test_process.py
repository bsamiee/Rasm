"""One process instrumented by `telemetry.process.instrumented`: its log file and levels, the state it restores, the trace context and exceptions it reads, the records it exports, the files it prunes, and its bounded release."""

from collections import deque
from collections.abc import Callable, Sequence
from contextlib import AbstractContextManager, ExitStack
from datetime import timedelta
import functools
from itertools import starmap
import logging
import os
from pathlib import Path
import secrets
import subprocess
import sys
import threading
from typing import override, Protocol
import warnings

import msgspec
from opentelemetry import baggage, trace
from expression.collections import seq
from opentelemetry.logs import SeverityNumber
from opentelemetry.sdk.logs import LogRecordProcessor
from opentelemetry.sdk.logs.export import InMemoryLogRecordExporter, SimpleLogRecordProcessor
from opentelemetry.sdk.trace import SpanProcessor
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
import pytest
import structlog

from rasm.telemetry import LogSettings
from rasm.telemetry.process import instrumented
from rasm.testing.telemetry import QUIET_OTEL_ENV

# --- [TYPES] ----------------------------------------------------------------------------


class Scope(Protocol):
    """Process scope of the test's folder, each option the `instrumented` argument of its name."""

    def __call__(
        self,
        *,
        settings: LogSettings = ...,
        scopes: Sequence[str] = ...,
        span_processors: Sequence[SpanProcessor] = ...,
        log_record_processors: Sequence[LogRecordProcessor] = ...,
        release: timedelta = ...,
    ) -> AbstractContextManager[Callable[[LogSettings], None]]:
        """Returns the scope over the options given, every other option its fixture default."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("isolated_telemetry")

# --- [SERVICES] -------------------------------------------------------------------------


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


# --- [OPERATIONS] -----------------------------------------------------------------------


def _bodies(folder: Path, /) -> list[tuple[object, object]]:
    path = folder / "suite.log"
    return [(line["scope"], line["body"]) for line in map(msgspec.json.Decoder(dict[str, object]).decode, path.read_bytes().splitlines())]


def test_entries_and_records_pass_the_levels_their_loggers_take(scope: Scope, tmp_path: Path) -> None:
    """Loggers under `scopes` pass the settings' level, a logger the filter names its own, and every other logger `WARNING`, structlog entries and stdlib records alike, into `<service>.log`."""
    with scope(settings=LogSettings(level="info", filter={"httpx": "debug"}), scopes=("suite",)):
        structlog.get_logger("suite.part").info("own info")
        logging.getLogger("httpx").debug("filtered debug")
        logging.getLogger("anyio").info("other info")
        logging.getLogger("anyio").warning("other warning")
    assert _bodies(tmp_path) == [("suite.part", "own info"), ("httpx", "filtered debug"), ("anyio", "other warning")]


def test_the_yielded_call_applies_other_settings_and_exit_restores_levels(scope: Scope, tmp_path: Path) -> None:
    """The call the scope yields moves the scope loggers to another settings record's level, and exit gives each logger the level it held before entry."""
    held = logging.getLogger("suite.reloaded")
    held.setLevel(logging.CRITICAL)
    with scope(settings=LogSettings(level="warning"), scopes=("suite.reloaded",)) as reload:
        held.info("before")
        reload(LogSettings(level="info"))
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
    with scope(scopes=("suite",), log_record_processors=(SimpleLogRecordProcessor(exported),)), trace.get_tracer("suite").start_as_current_span("render") as span:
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


def test_otel_sdk_disabled_leaves_providers_recording_and_exporting_nothing(scope: Scope, monkeypatch: pytest.MonkeyPatch) -> None:
    """Setting `OTEL_SDK_DISABLED=true` prevents spans from recording or reaching attached span processors."""
    monkeypatch.setenv("OTEL_SDK_DISABLED", "true")
    exported = InMemorySpanExporter()
    with scope(span_processors=(SimpleSpanProcessor(exported),)), trace.get_tracer("suite").start_as_current_span("skipped") as span:
        valid = span.get_span_context().is_valid
    assert not valid
    assert not exported.get_finished_spans()


def test_unwritable_log_folder_raises_oserror(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Passing a sink under a non-directory file raises `OSError` at scope entry."""
    deque(starmap(monkeypatch.setenv, QUIET_OTEL_ENV.items()), maxlen=0)
    blocker = tmp_path / "occupied"
    blocker.write_text("file", encoding="utf-8")
    with pytest.raises(OSError, match="occupied"), instrumented(blocker / "logs", service="suite", version="1.2.3", settings=LogSettings(), scopes=()):
        pass


def test_exit_bounds_wait_for_a_stuck_flush_to_release(scope: Scope) -> None:
    """A span processor whose shutdown blocks is entered on exit, yet exit returns before that shutdown unblocks."""
    stuck = _Stuck()
    with ExitStack() as cleanup:
        cleanup.callback(stuck.released.set)
        with scope(span_processors=(stuck,), release=timedelta(milliseconds=40)):
            pass
        assert stuck.started.is_set()
        assert not stuck.finished.is_set()
    assert stuck.finished.wait(timeout=2.0)


def test_locked_crash_log_and_dump_survive_peer_process_without_sigsegv(tmp_path: Path) -> None:
    """A live process's locked crash log is untouched by a peer, its non-empty dump survives after exit, and the clean peer removes its own empty crash log."""
    entered = (
        "import faulthandler, os, sys\n"
        "from pathlib import Path\n"
        "from rasm.telemetry import LogSettings\n"
        "from rasm.telemetry.process import instrumented\n"
        "root = Path(sys.argv[1])\n"
        "scope = instrumented(root, service='suite', version='1.2.3', settings=LogSettings(), scopes=())\n"
        "scope.__enter__()\n"
    )
    dumping = "print(flush=True)\nsys.stdin.readline()\nwith (root / f'suite.{os.getpid()}.crash.log').open('ab') as held:\n    faulthandler.dump_traceback(file=held)\nos._exit(0)\n"
    env = {key: value for key, value in os.environ.items() if not key.startswith(("OTEL_", "PYTHONFAULTHANDLER"))} | QUIET_OTEL_ENV
    with subprocess.Popen([sys.executable, "-c", f"{entered}{dumping}", str(tmp_path)], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as worker:
        assert worker.stdout is not None
        worker.stdout.readline()
        clean = subprocess.run([sys.executable, "-c", f"{entered}scope.__exit__(None, None, None)\n", str(tmp_path)], env=env, capture_output=True, text=True, check=False)
        worker.communicate("\n")
    assert worker.returncode == 0
    assert clean.returncode == 0, clean.stderr
    assert [path.name for path in tmp_path.glob("*.crash.log")] == [f"suite.{worker.pid}.crash.log"]
    assert "Current thread" in (tmp_path / f"suite.{worker.pid}.crash.log").read_text(encoding="utf-8")


def test_entry_prunes_abandoned_empty_and_oldest_crash_logs_past_retention(scope: Scope, tmp_path: Path) -> None:
    """Entering a scope removes abandoned empty crash logs and keeps only the newest `settings.files` non-empty dumps."""
    abandoned_empty = tmp_path / "suite.100001.crash.log"
    oldest = tmp_path / "suite.100002.crash.log"
    middle = tmp_path / "suite.100003.crash.log"
    newest = tmp_path / "suite.100004.crash.log"
    abandoned_empty.write_text("", encoding="utf-8")

    def dated_dump(offset: int, path: Path) -> None:
        path.write_text(f"dump {offset}\n", encoding="utf-8")
        timestamp = 1_700_000_000 + offset * 60
        os.utime(path, (timestamp, timestamp))

    deque(starmap(dated_dump, enumerate((oldest, middle, newest), start=1)), maxlen=0)
    with scope(settings=LogSettings(files=2)):
        pass
    assert sorted(path.name for path in tmp_path.glob("*.crash.log")) == ["suite.100003.crash.log", "suite.100004.crash.log"]


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def scope(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Scope:
    """Bind the test folder and quiet exporter defaults to process instrumentation."""
    deque(starmap(monkeypatch.setenv, QUIET_OTEL_ENV.items()), maxlen=0)
    return functools.partial(instrumented, tmp_path, service="suite", version="1.2.3", settings=LogSettings(), scopes=())
