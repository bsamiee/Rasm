"""Entries of `rasm.telemetry`: the level check of a filtered call, one entry formatted into a JSON line with its credentials redacted and its trace context, and another program's output as entries."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import closing, ExitStack
from functools import partial
import io
from itertools import cycle, islice
import logging
import os
import pathlib
from typing import TextIO

import msgspec
import pytest
lazy from opentelemetry.sdk.trace import TracerProvider

from rasm.telemetry.logs import logger, relay_output
from rasm.telemetry.settings import LogSettings
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced

# --- [VALUES] ---------------------------------------------------------------------------

_NESTING = (
    pytest.param({"frame": 12, "samples": 128, "duration_ms": 14.25, "layer": "ViewLayer"}, {"frame": 12, "samples": 128, "duration_ms": 14.25, "layer": "ViewLayer"}, id="nesting=flat"),
    pytest.param(
        {
            "headers": {"Authorization": "Bearer s3cr3t-token-value", "x-request-id": "req-0042"},
            "db": {"credentials": [{"password": "s3cr3t-db-password", "host": "127.0.0.1"}], "pool": ({"api_key": "s3cr3t-key", "size": 4},)},
            "metrics": {"frames": 240, "tokens": 12, "duration_ms": 14.25},
        },
        {
            "headers": {"Authorization": "[redacted]", "x-request-id": "req-0042"},
            "db": {"credentials": "[redacted]", "pool": [{"api_key": "[redacted]", "size": 4}]},
            "metrics": {"frames": 240, "tokens": 12, "duration_ms": 14.25},
        },
        id="nesting=credentials",
    ),
)
_OUTPUT = (
    pytest.param(
        (
            (
                b"Fra:12 Mem:1.20M (Peak 1.31M) | Time:00:01.42 | Mem:0.84M, Peak:0.84M | Scene, ViewLayer | Sample 64/128\n",
                "Fra:12 Mem:1.20M (Peak 1.31M) | Time:00:01.42 | Mem:0.84M, Peak:0.84M | Scene, ViewLayer | Sample 64/128",
            ),
            (b"\n", None),
            (b"  Synchronizing object | Cube.001  \r\n", "  Synchronizing object | Cube.001"),
            ("Saved: '/tmp/render/0012.exr' — نمای جنوبی\n".encode(), "Saved: '/tmp/render/0012.exr' — نمای جنوبی"),
        ),
        id="text=utf8",
    ),
    pytest.param(
        ((b"Fra:12 \xa0Mem:1.20M | Sample 64/128\n", repr(b"Fra:12 \xa0Mem:1.20M | Sample 64/128")), (b"\xff\xfeS\x00a\x00v\x00e\x00d\x00\n", repr(b"\xff\xfeS\x00a\x00v\x00e\x00d\x00"))),
        id="text=undecodable",
    ),
)

# --- [TYPES] ----------------------------------------------------------------------------


class _Line(msgspec.Struct, frozen=True, kw_only=True):
    """Fields of one JSON log line the oracles read."""

    body: str
    severity_text: str
    scope: str
    trace_id: str = ""
    span_id: str = ""
    attributes: Mapping[str, object] = msgspec.field(default_factory=dict)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def log_output() -> Iterator[tuple[logging.StreamHandler[TextIO], io.StringIO]]:
    """Yields a JSON line handler with a discard stream and a stream for reading records."""
    with (
        pathlib.Path(os.devnull).open("w", encoding="utf-8") as discarded,
        io.StringIO() as stream,
        closing(LogSettings().handler(discarded, service="bench", version="0.1.0")) as formatting,
        closing(logging.StreamHandler[TextIO](discarded)) as handler,
    ):
        handler.setFormatter(formatting.formatter)
        yield handler, stream


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_logger_disabled(benchmark: BenchmarkFixture, log_output: tuple[logging.StreamHandler[TextIO], io.StringIO], isolated_telemetry: Callable[[], list[logging.Handler]]) -> None:
    """Level check of a `debug` entry a `warning` threshold filters, context merge included, the cost every disabled entry pays."""
    handler, stream = log_output
    log = logger("bench.disabled")
    log.setLevel(logging.WARNING)
    handler.setStream(stream)
    isolated_telemetry()[:] = [handler]
    skipped = partial(log.debug, "Frame skipped", frame=12)
    assert benchmark(skipped) is None
    benchmark.extra_info |= counted(skipped, calls=4096)
    log.warning("Frame late", frame=12)
    assert tuple((line.body, line.attributes["frame"]) for line in msgspec.json.Decoder(_Line).decode_lines(stream.getvalue())) == (("Frame late", 12),)


@pytest.mark.parametrize("fields, masked", _NESTING)
def test_handler_formatted(
    benchmark: BenchmarkFixture,
    log_output: tuple[logging.StreamHandler[TextIO], io.StringIO],
    isolated_telemetry: Callable[[], list[logging.Handler]],
    fields: dict[str, object],
    masked: dict[str, object],
) -> None:
    """One `info` entry through the logger chain into a JSON line: call site, credentials redacted at any depth, the current span's trace context, and resource."""
    handler, stream = log_output
    log = logger("bench.formatted")
    log.setLevel(logging.INFO)
    isolated_telemetry()[:] = [handler]
    entered = partial(log.info, "Frame rendered", **fields)
    with ExitStack() as scope:
        provider = TracerProvider(shutdown_on_exit=False)
        scope.callback(provider.shutdown)
        span = scope.enter_context(provider.get_tracer("bench").start_as_current_span("bench-entry"))
        benchmark(entered)
        costs = counted(entered, calls=1024) | traced(entered)
        handler.setStream(stream)
        entered()
    line = msgspec.json.decode(stream.getvalue(), type=_Line)
    assert (line.body, line.severity_text, line.scope) == ("Frame rendered", "INFO", log.name)
    context = span.get_span_context()
    assert (line.trace_id, line.span_id) == (f"{context.trace_id:032x}", f"{context.span_id:016x}")
    assert line.attributes["code.function.name"] == test_handler_formatted.__name__
    assert {name: line.attributes[name] for name in fields} == masked
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode((line.body, masked), order="deterministic")), **costs}


@pytest.mark.parametrize("pattern", _OUTPUT)
def test_relay_output(benchmark: BenchmarkFixture, log_output: tuple[logging.StreamHandler[TextIO], io.StringIO], pattern: tuple[tuple[bytes, str | None], ...]) -> None:
    """Output of another program written line by line through a handler as `INFO` entries: trailing space removed, blank lines left out, and a line that is no UTF-8 written as the `repr` of its bytes."""
    handler, stream = log_output
    rows = tuple(islice(cycle(pattern), 1024))
    output, expected = tuple(raw for raw, _ in rows), tuple(text for _, text in rows if text is not None)

    def relay() -> tuple[str, ...]:
        return tuple(relay_output(output, handler, "bench.child"))

    yielded = benchmark(relay)
    costs = counted(relay, calls=8) | traced(relay)
    handler.setStream(stream)
    assert yielded == relay() == expected
    assert tuple((line.body, line.severity_text, line.scope) for line in msgspec.json.Decoder(_Line).decode_lines(stream.getvalue())) == tuple((text, "INFO", "bench.child") for text in expected)
    benchmark.extra_info |= {"digest": digest_bytes("\n".join(yielded).encode()), **costs}
