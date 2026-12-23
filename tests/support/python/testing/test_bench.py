"""Measurement passes and pytest benchmark hooks."""

import os
from pathlib import Path
import sys

import pytest

from rasm.testing import bench

# --- [TESTS] ----------------------------------------------------------------------------


def test_benchmark_plugin_collects_garbage_around_cases_and_runs_each_untimed_workload_once(pytester: pytest.Pytester) -> None:
    """With automatic GC disabled, the plugin collects before a measured case sets up and after it tears down, and an untimed run exercises each oracle without replaying a single-use workload."""
    pytester.makeconftest("""
        import gc
        import pytest
        import weakref

        class Cycle:
            def __init__(self):
                self.self = self

        gc.disable()
        before = weakref.ref(Cycle())
        after = None

        @pytest.fixture
        def cyclic():
            global after
            assert before() is None
            after = weakref.ref(Cycle())
            return after

        def pytest_sessionfinish(session):
            assert after() is None
    """)
    pytester.makepyfile("""
        from rasm.testing.bench import allocated, counted, traced, written

        def records():
            yield b"payload"
            raise AssertionError("replayed the workload")

        def test_cycle(cyclic, benchmark):
            assert benchmark(cyclic) is not None

        def test_consumed(benchmark):
            consume = records().__next__
            assert benchmark(consume) == b"payload"
            benchmark.extra_info |= {**counted(consume, calls=2), **written(consume, calls=2), **traced(consume), **allocated(consume, calls=2)}
    """)
    outcome = pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--benchmark-disable")
    outcome.assert_outcomes(passed=2)
    assert outcome.ret == pytest.ExitCode.OK


@pytest.mark.parametrize("mode", [(), ("--benchmark-disable",)], ids=["timed", "untimed"])
def test_benchmark_plugin_fails_skipped_measured_cases_and_modules(pytester: pytest.Pytester, mode: tuple[str, ...]) -> None:
    """A measured session fails a skipped benchmark case and a module skipped at import, and keeps a skipped case that measures nothing."""
    pytester.makepyfile(
        bench_skipped="""
        import pytest

        pytest.importorskip("rasm_absent_module")
    """,
        bench_cases="""
        import pytest

        def test_skipped(benchmark):
            pytest.skip("absent input")

        def test_unmeasured():
            pytest.skip("not a benchmark")
    """,
    )
    arguments = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--continue-on-collection-errors", "-o", "python_files=bench_*.py")
    outcome = pytester.runpytest_subprocess(*arguments, *mode)
    outcome.assert_outcomes(failed=1, skipped=1, errors=1)
    outcome.stdout.fnmatch_lines_random(["*Measured case skipped: Skipped: absent input*", "*Measured module skipped: Skipped: could not import 'rasm_absent_module'*"])


def test_benchmark_plugin_reports_cases_missing_from_a_direct_timed_run(pytester: pytest.Pytester) -> None:
    """An enabled run fails when a benchmark skips or never records timing, even without export flags."""
    pytester.makepyfile("""
        import pytest

        def test_skipped(benchmark):
            pytest.skip("absent input")

        def test_omitted(benchmark):
            benchmark.extra_info["digest"] = "case without timing"

        def test_timed(benchmark):
            assert benchmark.pedantic(lambda: 17, rounds=2) == 17

        def test_unmeasured():
            pytest.skip("not a benchmark")
    """)
    plugins = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench")
    outcome = pytester.runpytest_subprocess(*plugins)
    outcome.assert_outcomes(passed=1, failed=2, skipped=1)
    outcome.stdout.fnmatch_lines_random(["*Measured case skipped: Skipped: absent input*", "*Benchmark case recorded no timing samples*"])
    pytester.runpytest_subprocess(*plugins, "--benchmark-skip").assert_outcomes(skipped=4)


def test_benchmark_counter_unavailability_does_not_run_the_workload(monkeypatch: pytest.MonkeyPatch) -> None:
    """A missing counter sample disables its pass before a workload can write or consume input."""
    monkeypatch.setattr(bench, "darwin_counters", lambda: None)

    def invoked() -> None:
        pytest.fail("the unavailable counter pass replayed the workload")

    assert bench.counted(invoked, calls=2) == {}


@pytest.mark.skipif(sys.platform == "win32", reason="Memray requires POSIX")
def test_benchmark_allocation_pass_defers_to_pytest_memray(pytester: pytest.Pytester) -> None:
    """A case with a Memray budget leaves the active tracker in control."""
    pytester.makepyfile("""
        import pytest
        from rasm.testing.bench import allocated

        @pytest.mark.limit_memory("1 MB")
        def test_profiled(benchmark):
            assert benchmark.pedantic(lambda: 17, rounds=2) == 17
            assert allocated(lambda: pytest.fail("the allocation pass replayed the workload"), calls=1) == {}

        def test_unprofiled(benchmark):
            assert benchmark.pedantic(lambda: 29, rounds=2) == 29
            assert allocated(lambda: bytearray(1024), calls=16)["alloc_count"] > 0
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench").assert_outcomes(passed=2)


def test_benchmark_heap_pass_owns_its_trace(pytester: pytest.Pytester) -> None:
    """A transient allocation contributes to the peak, and an existing trace keeps its own peak."""
    pytester.makepyfile("""
        import tracemalloc

        import pytest
        from rasm.testing.bench import traced

        def test_peak():
            size = 2 ** 20
            metrics = traced(lambda: bytearray(size))
            assert size <= metrics["peak_bytes"] < 2 * size
            assert not tracemalloc.is_tracing()

        def test_existing_trace():
            tracemalloc.start()
            try:
                bytearray(2 ** 20)
                before = tracemalloc.get_traced_memory()[1]
                with pytest.raises(RuntimeError, match="already active"):
                    traced(lambda: pytest.fail("the workload ran under the caller's trace"))
                assert tracemalloc.get_traced_memory()[1] >= before
            finally:
                tracemalloc.stop()
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload").assert_outcomes(passed=2)


def test_benchmark_child_pass_reports_the_childs_final_diagnostic() -> None:
    """A subprocess can fail after a large stderr write and still report its final diagnostic."""
    script = "import sys; sys.stderr.write('context\\n' * 100_000); sys.exit('missing prerequisite')"
    with pytest.raises(pytest.fail.Exception, match=r"(?s)exited 1.*missing prerequisite"):
        bench.waited((sys.executable, "-c", script))


@pytest.mark.skipif(sys.platform == "win32", reason="wait4 and executable lookup via the supplied PATH require POSIX")
def test_benchmark_child_pass_measures_executable_from_supplied_path(tmp_path: Path) -> None:
    """Child measurement searches the supplied PATH and reports peak resident bytes."""
    executable = tmp_path / "measured-python"
    executable.symlink_to(sys.executable)
    assert bench.waited((executable.name, "-c", "raise SystemExit(0)"), env={"PATH": str(tmp_path)})["resident_peak_bytes"] > 0


@pytest.mark.skipif(sys.platform == "win32", reason="wait4 requires POSIX")
def test_benchmark_child_pass_reaps_interrupted_child(monkeypatch: pytest.MonkeyPatch) -> None:
    """Interrupting the wait reaps the spawned child before propagating the interruption."""
    children: list[int] = []

    def interrupted(pid: int, _options: int) -> None:
        children.append(pid)
        raise KeyboardInterrupt

    monkeypatch.setattr(os, "wait4", interrupted)
    with pytest.raises(KeyboardInterrupt):
        bench.waited((sys.executable, "-c", ""))
    (child,) = children
    with pytest.raises(ChildProcessError):
        os.waitpid(child, 0)


def test_footprint_budget_uses_native_byte_delta(monkeypatch: pytest.MonkeyPatch) -> None:
    """The memory gate accepts equality but refuses an increase exceeding the byte threshold."""
    readings = iter((1000, 1100, 1000, 1101))
    monkeypatch.setattr(bench, "memory_footprint", lambda: next(readings))
    with bench.memory_footprint_budget(100):
        pass
    with pytest.raises(pytest.fail.Exception, match="101 bytes; budget 100 bytes"), bench.memory_footprint_budget(100):
        pass


def test_digest_bytes_matches_blake2b_64_bit_vector() -> None:
    """The empty-input BLAKE2b-64 digest is independently specified by the algorithm."""
    assert bench.digest_bytes(b"") == "e4a6a0577479b2b4"
