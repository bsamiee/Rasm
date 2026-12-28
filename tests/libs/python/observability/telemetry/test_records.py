"""JSON lines the handler writes for standard library records and structured entries, the loggers writing them, another program's output as entries, and the levels of the log settings."""

from collections.abc import Callable, Iterator
from contextlib import closing
from functools import partial, reduce
import inspect
import io
import logging
import os
from pathlib import Path
import socket

from expression.collections import seq
from hypothesis import given, strategies
import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest
import structlog
from structlog.contextvars import bound_contextvars
from structlog.stdlib import BoundLogger
from structlog.typing import EventDict, WrappedLogger

from rasm.telemetry.logs import logger, relay_output
from rasm.telemetry.settings import LogSettings

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("log_settings")
_JSON = msgspec.json.Decoder(dict[str, object])

# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECORDS]


def test_a_record_is_one_line_in_the_log_record_order(handler: logging.Handler, entries: Callable[[], Iterator[dict[str, object]]], tracing: TracerProvider) -> None:
    """A stdlib warning at a fixed time inside a span writes, in order, its UTC time to the millisecond, `WARN` severity 13, interpolated body, logger scope, span context, attributes, and resource."""
    record = logging.LogRecord("suite.part", logging.WARNING, "/srv/part.py", 7, "%d of %s", (3, "frames"), None, func="rendered")
    record.created, record.msecs = 1584713566.123, 123
    with tracing.get_tracer("suite").start_as_current_span("render") as span:
        handler.handle(record)
    (line,) = entries()
    assert list(line) == ["timestamp", "severity_text", "severity_number", "body", "scope", "trace_id", "span_id", "trace_flags", "attributes", "resource"]
    assert (line["timestamp"], line["severity_text"], line["severity_number"], line["body"], line["scope"]) == ("2020-03-20T14:12:46.123Z", "WARN", 13, "3 of frames", "suite.part")
    assert (line["trace_id"], line["span_id"], line["trace_flags"]) == (
        f"{span.get_span_context().trace_id:032x}",
        f"{span.get_span_context().span_id:016x}",
        f"{span.get_span_context().trace_flags:02x}",
    )
    assert line["attributes"] == {"code.file.path": "/srv/part.py", "code.line.number": 7, "code.function.name": "rendered"}
    assert line["resource"] == {"service.name": "suite", "service.version": "1.2.3", "host.name": socket.gethostname(), "process.pid": os.getpid()}


def test_a_record_outside_a_span_and_without_a_level_holds_neither(handler: logging.Handler, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """A record with level 0 outside every span is `UNSPECIFIED` severity 0 and writes no trace context."""
    handler.handle(logging.makeLogRecord({"msg": "bare", "levelno": 0, "name": "suite"}))
    (line,) = entries()
    assert (line["severity_text"], line["severity_number"]) == ("UNSPECIFIED", 0)
    assert not {"trace_id", "span_id", "trace_flags"} & line.keys()


def test_an_entry_writes_its_fields_its_event_name_and_its_call_site(log: BoundLogger, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """A bound logger's entry writes its fields under `attributes` beside the file, line, and function of the call, and its `otel.event.name` as `event_name` after the body."""
    called = inspect.stack(context=0)[0]
    log.info("saved", frames=48, **{"otel.event.name": "Saved"})
    (line,) = entries()
    assert list(line)[:5] == ["timestamp", "severity_text", "severity_number", "body", "event_name"]
    assert (line["body"], line["event_name"], line["scope"]) == ("saved", "Saved", "suite.entries")
    assert line["attributes"] == {"frames": 48, "code.file.path": __file__, "code.line.number": called.lineno + 1, "code.function.name": called.function}


@pytest.mark.parametrize(
    "field,redacted",
    [
        ("password", True),
        ("db.passwd", True),
        ("client_secret", True),
        ("Authorization", True),
        ("Cookie", True),
        ("apiKey", True),
        ("private-key", True),
        ("auth.token", True),
        ("token", True),
        ("tokens", False),
        ("token_count", False),
        ("keyboard", False),
        ("passage", False),
    ],
)
def test_a_field_named_like_a_credential_is_redacted(handler: logging.Handler, entries: Callable[[], Iterator[dict[str, object]]], field: str, *, redacted: bool) -> None:
    """Fields naming a password, secret, credential, authorization, cookie, API or private key, or ending in a token word hold `[redacted]`, other fields their value."""
    handler.handle(logging.makeLogRecord({"msg": "sent", "levelno": logging.INFO, "name": "suite", field: "s3cr3t"}))
    (line,) = entries()
    attributes = msgspec.convert(line["attributes"], dict[str, object])
    assert attributes[field] == ("[redacted]" if redacted else "s3cr3t")


@given(
    path=strategies.lists(
        strategies.tuples(strategies.sampled_from(("headers", "extra", "db", "request", "upstream")), strategies.sampled_from((lambda held: held, lambda held: [held], lambda held: (held,)))),
        min_size=1,
        max_size=5,
    ),
    field=strategies.sampled_from(("password", "db.passwd", "client_secret", "Authorization", "Cookie", "apiKey", "private-key", "auth.token", "token")),
    secret=strategies.text(alphabet="0123456789abcdef", min_size=12, max_size=24).map("s3cr3t-{}".format),
)
def test_a_credential_nested_at_any_depth_is_redacted(path: list[tuple[str, Callable[[object], object]]], field: str, secret: str) -> None:
    """A credential field under nested mappings, each one bare or inside a list or tuple, writes `[redacted]` where its value stood, every other part of the field written as given."""
    nested = partial(reduce, lambda held, level: {level[0]: level[1](held)}, path[::-1])
    with io.StringIO() as stream, closing(LogSettings().handler(stream, service="suite", version="1.2.3")) as handler:
        handler.handle(logging.makeLogRecord({"msg": "sent", "levelno": logging.INFO, "name": "suite", **nested({field: secret, "frames": 48})}))
        line = stream.getvalue()
    attributes = msgspec.convert(_JSON.decode(line)["attributes"], dict[str, object])
    assert secret not in line
    assert msgspec.json.decode(msgspec.json.encode(nested({field: "[redacted]", "frames": 48}))).items() <= attributes.items()


def test_a_field_keyed_by_something_else_than_text_is_written(handler: logging.Handler, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """A mapping JSON has no form for costs no entry, each key written as text."""
    handler.handle(logging.makeLogRecord({"msg": "placed", "levelno": logging.INFO, "name": "suite", "pieces": {(1, 2): "arris"}}))
    (line,) = entries()
    assert line["attributes"] == {"pieces": {"(1, 2)": "arris"}}


def test_a_failure_writes_its_type_message_and_whole_cause_chain(handler: logging.Handler, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """An exception record writes `exception.type`, `exception.message`, and a stack trace holding the cause it was raised from."""
    with pytest.raises(msgspec.DecodeError) as decoded:
        msgspec.json.decode(b"frames", type=int)
    with pytest.raises(LookupError) as raised:
        raise LookupError("no frame count") from decoded.value
    handler.handle(logging.LogRecord("suite", logging.ERROR, __file__, 1, "failed", None, (LookupError, raised.value, raised.value.__traceback__)))
    (line,) = entries()
    attributes = msgspec.convert(line["attributes"], dict[str, object])
    assert (attributes["exception.type"], attributes["exception.message"]) == ("LookupError", "no frame count")
    stack = attributes["exception.stacktrace"]
    assert isinstance(stack, str)
    assert ("LookupError: no frame count" in stack, "msgspec.DecodeError: JSON is malformed" in stack) == (True, True)
    assert "The above exception was the direct cause of the following exception" in stack


def test_added_processors_read_redacted_fields_and_write_attributes(written: io.StringIO, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """A processor the handler adds runs after redaction and before fields nest, so it reads `[redacted]` and its field lands under `attributes`."""

    def copied(_logger: WrappedLogger, _method: str, event_dict: EventDict, /) -> EventDict:
        return {**event_dict, "copied": event_dict["password"]}

    with closing(LogSettings().handler(written, copied, service="suite", version="1.2.3")) as handler:
        handler.handle(logging.makeLogRecord({"msg": "sent", "levelno": logging.INFO, "name": "suite", "password": "hunter2"}))
    (line,) = entries()
    attributes = msgspec.convert(line["attributes"], dict[str, object])
    assert (attributes["password"], attributes["copied"]) == ("[redacted]", "[redacted]")


def test_a_path_sink_creates_its_folder_and_rotates_past_its_size(tmp_path: Path) -> None:
    """A log path in a missing folder is created, and past `size` bytes the file rotates, keeping `files` rotated files compressed under `gzip`."""
    log = tmp_path / "logs" / "nested" / "suite.log"
    handler = LogSettings(size=400, files=2, gzip=True).handler(log, service="suite", version="1.2.3")
    with closing(handler):

        def log_frame(frame: int, /) -> None:
            handler.handle(logging.makeLogRecord({"msg": f"frame {frame}", "levelno": logging.INFO, "name": "suite"}))

        seq.iter(log_frame)(range(12))
    rotated = sorted(path.name for path in log.parent.iterdir() if path.name.startswith("suite.log."))
    assert len(rotated) == 2
    assert all(name.endswith(".gz") for name in rotated)
    assert msgspec.json.decode(log.read_bytes().splitlines()[-1], type=dict[str, object])["body"] == "frame 11"


def test_each_line_of_output_is_one_info_record_written_as_it_is_consumed(caplog: pytest.LogCaptureFixture) -> None:
    """Lines lose trailing space and keep leading space, blank lines are left out, a line that is no UTF-8 is its bytes' `repr`, and each is one `INFO` record under the name given once consumed, before the next line exists."""
    lines = relay_output(iter([b"  indented frame 1 \r\n", b"\n", b" \t\n", b"\xffraw\n", b"last"]), caplog.handler, "blender.child")
    first = next(lines)
    assert [record.getMessage() for record in caplog.records] == [first]
    yielded = [first, *lines]
    assert yielded == ["  indented frame 1", "b'\\xffraw'", "last"]
    assert [(record.name, record.levelname, record.getMessage()) for record in caplog.records] == [("blender.child", "INFO", text) for text in yielded]


# --- [LOGGERS]


def test_an_entry_merges_context_local_fields(log: BoundLogger, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """Fields bound to the context reach every entry logged inside it beside the entry's own, and no entry logged after it."""
    with bound_contextvars(job="Scene 1-24"):
        log.info("started", frames=48)
    log.info("idle")
    attributes = (msgspec.convert(line["attributes"], dict[str, object]) for line in entries())
    assert [{key: value for key, value in held.items() if not key.startswith("code.")} for held in attributes] == [{"job": "Scene 1-24", "frames": 48}, {}]


def test_the_logger_ignores_structlog_process_configuration(log: BoundLogger, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """A process-wide structlog configuration dropping every event leaves the library's logger writing."""

    def dropped(_logger: WrappedLogger, _method: str, _event: EventDict, /) -> EventDict:
        raise structlog.DropEvent

    structlog.configure(processors=[dropped])
    logger(log.name).info("kept")
    assert [line["body"] for line in entries()] == ["kept"]


# --- [SETTINGS]


@pytest.mark.parametrize("name,level", [(" DeBug ", 10), ("WARNING", 30), ("critical", 50)])
def test_a_level_name_reads_in_any_case_with_space_around_it(name: str, level: int) -> None:
    """A structlog level name, any case and surrounding space ignored, reads as its stdlib level number."""
    assert LogSettings(level=name, filter=f"httpx={name}").levels("suite") == {"suite": level, "httpx": level}


def test_an_unknown_level_name_leaves_the_default_and_is_a_warning(log: BoundLogger, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """A name nobody knows leaves the program at `INFO` and a named logger alone, each a warning with its setting, value, and the names accepted."""
    settings = LogSettings(level="loud", filter="httpx=chatty, anyio = debug")
    assert settings.levels("suite") == {"suite": 20, "anyio": 10}
    settings.warn_unknown(log)
    reported = tuple(msgspec.convert(line["attributes"], dict[str, object]) for line in entries())
    assert [(held["setting"], held["value"]) for held in reported] == [("level", "loud"), ("filter", "httpx=chatty")]
    assert all({"debug", "warning", "critical"} <= set(str(held["accepted"]).split()) for held in reported)


def test_a_variable_supplies_each_field_an_argument_leaves_out(monkeypatch: pytest.MonkeyPatch) -> None:
    """`LOG_<FIELD>` variables fill the fields no argument names, an argument wins over its variable, and an empty variable is an unset one."""
    monkeypatch.setenv("LOG_LEVEL", "error")
    monkeypatch.setenv("LOG_FILES", "3")
    monkeypatch.setenv("LOG_FILTER", "httpx=debug")
    monkeypatch.setenv("LOG_SIZE", "")
    settings = LogSettings(files=5)
    assert (settings.levels("suite"), settings.files, settings.size) == ({"suite": 40, "httpx": 10}, 5, 8 << 20)


def test_a_variable_of_the_wrong_type_leaves_the_default_and_is_a_warning(log: BoundLogger, entries: Callable[[], Iterator[dict[str, object]]], monkeypatch: pytest.MonkeyPatch) -> None:
    """A size that is no number keeps the default, so one bad variable stops no program, and its name and value are a warning."""
    monkeypatch.setenv("LOG_SIZE", "8 MB")
    settings = LogSettings()
    settings.warn_unknown(log)
    (reported,) = (msgspec.convert(line["attributes"], dict[str, object]) for line in entries())
    assert (settings.size, reported["variable"], reported["value"]) == (8 << 20, "LOG_SIZE", "8 MB")
