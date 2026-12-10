"""Real Rasm invocation dispatch, JSON/fault output and cold process startup."""

import io
import logging
import os
from pathlib import Path
import shlex
import subprocess
import sys
from typing import Annotated

import anyio
from cyclopts import App, Parameter
from expression import Error, Ok
import msgspec
from opentelemetry.trace import NoOpTracerProvider
import pytest

from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.telemetry import QUIET_OTEL_ENV
from rasm_cli import EXITS, Invocation, Settings
from rasm_records import Fault, Outcome, Reason
from rasm_telemetry import logger

# --- [MODELS] ---------------------------------------------------------------------------


class Payload(msgspec.Struct, frozen=True, kw_only=True):
    """One emitted command result."""

    label: str
    count: int
    folder: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def _app_built() -> App:
    """Returns a fresh CLI with result and refusal commands and injected cache folders."""
    app = App(name="bench-tool")

    @app.command
    def emit(label: str, count: int = 1, *, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Payload, ...]]:
        return Ok(tuple(Payload(label=label, count=idx, folder=str(cache)) for idx in range(count)))

    @app.command
    def refuse(label: str) -> Outcome[object]:
        return Error(Fault.of(Reason.INVALID, label, "bad"))

    return app


async def _dispatch(invocation: Invocation, /) -> object:
    try:
        await invocation.run()
    except SystemExit as exited:
        return exited.code


_COLD_SCRIPT = """from pathlib import Path
import sys
from typing import Annotated

import anyio
from cyclopts import App, Parameter
from expression import Ok
import msgspec

from rasm_cli import invoked, Settings
from rasm_records import Outcome


class Payload(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    count: int
    folder: str


app = App(name="bench-tool")


@app.command
def emit(label: str, count: int = 1, *, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Payload, ...]]:
    return Ok(tuple(Payload(label=label, count=idx, folder=str(cache)) for idx in range(count)))


cache = Path(sys.argv[1])
with invoked(app, tuple(sys.argv[2:]), Settings(cache_dir=cache, output_dir=cache)) as invocation:
    anyio.run(invocation.run)
"""


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("batch_size", [pytest.param(16, id="easy-16"), pytest.param(400, id="hard-400")])
def test_bench_cli_parse_dispatch_and_exited(benchmark: BenchmarkFixture, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, batch_size: int) -> None:
    """Measures Invocation.run, including Cyclopts binding, folder injection, and exited."""
    app = _app_built()
    raw_out = io.BytesIO()
    stdout = io.TextIOWrapper(raw_out, encoding="utf-8")
    stderr = io.StringIO()
    monkeypatch.setattr(sys, "stdout", stdout)
    monkeypatch.setattr(sys, "stderr", stderr)
    bound = logger("bench-tool")
    previous = bound.level
    bound.setLevel(logging.CRITICAL)
    settings = Settings(cache_dir=tmp_path)
    tracer = NoOpTracerProvider().get_tracer("bench-tool")
    invocations = tuple(
        Invocation(
            app=app,
            tokens=("refuse", f"shot-{index}") if index % 8 == 7 else ("emit", f"shot-{index}", "--count", "4"),
            settings=settings,
            log=bound,
            reload=lambda _: None,
            span=tracer.start_span("bench-tool"),
        )
        for index in range(batch_size)
    )

    def setup() -> None:
        stdout.flush()
        raw_out.seek(0)
        raw_out.truncate()
        stderr.seek(0)
        stderr.truncate()

    async def run() -> tuple[object, ...]:
        return tuple([await _dispatch(invocation) for invocation in invocations])

    try:
        statuses = benchmark.pedantic(lambda: anyio.run(run), setup=setup, rounds=5, warmup_rounds=1)
    finally:
        bound.setLevel(previous)
    stdout.flush()
    expected = tuple(Payload(label=f"shot-{index}", count=slot, folder=str(tmp_path)) for index in range(batch_size) if index % 8 != 7 for slot in range(4))
    assert tuple(msgspec.json.Decoder(Payload).decode_lines(raw_out.getvalue())) == expected
    assert statuses == tuple(EXITS[Reason.INVALID] if index % 8 == 7 else 0 for index in range(batch_size))
    assert stderr.getvalue().splitlines() == [Fault.of(Reason.INVALID, f"shot-{index}", "bad")[0].message for index in range(batch_size) if index % 8 == 7]
    benchmark.extra_info["digest"] = digest_bytes(raw_out.getvalue())


def test_bench_cli_cold_startup(benchmark: BenchmarkFixture, tmp_path: Path, pytestconfig: pytest.Config) -> None:
    """Measures independent processes executing the real invocation scope, supplementing latency with Hyperfine counters."""
    entry = tmp_path / "entry.py"
    entry.write_text(_COLD_SCRIPT, encoding="utf-8")
    command = (sys.executable, str(entry), str(tmp_path), "emit", "cold", "--count", "4")
    cwd = tmp_path
    environment = {**os.environ, **QUIET_OTEL_ENV, "OTEL_SDK_DISABLED": "true"}

    def run() -> subprocess.CompletedProcess[bytes]:
        return subprocess.run(command, cwd=cwd, env=environment, capture_output=True, check=True)

    completed = benchmark.pedantic(run, rounds=5, warmup_rounds=1)
    assert tuple(msgspec.json.Decoder(Payload).decode_lines(completed.stdout)) == tuple(Payload(label="cold", count=index, folder=str(tmp_path)) for index in range(4))
    assert not completed.stderr
    benchmark.extra_info["digest"] = digest_bytes(completed.stdout)
    if not pytestconfig.getoption("benchmark_disable"):
        artifact = tmp_path / "hyperfine.json"
        subprocess.run(
            ("hyperfine", "--shell=none", "--metrics", "time_wall_clock,instructions,memory_peak_resident", "--warmup", "1", "--runs", "5", "--export-json", str(artifact), shlex.join(command)),
            cwd=cwd,
            env=environment,
            capture_output=True,
            check=True,
        )
        benchmark.extra_info["hyperfine"] = msgspec.json.decode(artifact.read_bytes())
