"""Spans held by `telemetry.export.ManualSpanProcessor` until a flush exports them, and the resource of `telemetry.export.provider`."""

from collections.abc import Sequence
from itertools import starmap
import os
from threading import Event
from typing import override

from expression.collections import seq
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.sdk.trace.export import SpanExportResult
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
from opentelemetry.trace import SpanContext, TraceFlags
import pytest

from rasm.telemetry.export import ManualSpanProcessor, provider

# --- [OPERATIONS] -----------------------------------------------------------------------


def _names(exporter: InMemorySpanExporter, /) -> list[str]:
    return [span.name for span in exporter.get_finished_spans()]


# --- [FIXTURES] -------------------------------------------------------------------------


class _Refusing(InMemorySpanExporter):
    """Exporter keeping each batch and answering every export with failure."""

    @override
    def export(self, spans: Sequence[ReadableSpan]) -> SpanExportResult:
        super().export(spans)
        return SpanExportResult.FAILURE


def _ended(name: str, flags: int = TraceFlags.SAMPLED, /) -> ReadableSpan:
    return ReadableSpan(name, context=SpanContext(trace_id=7, span_id=len(name), is_remote=False, trace_flags=TraceFlags(flags)))


# --- [TESTS] ----------------------------------------------------------------------------


def test_spans_wait_for_a_flush_and_export_in_one_batch(request: pytest.FixtureRequest) -> None:
    """Spans a provider ends reach no exporter until `force_flush`, which exports every sampled one and reports success."""
    exporter = InMemorySpanExporter()
    held = provider("suite-flush", "1.2.3", ManualSpanProcessor(exporter))
    request.addfinalizer(held.shutdown)
    tracer = held.get_tracer("suite")
    with tracer.start_as_current_span("render"), tracer.start_as_current_span("frame"):
        pass
    assert not _names(exporter)
    assert held.force_flush()
    assert _names(exporter) == ["frame", "render"]


@pytest.mark.parametrize(
    "capacity, spans, expected",
    [(3, (("kept", TraceFlags.SAMPLED), ("unsampled", TraceFlags.DEFAULT)), ["kept"]), (2, (("a", TraceFlags.SAMPLED), ("bb", TraceFlags.SAMPLED), ("ccc", TraceFlags.SAMPLED)), ["bb", "ccc"])],
)
def test_flush_exports_only_sampled_spans_within_capacity(request: pytest.FixtureRequest, capacity: int, spans: tuple[tuple[str, int], ...], expected: list[str]) -> None:
    """Drop unsampled spans and the oldest entries exceeding capacity."""
    exporter = InMemorySpanExporter()
    processor = ManualSpanProcessor(exporter, held=capacity)
    request.addfinalizer(processor.shutdown)
    seq.iter(processor.on_end)(starmap(_ended, spans))
    assert not _names(exporter)
    assert processor.force_flush()
    assert _names(exporter) == expected


def test_a_refused_send_keeps_the_spans_for_the_next_flush(request: pytest.FixtureRequest) -> None:
    """While the host refuses a send, a flush exports nothing and reports failure, and the next allowed flush exports the held spans."""
    exporter, allowed = InMemorySpanExporter(), Event()
    processor = ManualSpanProcessor(exporter, allowed=allowed.is_set)
    request.addfinalizer(processor.shutdown)
    processor.on_end(_ended("held"))
    assert (processor.force_flush(), _names(exporter)) == (False, [])
    allowed.set()
    assert (processor.force_flush(), _names(exporter)) == (True, ["held"])


def test_a_flush_reports_the_exporter_refusing_its_batch(request: pytest.FixtureRequest) -> None:
    """A flush whose exporter answers failure reports failure, and an empty flush reports success without exporting."""
    exporter = _Refusing()
    processor = ManualSpanProcessor(exporter)
    request.addfinalizer(processor.shutdown)
    assert processor.force_flush()
    processor.on_end(_ended("refused"))
    assert not processor.force_flush()
    assert _names(exporter) == ["refused"]


@pytest.mark.parametrize("allowed,exported", [(True, ["before"]), (False, [])])
def test_shutdown_exports_where_allowed_and_drops_every_later_span(*, allowed: bool, exported: list[str]) -> None:
    """Shutdown exports the held spans where a send is allowed, else drops them, drops spans ended after it, and shuts the exporter down."""
    exporter = InMemorySpanExporter()
    processor = ManualSpanProcessor(exporter, allowed=lambda: allowed)
    processor.on_end(_ended("before"))
    processor.shutdown()
    processor.on_end(_ended("after"))
    processor.force_flush()
    assert _names(exporter) == exported
    exporter.export([_ended("closed")])
    assert _names(exporter) == exported


def test_the_service_given_wins_over_its_variables_and_detectors_fill_the_rest(monkeypatch: pytest.MonkeyPatch, request: pytest.FixtureRequest) -> None:
    """The resource names the service and version given over `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`, keeps the other attributes those name, and holds the process detector's id."""
    monkeypatch.setenv("OTEL_SERVICE_NAME", "from-variable")
    monkeypatch.setenv("OTEL_RESOURCE_ATTRIBUTES", "service.name=from-attributes,service.version=0.0.0,deployment.environment.name=staging")
    held = provider("suite-resource", "1.2.3")
    request.addfinalizer(held.shutdown)
    attributes = held.resource.attributes
    assert (attributes["service.name"], attributes["service.version"], attributes["deployment.environment.name"], attributes["process.pid"]) == ("suite-resource", "1.2.3", "staging", os.getpid())
