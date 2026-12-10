"""OTLP HTTP trace collector (`rasm_telemetry.otlp.Collector`): option forwarding, compression codecs, environment fallback, and wire-to-in-memory span parity."""

from dataclasses import replace
import gzip
import zlib

from opentelemetry.exporter.otlp.common import http
from opentelemetry.exporter.otlp.proto.http import Compression
from opentelemetry.proto.collector.trace.v1.trace_service_pb2 import ExportTraceServiceRequest
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
import pytest

from rasm.testing.hosting import Answer, Hosted, Received
from rasm_telemetry.otlp import Collector

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("isolated_telemetry")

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


@pytest.mark.parametrize(
    "collector, variables, path, headers, encoding",
    [
        *(
            (
                Collector(endpoint="/custom/traces", headers={"x-api-key": "tok-42", "x-tenant": "north"}, timeout=5.0, compression=compression),
                {},
                "/custom/traces",
                {"x-api-key": "tok-42", "x-tenant": "north"},
                encoding,
            )
            for compression, encoding in ((Compression.NoCompression, None), (Compression.Gzip, "gzip"), (Compression.Deflate, "deflate"), (http.Compression.GZIP, "gzip"))
        ),
        (
            Collector(),
            {"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "{base}/env/traces", "OTEL_EXPORTER_OTLP_TRACES_HEADERS": "x-from-env=yes", "OTEL_EXPORTER_OTLP_TRACES_COMPRESSION": "gzip"},
            "/env/traces",
            {"x-from-env": "yes"},
            "gzip",
        ),
        (Collector(), {"OTEL_EXPORTER_OTLP_ENDPOINT": "{base}"}, "/v1/traces", {}, None),
    ],
)
def test_collector_posts_protobuf_spans(
    hosted: Hosted, monkeypatch: pytest.MonkeyPatch, collector: Collector, variables: dict[str, str], path: str, headers: dict[str, str], encoding: str | None
) -> None:
    """Explicit options or environment fallbacks select the wire destination, headers, and codec without changing span data."""
    base, received = hosted(lambda _: Answer())
    for name, value in variables.items():
        monkeypatch.setenv(name, value.format(base=base))
    configured = replace(collector, endpoint=f"{base}{collector.endpoint}" if collector.endpoint is not None else None)
    memory = InMemorySpanExporter()
    provider = TracerProvider()
    provider.add_span_processor(SimpleSpanProcessor(configured.exporter()))
    provider.add_span_processor(SimpleSpanProcessor(memory))
    with provider.get_tracer("probe").start_as_current_span("render.frame") as span:
        span.set_attribute("frame", 7)
    provider.shutdown()
    (request,) = received
    assert (request.method, request.path, request.headers.get("content-encoding")) == ("POST", path, encoding)
    assert headers.items() <= request.headers.items()
    envelope = _decoded(request)
    (wire_span,) = (span for resource_spans in envelope.resource_spans for scope_spans in resource_spans.scope_spans for span in scope_spans.spans)
    (mem_span,) = memory.get_finished_spans()
    assert mem_span.context is not None
    assert wire_span.name == mem_span.name == "render.frame"
    assert int.from_bytes(wire_span.trace_id, "big") == mem_span.context.trace_id
    assert int.from_bytes(wire_span.span_id, "big") == mem_span.context.span_id
    assert {attribute.key: attribute.value.int_value for attribute in wire_span.attributes} == {"frame": 7}
