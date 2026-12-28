"""Everything reachable from a start, which each edit of a node tree and each fingerprint of a scene walks."""

from functools import partial

from rasm.records.iterables import reachable
from rasm.testing.bench import BenchmarkFixture, counted

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_reachable(benchmark: BenchmarkFixture) -> None:
    """Walks 100,000 nodes with four children each in child order, the longest edge first, most of them reached more than once."""
    nodes, fanout = 100_000, 4
    links = {node: tuple(range(min(nodes - 1, node + fanout), node, -1)) for node in range(nodes)}
    walked = partial(reachable, (0,), links.__getitem__)
    spine = range(0, nodes, fanout)
    branches = (child for node in reversed(spine) for child in range(min(nodes - 1, node + fanout - 1), node, -1))
    assert tuple(benchmark(walked)) == (*spine, *branches)
    benchmark.extra_info |= counted(walked, calls=4)
