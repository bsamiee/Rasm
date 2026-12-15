"""Benchmark fixture typing, stable digests, counter, heap, allocation, and child passes outside the timed rounds, process memory gates, and the session rules of a measured run."""

__lazy_modules__ = ("memray",)

from collections import deque
from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import closing, contextmanager, ExitStack
from contextvars import ContextVar
import ctypes
from functools import cache, partial, wraps
import gc
import hashlib
import inspect
from itertools import repeat, starmap
import operator
import os
from pathlib import Path
import subprocess
import sys
import sysconfig
from tempfile import TemporaryDirectory
import tracemalloc
from typing import Final, Protocol

from expression import Some
from expression.collections import seq
import msgspec
import pytest
import pytest_benchmark.fixture

if sys.platform != "win32":
    import memray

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
_MAXRSS_BYTES: Final = 1 if sys.platform == "darwin" else 1024
_SAMPLING = ContextVar("sampling", default=True)
_BUDGETS: Final = ("limit_memory", "limit_leaks", "limit_leaked_objects")

# --- [MODELS] ---------------------------------------------------------------------------


class _RusageInfoV6(ctypes.Structure):
    """Darwin SDK struct rusage_info_v6, `ri_uuid` then 64-bit counters in header order."""

    _fields_ = (
        ("ri_uuid", ctypes.c_uint8 * 16),
        *(
            (name, ctypes.c_uint64)
            for name in (
                "ri_user_time",
                "ri_system_time",
                "ri_pkg_idle_wkups",
                "ri_interrupt_wkups",
                "ri_pageins",
                "ri_wired_size",
                "ri_resident_size",
                "ri_phys_footprint",
                "ri_proc_start_abstime",
                "ri_proc_exit_abstime",
                "ri_child_user_time",
                "ri_child_system_time",
                "ri_child_pkg_idle_wkups",
                "ri_child_interrupt_wkups",
                "ri_child_pageins",
                "ri_child_elapsed_abstime",
                "ri_diskio_bytesread",
                "ri_diskio_byteswritten",
                "ri_cpu_time_qos_default",
                "ri_cpu_time_qos_maintenance",
                "ri_cpu_time_qos_background",
                "ri_cpu_time_qos_utility",
                "ri_cpu_time_qos_legacy",
                "ri_cpu_time_qos_user_initiated",
                "ri_cpu_time_qos_user_interactive",
                "ri_billed_system_time",
                "ri_serviced_system_time",
                "ri_logical_writes",
                "ri_lifetime_max_phys_footprint",
                "ri_instructions",
                "ri_cycles",
                "ri_billed_energy",
                "ri_serviced_energy",
                "ri_interval_max_phys_footprint",
                "ri_runnable_time",
                "ri_flags",
                "ri_user_ptime",
                "ri_system_ptime",
                "ri_pinstructions",
                "ri_pcycles",
                "ri_energy_nj",
                "ri_penergy_nj",
                "ri_secure_time_in_system",
                "ri_secure_ptime_in_system",
                "ri_neural_footprint",
                "ri_lifetime_max_neural_footprint",
                "ri_interval_max_neural_footprint",
                "ri_conclave_footprint",
                "ri_page_wait_time_mach",
                "ri_page_cache_hits",
            )
        ),
        ("ri_reserved", ctypes.c_uint64 * 6),
    )


class DarwinCounters(msgspec.Struct, frozen=True, kw_only=True):
    """Footprint, hardware counter, storage, and energy readings of the running process, each named for its `ri_` field."""

    phys_footprint: int
    lifetime_max_phys_footprint: int
    interval_max_phys_footprint: int
    instructions: int
    pinstructions: int
    cycles: int
    pcycles: int
    diskio_byteswritten: int
    logical_writes: int
    energy_nj: int


class _ProcessMemoryCounters(ctypes.Structure):
    """Windows SDK PROCESS_MEMORY_COUNTERS."""

    _fields_ = (
        ("cb", ctypes.c_uint32),
        ("PageFaultCount", ctypes.c_uint32),
        *(
            (name, ctypes.c_size_t)
            for name in (
                "PeakWorkingSetSize",
                "WorkingSetSize",
                "QuotaPeakPagedPoolUsage",
                "QuotaPagedPoolUsage",
                "QuotaPeakNonPagedPoolUsage",
                "QuotaNonPagedPoolUsage",
                "PagefileUsage",
                "PeakPagefileUsage",
            )
        ),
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
    """Reports workload allocations except profiler bookkeeping and the bounded caches each builder function or innermost native frame prefix names."""
    functions = tuple(filter(inspect.isfunction, map(inspect.unwrap, filter(callable, builders))))
    match len(functions) == len(builders):
        case False:
            raise TypeError("Fixture cache filters require Python functions")
        case True:
            pass
    caches = frozenset((function.__code__.co_filename, function.__name__) for function in functions)

    def reported(stack: _Stack) -> bool:
        frames = tuple(stack.frames)
        names = tuple(frame.function for frame in frames)
        source = next((frame for frame in frames if frame.filename != "<unknown>"), None)
        return not (
            any((frame.filename, frame.function) in caches or any(marker in frame.function for marker in ("force_instrument_lock_held", "memray_7Tracker_5__exit__")) for frame in frames)
            or (source is not None and Path(source.filename).as_posix().endswith("/pytest_memray/plugin.py") and source.function == "wrapper")
            or any(names[: len(prefix)] == prefix for prefix in native_caches)
        )

    return reported


def clear_type_lookup_cache() -> None:
    """Settles CPython's bounded type attribute cache through its public C API."""
    ctypes.pythonapi.PyType_ClearCache()
    gc.collect()


# --- [COUNTERS]


@cache
def _proc_pid_rusage() -> Callable[[int, int, object], int]:
    function = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).proc_pid_rusage
    function.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_void_p)
    function.restype = ctypes.c_int
    return function


def darwin_counters() -> DarwinCounters | None:
    """Reads the process's `RUSAGE_INFO_V6` counters, or returns None outside Darwin or when the kernel refuses the flavor."""
    match sys.platform:
        case "darwin":
            info = _RusageInfoV6()
            match _proc_pid_rusage()(os.getpid(), 6, ctypes.byref(info)):
                case 0:
                    return DarwinCounters(**{field: int(getattr(info, f"ri_{field}")) for field in DarwinCounters.__struct_fields__})
                case _:
                    return None
        case _:
            return None


def _proc_field(path: Path, key: str, /) -> int:
    return int(next(line.split()[1] for line in path.read_text(encoding="utf-8").splitlines() if line.startswith(f"{key}:")))


def memory_footprint() -> int:
    """Returns current physical footprint on Darwin and resident bytes on Linux or Windows.

    Returns:
        Memory footprint in bytes.

    Raises:
        OSError: The platform has no supported footprint reader.
    """
    match sys.platform, darwin_counters():
        case "darwin", DarwinCounters(phys_footprint=footprint):
            return footprint
        case "darwin", None:
            raise OSError("proc_pid_rusage(RUSAGE_INFO_V6) failed")
        case "linux", _:
            return _proc_field(Path("/proc/self/status"), "VmRSS") * 1024
        case "win32", _:
            information = _ProcessMemoryCounters(cb=ctypes.sizeof(_ProcessMemoryCounters))
            read = ctypes.CDLL("psapi.dll", use_errno=True).GetProcessMemoryInfo
            read.argtypes = (ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32)
            match read(ctypes.c_void_p(-1), ctypes.byref(information), information.cb):
                case 0:
                    raise OSError("GetProcessMemoryInfo failed")
                case _:
                    return int(information.WorkingSetSize)
        case platform, _:
            raise OSError(f"Memory footprint unavailable on {platform}")


def _bytes_written() -> int | None:
    match sys.platform, darwin_counters():
        case "darwin", DarwinCounters(logical_writes=written_bytes):
            return written_bytes
        case "linux", _:
            return _proc_field(Path("/proc/self/io"), "write_bytes")
        case _:
            return None


# --- [PASSES]


def _metric[**P](measure: Callable[P, dict[str, float]], /) -> Callable[P, dict[str, float]]:
    """Run extra measurement passes only when the benchmark fixture is timing the case."""

    @wraps(measure)
    def sampled(*args: P.args, **kwargs: P.kwargs) -> dict[str, float]:
        return measure(*args, **kwargs) if _SAMPLING.get() else {}

    return sampled


def _idle() -> None:
    return None


def _drained(run: Callable[[], object], calls: int, /) -> None:
    deque(starmap(run, repeat((), calls)), maxlen=0)


@contextmanager
def _settled() -> Generator[None]:
    gc.collect()
    with ExitStack() as cleanup:
        match gc.isenabled():
            case True:
                cleanup.callback(gc.enable)
            case False:
                pass
        gc.disable()
        yield


def _counted(after: DarwinCounters, before: DarwinCounters, /) -> DarwinCounters:
    return DarwinCounters(**{field: getattr(after, field) - getattr(before, field) for field in DarwinCounters.__struct_fields__})


def _change[V](read: Callable[[], V | None], change: Callable[[V, V], V], run: Callable[[], object], calls: int, /) -> V | None:
    with _settled():
        before = read()
        _drained(run, calls)
        after = read()
    return None if before is None or after is None else change(after, before)


@_metric
def counted(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns retired instructions and cycles per call across `calls` calls on Darwin, net of the pass's own reads and loop, failing a pass the efficiency cores ran, and no metric elsewhere."""
    match _change(darwin_counters, _counted, run, calls), _change(darwin_counters, _counted, _idle, calls):
        case DarwinCounters() as spent, DarwinCounters() if spent.pcycles < _PCORE_SHARE * spent.cycles:
            pytest.fail(f"p_core_ratio {spent.pcycles / spent.cycles:.3f} below {_PCORE_SHARE} across {calls} calls", pytrace=False)
        case DarwinCounters() as spent, DarwinCounters() as idle:
            return {"instructions": (spent.instructions - idle.instructions) / calls, "cycles": (spent.cycles - idle.cycles) / calls}
        case _:
            return {}


@_metric
def written(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns bytes written per call across `calls` calls, logical writes from `proc_pid_rusage` on Darwin and `/proc/self/io` dirtied bytes on Linux, and no metric elsewhere."""
    match _change(_bytes_written, operator.sub, run, calls):
        case None:
            return {}
        case spent:
            return {"written_bytes": spent / calls}


def _collections() -> tuple[int, ...]:
    return tuple(generation["collections"] for generation in gc.get_stats())


@_metric
def traced(run: Callable[[], object], /) -> dict[str, float]:
    """Returns the Python heap peak of one call above the heap it started on and the collections it ran per generation, apart from any counter pass as tracing adds instructions to every allocation."""
    gc.collect()
    with ExitStack() as cleanup:
        match tracemalloc.is_tracing():
            case False:
                tracemalloc.start()
                cleanup.callback(tracemalloc.stop)
            case True:
                pass
        held, _ = tracemalloc.get_traced_memory()
        tracemalloc.reset_peak()
        before = _collections()
        run()
        after = _collections()
        _, peak = tracemalloc.get_traced_memory()
    return {"peak_bytes": peak - held, **{f"gen{generation}_collections": end - start for generation, (start, end) in enumerate(zip(before, after, strict=True))}}


def _allocations(run: Callable[[], object], calls: int, /) -> int:
    releases = frozenset((memray.AllocatorType.FREE, memray.AllocatorType.MUNMAP, memray.AllocatorType.PYMALLOC_FREE))
    with TemporaryDirectory(prefix="rasm-allocated-") as folder:
        capture = Path(folder, "capture.bin")
        with memray.Tracker(capture, trace_python_allocators=True):
            _drained(run, calls)
        with closing(memray.FileReader(capture)) as reader:
            return sum(record.allocator not in releases for record in reader.get_allocation_records())


@_metric
def allocated(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns native and Python allocations per call across `calls` calls under a memray tracker, net of the tracker's own pass, and no metric on Windows, which memray lacks."""
    match sys.platform:
        case "win32":
            return {}
        case _:
            return {"alloc_count": (_allocations(run, calls) - _allocations(_idle, calls)) / calls}


@_metric
def waited(command: Sequence[str], /, *, env: Mapping[str, str] | None = None) -> dict[str, float]:
    """Returns a child's peak resident bytes from POSIX `os.wait4` where available, failing a child that exits non-zero."""
    match os:
        case _ if hasattr(os, "wait4") and hasattr(os, "posix_spawnp") and hasattr(os, "POSIX_SPAWN_DUP2") and hasattr(os, "POSIX_SPAWN_OPEN"):
            silent = ((os.POSIX_SPAWN_OPEN, 0, os.devnull, os.O_RDONLY, 0), (os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0), (os.POSIX_SPAWN_DUP2, 1, 2))
            _, status, usage = os.wait4(os.posix_spawnp(command[0], tuple(command), os.environ if env is None else env, file_actions=silent), 0)
            code, metrics = os.waitstatus_to_exitcode(status), {"resident_peak_bytes": float(usage.ru_maxrss * _MAXRSS_BYTES)}
        case _:
            code, metrics = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False).returncode, {}

    match code:
        case 0:
            return metrics
        case _:
            pytest.fail(f"{command[0]} exited {code}", pytrace=False)


# --- [GATES]


@contextmanager
def memory_footprint_budget(max_delta_bytes: int, /, *, settle: Callable[[], object] = gc.collect) -> Generator[None]:
    """Fails a scope that completes holding more footprint bytes than its budget after `settle`, for memory memray never sees: GPU driver and IOSurface mappings, and Windows."""
    match max_delta_bytes:
        case budget if budget < 0:
            raise ValueError("Memory footprint budget must be nonnegative")
        case _:
            before = memory_footprint()
    with ExitStack() as cleanup:
        cleanup.callback(settle)
        yield
    match memory_footprint() - before:
        case delta if delta > max_delta_bytes:
            pytest.fail(f"Memory footprint grew by {delta:,} bytes; budget {max_delta_bytes:,} bytes", pytrace=False)
        case _:
            pass


# --- [COMPOSITION] ----------------------------------------------------------------------


def _tracked(config: pytest.Config, /) -> bool:
    match config.getoption("memray", default=None):
        case None:
            return False
        case flag:
            return bool(flag or config.getini("memray"))


def _measuring(config: pytest.Config, /) -> bool:
    return _tracked(config) or any(config.getoption(option, default=None) for option in ("benchmark_only", "benchmark_disable", "benchmark_json"))


def _measured(item: pytest.Item, /) -> bool:
    match item:
        case pytest.Function(fixturenames=names) if "benchmark" in names:
            return _measuring(item.config) and not item.config.getoption("benchmark_skip", default=False)
        case _:
            return _tracked(item.config) and any(map(item.get_closest_marker, _BUDGETS))


@pytest.hookimpl(trylast=True)
def pytest_configure(config: pytest.Config) -> None:
    """Declares the pytest-memray budget markers a session without its plugin leaves undeclared, which strict collection refuses."""
    declared = frozenset(line.split(":")[0].split("(")[0].strip() for line in config.getini("markers"))
    seq.iter(partial(config.addinivalue_line, "markers"))(f"{name}: pytest-memray budget, enforced where pytest-memray runs" for name in _BUDGETS if name not in declared)


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_setup(item: pytest.Item) -> None:
    """Collects unreachable objects before a measured case sets up."""
    Some(item).filter(_measured).map(lambda _: gc.collect())


@pytest.hookimpl(wrapper=True)
def pytest_pyfunc_call(pyfuncitem: pytest.Function) -> Generator[None, object, object]:
    """Scope auxiliary passes to the same mode as pytest-benchmark, including per-case overrides."""
    benchmark = pyfuncitem.funcargs.get("benchmark")
    with ExitStack() as cleanup:
        cleanup.callback(_SAMPLING.reset, _SAMPLING.set(not isinstance(benchmark, pytest_benchmark.fixture.BenchmarkFixture) or benchmark.enabled))
        return (yield)


@pytest.hookimpl(trylast=True)
def pytest_runtest_teardown(item: pytest.Item) -> None:
    """Collects unreachable objects after a measured case tears down."""
    Some(item).filter(_measured).map(lambda _: gc.collect())


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Fails a measured case that skipped, as pytest-benchmark's JSON never records one and the gate would pass it unseen."""
    report = yield
    match report:
        case pytest.TestReport(outcome="skipped", longrepr=(_, _, str(reason))) if _measured(item):
            report.outcome, report.longrepr = "failed", f"Measured case skipped: {reason}"
        case _:
            pass
    return report


@pytest.hookimpl(wrapper=True)
def pytest_make_collect_report(collector: pytest.Collector) -> Generator[None, pytest.CollectReport, pytest.CollectReport]:
    """Fails a measured session's module that skipped at import, as its cases never reach the benchmark JSON."""
    report = yield
    match collector, report:
        case pytest.Module(), pytest.CollectReport(outcome="skipped", longrepr=(_, _, str(reason))) if _measuring(collector.config):
            report.outcome, report.longrepr = "failed", f"Measured module skipped: {reason}"
        case _:
            pass
    return report


@pytest.hookimpl(optionalhook=True)
def pytest_benchmark_update_machine_info(machine_info: dict[str, object]) -> None:
    """Adds the interpreter build facts a baseline key needs beside pytest-benchmark's own: free-threaded build, GIL state, and JIT state."""
    machine_info |= {"free_threaded": bool(sysconfig.get_config_var("Py_GIL_DISABLED")), "gil_enabled": sys._is_gil_enabled(), "jit_enabled": sys.version_info >= (3, 14) and sys._jit.is_enabled()}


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
