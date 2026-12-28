"""Programs built on `rasm.cli`: a fresh process from its start to its exit, for its version alone and for few and many results."""

import os
from pathlib import Path
import subprocess
import sys
from textwrap import dedent

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, digest_bytes, waited
from rasm.testing.telemetry import QUIET_OTEL_ENV

# --- [VALUES] ---------------------------------------------------------------------------

_UNLOADED = tuple(
    f"{name}."
    for name in (
        "anyio",
        "concurrent_log_handler",
        "cyclopts.completion",
        "numpy",
        "opentelemetry",
        "platformdirs",
        "portalocker",
        "pydantic",
        "rasm.cli.results",
        "rasm.telemetry.process",
        "structlog",
    )
)

# --- [TYPES] ----------------------------------------------------------------------------


class _Line(msgspec.Struct, frozen=True, kw_only=True):
    """Label and position of one result line."""

    label: str
    count: int


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def program(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """Returns a program whose one command is registered by its module path."""
    folder = tmp_path_factory.mktemp("program")
    script = folder / "grader.py"
    script.write_text(
        dedent(
            """
            from rasm.cli.application import application

            __version__ = "0.1.0"
            app = application(__name__)
            app.command("grades:emit")

            if __name__ == "__main__":
                app.meta()
            """
        ),
        encoding="utf-8",
    )
    (folder / "grades.py").write_text(
        dedent(
            """
            from expression import Ok
            import msgspec

            from rasm.records.faults import Outcome


            class Grade(msgspec.Struct, frozen=True, kw_only=True):
                label: str
                count: int


            def emit(label: str, /, *, count: int = 1) -> Outcome[tuple[Grade, ...]]:
                return Ok(tuple(Grade(label=label, count=index) for index in range(count)))
            """
        ),
        encoding="utf-8",
    )
    return script


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_version(benchmark: BenchmarkFixture, program: Path) -> None:
    """`--version` answered with no telemetry, result, or folder module loaded."""
    command, environment = (sys.executable, str(program), "--version"), {**os.environ, **QUIET_OTEL_ENV}
    completed = benchmark.pedantic(lambda: subprocess.run(command, env=environment, capture_output=True, check=True), rounds=30, warmup_rounds=3)
    listing = dedent(
        """
        import atexit
        import runpy
        import sys

        atexit.register(lambda: print(*sys.modules, sep="\\n", file=sys.stderr))
        sys.argv[:] = sys.argv[1:]
        runpy.run_path(sys.argv[0], run_name="__main__")
        """
    )
    loaded = subprocess.run((sys.executable, "-c", listing, *command[1:]), env=environment, capture_output=True, check=True).stderr.decode().split()
    assert (completed.stdout, completed.stderr) == (b"0.1.0\n", b"")
    assert not any(f"{name}.".startswith(_UNLOADED) for name in loaded)
    benchmark.extra_info |= {"digest": digest_bytes(completed.stdout), **waited(command, env=environment)}


@pytest.mark.parametrize("count", [4, 65536], ids="lines={}".format)
def test_results(benchmark: BenchmarkFixture, program: Path, tmp_path: Path, count: int) -> None:
    """One command inside the program's log and span, its results written as JSON lines."""
    command = (sys.executable, str(program), "emit", "shot", "--count", str(count))
    environment = {**os.environ, **QUIET_OTEL_ENV, "GRADER_OUTPUT_DIR": str(tmp_path)}
    completed = benchmark.pedantic(lambda: subprocess.run(command, env=environment, capture_output=True, check=True), rounds=30, warmup_rounds=3)
    assert not completed.stderr
    assert msgspec.json.Decoder(_Line).decode_lines(completed.stdout) == [_Line(label="shot", count=index) for index in range(count)]
    benchmark.extra_info |= {"digest": digest_bytes(completed.stdout), **waited(command, env=environment)}
