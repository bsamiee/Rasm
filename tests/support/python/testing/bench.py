"""Benchmark fixture typing, a stable digest, and measurement passes outside the timed rounds."""

from collections.abc import Callable, Mapping, Sequence
import gc
import hashlib
from io import DEFAULT_BUFFER_SIZE
import subprocess
import sys
import tracemalloc
from typing import Final, Protocol

import pytest

# --- [VALUES] ---------------------------------------------------------------------------

_MAXRSS_BYTES: Final = 1 if sys.platform == "darwin" else 1024
_STARTER: Final = "import resource, subprocess, sys; code = subprocess.call(sys.argv[1:], stdout=subprocess.DEVNULL); print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss); sys.exit(code)"

# --- [TYPES] ----------------------------------------------------------------------------


class BenchmarkFixture(Protocol):
    """Pytest-benchmark's callable fixture, calibrated timing, explicit rounds, and exported metadata."""

    extra_info: dict[str, object]
    group: str | None

    def __call__[R, **P](self, function_to_benchmark: Callable[P, R], /, *args: P.args, **kwargs: P.kwargs) -> R:
        """Measures `function_to_benchmark` and returns its result outside the calibrated rounds."""
        ...

    def pedantic[R, **P, **Q](
        self,
        target: Callable[P, R],
        args: tuple[object, ...] = (),
        kwargs: Mapping[str, object] | None = None,
        setup: Callable[[], tuple[tuple[object, ...], Mapping[str, object]] | None] | None = None,
        teardown: Callable[Q, object] | None = None,
        rounds: int = 1,
        warmup_rounds: int = 0,
        iterations: int = 1,
    ) -> R:
        """Measures explicit rounds with untimed setup and teardown and returns the final result."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_bytes(data: bytes, /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest."""
    return hashlib.blake2b(data, digest_size=8).hexdigest()


def traced(run: Callable[[], object], /) -> dict[str, float]:
    """Returns the Python heap peak of one call, NumPy's arrays included."""
    gc.collect()
    tracemalloc.start()
    try:
        run()
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    return {"peak_bytes": peak}


def waited(command: Sequence[str], /, *, env: Mapping[str, str] | None = None) -> dict[str, float]:
    """Returns the peak resident bytes of a program that runs to its end, and no metric on Windows.

    A small program starts it, as Linux counts what the starting process held into the peak.
    """
    if sys.platform == "win32":
        return {}
    done = subprocess.run((sys.executable, "-I", "-S", "-c", _STARTER, *command), env=env, stdin=subprocess.DEVNULL, capture_output=True)
    if done.returncode:
        pytest.fail(f"{command[0]} exited {done.returncode}\n{done.stderr[-DEFAULT_BUFFER_SIZE:].decode(errors='replace').strip()}", pytrace=False)
    return {"resident_peak_bytes": float(int(done.stdout) * _MAXRSS_BYTES)}


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_addoption(pluginmanager: pytest.PytestPluginManager) -> None:
    """Loads pytest-memray under its entry-point name when automatic discovery is disabled."""
    pluginmanager.load_setuptools_entrypoints("pytest11", name="memray")


@pytest.hookimpl(trylast=True)
def pytest_configure(config: pytest.Config) -> None:
    """Declares the memory budgets where no pytest-memray does, as strict collection refuses undeclared markers."""
    if not config.pluginmanager.has_plugin("memray_manager"):
        for name in ("limit_memory", "limit_leaks", "limit_leaked_objects"):
            config.addinivalue_line("markers", f"{name}: pytest-memray budget, enforced where pytest-memray runs")


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_setup(item: pytest.Item) -> None:
    """Collects what earlier cases left before a benchmark makes its inputs."""
    if isinstance(item, pytest.Function) and "benchmark" in item.fixturenames:
        gc.collect()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BenchmarkFixture", "digest_bytes", "traced", "waited"]
