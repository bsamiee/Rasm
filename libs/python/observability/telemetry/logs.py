"""Loggers taking structured entries to standard library handlers, the JSON line and the rotated file an entry goes to, and exceptions nobody caught and another program's output as entries."""

from collections import UserDict
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from copy import copy
from datetime import datetime, UTC
from functools import partial
import logging
import re
import socket
import sys
import threading
import traceback
from types import MappingProxyType
from typing import Final, override, Self

from concurrent_log_handler import ConcurrentTimedRotatingFileHandler
from opentelemetry import trace
from opentelemetry.instrumentation.log_utils import std_to_otel
from opentelemetry.logs import Logger
from opentelemetry.semconv.attributes.code_attributes import CODE_FILE_PATH, CODE_FUNCTION_NAME, CODE_LINE_NUMBER
from opentelemetry.semconv.attributes.exception_attributes import EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE, EXCEPTION_TYPE
from opentelemetry.semconv.attributes.otel_attributes import OTEL_EVENT_NAME
from opentelemetry.semconv.attributes.service_attributes import SERVICE_NAME, SERVICE_VERSION
from structlog.contextvars import merge_contextvars
from structlog.processors import CallsiteParameter, CallsiteParameterAdder, EventRenamer, ExceptionRenderer, JSONRenderer
from structlog.stdlib import BoundLogger, ExtraAdder, filter_by_level, ProcessorFormatter
from structlog.typing import EventDict, ExcInfo, Processor, WrappedLogger

# --- [VALUES] ---------------------------------------------------------------------------

_LOCATION: Final = MappingProxyType({CallsiteParameter.PATHNAME.value: CODE_FILE_PATH, CallsiteParameter.LINENO.value: CODE_LINE_NUMBER, CallsiteParameter.FUNC_NAME.value: CODE_FUNCTION_NAME})
_SENSITIVE: Final = re.compile(r"passw(or)?d|secret|credential|authorization|cookie|(api|private)[._-]?key|(^|[._-])token$", re.IGNORECASE)
_CALLSITE: Final = CallsiteParameterAdder([CallsiteParameter(key) for key in _LOCATION], additional_ignores=[__name__])
_CONTEXT_KEYS: Final = ("trace_id", "span_id", "trace_flags")

# --- [TYPES] ----------------------------------------------------------------------------


class _Entry(UserDict[str, object]):
    """Entry a formatter outside structlog prints as its event."""

    @override
    def __str__(self) -> str:
        """Returns the event."""
        return str(self["event"])

    @override
    def copy(self) -> Self:
        """Copies the entry for a formatter while its original remains readable."""
        return copy(self)


class RotatedFile(ConcurrentTimedRotatingFileHandler):
    """Log file whose entries go to standard error for as long as the file refuses them.

    A drive that fills up or goes away loses no entry, and the program gets one line naming the file in place of an exception.
    The next entry the file takes starts a line of its own, as the last one refused can have left part of itself.
    """

    _entry: str | None = None
    _refused = False
    _refusing = False

    @override
    def format(self, record: logging.LogRecord) -> str:
        """Keeps the entry for standard error, as writing one also exports it and happens once."""
        self._entry = None
        self._entry = entry = super().format(record)
        return f"\n{entry}" if self._refusing else entry

    @override
    def emit(self, record: logging.LogRecord) -> None:
        self._refused = False
        super().emit(record)
        self._refusing = self._refused

    @override
    def handleError(self, record: logging.LogRecord) -> None:
        """Writes a refused entry to standard error, and leaves one that has no text to the standard library's report."""
        if self._entry is None or sys.stderr is None:
            super().handleError(record)
            return
        opening = "" if self._refusing else f"{self.baseFilename} is unwritable. {sys.exception()}\n"
        self._refused = True
        try:
            sys.stderr.write(f"{opening}{self._entry}\n")
        except OSError:
            return


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FORMATTING]


def formatter(*added: Processor, service: str, version: str, export: Callable[[logging.LogRecord], Logger | None] | None = None) -> ProcessorFormatter:
    """Returns the formatter rendering each record it receives as one JSON line, a structlog entry and a `logging` record alike.

    Lines hold, in order, `timestamp` in UTC, `severity_text`, `severity_number`, `body`, `event_name` of an entry holding `otel.event.name`, `scope` naming the logger, the current span's `trace_id`, `span_id`, and `trace_flags`, `attributes`, and `resource` naming the service, host, and process.
    Attributes hold each field of the entry or `extra` of the record, a field named like a credential redacted, and `code.file.path`, `code.line.number`, and `code.function.name` of the frame that logged it, where one did.
    Failures add `exception.type`, `exception.message`, and `exception.stacktrace` with the whole cause chain.

    Args:
        added: Processors reading each entry after its timestamp, code location, and redaction, before its fields nest under `attributes`.
        service: Service name of every line, the program or plug-in.
        version: Service version of every line.
        export: OpenTelemetry logger an entry is also exported through, `None` for a record that stays local.
    """
    resource = {SERVICE_NAME: service, SERVICE_VERSION: version, "host.name": socket.gethostname()}
    return ProcessorFormatter(
        foreign_pre_chain=(ExtraAdder(), _CALLSITE),
        processors=(_recorded, _redacted, *added, ExceptionRenderer(_failure), EventRenamer("body"), partial(_nested, resource, export), JSONRenderer(ensure_ascii=False, separators=(",", ":"))),
    )


def _recorded(_logger: WrappedLogger, _method: str, event_dict: EventDict, /) -> EventDict:
    """Adds the UTC time the entry's stdlib record was created, to the millisecond, and names its code location by semantic convention, leaving out each part the record lacks."""
    record = event_dict["_record"]
    timestamp = datetime.fromtimestamp(record.created, UTC).replace(microsecond=int(record.msecs) * 1000).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    return {**{_LOCATION.get(key, key): value for key, value in event_dict.items() if key not in _LOCATION or value}, "timestamp": timestamp}


def _redacted(_logger: WrappedLogger, _method: str, event_dict: EventDict, /) -> EventDict:
    """Replaces the value of each field named like a credential, at the top of the entry or inside any mapping, list, or tuple its fields hold, each key as text."""

    def masked(name: object, value: object, /) -> object:
        match value:
            case _ if _SENSITIVE.search(str(name)):
                return "[redacted]"
            case Mapping():
                return {str(key): masked(key, held) for key, held in value.items()}
            case list():
                return [masked(name, held) for held in value]
            case tuple():
                return tuple(masked(name, held) for held in value)
            case _:
                return value

    return {key: masked(key, value) for key, value in event_dict.items()}


def _failure(exc_info: ExcInfo) -> dict[str, str]:
    """Returns the exception attributes of a failure, its stack trace holding the cause chain, notes, and group members Python prints."""
    return {EXCEPTION_TYPE: exc_info[0].__name__, EXCEPTION_MESSAGE: str(exc_info[1]), EXCEPTION_STACKTRACE: "".join(traceback.format_exception(*exc_info))}


def _nested(resource: Mapping[str, str], export: Callable[[logging.LogRecord], Logger | None] | None, logger: WrappedLogger, method: str, event_dict: EventDict, /) -> EventDict:
    """Returns an entry as one log record in key order: severity, scope, and process id from its stdlib record, a record holding no level unspecified, event name and trace context beside the body, every other field under `attributes`."""
    record = event_dict["_record"]
    severity = std_to_otel(record.levelno or logging.NOTSET)
    message: EventDict = {
        "severity_text": severity.name,
        "severity_number": severity,
        "body": event_dict["body"],
        **({"event_name": event_dict[OTEL_EVENT_NAME]} if OTEL_EVENT_NAME in event_dict else {}),
    }
    span = trace.get_current_span().get_span_context()
    correlation = (
        dict(zip(_CONTEXT_KEYS, (trace.format_trace_id(span.trace_id), trace.format_span_id(span.span_id), f"{span.trace_flags:02x}"), strict=True))
        if span.is_valid
        else {key: event_dict[key] for key in _CONTEXT_KEYS if key in event_dict}
    )
    exception = event_dict.get("exception")
    fields = {"timestamp", "body", OTEL_EVENT_NAME, *correlation}
    failure, fields = (exception, fields | {"exception"}) if isinstance(exception, Mapping) else ({}, fields)
    attributes = {**failure, **ProcessorFormatter.remove_processors_meta(logger, method, {key: value for key, value in event_dict.items() if key not in fields})}
    if export is not None and (target := export(record)) is not None:
        target.emit(timestamp=round(record.created * 1_000_000_000), attributes=attributes, **message)
    return {
        "timestamp": event_dict["timestamp"],
        **message,
        "scope": record.name,
        **correlation,
        **({"attributes": attributes} if attributes else {}),
        "resource": {**resource, "process.pid": record.process},
    }


# --- [RECORDING]


def _wrapped(logger: logging.Logger, method: str, event_dict: EventDict, /) -> tuple[tuple[EventDict], dict[str, dict[str, object]]]:
    """Hands an entry and the code location of its call to stdlib handlers in the form `ProcessorFormatter` reads, printing as its event through every other formatter."""
    message = {"event": str(error)} if "event" not in event_dict and isinstance(error := event_dict.get("exc_info"), BaseException) else {}
    return ProcessorFormatter.wrap_for_formatter(logger, method, _Entry(event_dict, **_CALLSITE(logger, method, {}), **message))


PROCESSORS: Final[tuple[Processor, ...]] = (merge_contextvars, filter_by_level, _wrapped)


def logger(name: str, /) -> BoundLogger:
    """Returns a logger taking structured entries, whatever the process configures structlog to do.

    Each entry at or above the level of the standard library's logger of that name reaches its handlers with context-local fields merged and the code location of its call.
    With no handler anywhere, the event of a warning or worse goes to standard error.
    """
    return BoundLogger(logging.getLogger(name), PROCESSORS, {})


def relay_output(lines: Iterable[bytes], handler: logging.Handler, name: str, /) -> Generator[str]:
    """Writes each line of another program's output through a handler, as one `INFO` entry of the logger named.

    Consume the generator on a thread for the program's whole run. The handler's rotation bounds what is written, and `collections.deque(maxlen=<count>).extend` keeps the last lines.
    Entries hold the trace context current where the generator is consumed.

    Yields:
        Each line written, trailing space removed, a line that is no UTF-8 as the `repr` of its bytes, blank lines left out.
    """

    def relay(line: bytes, /) -> str:
        try:
            message = line.decode()
        except UnicodeDecodeError:
            message = repr(line)
        handler.handle(logging.LogRecord(name, logging.INFO, "", 0, message, None, None))
        return message

    yield from map(relay, filter(None, map(bytes.rstrip, lines)))


@contextmanager
def leveled(levels: Mapping[str, int], /) -> Generator[None]:
    """Sets the level of each logger named, and puts the levels found back on leaving."""
    with ExitStack() as stack:
        for name, level in levels.items():
            target = logger(name)
            stack.callback(target.setLevel, target.level)
            target.setLevel(level)
        yield


@contextmanager
def unhandled(log: BoundLogger, /, *packages: str) -> Generator[None]:
    """Logs each `Exception` that ends the process or a thread, is left unraisable, or leaves the scope, then passes it on.

    Entries hold the exception's message as body, its type name as `otel.event.name`, and its exception attributes.
    An exception ending the process or leaving the scope logs at `CRITICAL`, one ending a thread or left unraisable at `ERROR`.
    With `packages`, an exception logs only where a frame of its traceback runs a module under one of them.
    Each hook calls the hook held before it, so the host prints what it printed.
    Leaving puts a held hook back, or, where another owner has installed a hook over this one, leaves this one passing every exception on unlogged.
    """
    prefixes = tuple(f"{package}." for package in packages)
    recording = True

    def owned(error: Exception, /) -> bool:
        return any(f"{frame.f_globals.get('__name__')}.".startswith(prefixes) for frame, _ in traceback.walk_tb(error.__traceback__))

    def recorded(level: int, value: BaseException | None, /) -> None:
        match value:
            case Exception() if recording and (not packages or owned(value)):
                log.log(level, exc_info=value, **{OTEL_EVENT_NAME: type(value).__name__})
            case _:
                pass

    def chained[**P](hook: Callable[P, object], level: int, failed: Callable[P, BaseException | None], /) -> Callable[P, None]:
        def raised(*args: P.args, **kwargs: P.kwargs) -> None:
            try:
                recorded(level, failed(*args, **kwargs))
            finally:
                hook(*args, **kwargs)

        return raised

    held = (sys.excepthook, threading.excepthook, sys.unraisablehook)
    sys.excepthook, threading.excepthook, sys.unraisablehook = installed = (
        chained(held[0], logging.CRITICAL, lambda _kind, value, _frames: value),
        chained(held[1], logging.ERROR, lambda arguments: arguments.exc_value),
        chained(held[2], logging.ERROR, lambda arguments: arguments.exc_value),
    )
    try:
        yield
    except BaseException as error:
        recorded(logging.CRITICAL, error)
        raise
    finally:
        recording = False
        if sys.excepthook is installed[0]:
            sys.excepthook = held[0]
        if threading.excepthook is installed[1]:
            threading.excepthook = held[1]
        if sys.unraisablehook is installed[2]:
            sys.unraisablehook = held[2]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["logger", "relay_output"]
