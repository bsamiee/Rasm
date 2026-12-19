"""`rasm.cli` invocations: one command line parsed, supplied its folders, run, written, logged, and ended inside a held telemetry scope, and a tool's start to exit in a fresh process."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import redirect_stderr, redirect_stdout
from functools import partial
import importlib
import io
import logging
import os
from pathlib import Path
import subprocess
import sys

import msgspec
import pytest

from rasm.cli.invocations import Invocation, invoked
from rasm.cli.results import reason_status
from rasm.cli.settings import Settings
from rasm.records.faults import Fault, Reason
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced, waited
from rasm.testing.telemetry import QUIET_OTEL_ENV

# --- [CONSTANTS] ------------------------------------------------------------------------

_UNLOADED = tuple(
    f"{name}."
    for name in ("concurrent_log_handler", "numpy", "opentelemetry", "platformdirs", "portalocker", "pydantic", "pydantic_settings", "rasm.cli.invocations", "rasm.telemetry.process", "structlog")
)
_INVOKED = (
    *(pytest.param(("emit", "shot", "--count", str(lines)), lines, (), id=f"result=lines-{lines}") for lines in (1, 1024)),
    pytest.param(("refuse", "shot"), 0, Fault.of(Reason.INVALID, "shot", "bad"), id="result=fault"),
)
_COLD = (pytest.param(("--version",), id="tokens=version"), pytest.param(("emit", "cold", "--count", "4"), id="tokens=emit"))

# --- [MODELS] ---------------------------------------------------------------------------


class _Line(msgspec.Struct, frozen=True, kw_only=True):
    """Body and attributes of one log line."""

    body: str
    attributes: Mapping[str, object]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _status(invocation: Invocation, /) -> int | str | None:
    """Runs a command line whose command never suspends to the status its exit carries."""
    try:
        invocation.run().send(None)
    except SystemExit as exited:
        return exited.code
    return None


def _payload_bytes(rows: Iterable[msgspec.Struct], /) -> bytes:
    """Represent emitted records with the fixture's cache path removed."""
    return msgspec.json.Encoder().encode_lines(msgspec.structs.replace(row, folder="") for row in rows)


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def tool(tmp_path_factory: pytest.TempPathFactory) -> Iterator[Path]:
    """Yields a CLI script with lazily registered commands and its folder on `sys.path`."""
    folder = tmp_path_factory.mktemp("tool")
    script = folder / "bench_tool.py"
    script.write_text(
        """from typing import Annotated, NoReturn

from cyclopts import App, config, Parameter

from rasm.cli.settings import Settings
lazy from rasm.cli.invocations import invoked

app = App(name="bench-tool", version="0.1.0", version_format="plaintext", default_parameter=Parameter(negative=()), error_formatter=str)
app.meta.config = config.Env("BENCH_TOOL_", command=False)
app.command("bench_commands:emit")
app.command("bench_commands:refuse")


@app.meta.default
async def main(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings | None = None) -> NoReturn:
    with invoked(app, tokens, settings) as invocation:
        await invocation.run()


if __name__ == "__main__":
    app.meta()
""",
        encoding="utf-8",
    )
    (folder / "bench_commands.py").write_text(
        """from pathlib import Path
from typing import Annotated

from cyclopts import Parameter
from expression import Error, Ok
import msgspec

from rasm.records.faults import Fault, Outcome, Reason


class Payload(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    count: int
    folder: str


def emit(label: str, /, *, count: int = 1, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[Payload, ...]]:
    return Ok(tuple(Payload(label=label, count=index, folder=str(cache)) for index in range(count)))


def refuse(label: str, /) -> Outcome[Payload]:
    return Error(Fault.of(Reason.INVALID, label, "bad"))
""",
        encoding="utf-8",
    )
    with pytest.MonkeyPatch.context() as path:
        path.syspath_prepend(folder)
        yield script


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("tokens, lines, faults", _INVOKED)
def test_invoked(quiet_telemetry: Callable[[], list[logging.Handler]], benchmark: BenchmarkFixture, tool: Path, tokens: tuple[str, ...], lines: int, faults: tuple[Fault, ...]) -> None:
    """Parse, folder supply, dispatch, result lines, entries, and exit status of one command line inside a held telemetry scope, the cost an invocation pays past its process start."""
    payload = importlib.import_module("bench_commands").Payload
    status = reason_status(faults[0].reason) if faults else 0
    settings = Settings(log_target="stderr", cache_dir=tool.parent)
    written = io.BytesIO()
    with (
        Path(os.devnull).open("w", encoding="utf-8") as discarded,
        io.TextIOWrapper(written, encoding="utf-8", write_through=True) as captured,
        io.StringIO() as refused,
        io.StringIO() as logged,
        redirect_stdout(discarded),
        redirect_stderr(discarded),
        invoked(importlib.import_module(tool.stem).app, tokens, settings) as invocation,
    ):
        handlers = quiet_telemetry()
        handler = next(handler for handler in handlers if isinstance(handler, logging.StreamHandler) and handler.stream is discarded)
        handlers[:] = [handler]
        run = partial(_status, invocation)
        assert benchmark(run) == status
        costs = counted(run, calls=256) | traced(run)
        observed = logging.StreamHandler(logged)
        observed.setFormatter(handler.formatter)
        observed.setLevel(handler.level)
        observed.filters[:] = handler.filters
        handlers[:] = [observed]
        with redirect_stdout(captured), redirect_stderr(refused):
            assert run() == status
        output, errors = written.getvalue(), refused.getvalue()
        entries = msgspec.json.Decoder(_Line).decode_lines(logged.getvalue())
    rows = msgspec.json.Decoder(payload).decode_lines(output)
    assert rows == [payload(label=tokens[1], count=index, folder=str(tool.parent)) for index in range(lines)]
    assert errors == "".join(f"{fault.message}\n" for fault in faults)
    assert tuple((line.body, line.attributes.get("status")) for line in entries) == (*(("Command refused", None) for _ in faults), ("Command ended", status))
    benchmark.extra_info |= {"digest": digest_bytes(_payload_bytes(rows) + errors.encode()), **costs}


@pytest.mark.parametrize("tokens", _COLD)
def test_invoked_cold(benchmark: BenchmarkFixture, tool: Path, tmp_path: Path, tokens: tuple[str, ...]) -> None:
    """Start to exit of a fresh tool process: `--version` answered past argument parsing alone, with no telemetry, settings, or array package loaded, and `emit` run inside the telemetry scope it opens."""
    command = (sys.executable, str(tool), *tokens)
    environment = {**os.environ, **QUIET_OTEL_ENV, "BENCH_TOOL_CACHE_DIR": str(tmp_path), "BENCH_TOOL_OUTPUT_DIR": str(tmp_path)}

    def invoke() -> subprocess.CompletedProcess[bytes]:
        return subprocess.run(command, env=environment, capture_output=True, check=True)

    completed = benchmark.pedantic(invoke, rounds=30, warmup_rounds=3)
    output = completed.stdout
    match tokens:
        case ("--version",):
            loaded = """import atexit
import runpy
import sys

atexit.register(lambda: print(*sys.modules, sep='\\n', file=sys.stderr))
sys.argv[:] = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name='__main__')
"""
            probed = subprocess.run((sys.executable, "-c", loaded, *command[1:]), env=environment, capture_output=True, check=True)
            assert output == b"0.1.0\n"
            assert not any(f"{name}.".startswith(_UNLOADED) for name in probed.stderr.decode().split())
        case _:
            _, label, _, count = tokens
            payload = importlib.import_module("bench_commands").Payload
            ended = msgspec.json.decode((tmp_path / "log" / "bench-tool.log").read_bytes().splitlines()[-1], type=_Line)
            rows = msgspec.json.Decoder(payload).decode_lines(output)
            assert rows == [payload(label=label, count=index, folder=str(tmp_path)) for index in range(int(count))]
            output = _payload_bytes(rows)
            assert (ended.body, ended.attributes["status"]) == ("Command ended", 0)
    assert not completed.stderr
    benchmark.extra_info |= {"digest": digest_bytes(output), **waited(command, env=environment)}
