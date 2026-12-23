"""OpenTelemetry SDK parts a process entry or a host plug-in composes: the resource of an exported signal, a tracer provider outside the API's process-wide one, and a span processor exporting on flush alone, on the thread that flushes."""

from collections import deque
from collections.abc import Callable
from functools import cache
from importlib.metadata import entry_points
import os
from threading import Lock
from typing import override

from expression.collections import seq
from opentelemetry.sdk.environment_variables import OTEL_BSP_MAX_QUEUE_SIZE
from opentelemetry.sdk.resources import get_aggregated_resources, Resource, SERVICE_NAME, SERVICE_VERSION
from opentelemetry.sdk.trace import ReadableSpan, SpanProcessor, TracerProvider
from opentelemetry.sdk.trace.export import SpanExporter, SpanExportResult

# --- [TYPES] ----------------------------------------------------------------------------


class ManualSpanProcessor(SpanProcessor):
    """Span processor holding ended sampled spans until `force_flush` or `shutdown` exports them on the calling thread, starting no thread and exporting nothing at span end.

    A tracer provider flushes it through `TracerProvider.force_flush`, and a meter provider collects the same way through `PeriodicExportingMetricReader(<exporter>, export_interval_millis=math.inf)`.
    """

    __slots__ = ("_allowed", "_ended", "_export", "_exporter", "_queue")

    def __init__(self, exporter: SpanExporter, /, *, held: int | None = None, allowed: Callable[[], bool] = lambda: True) -> None:
        """Initializes the processor over an exporter.

        Args:
            exporter: Exporter receiving each flushed batch, its own timeout bounding the flush.
            held: Ended spans kept between flushes, the oldest dropped past it, else the queue size `OTEL_BSP_MAX_QUEUE_SIZE` states for every batch span processor, else the specification's 2048.
            allowed: Whether a host permits a send, read at each flush, a refused flush keeping its spans and a refused shutdown dropping them.
        """
        self._exporter, self._allowed = exporter, allowed
        self._ended: deque[ReadableSpan] | None = deque(maxlen=int(os.environ.get(OTEL_BSP_MAX_QUEUE_SIZE, "2048")) if held is None else held)
        self._queue, self._export = Lock(), Lock()

    @override
    def on_end(self, span: ReadableSpan) -> None:
        """Holds an ended span its sampler recorded for export, dropping it after shutdown."""
        with self._queue:
            if (ended := self._ended) is not None and (context := span.context) is not None and context.trace_flags.sampled:
                ended.append(span)

    @override
    def force_flush(self, timeout_millis: int = 30000) -> bool:
        """Exports every held span in one batch where a send is allowed, returning whether no span stays held and the exporter accepted the batch."""
        with self._export:
            allowed = self._allowed()
            with self._queue:
                ended = self._ended
                if ended is None:
                    return True
                if not ended or not allowed:
                    return not ended
                self._ended = deque(maxlen=ended.maxlen)
            return self._exporter.export(tuple(ended)) is SpanExportResult.SUCCESS

    @override
    def shutdown(self) -> None:
        """Exports held spans where a send is allowed, drops the rest and every span ended later, and shuts the exporter down."""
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


def provider(service: str, version: str, /, *processors: SpanProcessor) -> TracerProvider:
    """Returns a tracer provider of one service over its detected resource, process-wide only once its caller sets it so.

    Its spans give log records and child processes their ids, and reach each processor in order.
    It shuts its processors down once: at its owner's `shutdown`, else at interpreter exit as every SDK provider does.
    """
    held = TracerProvider(resource=detected(service, version))
    seq.iter(held.add_span_processor)(processors)
    return held


def detected(service: str, version: str, /) -> Resource:
    """Returns the resource of a service's exported signals, detected once per process.

    Its name and version are the ones given, over `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES` as `Resource.create` orders them.
    Every other attribute of those variables and of the detectors `OTEL_EXPERIMENTAL_RESOURCE_DETECTORS` names sits over the process, runtime, operating system, and host attributes the SDK's own detectors read.
    """
    return _detected(os.getpid(), service, version)


@cache
def _detected(_pid: int, service: str, version: str, /) -> Resource:
    detectors = tuple(point.load()() for point in entry_points(group="opentelemetry_resource_detector") if point.name in {"host", "os", "process"})
    return get_aggregated_resources(detectors, Resource.get_empty()).merge(Resource.create({SERVICE_NAME: service, SERVICE_VERSION: version}))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ManualSpanProcessor", "detected", "provider"]
