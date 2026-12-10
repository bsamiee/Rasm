"""`pytest-memray` peak-memory and zero-leak gates for `rasm_imaging.Comparison.of`."""

import numpy as np
import pytest
from rasm_imaging import Comparison, Metric
from rasm_testing import settled

from fixtures.images import digest_array, hdr_plate, ocio_config

# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.limit_memory("128 MB")
@pytest.mark.limit_leaks("64 KB")
def test_mem_comparison_bounded_and_leak_free() -> None:
    """Repeated `Comparison.of` runs over 640x360 plates stay under 128 MB peak and retain zero frame leaks."""
    config = ocio_config()
    reference = hdr_plate(360, 640, channels=3)
    edited = reference.copy()
    edited[:, 320:, 0] *= np.float32(0.9)
    digest = ""
    for _ in range(10):
        measured = settled(Comparison.of(reference, edited, config, "Display P3 - Display", data_range=1.0))
        assert 0.0 < measured.measures[Metric.FLIP] < 1.0
        digest = digest_array(measured.perceptual)
    assert len(digest) == 16
