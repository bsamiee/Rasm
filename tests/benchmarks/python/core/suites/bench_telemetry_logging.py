"""Benchmarks for `rasm_telemetry` structured JSON record encoding, nested credential redaction, and disabled-level fast paths."""

import io
import logging

import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest
import rasm_telemetry

from conftest import BenchmarkFixture
from fixtures.records import digest_bytes

# --- [CONSTANTS] ------------------------------------------------------------------------

_NESTED_PAYLOAD: dict[str, object] = {
    "headers": {"Authorization": "Bearer s3cr3t-token-value", "x-request-id": "req-0042"},
    "db": {"credentials": [{"password": "s3cr3t-db-password", "host": "127.0.0.1"}]},
    "metrics": {"frames": 240, "tokens": 12, "duration_ms": 14.25},
}

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("calls", [pytest.param(1000, id="easy-1000"), pytest.param(50_000, id="hard-50000")])
def test_bench_telemetry_disabled_level_fast_path(benchmark: BenchmarkFixture, calls: int) -> None:
    """Measures `rasm_telemetry.logger` overhead when DEBUG records are filtered by WARNING threshold."""
    stream = io.StringIO()
    handler = rasm_telemetry.LogSettings(level="warning").handler(stream, service="bench", version="0.1.0")
    log = rasm_telemetry.logger(f"bench.disabled.{calls}")
    log.addHandler(handler)
    log.setLevel(logging.WARNING)
    try:

        def run() -> int:
            for index in range(calls):
                log.debug("skipped", step=index)
            return stream.tell()

        written_bytes = benchmark(run)
    finally:
        log.removeHandler(handler)
    assert written_bytes == 0


@pytest.mark.parametrize("records,nested_secrets", [pytest.param(100, False, id="easy-100-flat"), pytest.param(2000, True, id="hard-2000-nested-redaction-span")])
def test_bench_telemetry_json_encoding_and_redaction(benchmark: BenchmarkFixture, records: int, *, nested_secrets: bool) -> None:
    """Measures `LogSettings.handler` JSON line formatting, OTel span correlation, and deep credential redaction."""
    tracer = TracerProvider().get_tracer("bench.telemetry")

    def run() -> tuple[int, str, bytes]:
        stream = io.StringIO()
        handler = rasm_telemetry.LogSettings().handler(stream, service="bench", version="0.1.0")
        with tracer.start_as_current_span("bench-emit"):
            for index in range(records):
                fields: dict[str, object] = (
                    {"msg": "request %d", "args": (index,), "levelno": logging.INFO, "name": "bench.hot", **_NESTED_PAYLOAD}
                    if nested_secrets
                    else {"msg": "tick %d", "args": (index,), "levelno": logging.INFO, "name": "bench.hot", "frames": index}
                )
                handler.handle(logging.makeLogRecord(fields))
        raw = stream.getvalue().encode("utf-8")
        lines = raw.splitlines()
        return len(lines), digest_bytes(raw), raw

    line_count, digest, raw = benchmark(run)
    assert line_count == records
    assert len(digest) == 16
    assert b"s3cr3t" not in raw
    if nested_secrets:
        sample = msgspec.json.decode(raw.splitlines()[0], type=dict[str, object])
        assert sample["body"] == "request 0"
        assert b"[redacted]" in raw
