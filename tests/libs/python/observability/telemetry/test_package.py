"""Spans of one package recorded by `instrument_package` inside a process another program owns: when they leave, and the resource they state."""

from collections.abc import Sequence
import io
import os
from threading import Event
from typing import override

from opentelemetry.sdk.trace import ReadableSpan, TracerProvider
from opentelemetry.sdk.trace.export import SpanExportResult
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
from opentelemetry.sdk.trace.sampling import Decision, StaticSampler
import pytest

from rasm.telemetry.package import instrument_package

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


def test_spans_wait_for_a_flush_and_leave_in_one_batch(written: io.StringIO) -> None:
    """Ended spans reach no exporter until `force_flush`, which exports them all and reports success."""
    exporter = InMemorySpanExporter()
    with instrument_package("plugin", written, service="plugin", exporter=exporter) as provider:
        _ended(provider, "frame", "render")
        assert not _names(exporter)
        assert provider.force_flush()
        assert _names(exporter) == ["frame", "render"]


def test_a_flush_exports_only_sampled_spans_within_capacity(written: io.StringIO, monkeypatch: pytest.MonkeyPatch) -> None:
    """Spans past `OTEL_BSP_MAX_QUEUE_SIZE` push out the oldest, and one the sampler records without sampling takes no place."""
    monkeypatch.setenv("OTEL_BSP_MAX_QUEUE_SIZE", "2")
    exporter = InMemorySpanExporter()
    with instrument_package("plugin", written, service="plugin", exporter=exporter) as provider:
        _ended(provider, "a", "b", "c")
        provider.sampler = StaticSampler(Decision.RECORD_ONLY)
        with provider.get_tracer("plugin.unsampled").start_as_current_span("d") as unsampled:
            assert unsampled.is_recording()
        assert not _names(exporter)
        assert provider.force_flush()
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
    """A flush whose exporter answers failure reports failure, and an empty flush reports success without exporting."""
    exporter = _Refusing()
    with instrument_package("plugin", written, service="plugin", exporter=exporter) as provider:
        assert provider.force_flush()
        _ended(provider, "refused")
        assert not provider.force_flush()
        assert _names(exporter) == ["refused"]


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
