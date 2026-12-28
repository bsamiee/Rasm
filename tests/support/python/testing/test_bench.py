"""Measurements that would be wrong unseen: the memory of a child process, counts of a call whose number is known, and benchmarks that skipped themselves."""

from functools import partial
from pathlib import Path
import sys

import pytest

from rasm.testing.bench import allocated, waited, written

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.skipif(sys.platform == "win32", reason="Windows counts no resource usage of a child")
def test_child_pass_reports_the_peak_of_the_program_and_not_of_pytest() -> None:
    """A program that fills 64 MiB peaks between that and twice it while the test holds three times as much."""
    filled = 64 * 1024 * 1024
    held = bytearray(b"x") * (3 * filled)
    peak = waited((sys.executable, "-c", f"bytearray(b'x') * {filled}"))["resident_peak_bytes"]
    assert filled < peak < 2 * filled < len(held)


@pytest.mark.skipif(sys.platform == "win32", reason="Windows has neither count")
def test_passes_count_what_one_of_several_calls_does(tmp_path: Path) -> None:
    """A thousand objects and a mebibyte count as that for each of three calls."""
    size = 1 << 20
    assert 1_000 <= allocated(lambda: [object() for _ in range(1_000)], calls=3)["alloc_count"] < 1_100
    assert size <= written(partial((tmp_path / "plate.bin").write_bytes, bytes(size)), calls=3)["written_bytes"] < 2 * size


def test_a_run_fails_for_each_benchmark_it_skipped(pytester: pytest.Pytester) -> None:
    """A case and a file that skip themselves fail, as no report names them, and a test that is no benchmark keeps its skip."""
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
    arguments = ("--disable-plugin-autoload", "-p", "pytest_benchmark.plugin", "-p", "rasm.testing.bench", "--continue-on-collection-errors", "-o", "python_files=bench_*.py")
    pytester.runpytest_subprocess(*arguments).assert_outcomes(passed=1, failed=1, skipped=1, errors=1)
