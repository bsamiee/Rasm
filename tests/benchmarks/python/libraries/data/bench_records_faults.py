"""Results read together, as the many short reads a program makes and as one long one."""

from expression import Error, Ok
import pytest

from rasm.records.faults import accumulated, completed, Fault, Reason
from rasm.testing.bench import BenchmarkFixture, counted, traced

# --- [VALUES] ---------------------------------------------------------------------------

_READS = pytest.mark.parametrize("reads, results", [(25_000, 4), (1, 100_000)], ids=("reads=25000-results=4", "reads=1-results=100000"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@_READS
def test_accumulated(benchmark: BenchmarkFixture, reads: int, results: int) -> None:
    """Values of results that all succeeded, in order."""
    groups = tuple(tuple(map(Ok, range(start, start + results))) for start in range(0, reads * results, results))

    def run() -> tuple[object, ...]:
        return tuple(map(accumulated, groups))

    assert benchmark(run) == tuple(Ok(tuple(range(start, start + results))) for start in range(0, reads * results, results))
    benchmark.extra_info |= {**counted(run, calls=4), **traced(run)}


def test_accumulated_faults(benchmark: BenchmarkFixture) -> None:
    """Every fault of 100,000 results where one in ten failed, in order."""
    refused = tuple(Fault.of(Reason.INVALID, str(index)) for index in range(10_000))
    held = tuple(Error(refused[index // 10]) if index % 10 == 0 else Ok(index) for index in range(100_000))

    def run() -> object:
        return accumulated(held)

    assert benchmark(run) == Error(tuple(fault for faults in refused for fault in faults))
    benchmark.extra_info |= {**counted(run, calls=4), **traced(run)}


@_READS
def test_completed(benchmark: BenchmarkFixture, reads: int, results: int) -> None:
    """Values of results read one after another until the first fault, which never comes."""
    groups = tuple(tuple(map(Ok, range(start, start + results))) for start in range(0, reads * results, results))

    def run() -> tuple[object, ...]:
        return tuple(map(completed, groups))

    assert benchmark(run) == tuple(Ok(tuple(range(start, start + results))) for start in range(0, reads * results, results))
    benchmark.extra_info |= {**counted(run, calls=4), **traced(run)}
