"""Log entries: the structlog chain handing each entry to stdlib handlers, the formatter writing one JSON record per line, child process output relayed as records, and unhandled exceptions as entries."""

from collections import UserDict
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
import logging
import re
import sys
import threading
import time
import traceback
from types import MappingProxyType
from typing import Final, override

from opentelemetry import trace
from opentelemetry.logs import Logger, SeverityNumber
from opentelemetry.semconv.attributes.code_attributes import CODE_FILE_PATH, CODE_FUNCTION_NAME, CODE_LINE_NUMBER
from opentelemetry.semconv.attributes.exception_attributes import EXCEPTION_MESSAGE, EXCEPTION_STACKTRACE, EXCEPTION_TYPE
from opentelemetry.semconv.attributes.otel_attributes import OTEL_EVENT_NAME
from opentelemetry.semconv.attributes.service_attributes import SERVICE_NAME, SERVICE_VERSION
from structlog.contextvars import merge_contextvars
from structlog.processors import CallsiteParameter, CallsiteParameterAdder, EventRenamer, ExceptionRenderer, JSONRenderer
from structlog.stdlib import BoundLogger, ExtraAdder, filter_by_level, ProcessorFormatter
from structlog.typing import EventDict, ExcInfo, Processor, WrappedLogger

# --- [CONSTANTS] ------------------------------------------------------------------------

_CORRELATION: Final = ("trace_id", "span_id", "trace_flags")
_LOCATION: Final = MappingProxyType({CallsiteParameter.PATHNAME.value: CODE_FILE_PATH, CallsiteParameter.LINENO.value: CODE_LINE_NUMBER, CallsiteParameter.FUNC_NAME.value: CODE_FUNCTION_NAME})
_SENSITIVE: Final = re.compile(r"passw(or)?d|secret|credential|authorization|cookie|(api|private)[._-]?key|(^|[._-])token$", re.IGNORECASE)
_INVALID_UTF8: Final = re.compile(r"[\udc80-\udcff]")
_SEVERITIES: Final = (
    *((SeverityNumber.UNSPECIFIED,) * logging.DEBUG),
    *(
        SeverityNumber(base + min(offset, SeverityNumber.DEBUG4 - SeverityNumber.DEBUG))
        for base in (SeverityNumber.DEBUG, SeverityNumber.INFO, SeverityNumber.WARN, SeverityNumber.ERROR, SeverityNumber.FATAL)
        for offset in range(logging.DEBUG)
    ),
)

# --- [MODELS] ---------------------------------------------------------------------------


class _Entry(UserDict[str, object]):
    """Entry a formatter outside structlog prints as its event."""

    @override
    def __str__(self) -> str:
        """Returns the event."""
        return str(self["event"])


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PROCESSORS]

_CALLSITE: Final = CallsiteParameterAdder([CallsiteParameter(key) for key in _LOCATION], additional_ignores=[__name__])


def formatter(*added: Processor, service: str, version: str, export: Callable[[logging.LogRecord], Logger | None] | None = None) -> ProcessorFormatter:
    """Returns the formatter rendering each record it receives as one JSON line, a structlog entry and a `logging` record alike.

    Lines hold, in order, `timestamp` in UTC, `severity_text`, `severity_number`, `body`, `event_name` of an entry holding `otel.event.name`, `scope` naming the logger, the current span's `trace_id`, `span_id`, and `trace_flags`, `attributes`, and `resource`.
    Attributes hold each field of the entry or `extra` of the record, a field named like a credential redacted, and `code.file.path`, `code.line.number`, and `code.function.name` of the frame that logged it.
    Failures add `exception.type`, `exception.message`, and `exception.stacktrace` with the whole cause chain.

    Args:
        added: Processors reading each entry after its timestamp, code location, and redaction, before its fields nest under `attributes`.
        service: Service name of every line, the program or plug-in.
        version: Service version of every line.
        export: Logger receiving the normalized entry when the record is exported.
    """
    return ProcessorFormatter(
        foreign_pre_chain=(ExtraAdder(), _CALLSITE),
        processors=(
            _recorded,
            _redacted,
            *added,
            correlated,
            ExceptionRenderer(_failure),
            EventRenamer("body"),
            partial(_nested, service, version, export),
            JSONRenderer(ensure_ascii=False, separators=(",", ":")),
        ),
    )


def correlated(_logger: WrappedLogger, _method: str, event_dict: EventDict, /) -> EventDict:
    """Adds the current span's `trace_id`, `span_id`, and `trace_flags` in their W3C hexadecimal form, a remote parent's where the process starts no span of its own."""
    span = trace.get_current_span().get_span_context()
    return {**event_dict, **dict(zip(_CORRELATION, (trace.format_trace_id(span.trace_id), trace.format_span_id(span.span_id), f"{span.trace_flags:02x}")))} if span.is_valid else event_dict


def _wrapped(logger: logging.Logger, method: str, event_dict: EventDict, /) -> tuple[tuple[EventDict], dict[str, dict[str, object]]]:
    """Hands an entry and the code location of its call to stdlib handlers in the form `ProcessorFormatter` reads, printing as its event through every other formatter."""
    message = {"event": str(error)} if "event" not in event_dict and isinstance(error := event_dict.get("exc_info"), BaseException) else {}
    return ProcessorFormatter.wrap_for_formatter(logger, method, _Entry(event_dict, **_CALLSITE(logger, method, {}), **message))


def _recorded(_logger: WrappedLogger, _method: str, event_dict: EventDict, /) -> EventDict:
    """Adds the UTC time the entry's stdlib record was created, to the millisecond, and names its code location by semantic convention."""
    record = event_dict["_record"]
    return {"timestamp": f"{time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime(record.created))}.{record.msecs:03.0f}Z", **{_LOCATION.get(key, key): value for key, value in event_dict.items()}}


def _redacted(_logger: WrappedLogger, _method: str, event_dict: EventDict, /) -> EventDict:
    """Replaces the value of each field named like a credential, at the top of the entry or inside any mapping, list, or tuple its fields hold."""

    def masked(name: object, value: object, /) -> object:
        match value:
            case _ if _SENSITIVE.search(str(name)):
                return "[redacted]"
            case Mapping():
                return {key: masked(key, held) for key, held in value.items()}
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


def _nested(service: str, version: str, export: Callable[[logging.LogRecord], Logger | None] | None, logger: WrappedLogger, method: str, event_dict: EventDict, /) -> EventDict:
    """Returns an entry as one log record in key order: severity, scope, and process id from its stdlib record, a record holding no level unspecified, event name and trace context beside the body, every other field under `attributes`."""
    record = event_dict["_record"]
    severity = _SEVERITIES[min(max(record.levelno or logging.NOTSET, logging.NOTSET), len(_SEVERITIES) - 1)]
    timestamp, body = event_dict.pop("timestamp"), event_dict.pop("body")
    event = {"event_name": event_dict.pop(OTEL_EVENT_NAME)} if OTEL_EVENT_NAME in event_dict else {}
    correlation = {key: event_dict.pop(key) for key in _CORRELATION if key in event_dict}
    attributes = {**(event_dict.pop("exception") if isinstance(event_dict.get("exception"), Mapping) else {}), **ProcessorFormatter.remove_processors_meta(logger, method, event_dict)}
    target = export(record) if export is not None else None
    match target:
        case None:
            pass
        case target:
            target.emit(timestamp=round(record.created * 1_000_000_000), severity_text=severity.name, severity_number=severity, body=body, attributes=attributes, **event)
    return {
        "timestamp": timestamp,
        "severity_text": severity.name,
        "severity_number": severity.value,
        "body": body,
        **event,
        "scope": record.name,
        **correlation,
        **({"attributes": attributes} if attributes else {}),
        "resource": {SERVICE_NAME: service, SERVICE_VERSION: version, "process.pid": record.process},
    }


# --- [LOGGERS]

PROCESSORS: Final[tuple[Processor, ...]] = (merge_contextvars, filter_by_level, _wrapped)


def logger(name: str, /) -> BoundLogger:
    """Returns the bound logger over the stdlib logger of a name, outside structlog's process-wide configuration.

    Each entry at or above that logger's level reaches its handlers with context-local fields merged and the code location of its call.
    With no handler anywhere, stdlib `logging` prints the event of a warning or worse to standard error.
    """
    return BoundLogger(logging.getLogger(name), PROCESSORS, {})


# --- [PROCESSES]


def relayed(lines: Iterable[bytes], handler: logging.Handler, scope: str, /) -> Generator[str]:
    """Writes each line of another program's output through a handler as one `INFO` record under a scope.

    A parent consumes the generator on a thread for the program's whole run, so the handler's rotation bounds the output, and `collections.deque(maxlen=<count>).extend` keeps its last lines.
    Records hold the trace context current where the generator is consumed.

    Yields:
        Each line written, trailing space removed, a line that is no UTF-8 as the `repr` of its bytes, blank lines left out.
    """

    def relayed_text(line: bytes, /) -> str:
        text = line.decode(errors="surrogateescape")
        message = repr(line) if not text.isascii() and _INVALID_UTF8.search(text) else text
        handler.handle(logging.LogRecord(scope, logging.INFO, "", 0, message, None, None))
        return message

    yield from map(relayed_text, filter(None, map(bytes.rstrip, lines)))


# --- [EXCEPTIONS]

_UNHANDLED: Final = set[tuple[str, tuple[str, ...]]]()


@contextmanager
def unhandled(log: BoundLogger, /, *packages: str) -> Generator[None]:
    """Logs each `Exception` reaching `sys.excepthook`, `threading.excepthook`, or `sys.unraisablehook`, and each one leaving the scope, then passes it on.

    Entries hold the exception's message as body, its type name as `otel.event.name`, and its exception attributes.
    An exception ending the process (`sys.excepthook`, or leaving the scope) logs at `CRITICAL`, one ending a thread or left unraisable at `ERROR`.
    With `packages`, an exception logs only where a frame of its traceback runs a module under one of them, so a plug-in records the failures of its own code in a host process.
    Each hook calls the hook held before it, so the host prints what it printed.
    Entering again with the same logger name and packages while the scope is open installs nothing, so each exception logs once.
    Scope exit restores a held hook while this one is still installed, and leaves a hook installed over it in place with this one passing every exception on unlogged.
    """
    key = (log.name, packages)
    match key in _UNHANDLED:
        case True:
            yield
            return
        case False:
            pass
    process, thread, unraisable = sys.excepthook, threading.excepthook, sys.unraisablehook

    def logged(level: int, value: BaseException | None, /) -> None:
        match value:
            case Exception() if key in _UNHANDLED and (not packages or any(str(frame.f_globals.get("__name__", "")).startswith(packages) for frame, _ in traceback.walk_tb(value.__traceback__))):
                log.log(level, exc_info=value, **{OTEL_EVENT_NAME: type(value).__name__})
            case _:
                pass

    def chained[**P](hook: Callable[P, object], level: int, failed: Callable[P, BaseException | None], /) -> Callable[P, None]:
        def raised(*args: P.args, **kwargs: P.kwargs) -> None:
            logged(level, failed(*args, **kwargs))
            hook(*args, **kwargs)

        return raised

    _UNHANDLED.add(key)
    sys.excepthook, threading.excepthook, sys.unraisablehook = installed = (
        chained(process, logging.CRITICAL, lambda _kind, value, _frames: value),
        chained(thread, logging.ERROR, lambda arguments: arguments.exc_value),
        chained(unraisable, logging.ERROR, lambda arguments: arguments.exc_value),
    )

    def restored() -> None:
        _UNHANDLED.discard(key)
        match sys.excepthook is installed[0]:
            case True:
                sys.excepthook = process
            case False:
                pass
        match threading.excepthook is installed[1]:
            case True:
                threading.excepthook = thread
            case False:
                pass
        match sys.unraisablehook is installed[2]:
            case True:
                sys.unraisablehook = unraisable
            case False:
                pass

    with ExitStack() as scope:
        scope.callback(restored)
        scope.push(lambda _, error, _traceback: logged(logging.CRITICAL, error))
        yield


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PROCESSORS", "correlated", "formatter", "logger", "relayed", "unhandled"]
