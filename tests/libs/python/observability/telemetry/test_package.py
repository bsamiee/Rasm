"""One package recorded by `instrument_package` inside a process another program owns: what reaches its log, when its spans leave, and what the host keeps."""

from collections.abc import Callable, Iterator, Sequence
import io
import os
from threading import Event
from typing import override

from opentelemetry import trace
from opentelemetry.sdk.trace import ReadableSpan, TracerProvider
from opentelemetry.sdk.trace.export import SpanExportResult
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
import pytest
import structlog

from rasm.telemetry.logs import logger
from rasm.telemetry.package import instrument_package
from rasm.telemetry.settings import LogSettings

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("log_settings")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _names(exporter: InMemorySpanExporter, /) -> list[str]:
    return [span.name for span in exporter.get_finished_spans()]


def _ended(provider: TracerProvider, /, *names: str) -> None:
    for name in names:
        provider.get_tracer("plugin").start_span(name).end()


# --- [FIXTURES] -------------------------------------------------------------------------


class _Refusing(InMemorySpanExporter):
    """Exporter keeping each batch and answering every export with failure."""

    @override
    def export(self, spans: Sequence[ReadableSpan]) -> SpanExportResult:
        super().export(spans)
        return SpanExportResult.FAILURE


# --- [TESTS] ----------------------------------------------------------------------------

# --- [LOG]


def test_the_package_alone_is_recorded_and_the_host_stays_as_it_was(written: io.StringIO, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """Loggers of the package write at its levels, those of the host nowhere and at their own, and leaving takes the handler and levels away again."""
    root, own, library = logger("root"), logger("plugin"), logger("hostlib")
    before = (root.handlers.copy(), own.handlers.copy(), own.level, library.level, structlog.is_configured(), trace.get_tracer_provider())
    with instrument_package("plugin", written, service="plugin", settings=LogSettings(filter="plugin.export=debug,hostlib=debug")):
        logger("plugin").debug("hidden")
        logger("plugin.export").debug("detail")
        logger("plugins").error("another package")
        library.error("host")
        assert (root.handlers, library.level, structlog.is_configured(), trace.get_tracer_provider()) == (before[0], *before[3:])
    logger("plugin").error("after")
    assert [(line["scope"], line["body"]) for line in entries()] == [("plugin.export", "detail")]
    assert (root.handlers, own.handlers, own.level, library.level) == before[:4]


def test_an_entry_inside_a_span_holds_its_ids_without_an_exporter(written: io.StringIO, entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """Spans of a package that exports nothing still tie its entries together."""
    with instrument_package("plugin", written, service="plugin") as provider, provider.get_tracer("plugin").start_as_current_span("export") as span:
        logger("plugin").info("saved")
    (line,) = entries()
    assert (line["trace_id"], line["span_id"]) == (f"{span.get_span_context().trace_id:032x}", f"{span.get_span_context().span_id:016x}")


# --- [SPANS]


def test_spans_wait_for_a_flush_and_leave_in_one_batch(written: io.StringIO) -> None:
    """Ended spans reach no exporter until `force_flush`, which exports them all and reports success."""
    exporter = InMemorySpanExporter()
    with instrument_package("plugin", written, service="plugin", exporter=exporter) as provider:
        _ended(provider, "frame", "render")
        assert not _names(exporter)
        assert provider.force_flush()
        assert _names(exporter) == ["frame", "render"]


def test_the_newest_spans_are_kept_past_the_queue_size(written: io.StringIO, monkeypatch: pytest.MonkeyPatch) -> None:
    """`OTEL_BSP_MAX_QUEUE_SIZE` bounds what waits, and the oldest go first."""
    monkeypatch.setenv("OTEL_BSP_MAX_QUEUE_SIZE", "2")
    exporter = InMemorySpanExporter()
    with instrument_package("plugin", written, service="plugin", exporter=exporter) as provider:
        _ended(provider, "a", "b", "c")
    assert _names(exporter) == ["b", "c"]


def test_a_refused_send_keeps_the_spans_for_the_next_flush(written: io.StringIO) -> None:
    """While the host refuses a send, a flush exports nothing and reports failure, and the next allowed one exports what waited."""
    exporter, allowed = InMemorySpanExporter(), Event()
    with instrument_package("plugin", written, service="plugin", exporter=exporter, export_allowed=allowed.is_set) as provider:
        _ended(provider, "waiting")
        assert (provider.force_flush(), _names(exporter)) == (False, [])
        allowed.set()
        assert (provider.force_flush(), _names(exporter)) == (True, ["waiting"])


def test_a_flush_reports_the_exporter_refusing_its_batch(written: io.StringIO) -> None:
    """A flush whose exporter answers failure reports failure, and an empty flush success."""
    exporter = _Refusing()
    with instrument_package("plugin", written, service="plugin", exporter=exporter) as provider:
        assert provider.force_flush()
        _ended(provider, "refused")
        assert not provider.force_flush()


@pytest.mark.parametrize("allowed,exported", [(True, ["before"]), (False, [])])
def test_leaving_exports_where_allowed_and_shuts_the_exporter_down(written: io.StringIO, *, allowed: bool, exported: list[str]) -> None:
    """Leaving exports waiting spans where a send is allowed, else drops them, and nothing that ends later arrives."""
    exporter = InMemorySpanExporter()
    with instrument_package("plugin", written, service="plugin", exporter=exporter, export_allowed=lambda: allowed) as provider:
        _ended(provider, "before")
    _ended(provider, "after")
    provider.force_flush()
    assert _names(exporter) == exported
    assert exporter.export(()) is SpanExportResult.FAILURE


def test_the_service_given_wins_over_its_variables_and_detectors_fill_the_rest(written: io.StringIO, monkeypatch: pytest.MonkeyPatch) -> None:
    """The resource names the service and version given over `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`, keeps the other attributes those name, and holds the process detector's id."""
    monkeypatch.setenv("OTEL_SERVICE_NAME", "from-variable")
    monkeypatch.setenv("OTEL_RESOURCE_ATTRIBUTES", "service.name=from-attributes,service.version=0.0.0,deployment.environment.name=staging")
    with instrument_package("plugin", written, service="suite-resource", version="1.2.3") as provider:
        attributes = provider.resource.attributes
    assert (attributes["service.name"], attributes["service.version"], attributes["deployment.environment.name"], attributes["process.pid"]) == ("suite-resource", "1.2.3", "staging", os.getpid())
