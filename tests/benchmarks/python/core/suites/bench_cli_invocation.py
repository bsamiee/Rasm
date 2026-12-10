"""Benchmarks for `rasm_cli` `Settings.folder` resolution, `exited` outcome encoding, and `cyclopts` command dispatch."""

import io
from pathlib import Path

from cyclopts import App
from expression import Error, Ok
import msgspec
import pytest
from rasm_cli import exited, Folder, Settings
from rasm_records import Fault, Reason

from conftest import BenchmarkFixture
from fixtures.records import digest_bytes

# --- [MODELS] ---------------------------------------------------------------------------


class _CliPayload(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    count: int


# --- [CONSTANTS] ------------------------------------------------------------------------

_ALL_FOLDERS: tuple[Folder, ...] = tuple(Folder)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _build_app() -> App:
    app = App(name="bench-tool")

    @app.command
    def emit(label: str, count: int = 1) -> tuple[_CliPayload, ...]:
        return tuple(_CliPayload(label=f"{label}-{idx}", count=idx) for idx in range(count))

    del emit
    return app


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("iterations", [pytest.param(100, id="easy-100"), pytest.param(4000, id="hard-4000")])
def test_bench_cli_settings_folder_resolution(benchmark: BenchmarkFixture, tmp_path: Path, iterations: int) -> None:
    """Measures `Settings.folder` resolution across all 7 `Folder` enum variants."""
    settings = Settings(output_dir=tmp_path / "out", cache_dir=tmp_path / "cache")

    def run() -> tuple[int, str]:
        resolved = tuple(settings.folder(kind, "bench-tool") for _ in range(iterations) for kind in _ALL_FOLDERS)
        return len(resolved), digest_bytes(str(resolved[-1]).encode())

    count, digest = benchmark(run)
    assert count == iterations * len(_ALL_FOLDERS)
    assert len(digest) == 16


@pytest.mark.parametrize("batch_size", [pytest.param(16, id="easy-16"), pytest.param(400, id="hard-400")])
def test_bench_cli_parse_dispatch_and_exited(benchmark: BenchmarkFixture, monkeypatch: pytest.MonkeyPatch, batch_size: int) -> None:
    """Measures `cyclopts.App.parse_args` + command execution + `rasm_cli.exited` JSON-lines serialization."""
    app = _build_app()
    tokens_list = tuple(("emit", f"shot-{index}", "--count", "4") for index in range(batch_size))

    def run() -> tuple[int, int, str]:
        raw_out = io.BytesIO()
        stdout = io.TextIOWrapper(raw_out, encoding="utf-8")
        stderr = io.StringIO()
        monkeypatch.setattr("sys.stdout", stdout)
        monkeypatch.setattr("sys.stderr", stderr)
        ok_total = 0
        err_total = 0
        for index, tokens in enumerate(tokens_list):
            command, bound, _ = app.parse_args(tokens)
            rows = command(*bound.args, **bound.kwargs)
            status = exited(Ok(rows)) if index % 8 != 7 else exited(Error(Fault.of(Reason.INVALID, f"shot-{index}", "bad")))
            if status == 0:
                ok_total += 1
            else:
                err_total += 1
        stdout.flush()
        return ok_total, err_total, digest_bytes(raw_out.getvalue())

    ok_total, err_total, digest = benchmark(run)
    assert ok_total + err_total == batch_size
    assert ok_total > err_total > 0
    assert len(digest) == 16
