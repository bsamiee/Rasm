"""Reachability over a chain and over a lattice whose nodes share children."""

from functools import partial

import msgspec
import pytest

from rasm.records.traversal import reachable
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("nodes", [1000, 100_000], ids=lambda nodes: f"nodes={nodes}")
@pytest.mark.parametrize("fanout", [pytest.param(1, id="shape=chain"), pytest.param(4, id="shape=lattice")])
def test_reachable(benchmark: BenchmarkFixture, nodes: int, fanout: int) -> None:
    """Walks the chain and lattice in child order, following the longest edge before visiting shorter branches."""
    links = {node: tuple(range(min(nodes - 1, node + fanout), node, -1)) for node in range(nodes)}
    walked = partial(reachable, (0,), links.__getitem__)
    visited = tuple(benchmark(walked))
    spine = range(0, nodes, fanout)
    branches = (child for node in reversed(spine) for child in range(min(nodes - 1, node + fanout - 1), node, -1))
    assert visited == (*spine, *branches)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(visited)), **counted(walked, calls=16), **traced(walked)}
