"""Production log formatting and redaction, disabled tracing, and OTLP batch serialization."""

from contextlib import closing
import io
import logging

import msgspec
from opentelemetry.exporter.otlp.proto.common.trace_encoder import encode_spans
from opentelemetry.proto.collector.trace.v1.trace_service_pb2 import ExportTraceServiceRequest
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter
from opentelemetry.trace import NoOpTracerProvider
import pytest

from rasm.testing.bench import BenchmarkFixture, digest_bytes
import rasm_telemetry
from rasm_telemetry.export import ManualSpanProcessor, provider

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("isolated_telemetry")

_NESTED_PAYLOAD: dict[str, object] = {
    "headers": {"Authorization": "Bearer s3cr3t-token-value", "x-request-id": "req-0042"},
    "db": {"credentials": [{"password": "s3cr3t-db-password", "host": "127.0.0.1"}]},
    "metrics": {"frames": 240, "tokens": 12, "duration_ms": 14.25},
}

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("calls", [pytest.param(1000, id="easy-1000"), pytest.param(100_000, id="hard-100000")])
def test_bench_telemetry_disabled_level_fast_path(benchmark: BenchmarkFixture, calls: int) -> None:
    """Measures the Rasm logger's DEBUG fast path under a WARNING threshold."""
    stream = io.StringIO()
    bound = rasm_telemetry.logger("bench.disabled")
    previous = bound.level
    bound.setLevel(logging.WARNING)

    def run() -> None:
        for index in range(calls):
            bound.debug("skipped", step=index)

    with closing(rasm_telemetry.LogSettings(level="warning").handler(stream, service="bench", version="0.1.0")) as handler:
        bound.addHandler(handler)
        try:
            benchmark(run)
        finally:
            bound.removeHandler(handler)
            bound.setLevel(previous)
    assert not stream.getvalue()


@pytest.mark.parametrize("calls", [pytest.param(1000, id="easy-1000"), pytest.param(100_000, id="hard-100000")])
def test_bench_telemetry_disabled_span(benchmark: BenchmarkFixture, calls: int) -> None:
    """Measures the OTel API fast path when the SDK is disabled."""
    tracer = NoOpTracerProvider().get_tracer("bench.telemetry")

    def run() -> None:
        for index in range(calls):
            with tracer.start_as_current_span("disabled", attributes={"step": index}):
                pass

    benchmark(run)
    with tracer.start_as_current_span("oracle") as span:
        assert not span.is_recording()
        assert not span.get_span_context().is_valid


@pytest.mark.parametrize("records,nested_secrets", [pytest.param(100, False, id="easy-100-flat"), pytest.param(5000, True, id="hard-5000-nested-redaction-span")])
def test_bench_telemetry_json_encoding_and_redaction(benchmark: BenchmarkFixture, records: int, *, nested_secrets: bool) -> None:
    """Measures JSON lines and deep credential redaction under an enabled span."""
    tracer_provider = TracerProvider(shutdown_on_exit=False)
    tracer = tracer_provider.get_tracer("bench.telemetry")
    stream = io.StringIO()
    log_records = tuple(
        logging.makeLogRecord(
            {"msg": "request %d", "args": (index,), "levelno": logging.INFO, "name": "bench.hot", **_NESTED_PAYLOAD}
            if nested_secrets
            else {"msg": "tick %d", "args": (index,), "levelno": logging.INFO, "name": "bench.hot", "frames": index}
        )
        for index in range(records)
    )

    def setup() -> None:
        stream.seek(0)
        stream.truncate()

    with closing(rasm_telemetry.LogSettings().handler(stream, service="bench", version="0.1.0")) as handler, tracer.start_as_current_span("bench-emit") as span:

        def run() -> None:
            for record in log_records:
                handler.handle(record)

        benchmark.pedantic(run, setup=setup, rounds=5, warmup_rounds=1)
        raw = stream.getvalue().encode()
        decoded = tuple(msgspec.json.decode(line, type=dict[str, object]) for line in raw.splitlines())
        assert tuple(row["body"] for row in decoded) == tuple(f"{'request' if nested_secrets else 'tick'} {index}" for index in range(records))
        assert all(row["trace_id"] == f"{span.get_span_context().trace_id:032x}" for row in decoded)
        assert b"s3cr3t" not in raw
        if nested_secrets:
            assert raw.count(b"[redacted]") == records * 2
        benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(tuple((row["body"], row["attributes"]) for row in decoded), order="deterministic"))
    tracer_provider.shutdown()


@pytest.mark.parametrize("records", [pytest.param(100, id="easy-100"), pytest.param(5000, id="hard-5000")])
def test_bench_telemetry_otlp_batch_serialization(benchmark: BenchmarkFixture, records: int) -> None:
    """Serializes real sampled spans held by the Rasm manual processor into an OTLP payload."""
    exporter = InMemorySpanExporter()
    held = provider("bench", "0.1.0", ManualSpanProcessor(exporter, held=records))
    try:
        tracer = held.get_tracer("bench.telemetry")
        for index in range(records):
            with tracer.start_as_current_span(f"request-{index}", attributes={"step": index, "duration_ms": 14.25}) as span:
                span.add_event("frame", attributes={"frames": 240})
        assert held.force_flush()
        spans = exporter.get_finished_spans()
        assert len(spans) == records

        raw = benchmark(lambda: encode_spans(spans).SerializeToString(deterministic=True))

        request = ExportTraceServiceRequest.FromString(raw)
        decoded = tuple(span for resource in request.resource_spans for scope in resource.scope_spans for span in scope.spans)
        assert tuple(span.name for span in decoded) == tuple(span.name for span in spans)
        assert tuple(span.span_id for span in decoded) == tuple(span.context.span_id.to_bytes(8, "big") for span in spans)
        assert all(span.events[0].name == "frame" for span in decoded)
        benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(tuple(span.name for span in decoded)))
    finally:
        held.shutdown()
