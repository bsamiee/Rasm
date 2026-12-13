"""Benchmarks of `rasm.rendering.lighting.references`: seeded lighting references drawn and rasterized per distribution and size."""

import numpy
from numpy.typing import NDArray
import pytest

from rasm.rendering.lighting.references import ReferenceDistribution, ReferenceImage
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

_DISTRIBUTIONS = tuple(pytest.param(member, id=f"distribution={member.name.lower()}") for member in ReferenceDistribution)
_SIZES = (pytest.param(256, id="size=256"), pytest.param(2048, id="size=2048"))

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("size", _SIZES)
@pytest.mark.parametrize("distribution", _DISTRIBUTIONS)
def test_reference_image_drawn(benchmark: BenchmarkFixture, distribution: ReferenceDistribution, size: int) -> None:
    """Measures one seeded reference drawn from its distribution and rasterized to a square scene-linear plate."""

    def run() -> NDArray[numpy.float32]:
        return settled(ReferenceImage.drawn(distribution, 42).plane(size))

    plane = benchmark(run)
    assert plane.shape == (size, size, 3)
    assert numpy.isfinite(plane).all()
    assert 0.0 <= float(plane.min()) < float(plane.max())
    numpy.testing.assert_array_equal(plane, run())
    benchmark.extra_info |= {"digest": digest_array(plane), **counted(run, calls=4)}
