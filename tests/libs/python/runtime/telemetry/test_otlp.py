"""OTLP HTTP trace collector (`rasm_telemetry.otlp.Collector`): option forwarding, compression codecs, environment fallback, and wire-to-in-memory span parity."""

import gzip
import os
import zlib

from opentelemetry.exporter.otlp.common import http
from opentelemetry.exporter.otlp.proto.http import Compression
from opentelemetry.proto.collector.trace.v1.trace_service_pb2 import ExportTraceServiceRequest
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
import pytest

from rasm_telemetry.otlp import Collector
from rasm_testing.hosting import Answer, Hosted, Received

# --- [OPERATIONS] -----------------------------------------------------------------------


def _decoded(request: Received, /) -> ExportTraceServiceRequest:
    match request.headers.get("content-encoding"):
        case "gzip":
            payload = gzip.decompress(request.body)
        case "deflate":
            payload = zlib.decompress(request.body)
        case _:
            payload = request.body
    envelope = ExportTraceServiceRequest()
    envelope.ParseFromString(payload)
    return envelope


def _clear_otlp(monkeypatch: pytest.MonkeyPatch, /) -> None:
    for name in [name for name in os.environ if name.startswith("OTEL_EXPORTER_OTLP")]:
        monkeypatch.delenv(name)


@pytest.mark.parametrize(
    "compression, expected_encoding",
    [
        (Compression.NoCompression, None),
        (Compression.Gzip, "gzip"),
        (Compression.Deflate, "deflate"),
        (http.Compression.GZIP, "gzip"),
    ],
)
def test_collector_forwards_endpoint_headers_timeout_and_compression_matching_in_memory_spans(
    hosted: Hosted, monkeypatch: pytest.MonkeyPatch, compression: Compression | http.Compression, expected_encoding: str | None
) -> None:
    """Explicit collector options post protobuf spans to the exact URL with headers and encoding, matching `InMemorySpanExporter` span IDs and attributes."""
    _clear_otlp(monkeypatch)
    base, received = hosted(lambda _: Answer(status=200))
    collector = Collector(endpoint=f"{base}/custom/traces", headers={"x-api-key": "tok-42", "x-tenant": "north"}, timeout=5.0, compression=compression)
    exporter = collector.exporter()
    memory = InMemorySpanExporter()
    provider = TracerProvider()
    provider.add_span_processor(SimpleSpanProcessor(exporter))
    provider.add_span_processor(SimpleSpanProcessor(memory))
    with provider.get_tracer("probe").start_as_current_span("render.frame") as span:
        span.set_attribute("frame", 7)
    provider.shutdown()
    assert len(received) == 1
    request = received[0]
    assert (request.method, request.path) == ("POST", "/custom/traces")
    assert request.headers["x-api-key"] == "tok-42"
    assert request.headers["x-tenant"] == "north"
    assert request.headers.get("content-encoding") == expected_encoding
    envelope = _decoded(request)
    (wire_span,) = [span for resource_spans in envelope.resource_spans for scope_spans in resource_spans.scope_spans for span in scope_spans.spans]
    (mem_span,) = memory.get_finished_spans()
    assert mem_span.context is not None
    assert wire_span.name == mem_span.name == "render.frame"
    assert int.from_bytes(wire_span.trace_id, "big") == mem_span.context.trace_id
    assert int.from_bytes(wire_span.span_id, "big") == mem_span.context.span_id
    assert {attribute.key: attribute.value.int_value for attribute in wire_span.attributes} == {"frame": 7}


def test_collector_defers_none_options_to_otlp_environment_variables(hosted: Hosted, monkeypatch: pytest.MonkeyPatch) -> None:
    """Leaving `Collector` fields `None` falls back to `OTEL_EXPORTER_OTLP_TRACES_*` and `OTEL_EXPORTER_OTLP_*` environment variables."""
    _clear_otlp(monkeypatch)
    base, received = hosted(lambda _: Answer(status=200))
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", f"{base}/env/traces")
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_TRACES_HEADERS", "x-from-env=yes")
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_TRACES_COMPRESSION", "gzip")
    provider = TracerProvider()
    provider.add_span_processor(SimpleSpanProcessor(Collector().exporter()))
    with provider.get_tracer("probe").start_as_current_span("env.routed"):
        pass
    provider.shutdown()
    assert len(received) == 1
    request = received[0]
    assert (request.method, request.path, request.headers.get("x-from-env"), request.headers.get("content-encoding")) == ("POST", "/env/traces", "yes", "gzip")
    envelope = _decoded(request)
    names = [span.name for resource_spans in envelope.resource_spans for scope_spans in resource_spans.scope_spans for span in scope_spans.spans]
    assert names == ["env.routed"]


def test_collector_base_endpoint_env_appends_traces_signal_path(hosted: Hosted, monkeypatch: pytest.MonkeyPatch) -> None:
    """When only the generic `OTEL_EXPORTER_OTLP_ENDPOINT` is set, the exporter appends `/v1/traces`."""
    _clear_otlp(monkeypatch)
    base, received = hosted(lambda _: Answer(status=200))
    monkeypatch.setenv("OTEL_EXPORTER_OTLP_ENDPOINT", base)
    provider = TracerProvider()
    provider.add_span_processor(SimpleSpanProcessor(Collector().exporter()))
    with provider.get_tracer("probe").start_as_current_span("signal.path"):
        pass
    provider.shutdown()
    assert len(received) == 1
    assert (received[0].method, received[0].path) == ("POST", "/v1/traces")
