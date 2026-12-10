"""Benchmarks for `rasm_imaging.Comparison.of`: multi-scale L2/L3/DRAM frames, strided ROI views, and HDR/subnormal stress."""

import numpy as np
import pytest
from rasm_imaging import Comparison, Metric
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.images import digest_array, hdr_plate, ocio_config

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,strided,denormal",
    [
        pytest.param(96, 128, False, False, id="easy-128x96-contiguous"),
        pytest.param(360, 640, False, False, id="mid-640x360-contiguous"),
        pytest.param(1080, 1920, False, False, id="hard-1920x1080-contiguous"),
        pytest.param(360, 640, True, False, id="strided-640x360-roi"),
        pytest.param(360, 640, False, True, id="edge-640x360-hdr-denormal"),
    ],
)
def test_bench_comparison_multi_regime(benchmark: BenchmarkFixture, height: int, width: int, *, strided: bool, denormal: bool) -> None:
    """Measures `Comparison.of` (display decoding + FLIP + SSIM) across L2/L3/DRAM sizes, strided views, and subnormal/HDR values."""
    config = ocio_config()
    reference = hdr_plate(height, width, channels=3, strided=strided, denormal=denormal)
    edited = reference.copy()
    edited[:, width // 2 :, 0] *= np.float32(0.9)

    measured = benchmark(lambda: settled(Comparison.of(reference, edited, config, "Display P3 - Display", data_range=1.0)))
    assert measured.perceptual.shape == (height, width, 1)
    assert 0.0 < measured.measures[Metric.FLIP] < 1.0
    assert len(digest_array(measured.perceptual)) == 16
