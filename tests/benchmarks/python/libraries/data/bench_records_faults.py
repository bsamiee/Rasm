"""Results read together, over the short calls most programs make and over long lists."""

from functools import partial

from expression import Error, Ok
import pytest

from rasm.records.faults import accumulated, completed, Fault, Reason
from rasm.testing.bench import BenchmarkFixture, counted, traced

# --- [VALUES] ---------------------------------------------------------------------------

_RESULTS = pytest.mark.parametrize("results", [4, 100_000], ids=lambda count: f"results={count}")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@_RESULTS
def test_accumulated(benchmark: BenchmarkFixture, results: int) -> None:
    """Values of results that all succeeded, in order."""
    run = partial(accumulated, tuple(map(Ok, range(results))))
    assert benchmark(run) == Ok(tuple(range(results)))
    benchmark.extra_info |= {**counted(run, calls=16), **traced(run)}


@pytest.mark.parametrize("results", [100_000], ids=lambda count: f"results={count}")
def test_accumulated_faults(benchmark: BenchmarkFixture, results: int) -> None:
    """Every fault of results where one in ten failed, in order."""
    refused = tuple(Fault.of(Reason.INVALID, str(index)) for index in range(0, results, 10))
    run = partial(accumulated, tuple(Error(refused[index // 10]) if index % 10 == 0 else Ok(index) for index in range(results)))
    assert benchmark(run) == Error(tuple(fault for faults in refused for fault in faults))
    benchmark.extra_info |= {**counted(run, calls=16), **traced(run)}


@_RESULTS
def test_completed(benchmark: BenchmarkFixture, results: int) -> None:
    """Values of results read one after another until the first fault, which never comes."""
    run = partial(completed, tuple(map(Ok, range(results))))
    assert benchmark(run) == Ok(tuple(range(results)))
    benchmark.extra_info |= {**counted(run, calls=16), **traced(run)}
