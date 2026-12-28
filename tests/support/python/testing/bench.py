"""Benchmark fixture typing, a stable digest, measurement passes outside the timed rounds, a budget for memory memray misses, and the refusal of benchmarks a run skipped."""

__lazy_modules__ = ("memray", "psutil")

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import closing, contextmanager
from contextvars import ContextVar
import ctypes
from functools import partial, wraps
import gc
import hashlib
from io import DEFAULT_BUFFER_SIZE
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import tracemalloc
from typing import Final, Protocol

import psutil
import pytest

if sys.platform != "win32":
    import memray

# --- [VALUES] ---------------------------------------------------------------------------

_MAXRSS_BYTES: Final = 1 if sys.platform == "darwin" else 1024
_STARTER: Final = "import resource, subprocess, sys; code = subprocess.call(sys.argv[1:], stdout=subprocess.DEVNULL); print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss); sys.exit(code)"
_COUNTERS: Final = {"phys_footprint": 7, "logical_writes": 27, "lifetime_max_phys_footprint": 28, "instructions": 29, "cycles": 30, "pcycles": 39, "energy_nj": 40}
_PERFORMANCE_SHARE: Final = 0.98
_MEASURING: Final = ContextVar("measuring", default=True)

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


class _RusageInfoV6(ctypes.Structure):
    """Darwin SDK struct rusage_info_v6: `ri_uuid`, then its counters and reserved words in header order, 64 bits each."""

    _fields_ = (("ri_uuid", ctypes.c_uint8 * 16), ("counters", ctypes.c_uint64 * 56))


# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_bytes(data: bytes, /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest."""
    return hashlib.blake2b(data, digest_size=8).hexdigest()


# --- [COUNTERS]


def darwin_counters() -> dict[str, int]:
    """Returns what Darwin has counted for this process, by the place of each counter after `ri_uuid`, and nothing elsewhere."""
    info = _RusageInfoV6()
    if sys.platform != "darwin" or ctypes.CDLL("/usr/lib/libSystem.B.dylib").proc_pid_rusage(os.getpid(), 6, ctypes.byref(info)):
        return {}
    return {name: int(info.counters[place]) for name, place in _COUNTERS.items()}


def _process_counters() -> dict[str, int]:
    """Returns the counters of Darwin, or those Linux keeps of a process's reads and writes."""
    if sys.platform != "linux":
        return darwin_counters()
    return {name: int(count) for name, count in (line.split(": ") for line in Path("/proc/self/io").read_text(encoding="ascii").splitlines())}


def _spent(read: Callable[[], dict[str, int]], run: Callable[[], object], calls: int, /) -> dict[str, float]:
    """Returns how far one call moves each counter, less what the loop and the reads move it, without a garbage collection meanwhile, and calls nothing where there is no counter."""

    def moved(called: Callable[[], object], /) -> dict[str, int]:
        before = read()
        for _ in range(calls):
            called()
        return {name: count - before[name] for name, count in read().items()}

    if not read():
        return {}
    collecting = gc.isenabled()
    gc.collect()
    gc.disable()
    try:
        idle, total = moved(lambda: None), moved(run)
    finally:
        if collecting:
            gc.enable()
    return {name: (count - idle[name]) / calls for name, count in total.items()}


# --- [MEMORY]


def memory_footprint() -> int:
    """Returns the bytes this process holds now, GPU buffers and IOSurfaces among them on Darwin, and those resident elsewhere."""
    match darwin_counters():
        case {"phys_footprint": held}:
            return held
        case _:
            return psutil.Process().memory_info().rss


@contextmanager
def memory_footprint_budget(limit: int, /, *, settle: Callable[[], object] = gc.collect) -> Generator[None]:
    """Fails a block that leaves the process holding over `limit` more bytes once `settle` ran, for what memray never sees: GPU buffers, IOSurfaces, and everything on Windows."""
    settle()
    before = memory_footprint()
    try:
        yield
    finally:
        settle()
    if (growth := memory_footprint() - before) > limit:
        pytest.fail(f"The process holds {growth:,} bytes more than before, over its budget of {limit:,}", pytrace=False)


# --- [PASSES]


def _measuring[**P](measure: Callable[P, dict[str, float]], /) -> Callable[P, dict[str, float]]:
    """Leaves a pass out of a run that times nothing or is profiled, where it would run the workload again for no reader."""

    @wraps(measure)
    def measured(*args: P.args, **kwargs: P.kwargs) -> dict[str, float]:
        return measure(*args, **kwargs) if _MEASURING.get() else {}

    return measured


@_measuring
def counted(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns the instructions one call retires on Darwin, failing a pass the efficiency cores ran, and no metric elsewhere."""
    match _spent(darwin_counters, run, calls):
        case {"instructions": instructions, "cycles": cycles, "pcycles": performance}:
            if performance < _PERFORMANCE_SHARE * cycles:
                pytest.fail(f"Performance cores ran {performance / cycles:.1%} of {calls} calls, under {_PERFORMANCE_SHARE:.0%}", pytrace=False)
            return {"instructions": instructions}
        case _:
            return {}


@_measuring
def written(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns the bytes one call hands to files, whatever drive they are on, and no metric on Windows."""
    match _spent(_process_counters, run, calls):
        case {"logical_writes": count} | {"wchar": count}:
            return {"written_bytes": count}
        case _:
            return {}


@_measuring
def allocated(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns the allocations of one call on every thread, Python's own included, less those of the loop, and no metric on Windows."""
    if sys.platform == "win32":
        return {}
    releases = {memray.AllocatorType.FREE, memray.AllocatorType.MUNMAP, memray.AllocatorType.PYMALLOC_FREE}

    def allocations(called: Callable[[], object], /) -> int:
        with TemporaryDirectory(prefix="allocations-") as folder:
            capture = Path(folder, "capture.bin")
            with memray.Tracker(capture, trace_python_allocators=True):
                for _ in range(calls):
                    called()
            with closing(memray.FileReader(capture)) as reader:
                return sum(record.n_allocations for record in reader.get_allocation_records() if record.allocator not in releases)

    return {"alloc_count": (allocations(run) - allocations(lambda: None)) / calls}


@_measuring
def traced(run: Callable[[], object], /) -> dict[str, float]:
    """Returns the Python heap peak of one call, NumPy's arrays included.

    Raises:
        RuntimeError: Something traces already, whose own peak would stand in for that of the call.
    """
    if tracemalloc.is_tracing():
        raise RuntimeError("tracemalloc is tracing already")
    gc.collect()
    tracemalloc.start()
    try:
        run()
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    return {"peak_bytes": peak}


@_measuring
def waited(command: Sequence[str], /, *, env: Mapping[str, str] | None = None) -> dict[str, float]:
    """Returns the peak resident bytes of a program that runs to its end, and no metric on Windows.

    A small program starts it, as Linux counts what the starting process held into the peak.
    """
    if sys.platform == "win32":
        return {}
    words = (sys.executable, "-I", "-S", "-c", _STARTER, *command)
    with subprocess.Popen(words, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True) as starter:
        try:
            printed, errors = starter.communicate()
        except BaseException:
            os.killpg(starter.pid, signal.SIGKILL)
            raise
    if starter.returncode:
        pytest.fail(f"{command[0]} exited {starter.returncode}\n{errors[-DEFAULT_BUFFER_SIZE:].decode(errors='replace').strip()}", pytrace=False)
    return {"resident_peak_bytes": float(int(printed) * _MAXRSS_BYTES)}


# --- [REPORTS]


def _refused[R: (pytest.TestReport, pytest.CollectReport)](config: pytest.Config, report: R, /, *, measured: bool) -> R:
    match report.longrepr:
        case (_, _, str(reason)) if measured and report.skipped and not config.getoption("benchmark_skip", default=False):
            report.outcome, report.longrepr = "failed", f"Benchmark not measured. {reason}"
        case _:
            pass
    return report


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_addoption(pluginmanager: pytest.PytestPluginManager) -> None:
    """Loads pytest-memray under its entry-point name when automatic discovery is disabled."""
    pluginmanager.load_setuptools_entrypoints("pytest11", name="memray")


@pytest.hookimpl(trylast=True)
def pytest_configure(config: pytest.Config) -> None:
    """Leaves the passes out of a run that asks for no times or for a profile, and declares the memory budgets where no pytest-memray does, as strict collection refuses undeclared markers."""
    timed = not any(config.getoption(name, default=False) for name in ("benchmark_disable", "memray"))
    config.add_cleanup(partial(_MEASURING.reset, _MEASURING.set(timed)))
    if not config.pluginmanager.has_plugin("memray_manager"):
        for name in ("limit_memory", "limit_leaks", "limit_leaked_objects"):
            config.addinivalue_line("markers", f"{name}: pytest-memray budget, enforced where pytest-memray runs")


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_setup(item: pytest.Item) -> None:
    """Collects what earlier cases left before a benchmark makes its inputs."""
    if isinstance(item, pytest.Function) and "benchmark" in item.fixturenames:
        gc.collect()


@pytest.hookimpl(wrapper=True, tryfirst=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Fails a benchmark that skipped itself, as its report names it nowhere and a comparison misses only a case one side has."""
    return _refused(item.config, (yield), measured=isinstance(item, pytest.Function) and "benchmark" in item.fixturenames)


@pytest.hookimpl(wrapper=True)
def pytest_make_collect_report(collector: pytest.Collector) -> Generator[None, pytest.CollectReport, pytest.CollectReport]:
    """Fails a file of benchmarks that skipped itself while it was imported."""
    return _refused(collector.config, (yield), measured=isinstance(collector, pytest.Module) and collector.path.match("bench_*.py"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BenchmarkFixture", "allocated", "counted", "darwin_counters", "digest_bytes", "memory_footprint", "memory_footprint_budget", "traced", "waited", "written"]
