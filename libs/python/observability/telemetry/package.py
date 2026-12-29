"""Logs and spans of one package inside a process another program owns, and the resource any signal of a service states."""

from collections import deque
from collections.abc import Callable, Generator
from contextlib import closing, contextmanager, ExitStack
from functools import cache
from importlib.metadata import entry_points
import os
from pathlib import Path
from threading import Lock
from typing import override, TextIO

from opentelemetry.sdk.environment_variables import OTEL_BSP_MAX_QUEUE_SIZE
from opentelemetry.sdk.resources import get_aggregated_resources, Resource, SERVICE_NAME, SERVICE_VERSION
from opentelemetry.sdk.trace import ReadableSpan, SpanProcessor, TracerProvider
from opentelemetry.sdk.trace.export import SpanExporter, SpanExportResult

from rasm.telemetry.logs import leveled, logger, unhandled
from rasm.telemetry.settings import LogSettings

# --- [TYPES] ----------------------------------------------------------------------------


class _WaitingSpans(SpanProcessor):
    """Ended sampled spans, kept until `force_flush` or `shutdown` exports them on the calling thread.

    The newest are kept, as many as `OTEL_BSP_MAX_QUEUE_SIZE` states, else the 2048 of the specification.
    A flush the host refuses keeps its spans, and a shutdown it refuses drops them.
    """

    __slots__ = ("_allowed", "_ended", "_export", "_exporter", "_queue")

    def __init__(self, exporter: SpanExporter, allowed: Callable[[], bool], /) -> None:
        self._exporter, self._allowed = exporter, allowed
        self._ended: deque[ReadableSpan] | None = deque(maxlen=int(os.environ.get(OTEL_BSP_MAX_QUEUE_SIZE, "") or 2048))
        self._queue, self._export = Lock(), Lock()

    @override
    def on_end(self, span: ReadableSpan) -> None:
        with self._queue:
            if (ended := self._ended) is not None and (context := span.context) is not None and context.trace_flags.sampled:
                ended.append(span)

    @override
    def force_flush(self, timeout_millis: int = 30000) -> bool:
        with self._export:
            allowed = self._allowed()
            with self._queue:
                ended = self._ended
                if ended is None or not ended:
                    return True
                if not allowed:
                    return False
                self._ended = deque(maxlen=ended.maxlen)
            return self._exporter.export(tuple(ended)) is SpanExportResult.SUCCESS

    @override
    def shutdown(self) -> None:
        with self._export:
            with self._queue:
                ended, self._ended = self._ended, None
            if ended is not None:
                try:
                    if ended and self._allowed():
                        self._exporter.export(tuple(ended))
                finally:
                    self._exporter.shutdown()


# --- [OPERATIONS] -----------------------------------------------------------------------


def service_resource(service: str, version: str, /) -> Resource:
    """Returns the resource of a service's signals, detected once per process.

    The name and version given win over `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`.
    Other attributes of those variables, and of the detectors `OTEL_EXPERIMENTAL_RESOURCE_DETECTORS` names, win over what the SDK's own detectors read.
    """
    return _detected(os.getpid(), service, version)


@cache
def _detected(_pid: int, service: str, version: str, /) -> Resource:
    detectors = tuple(point.load()() for point in entry_points(group="opentelemetry_resource_detector") if point.name in {"host", "os", "process"})
    return get_aggregated_resources(detectors, Resource.get_empty()).merge(Resource.create({SERVICE_NAME: service, SERVICE_VERSION: version}))


@contextmanager
def instrument_package(
    package: str,
    sink: Path | TextIO,
    /,
    *,
    service: str,
    version: str = "",
    settings: LogSettings | None = None,
    exporter: SpanExporter | None = None,
    export_allowed: Callable[[], bool] = lambda: True,
) -> Generator[TracerProvider]:
    """Records the log and spans of one package, and leaves the host's own logging, structlog configuration, and tracer provider alone.

    Entries of the package's loggers go to `<service>.log` in a folder, or to a text stream. Exceptions nobody caught are entries where a frame of theirs runs in the package.
    No thread starts. Ended spans wait for `TracerProvider.force_flush` or the end of the scope, which export them on the calling thread, the exporter's own timeout bounding the wait.
    Without an exporter, spans still give log lines and child processes their ids.
    Leaving restores the levels found on entry, so leave one scope of a package before entering its next.
    Entry raises `OSError` for a folder or file that refuses writing, and `ValueError` for a setting out of bounds.

    Args:
        package: Package whose loggers and exceptions are recorded, its subpackages included.
        sink: Folder of the log file, created where missing, or an open stream.
        service: Service name of each entry and span, and the name of the log file.
        version: Service version of each entry and span.
        settings: Levels and rotation of the log. `filter` reaches loggers of the package alone. The `LOG_*` variables decide when omitted.
        exporter: Exporter receiving ended spans, shut down with the scope.
        export_allowed: Whether the host permits a send, asked at each flush. A flush it refuses keeps its spans for the next.

    Yields:
        OpenTelemetry's tracer provider, apart from the process-wide one.
    """
    chosen, log = LogSettings() if settings is None else settings, logger(package)
    with ExitStack() as stack:
        handler = stack.enter_context(closing(chosen.handler(sink / f"{service}.log" if isinstance(sink, Path) else sink, service=service, version=version)))
        provider = TracerProvider(resource=service_resource(service, version), shutdown_on_exit=False)
        stack.callback(provider.shutdown)
        if exporter is not None:
            provider.add_span_processor(_WaitingSpans(exporter, export_allowed))
        stack.enter_context(leveled({name: level for name, level in chosen.levels(package).items() if f"{name}.".startswith(f"{package}.")}))
        stack.callback(log.removeHandler, handler)
        log.addHandler(handler)
        stack.enter_context(unhandled(log, package))
        chosen.warn_unknown(log)
        yield provider


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["instrument_package"]
