"""Benchmark fixture typing, stable digests, counter, heap, allocation, and child passes outside the timed rounds, process memory gates, and the session rules of a measured run."""

__lazy_modules__ = ("memray",)

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import contextmanager
import ctypes
from functools import cache
import gc
import hashlib
import inspect
import os
from pathlib import Path
import subprocess
import sys
import sysconfig
from tempfile import TemporaryDirectory
import tracemalloc
from typing import Final, Protocol

import memray
import msgspec
import pytest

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


class _Frame(Protocol):
    @property
    def filename(self) -> str: ...

    @property
    def function(self) -> str: ...


class _Stack(Protocol):
    @property
    def frames(self) -> Iterable[_Frame]: ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_PCORE_SHARE: Final = 0.98
_MAXRSS_UNIT: Final = 1 if sys.platform == "darwin" else 1024

# --- [MODELS] ---------------------------------------------------------------------------


class _RusageInfoV6(ctypes.Structure):
    """Darwin SDK struct rusage_info_v6."""

    _fields_ = (
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
        ("ri_child_user_time", ctypes.c_uint64),
        ("ri_child_system_time", ctypes.c_uint64),
        ("ri_child_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_child_interrupt_wkups", ctypes.c_uint64),
        ("ri_child_pageins", ctypes.c_uint64),
        ("ri_child_elapsed_abstime", ctypes.c_uint64),
        ("ri_diskio_bytesread", ctypes.c_uint64),
        ("ri_diskio_byteswritten", ctypes.c_uint64),
        ("ri_cpu_time_qos_default", ctypes.c_uint64),
        ("ri_cpu_time_qos_maintenance", ctypes.c_uint64),
        ("ri_cpu_time_qos_background", ctypes.c_uint64),
        ("ri_cpu_time_qos_utility", ctypes.c_uint64),
        ("ri_cpu_time_qos_legacy", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_initiated", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_interactive", ctypes.c_uint64),
        ("ri_billed_system_time", ctypes.c_uint64),
        ("ri_serviced_system_time", ctypes.c_uint64),
        ("ri_logical_writes", ctypes.c_uint64),
        ("ri_lifetime_max_phys_footprint", ctypes.c_uint64),
        ("ri_instructions", ctypes.c_uint64),
        ("ri_cycles", ctypes.c_uint64),
        ("ri_billed_energy", ctypes.c_uint64),
        ("ri_serviced_energy", ctypes.c_uint64),
        ("ri_interval_max_phys_footprint", ctypes.c_uint64),
        ("ri_runnable_time", ctypes.c_uint64),
        ("ri_flags", ctypes.c_uint64),
        ("ri_user_ptime", ctypes.c_uint64),
        ("ri_system_ptime", ctypes.c_uint64),
        ("ri_pinstructions", ctypes.c_uint64),
        ("ri_pcycles", ctypes.c_uint64),
        ("ri_energy_nj", ctypes.c_uint64),
        ("ri_penergy_nj", ctypes.c_uint64),
        ("ri_secure_time_in_system", ctypes.c_uint64),
        ("ri_secure_ptime_in_system", ctypes.c_uint64),
        ("ri_neural_footprint", ctypes.c_uint64),
        ("ri_lifetime_max_neural_footprint", ctypes.c_uint64),
        ("ri_interval_max_neural_footprint", ctypes.c_uint64),
        ("ri_conclave_footprint", ctypes.c_uint64),
        ("ri_page_wait_time_mach", ctypes.c_uint64),
        ("ri_page_cache_hits", ctypes.c_uint64),
        ("ri_reserved", ctypes.c_uint64 * 6),
    )


class DarwinCounters(msgspec.Struct, frozen=True, kw_only=True):
    """Current footprint and Darwin hardware counters for the running process."""

    phys_footprint: int
    lifetime_max_phys_footprint: int
    interval_max_phys_footprint: int
    instructions: int
    pinstructions: int
    cycles: int
    pcycles: int
    diskio_byteswritten: int
    energy_nj: int


class _ProcessMemoryCounters(ctypes.Structure):
    """Windows SDK PROCESS_MEMORY_COUNTERS."""

    _fields_ = (
        ("cb", ctypes.c_uint32),
        ("PageFaultCount", ctypes.c_uint32),
        ("PeakWorkingSetSize", ctypes.c_size_t),
        ("WorkingSetSize", ctypes.c_size_t),
        ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPagedPoolUsage", ctypes.c_size_t),
        ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
        ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
        ("PagefileUsage", ctypes.c_size_t),
        ("PeakPagefileUsage", ctypes.c_size_t),
    )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FIXTURES]


def digest_bytes(data: bytes, /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest."""
    return hashlib.blake2b(data, digest_size=8).hexdigest()


def fixture_word(seed: int, step: int, /) -> int:
    """Returns a reproducible 32-bit fixture word from a seed and indexed LCG step."""
    return ((seed + step * 0x9E3779B9) * 1664525 + 1013904223) & 0xFFFFFFFF


def fixture_cache_filter(*builders: object, native_caches: tuple[tuple[str, *tuple[str, ...]], ...] = ()) -> Callable[[_Stack], bool]:
    """Reports workload allocations except profiler bookkeeping and explicitly identified bounded caches."""
    functions = tuple(filter(inspect.isfunction, (inspect.unwrap(builder) for builder in builders if callable(builder))))
    if len(functions) != len(builders):
        raise TypeError("Fixture cache filters require Python functions")
    caches = frozenset((function.__code__.co_filename, function.__name__) for function in functions)

    def reported(stack: _Stack) -> bool:
        frames = tuple(stack.frames)
        source = next((frame for frame in frames if frame.filename != "<unknown>"), None)
        functions = tuple(frame.function for frame in frames)
        return not (
            any((frame.filename, frame.function) in caches for frame in frames)
            or any(frame.function == "force_instrument_lock_held" or "memray_7Tracker_5__exit__" in frame.function for frame in frames)
            or (source is not None and Path(source.filename).as_posix().endswith("/pytest_memray/plugin.py") and source.function == "wrapper")
            or any(functions[: len(prefix)] == prefix for prefix in native_caches)
        )

    return reported


def clear_type_lookup_cache() -> None:
    """Settles CPython's bounded type attribute cache through its public C API."""
    clear = ctypes.pythonapi.PyType_ClearCache
    clear.argtypes = ()
    clear.restype = ctypes.c_uint
    clear()
    gc.collect()


# --- [COUNTERS]


@cache
def _proc_pid_rusage() -> Callable[[int, int, object], int]:
    fn = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).proc_pid_rusage
    fn.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_void_p)
    fn.restype = ctypes.c_int
    return fn


def darwin_counters() -> DarwinCounters | None:
    """Queries Darwin RUSAGE_INFO_V6 counters, or returns None outside Darwin.

    Returns:
        The current telemetry snapshot if the kernel supports the flavor.
    """
    if sys.platform != "darwin":
        return None
    info = _RusageInfoV6()
    if _proc_pid_rusage()(os.getpid(), 6, ctypes.byref(info)) != 0:
        return None
    return DarwinCounters(
        phys_footprint=int(info.ri_phys_footprint),
        lifetime_max_phys_footprint=int(info.ri_lifetime_max_phys_footprint),
        interval_max_phys_footprint=int(info.ri_interval_max_phys_footprint),
        instructions=int(info.ri_instructions),
        pinstructions=int(info.ri_pinstructions),
        cycles=int(info.ri_cycles),
        pcycles=int(info.ri_pcycles),
        diskio_byteswritten=int(info.ri_diskio_byteswritten),
        energy_nj=int(info.ri_energy_nj),
    )


def memory_footprint() -> int:
    """Returns current physical footprint on Darwin and resident bytes on Linux or Windows.

    Returns:
        Memory footprint in bytes.

    Raises:
        OSError: The platform has no supported footprint reader.
    """
    match sys.platform:
        case "darwin":
            if (counters := darwin_counters()) is not None:
                return counters.phys_footprint
            raise OSError("proc_pid_rusage(RUSAGE_INFO_V6) failed")
        case "linux":
            status = Path("/proc/self/status").read_text(encoding="utf-8")
            return int(next(line.split()[1] for line in status.splitlines() if line.startswith("VmRSS:"))) * 1024
        case "win32":
            library = ctypes.CDLL("kernel32.dll", use_errno=True)
            current = library.GetCurrentProcess
            current.argtypes = ()
            current.restype = ctypes.c_void_p
            information = _ProcessMemoryCounters()
            information.cb = ctypes.sizeof(information)
            read = ctypes.CDLL("psapi.dll", use_errno=True).GetProcessMemoryInfo
            read.argtypes = (ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32)
            read.restype = ctypes.c_int
            if not read(current(), ctypes.byref(information), information.cb):
                raise OSError("GetProcessMemoryInfo failed")
            return int(information.WorkingSetSize)
        case _:
            raise OSError(f"Memory footprint unavailable on {sys.platform}")


# --- [PASSES]


def counted(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns retired instructions and cycles per call across `calls` calls on Darwin, failing a pass the efficiency cores ran, and no metric elsewhere."""
    gc.collect()
    before, _, after = darwin_counters(), tuple(run() for _ in range(calls)), darwin_counters()
    match before, after:
        case DarwinCounters(), DarwinCounters() if after.pinstructions - before.pinstructions < _PCORE_SHARE * (after.instructions - before.instructions):
            pytest.fail(f"P-core share below {_PCORE_SHARE} across {calls} calls", pytrace=False)
        case DarwinCounters(), DarwinCounters():
            return {"instructions": (after.instructions - before.instructions) / calls, "cycles": (after.cycles - before.cycles) / calls}
        case _:
            return {}


def written(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns storage bytes written per call across `calls` calls, from `proc_pid_rusage` on Darwin and `/proc/self/io` on Linux, and no metric elsewhere."""
    before, _, after = _bytes_written(), tuple(run() for _ in range(calls)), _bytes_written()
    return {} if before is None or after is None else {"written_bytes": (after - before) / calls}


def traced(run: Callable[[], object], /) -> dict[str, float]:
    """Returns the Python heap peak of one call over its traced start and the garbage collections it ran, apart from any counter pass as tracing adds instructions to every allocation."""
    gc.collect()
    collections = sum(generation["collections"] for generation in gc.get_stats())
    tracemalloc.start()
    try:
        run()
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    return {"alloc_peak_bytes": peak, "gc_collections": sum(generation["collections"] for generation in gc.get_stats()) - collections}


def allocated(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns native and Python allocations per call across `calls` calls, captured by a memray tracker, and no metric on Windows, which memray lacks."""
    match sys.platform:
        case "win32":
            return {}
        case _:
            with TemporaryDirectory(prefix="rasm-allocated-") as folder:
                capture = Path(folder) / "capture.bin"
                with memray.Tracker(capture, trace_python_allocators=True):
                    tuple(run() for _ in range(calls))
                return {"allocations": memray.FileReader(capture).metadata.total_allocations / calls}


def waited(command: Sequence[str], /, *, env: Mapping[str, str] | None = None) -> dict[str, float]:
    """Returns the peak resident bytes and CPU nanoseconds of one child process from start to exit, read through POSIX `os.wait4`, and no metric on Windows, failing a child that exits non-zero."""
    child = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    match sys.platform:
        case "win32":
            child.returncode, usage = child.wait(), None
        case _:
            _, status, usage = os.wait4(child.pid, 0)
            child.returncode = os.waitstatus_to_exitcode(status)
    if child.returncode != 0:
        pytest.fail(f"{command[0]} exited {child.returncode}", pytrace=False)
    return {} if usage is None else {"child_maxrss_bytes": usage.ru_maxrss * _MAXRSS_UNIT, "child_cpu_ns": round((usage.ru_utime + usage.ru_stime) * 1e9)}


def _bytes_written() -> int | None:
    match sys.platform, darwin_counters():
        case "darwin", DarwinCounters(diskio_byteswritten=written_bytes):
            return written_bytes
        case "linux", _:
            return int(next(line.split()[1] for line in Path("/proc/self/io").read_text(encoding="utf-8").splitlines() if line.startswith("write_bytes:")))
        case _:
            return None


# --- [GATES]


@contextmanager
def memory_footprint_budget(max_delta_bytes: int, /, *, settle: Callable[[], object] = gc.collect) -> Generator[None]:
    """Fails if a completed scope retained more resident bytes than its budget after runtime cache and garbage collection."""
    if max_delta_bytes < 0:
        raise ValueError("Memory footprint budget must be nonnegative")
    before = memory_footprint()
    try:
        yield
    finally:
        settle()
        if sys.exception() is None and (delta := memory_footprint() - before) > max_delta_bytes:
            pytest.fail(f"Memory footprint grew by {delta:,} bytes; budget {max_delta_bytes:,} bytes", pytrace=False)
        gc.collect()


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_setup() -> None:
    """Collects unreachable objects before a benchmark."""
    gc.collect()


@pytest.hookimpl(trylast=True)
def pytest_runtest_teardown() -> None:
    """Collects unreachable objects after a benchmark."""
    gc.collect()


def pytest_benchmark_update_machine_info(machine_info: dict[str, object]) -> None:
    """Adds the interpreter build facts a baseline key needs beside pytest-benchmark's own: free-threaded build, GIL state, and JIT state."""
    machine_info |= {
        "free_threaded": bool(sysconfig.get_config_var("Py_GIL_DISABLED")),
        "gil_enabled": sys._is_gil_enabled(),
        "jit_enabled": bool(getattr(getattr(sys, "_jit", None), "is_enabled", bool)()),
    }


@pytest.hookimpl(trylast=True)
def pytest_sessionfinish(session: pytest.Session) -> None:
    """Fails a benchmark session that skipped a case, as pytest-benchmark's JSON never records one and a skip would pass unseen."""
    reporter = session.config.pluginmanager.get_plugin("terminalreporter")
    measured = session.config.pluginmanager.hasplugin("benchmark") and reporter is not None
    match tuple(report.nodeid for report in (reporter.stats.get("skipped", ()) if measured else ())):
        case ():
            return
        case skipped:
            reporter.write_line(f"Benchmark session refuses skipped cases: {', '.join(skipped)}", red=True)
            session.exitstatus = pytest.ExitCode.TESTS_FAILED


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BenchmarkFixture",
    "DarwinCounters",
    "allocated",
    "clear_type_lookup_cache",
    "counted",
    "darwin_counters",
    "digest_bytes",
    "fixture_cache_filter",
    "fixture_word",
    "memory_footprint",
    "memory_footprint_budget",
    "traced",
    "waited",
    "written",
]
