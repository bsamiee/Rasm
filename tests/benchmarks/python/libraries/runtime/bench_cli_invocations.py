"""`rasm.cli` invocations: one command line parsed, supplied its folders, run, written, logged, and ended inside a held telemetry scope, and a tool's start to exit in a fresh process."""

from collections import deque
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
import importlib
import io
from itertools import starmap
import logging
import os
from pathlib import Path
import subprocess
import sys

import msgspec
import pytest

from rasm.cli import EXITS, Invocation, invoked, Settings
from rasm.records import Fault, Reason
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced, waited
from rasm.testing.telemetry import QUIET_OTEL_ENV

# --- [CONSTANTS] ------------------------------------------------------------------------

_UNLOADED = tuple(
    f"{name}."
    for name in ("concurrent_log_handler", "numpy", "opentelemetry", "platformdirs", "portalocker", "pydantic", "pydantic_settings", "rasm.cli._invocations", "rasm.telemetry.process", "structlog")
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
    with pytest.raises(SystemExit) as exited:
        invocation.run().send(None)
    return exited.value.code


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def tool(tmp_path_factory: pytest.TempPathFactory) -> Iterator[Path]:
    """Yields the folder of a tool shaped like a product entry point, its commands registered by import path, on `sys.path`."""
    folder = tmp_path_factory.mktemp("tool")
    (folder / "bench_tool.py").write_text(
        """from typing import Annotated, NoReturn

from cyclopts import App, config, Parameter

from rasm.cli import DEFAULTS, Settings
lazy from rasm.cli import invoked

app = App(name="bench-tool", version="0.1.0", version_format="plaintext", default_parameter=Parameter(negative=()), error_formatter=str)
app.meta.config = config.Env("BENCH_TOOL_", command=False)
app.command("bench_commands:emit")
app.command("bench_commands:refuse")


@app.meta.default
async def main(*tokens: Annotated[str, Parameter(show=False, allow_leading_hyphen=True)], settings: Settings = DEFAULTS) -> NoReturn:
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

from rasm.records import Fault, Outcome, Reason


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
    with pytest.MonkeyPatch.context() as patch:
        patch.syspath_prepend(folder)
        yield folder


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("tokens, lines, faults", _INVOKED)
def test_invoked(isolated_telemetry: Callable[[], list[logging.Handler]], benchmark: BenchmarkFixture, tool: Path, tokens: tuple[str, ...], lines: int, faults: tuple[Fault, ...]) -> None:
    """Parse, folder supply, dispatch, result lines, entries, and exit status of one command line inside a held telemetry scope, the cost an invocation pays past its process start."""
    commands, status = importlib.import_module("bench_commands"), EXITS[faults[0].reason] if faults else 0
    written, refused, logged = io.BytesIO(), io.StringIO(), io.StringIO()
    captured = io.TextIOWrapper(written, encoding="utf-8")
    with ExitStack() as stack:
        discarded = stack.enter_context(Path(os.devnull).open("w", encoding="utf-8"))
        process = stack.enter_context(pytest.MonkeyPatch.context())
        deque(starmap(process.setenv, QUIET_OTEL_ENV.items()), maxlen=0)
        process.setattr(sys, "stdout", discarded)
        process.setattr(sys, "stderr", discarded)
        invocation = stack.enter_context(invoked(importlib.import_module("bench_tool").app, tokens, Settings(log_target="stderr", cache_dir=tool)))
        scope = next(handler for handler in isolated_telemetry() if isinstance(handler, logging.StreamHandler) and handler.stream is discarded)
        held = stack.enter_context(pytest.MonkeyPatch.context())
        isolated_telemetry()[:] = [scope]
        assert benchmark(_status, invocation) == status
        costs = {**counted(partial(_status, invocation), calls=256), **traced(partial(_status, invocation))}
        held.setattr(sys, "stdout", captured)
        held.setattr(sys, "stderr", refused)
        held.setattr(scope, "stream", logged)
        assert _status(invocation) == status
    assert tuple(msgspec.json.Decoder(commands.Payload).decode_lines(written.getvalue())) == tuple(commands.Payload(label="shot", count=index, folder=str(tool)) for index in range(lines))
    assert refused.getvalue() == "".join(f"{fault.message}\n" for fault in faults)
    assert tuple((line.body, line.attributes.get("status")) for line in msgspec.json.Decoder(_Line).decode_lines(logged.getvalue())) == (
        *(("Command refused", None) for _ in faults),
        ("Command ended", status),
    )
    benchmark.extra_info |= {"digest": digest_bytes(written.getvalue() + refused.getvalue().encode()), **costs}


@pytest.mark.parametrize("tokens", _COLD)
def test_invoked_cold(benchmark: BenchmarkFixture, tool: Path, tmp_path: Path, tokens: tuple[str, ...]) -> None:
    """Start to exit of a fresh tool process: `--version` answered past argument parsing alone, with no telemetry, settings, or array package loaded, and `emit` run inside the telemetry scope it opens."""
    command = (sys.executable, str(tool / "bench_tool.py"), *tokens)
    environment = {**os.environ, **QUIET_OTEL_ENV, "BENCH_TOOL_CACHE_DIR": str(tmp_path), "BENCH_TOOL_OUTPUT_DIR": str(tmp_path)}

    def invoke() -> subprocess.CompletedProcess[bytes]:
        return subprocess.run(command, env=environment, capture_output=True, check=True)

    completed = benchmark.pedantic(invoke, rounds=30, warmup_rounds=3)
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
            assert completed.stdout == b"0.1.0\n"
            assert not any(f"{name}.".startswith(_UNLOADED) for name in probed.stderr.decode().split())
        case _:
            payload = importlib.import_module("bench_commands").Payload
            ended = msgspec.json.decode((tmp_path / "log" / "bench-tool.log").read_bytes().splitlines()[-1], type=_Line)
            assert tuple(msgspec.json.Decoder(payload).decode_lines(completed.stdout)) == tuple(payload(label="cold", count=index, folder=str(tmp_path)) for index in range(4))
            assert (ended.body, ended.attributes["status"]) == ("Command ended", 0)
    assert not completed.stderr
    benchmark.extra_info |= {"digest": digest_bytes(completed.stdout), **waited(command, env=environment)}
