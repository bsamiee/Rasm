"""Measurement passes and pytest benchmark hooks."""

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


@pytest.mark.parametrize(
    "mode, outcomes",
    [
        pytest.param((), {"passed": 1, "failed": 2, "skipped": 1, "errors": 1}, id="timed"),
        pytest.param(("--benchmark-disable",), {"passed": 2, "failed": 1, "skipped": 1, "errors": 1}, id="untimed"),
        pytest.param(("--benchmark-skip",), {"skipped": 5}, id="skipped"),
    ],
)
def test_a_measured_session_fails_for_each_case_it_did_not_measure(pytester: pytest.Pytester, mode: tuple[str, ...], outcomes: dict[str, int]) -> None:
    """A case or module skipped in a measured session fails it, as does a timed case that recorded no time, and a session that measures nothing keeps its skips."""
    pytester.makepyfile(
        bench_skipped="""
        import pytest

        pytest.importorskip("rasm_absent_module")
    """,
        bench_cases="""
        import pytest

        def test_skipped(benchmark):
            pytest.skip("absent input")

        def test_omitted(benchmark):
            benchmark.extra_info["digest"] = "case without timing"

        def test_timed(benchmark):
            assert benchmark.pedantic(lambda: 17, rounds=2) == 17

        def test_unmeasured():
            pytest.skip("not a benchmark")
    """,
    )
    arguments = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--continue-on-collection-errors", "-o", "python_files=bench_*.py")
    pytester.runpytest_subprocess(*arguments, *mode).assert_outcomes(**outcomes)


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


@pytest.mark.skipif(sys.platform == "win32", reason="Windows counts no resource usage of a child")
def test_child_pass_reports_the_last_lines_a_failed_program_wrote() -> None:
    """A program can fail after a large write to standard error and still show why."""
    script = "import sys; sys.stderr.write('context\\n' * 100_000); sys.exit('missing prerequisite')"
    with pytest.raises(pytest.fail.Exception, match=r"(?s)exited 1.*missing prerequisite"):
        bench.waited((sys.executable, "-c", script))


@pytest.mark.skipif(sys.platform == "win32", reason="Windows counts no resource usage of a child")
def test_child_pass_reports_the_peak_of_the_program_and_not_of_pytest() -> None:
    """A program that fills 64 MiB peaks between that and twice it while the test holds three times as much."""
    filled = 64 * 1024 * 1024
    held = bytearray(b"x") * (3 * filled)
    peak = bench.waited((sys.executable, "-c", f"bytearray(b'x') * {filled}"))["resident_peak_bytes"]
    assert filled < peak < 2 * filled < len(held)
