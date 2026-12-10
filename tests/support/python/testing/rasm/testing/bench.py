"""Benchmark fixture typing, stable digests, and process memory gates."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
import ctypes
from functools import cache
import gc
import hashlib
import inspect
import os
from pathlib import Path
import sys
from typing import Protocol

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

    def pedantic[R](
        self,
        target: Callable[..., R],
        args: tuple[object, ...] = (),
        kwargs: Mapping[str, object] | None = None,
        setup: Callable[[], tuple[tuple[object, ...], Mapping[str, object]] | None] | None = None,
        teardown: Callable[..., object] | None = None,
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

_RUSAGE_INFO_V6 = 6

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


def digest_bytes(data: bytes, /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest."""
    return hashlib.blake2b(data, digest_size=8).hexdigest()


def fixture_word(seed: int, step: int, /) -> int:
    """Returns a reproducible 32-bit fixture word from a seed and indexed LCG step."""
    return ((seed + step * 0x9E3779B9) * 1664525 + 1013904223) & 0xFFFFFFFF


def fixture_cache_filter(*builders: Callable[..., object], native_caches: tuple[tuple[str, *tuple[str, ...]], ...] = ()) -> Callable[[_Stack], bool]:
    """Reports workload allocations except profiler bookkeeping and explicitly identified bounded caches."""
    functions = tuple(filter(inspect.isfunction, map(inspect.unwrap, builders)))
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
    if _proc_pid_rusage()(os.getpid(), _RUSAGE_INFO_V6, ctypes.byref(info)) != 0:
        return None
    return DarwinCounters(
        phys_footprint=int(info.ri_phys_footprint),
        lifetime_max_phys_footprint=int(info.ri_lifetime_max_phys_footprint),
        interval_max_phys_footprint=int(info.ri_interval_max_phys_footprint),
        instructions=int(info.ri_instructions),
        pinstructions=int(info.ri_pinstructions),
        energy_nj=int(info.ri_energy_nj),
    )


def _linux_footprint() -> int:
    status = Path("/proc/self/status").read_text(encoding="utf-8")
    return int(next(line.split()[1] for line in status.splitlines() if line.startswith("VmRSS:"))) * 1024


def _windows_footprint() -> int:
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
            return _linux_footprint()
        case "win32":
            return _windows_footprint()
        case _:
            raise OSError(f"Memory footprint unavailable on {sys.platform}")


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BenchmarkFixture", "DarwinCounters", "clear_type_lookup_cache", "darwin_counters", "digest_bytes", "fixture_cache_filter", "fixture_word", "memory_footprint", "memory_footprint_budget"]
