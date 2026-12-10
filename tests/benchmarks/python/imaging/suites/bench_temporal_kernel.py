"""Benchmarks for the NumPy/SciPy motion-compensated temporal reconstruction kernel across SD, 720p, and 1080p windows."""

import numpy as np
import pytest

from conftest import BenchmarkFixture
from fixtures.images import digest_array, reconstruct_temporal, temporal_triplet

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,two_neighbors",
    [pytest.param(256, 256, False, id="easy-256x256-1neighbor"), pytest.param(720, 1280, True, id="mid-1280x720-2neighbors"), pytest.param(1080, 1920, True, id="hard-1920x1080-2neighbors")],
)
def test_bench_temporal_reconstruction_kernel(benchmark: BenchmarkFixture, height: int, width: int, *, two_neighbors: bool) -> None:
    """Measures motion-compensated temporal reconstruction across 256x256, 720p, and 1080p frames."""
    center, previous, following = temporal_triplet(height, width)
    second = following if two_neighbors else None

    reconstructed = benchmark(lambda: reconstruct_temporal(center, previous, second))
    assert reconstructed.shape == (height, width, 4)
    assert np.all(np.isfinite(reconstructed))
    np.testing.assert_array_equal(reconstructed[..., 3], center[0][..., 3])
    assert len(digest_array(reconstructed)) == 16
