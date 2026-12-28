"""Programs built on `rasm.cli`: what a person waits from Enter to the end of the shortest commands, and of one that prints much."""

import os
from pathlib import Path
import subprocess
import sys
from textwrap import dedent

import pytest

from rasm.testing.bench import BenchmarkFixture, digest_bytes, waited
from rasm.testing.telemetry import QUIET_OTEL_ENV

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

            from rasm.records.faults import Outcome


            def emit(label: str, /, *, count: int = 1) -> Outcome[tuple[str, ...]]:
                return Ok((label,) * count)
            """
        ),
        encoding="utf-8",
    )
    return script


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "arguments, printed",
    [(("--version",), b"0.1.0\n"), (("emit", "shot"), b'"shot"\n'), (("emit", "shot", "--count", "65536"), b'"shot"\n' * 65_536)],
    ids=("command=version", "command=emit", "command=emit-lines=65536"),
)
def test_program_run(benchmark: BenchmarkFixture, program: Path, tmp_path: Path, arguments: tuple[str, ...], printed: bytes) -> None:
    """A fresh process for the version alone, and for one and for many results inside the program's log and span."""
    command = (sys.executable, str(program), *arguments)
    environment = {**os.environ, **QUIET_OTEL_ENV, "GRADER_OUTPUT_DIR": str(tmp_path)}
    completed = benchmark.pedantic(lambda: subprocess.run(command, env=environment, capture_output=True, check=True), rounds=30, warmup_rounds=3)
    assert (completed.stdout, completed.stderr) == (printed, b"")
    benchmark.extra_info |= {"digest": digest_bytes(completed.stdout), **waited(command, env=environment)}
