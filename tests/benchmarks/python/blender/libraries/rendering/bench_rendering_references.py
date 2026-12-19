"""Benchmarks of `rasm.rendering.lighting.references`: seeded lighting references drawn and rasterized per distribution and size."""

import numpy
from numpy.typing import NDArray
import pytest

from rasm.rendering.lighting.references import ReferenceDistribution, ReferenceImage
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("size", [256, 2048], ids="size={}".format)
@pytest.mark.parametrize("distribution", tuple(ReferenceDistribution), ids=lambda member: f"distribution={member.name.lower()}")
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
