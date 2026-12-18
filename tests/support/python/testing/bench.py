"""Benchmark fixture typing, stable digests, counter, heap, allocation, and child passes outside the timed rounds, process memory gates, and the session rules of a measured run."""

__lazy_modules__ = ("memray",)

from collections import deque
from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import closing, contextmanager, ExitStack
from contextvars import ContextVar
import ctypes
import errno
from functools import cache, partial, wraps
import gc
import hashlib
import inspect
from io import DEFAULT_BUFFER_SIZE
from itertools import repeat, starmap
import operator
import os
from pathlib import Path
from shutil import which
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory, TemporaryFile
import tracemalloc
from typing import Final, Protocol

from expression import Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import psutil
import pytest
import pytest_benchmark.fixture
import pytest_benchmark.session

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
_MEMRAY_TRACKING = ContextVar("memray_tracking", default=False)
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
            or (source is not None and Path(source.filename).match("pytest_memray/plugin.py") and source.function == "wrapper")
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


def memory_footprint() -> int:
    """Returns current physical footprint on Darwin and resident bytes elsewhere.

    Returns:
        Memory footprint in bytes.

    Raises:
        OSError: The Darwin kernel refused the `RUSAGE_INFO_V6` flavor.
    """
    match sys.platform, darwin_counters():
        case "darwin", DarwinCounters(phys_footprint=footprint):
            return footprint
        case "darwin", None:
            raise OSError("proc_pid_rusage(RUSAGE_INFO_V6) failed")
        case _:
            return psutil.Process().memory_info().rss


def _bytes_written() -> int | None:
    match sys.platform, darwin_counters():
        case "darwin", DarwinCounters(logical_writes=written_bytes):
            return written_bytes
        case "linux", _:
            try:
                with Path("/proc/self/io").open(encoding="utf-8") as counters:
                    return next((int(value) for line in counters for key, _, value in (line.partition(": "),) if key == "write_bytes"), None)
            except (FileNotFoundError, PermissionError):
                return None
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


def _positive_calls(calls: int, /) -> None:
    match calls:
        case count if count > 0:
            return
        case _:
            raise ValueError("Measurement calls must be positive")


def _repeated(run: Callable[[], object], calls: int, /) -> None:
    deque(starmap(run, repeat((), calls)), maxlen=0)


@contextmanager
def _settled() -> Generator[None]:
    gc.collect()
    restore = gc.enable if gc.isenabled() else gc.disable
    gc.disable()
    try:
        yield
    finally:
        restore()


def _counted(after: DarwinCounters, before: DarwinCounters, /) -> DarwinCounters:
    return DarwinCounters(**{field: getattr(after, field) - getattr(before, field) for field in DarwinCounters.__struct_fields__})


def _change[V](read: Callable[[], V | None], change: Callable[[V, V], V], run: Callable[[], object], calls: int, /) -> V | None:
    with _settled():
        match read():
            case None:
                return None
            case before:
                _repeated(run, calls)
                after = read()
    return change(after, before) if after is not None else None


@_metric
def counted(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns retired instructions and cycles per call across `calls` calls on Darwin, net of the pass's own reads and loop, failing a pass the efficiency cores ran, and no metric elsewhere."""
    _positive_calls(calls)
    match _change(darwin_counters, _counted, run, calls) if sys.platform == "darwin" else None:
        case None:
            return {}
        case DarwinCounters(cycles=cycles, pcycles=performance_cycles) if cycles and performance_cycles < _PCORE_SHARE * cycles:
            pytest.fail(f"p_core_ratio {performance_cycles / cycles:.3f} below {_PCORE_SHARE} across {calls} calls", pytrace=False)
        case spent:
            match _change(darwin_counters, _counted, _idle, calls):
                case None:
                    return {}
                case idle:
                    return {"instructions": (spent.instructions - idle.instructions) / calls, "cycles": (spent.cycles - idle.cycles) / calls}


@_metric
def written(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns bytes written per call across `calls` calls, logical writes from `proc_pid_rusage` on Darwin and `/proc/self/io` dirtied bytes on Linux, and no metric elsewhere."""
    _positive_calls(calls)
    match _change(_bytes_written, operator.sub, run, calls):
        case None:
            return {}
        case spent:
            return {"written_bytes": spent / calls}


def _collections() -> tuple[int, ...]:
    return tuple(generation["collections"] for generation in gc.get_stats())


@_metric
def traced(run: Callable[[], object], /) -> dict[str, float]:
    """Returns the Python heap peak and collection counts per generation for one call."""
    match tracemalloc.is_tracing():
        case True:
            raise RuntimeError("A tracemalloc trace is already active")
        case False:
            pass
    gc.collect()
    before = _collections()
    tracemalloc.start()
    try:
        run()
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    return {"peak_bytes": peak, **{f"gen{generation}_collections": end - start for generation, (start, end) in enumerate(zip(before, _collections(), strict=True))}}


def _allocations(run: Callable[[], object], calls: int, /) -> int:
    releases = frozenset((memray.AllocatorType.FREE, memray.AllocatorType.MUNMAP, memray.AllocatorType.PYMALLOC_FREE))
    with TemporaryDirectory(prefix="allocation-profile-") as folder:
        capture = Path(folder, "capture.bin")
        with memray.Tracker(capture, trace_python_allocators=True):
            _repeated(run, calls)
        with closing(memray.FileReader(capture)) as reader:
            return sum(record.n_allocations for record in reader.get_allocation_records() if record.allocator not in releases)


@_metric
def allocated(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    """Returns allocations per call net of an idle Memray pass when Memray can own a capture."""
    _positive_calls(calls)
    return {} if sys.platform == "win32" or _MEMRAY_TRACKING.get() else {"alloc_count": (_allocations(run, calls) - _allocations(_idle, calls)) / calls}


@_metric
def waited(command: Sequence[str], /, *, env: Mapping[str, str] | None = None) -> dict[str, float]:
    """Returns a child's peak resident bytes where `os.wait4` is available and reports stderr on failure."""
    match command:
        case str() | []:
            raise ValueError("A process measurement requires an executable and its argument sequence")
        case _:
            executable = command[0]
    with TemporaryFile() as errors:
        match sys.platform:
            case "win32":
                code, metrics = subprocess.run(command, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errors).returncode, {}
            case _:
                redirections = ((os.POSIX_SPAWN_DUP2, errors.fileno(), 2), (os.POSIX_SPAWN_OPEN, 0, os.devnull, os.O_RDONLY, 0), (os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0))
                match which(executable, path=os.pathsep.join(os.get_exec_path(env))):
                    case None:
                        raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), executable)
                    case resolved:
                        child = os.posix_spawn(resolved, tuple(command), env, file_actions=redirections)
                try:
                    _, status, usage = os.wait4(child, 0)
                except BaseException:
                    match catch(os.waitpid, exception=ChildProcessError)(child, os.WNOHANG):
                        case Ok((0, _)):
                            catch(os.kill, exception=ProcessLookupError)(child, signal.SIGKILL)
                            os.waitpid(child, 0)
                        case _:
                            pass
                    raise
                code, metrics = os.waitstatus_to_exitcode(status), {"resident_peak_bytes": float(usage.ru_maxrss * _MAXRSS_BYTES)}
        match code:
            case 0:
                return metrics
            case _:
                errors.seek(max(0, errors.seek(0, os.SEEK_END) - DEFAULT_BUFFER_SIZE))
                diagnostic = errors.read(DEFAULT_BUFFER_SIZE).decode("utf-8", errors="replace").strip()
    status_line = f"{executable} exited {code}"
    pytest.fail(f"{status_line}\n{diagnostic}" if diagnostic else status_line, pytrace=False)


# --- [GATES]


@contextmanager
def memory_footprint_budget(max_delta_bytes: int, /, *, settle: Callable[[], object] = gc.collect) -> Generator[None]:
    """Fails a scope that completes holding more footprint bytes than its budget after `settle`, for memory memray never sees: GPU driver and IOSurface mappings, and Windows."""
    match max_delta_bytes:
        case budget if budget < 0:
            raise ValueError("Memory footprint budget must be nonnegative")
        case _:
            before = memory_footprint()
    try:
        yield
    finally:
        settle()
    match memory_footprint() - before:
        case delta if delta > max_delta_bytes:
            pytest.fail(f"Memory footprint grew by {delta:,} bytes; budget {max_delta_bytes:,} bytes", pytrace=False)
        case _:
            pass


# --- [COMPOSITION] ----------------------------------------------------------------------


def pytest_addoption(pluginmanager: pytest.PytestPluginManager) -> None:
    """Loads pytest-memray under its entry-point name when automatic discovery is disabled."""
    pluginmanager.load_setuptools_entrypoints("pytest11", name="memray")


def _tracked(config: pytest.Config, /) -> bool:
    return config.pluginmanager.has_plugin("memray_manager") and bool(config.getoption("memray") or config.getini("memray"))


def _memory_profiled(item: pytest.Function, /) -> bool:
    return _tracked(item.config) or (item.config.pluginmanager.has_plugin("memray_manager") and any(map(item.get_closest_marker, _BUDGETS)))


def _measuring(module: pytest.Module, /) -> bool:
    config = module.config
    match config.pluginmanager.get_plugin("pytest-benchmark"):
        case pytest_benchmark.session.BenchmarkSession(skip=False) as session:
            return _tracked(config) or bool(
                module.path.match("bench_*.py")
                or session.only
                or session.json
                or session.save
                or session.autosave
                or session.compare
                or config.getoption("benchmark_disable")
                or config.getoption("benchmark_enable")
            )
        case _:
            return _tracked(config)


def _measured(item: pytest.Item, /) -> bool:
    match item, item.config.pluginmanager.get_plugin("pytest-benchmark"):
        case pytest.Function(fixturenames=names), pytest_benchmark.session.BenchmarkSession(skip=skip) if "benchmark" in names:
            return not skip
        case _, pytest_benchmark.session.BenchmarkSession(only=True):
            return False
        case pytest.Function(), _:
            return _memory_profiled(item)
        case _:
            return False


@pytest.hookimpl(trylast=True)
def pytest_configure(config: pytest.Config) -> None:
    """Declares the pytest-memray budget markers in a session whose pytest-memray configure registered no `memray_manager`, as strict collection refuses undeclared markers."""
    seq.iter(partial(config.addinivalue_line, "markers"))(
        f"{name}: pytest-memray budget, enforced where pytest-memray runs" for name in (() if config.pluginmanager.has_plugin("memray_manager") else _BUDGETS)
    )


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_setup(item: pytest.Item) -> None:
    """Collects unreachable objects before the measured case sets up its fixtures."""
    match _measured(item):
        case True:
            gc.collect()
        case False:
            pass


@pytest.hookimpl(wrapper=True, tryfirst=True)
def pytest_runtest_teardown(item: pytest.Item) -> Generator[None, object, object]:
    """Collects unreachable objects after measured fixtures finish, including timer-driven cases."""
    try:
        return (yield)
    finally:
        match _measured(item):
            case True:
                gc.collect()
            case False:
                pass


@pytest.hookimpl(wrapper=True)
def pytest_pyfunc_call(pyfuncitem: pytest.Function) -> Generator[None, object, object]:
    """Scope auxiliary passes to the same mode as pytest-benchmark, including per-case overrides."""
    benchmark = pyfuncitem.funcargs.get("benchmark")
    with ExitStack() as cleanup:
        cleanup.callback(_SAMPLING.reset, _SAMPLING.set(not isinstance(benchmark, pytest_benchmark.fixture.BenchmarkFixture) or benchmark.enabled))
        cleanup.callback(_MEMRAY_TRACKING.reset, _MEMRAY_TRACKING.set(_memory_profiled(pyfuncitem)))
        return (yield)


@pytest.hookimpl(wrapper=True, tryfirst=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Fails cases missing required measurements and excludes failed cases from benchmark data."""
    report = yield
    match report:
        case pytest.TestReport(outcome="skipped", longrepr=(_, _, str(reason))) if _measured(item):
            report.outcome, report.longrepr = "failed", f"Measured case skipped: {reason}"
        case _:
            pass
    fixture = item.funcargs.get("benchmark") if isinstance(item, pytest.Function) else None
    match report, fixture:
        case pytest.TestReport(outcome="failed"), pytest_benchmark.fixture.BenchmarkFixture() as benchmark:
            benchmark.has_error = True
        case pytest.TestReport(outcome="passed", when="call"), pytest_benchmark.fixture.BenchmarkFixture() as benchmark if benchmark.enabled and (benchmark.has_error or not benchmark.stats):
            report.outcome, report.longrepr = "failed", "Benchmark case recorded no timing samples"
            benchmark.has_error = True
        case _:
            pass
    return report


@pytest.hookimpl(wrapper=True)
def pytest_make_collect_report(collector: pytest.Collector) -> Generator[None, pytest.CollectReport, pytest.CollectReport]:
    """Fails a measured session's module that skipped at import, as its cases never reach the benchmark JSON."""
    report = yield
    match collector, report:
        case pytest.Module(), pytest.CollectReport(outcome="skipped", longrepr=(_, _, str(reason))) if _measuring(collector):
            report.outcome, report.longrepr = "failed", f"Measured module skipped: {reason}"
        case _:
            pass
    return report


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
