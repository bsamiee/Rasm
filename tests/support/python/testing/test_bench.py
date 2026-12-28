"""Measurements that would be wrong unseen, and benchmarks a run left out."""

from functools import partial
from io import BufferedReader
import os
from pathlib import Path
import subprocess
import sys
import tracemalloc

import pytest

from rasm.testing import bench
from rasm.testing.bench import allocated, counted, digest_bytes, memory_footprint_budget, traced, waited, written

# --- [VALUES] ---------------------------------------------------------------------------

_POSIX = pytest.mark.skipif(sys.platform == "win32", reason="Windows has none of these counts")
_PLUGINS = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench")

# --- [TESTS] ----------------------------------------------------------------------------

# --- [PASSES]


def test_digest_is_blake2b_of_64_bits() -> None:
    """`b2sum --length 64` prints the same for an empty file."""
    assert digest_bytes(b"") == "e4a6a0577479b2b4"


@_POSIX
def test_passes_count_what_one_of_several_calls_does(tmp_path: Path) -> None:
    """A thousand objects and a mebibyte count as that for each of three calls."""
    size = 1 << 20
    assert 1_000 <= allocated(lambda: [object() for _ in range(1_000)], calls=3)["alloc_count"] < 1_100
    assert size <= written(partial((tmp_path / "plate.bin").write_bytes, bytes(size)), calls=3)["written_bytes"] < 2 * size


def test_a_system_without_the_counter_runs_no_workload(monkeypatch: pytest.MonkeyPatch) -> None:
    """A count nobody gets back is worth no call."""
    monkeypatch.setattr(bench, "darwin_counters", dict)
    assert counted(lambda: pytest.fail("the workload ran"), calls=2) == {}


def test_heap_pass_sees_a_buffer_freed_at_once_and_refuses_a_trace_of_its_caller() -> None:
    """The peak of a trace that runs already is that of its caller, who keeps the trace."""
    size = 1 << 20
    assert size <= traced(lambda: bytearray(size))["peak_bytes"] < 2 * size
    tracemalloc.start()
    try:
        with pytest.raises(RuntimeError, match="tracing already"):
            traced(lambda: pytest.fail("the workload ran"))
        assert tracemalloc.is_tracing()
    finally:
        tracemalloc.stop()


def test_footprint_budget_takes_growth_up_to_its_limit(monkeypatch: pytest.MonkeyPatch) -> None:
    """A block may hold 100 bytes more and no byte beyond."""
    held = iter((1_000, 1_100, 1_000, 1_101))
    monkeypatch.setattr(bench, "memory_footprint", lambda: next(held))
    with memory_footprint_budget(100):
        pass
    with pytest.raises(pytest.fail.Exception, match="101 bytes more"), memory_footprint_budget(100):
        pass


# --- [CHILD]


@_POSIX
def test_child_pass_reports_the_peak_of_the_program_and_not_of_pytest(tmp_path: Path) -> None:
    """A program found on the `PATH` it is given fills 64 MiB and peaks between that and twice it, while the test holds three times as much."""
    filled = 64 * 1024 * 1024
    held = bytearray(b"x") * (3 * filled)
    (tmp_path / "filler").symlink_to(sys.executable)
    peak = waited(("filler", "-c", f"bytearray(b'x') * {filled}"), env={"PATH": str(tmp_path)})["resident_peak_bytes"]
    assert filled < peak < 2 * filled < len(held)


@_POSIX
def test_child_pass_shows_the_last_lines_of_a_program_that_failed() -> None:
    """The reason stands at the end of whatever the program wrote before it."""
    script = "import sys; sys.stderr.write('context\\n' * 100_000); sys.exit('missing prerequisite')"
    with pytest.raises(pytest.fail.Exception, match=r"(?s)exited 1.*missing prerequisite"):
        waited((sys.executable, "-c", script))


@_POSIX
def test_child_pass_that_is_interrupted_ends_the_program(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """The program holds one end of a pipe, whose other end reads to its end once the program is gone."""
    assert sys.platform != "win32"
    pipe, ends = tmp_path / "pipe", list[BufferedReader]()
    os.mkfifo(pipe)

    def interrupted(_: subprocess.Popen[bytes]) -> None:
        ends.append(pipe.open("rb"))
        raise KeyboardInterrupt

    monkeypatch.setattr(subprocess.Popen, "communicate", interrupted)
    with pytest.raises(KeyboardInterrupt):
        waited((sys.executable, "-c", "import sys, time; held = open(sys.argv[1], 'wb', 0); time.sleep(10); held.write(b'ran on')", str(pipe)))
    with ends.pop() as end:
        assert end.read() == b""


# --- [SESSION]


@pytest.mark.parametrize("mode, outcomes", [((), {"passed": 1, "failed": 1, "skipped": 1, "errors": 1}), (("--benchmark-skip",), {"skipped": 4})], ids=["measured", "skipped"])
def test_a_run_fails_for_each_benchmark_it_was_to_measure_and_skipped(pytester: pytest.Pytester, mode: tuple[str, ...], outcomes: dict[str, int]) -> None:
    """A case and a file that skip themselves fail, as no report names them. A test that is no benchmark keeps its skip, and so does a run told to skip benchmarks."""
    pytester.makepyfile(
        bench_absent="""
        import pytest

        pytest.importorskip("rasm_absent_module")
    """,
        bench_cases="""
        import pytest

        def test_skipped(benchmark):
            pytest.skip("absent input")

        def test_timed(benchmark):
            assert benchmark.pedantic(lambda: 17, rounds=2) == 17

        def test_unmeasured():
            pytest.skip("not a benchmark")
    """,
    )
    pytester.runpytest_subprocess(*_PLUGINS, "--continue-on-collection-errors", "-o", "python_files=bench_*.py", *mode).assert_outcomes(**outcomes)


@pytest.mark.parametrize("mode", ["--benchmark-disable", pytest.param("--memray", marks=_POSIX)])
def test_a_run_without_times_starts_clean_and_leaves_the_passes_out(pytester: pytest.Pytester, mode: str) -> None:
    """Garbage of an earlier case is gone before a benchmark makes its inputs, and a check of each case once, or a profile of it, runs no workload for a count."""
    pytester.makepyfile("""
        import gc
        import weakref

        import pytest

        from rasm.testing.bench import allocated, counted, traced, written

        class Cycle:
            def __init__(self):
                self.held = self

        gc.disable()
        left = weakref.ref(Cycle())

        @pytest.fixture
        def collected():
            return left() is None

        def again():
            pytest.fail("a pass ran the workload")

        def test_timed(benchmark, collected):
            assert benchmark(lambda: collected)
            assert {**counted(again, calls=2), **written(again, calls=2), **traced(again), **allocated(again, calls=2)} == {}
    """)
    pytester.runpytest_subprocess(*_PLUGINS, mode).assert_outcomes(passed=1)
