"""`pytest-memray` peak-memory and zero-leak gates for the motion-compensated temporal reconstruction kernel."""

import numpy as np
import pytest

from fixtures.images import digest_array, reconstruct_temporal, temporal_triplet

# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.limit_memory("256 MB")
@pytest.mark.limit_leaks("64 KB")
def test_mem_temporal_kernel_bounded_and_leak_free() -> None:
    """Repeated 2-neighbor 720p temporal reconstructions stay within peak memory budget and retain zero leaked frames."""
    center, previous, following = temporal_triplet(720, 1280)
    digest = ""
    for _ in range(10):
        out = reconstruct_temporal(center, previous, following)
        np.testing.assert_array_equal(out[..., 3], center[0][..., 3])
        digest = digest_array(out)
    assert len(digest) == 16
