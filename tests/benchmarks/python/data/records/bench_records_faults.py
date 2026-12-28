"""Results of the parts of one operation read together, as every write to a scene reads its own."""

from collections.abc import Callable, Iterable

from expression import Ok
import pytest

from rasm.records.faults import accumulated, completed, Outcome
from rasm.testing.bench import allocated, BenchmarkFixture, counted

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("read", [accumulated, completed], ids="read={.__name__}".format)
def test_results_read(benchmark: BenchmarkFixture, read: Callable[[Iterable[Outcome[int]]], Outcome[tuple[int, ...]]]) -> None:
    """Reads 25,000 groups of four results that all succeeded, the values of each in order."""
    values = tuple(tuple(range(start, start + 4)) for start in range(0, 100_000, 4))
    groups = tuple(tuple(map(Ok, held)) for held in values)

    def run() -> tuple[Outcome[tuple[int, ...]], ...]:
        return tuple(map(read, groups))

    assert benchmark(run) == tuple(map(Ok, values))
    benchmark.extra_info |= {**counted(run, calls=4), **allocated(run, calls=1)}
