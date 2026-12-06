"""CPU time for full display-referred comparison at two image sizes."""

from collections.abc import Callable

import numpy as np
import PyOpenColorIO
import pytest

from rasm.imaging import Comparison, Metric
from rasm.testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("height, width", [(96, 128), (360, 640)], ids=["128x96", "640x360"])
def test_comparison(benchmark: Callable[[Callable[[], Comparison]], Comparison], height: int, width: int) -> None:
    """Measure a full comparison, including display decoding and structural and perceptual maps."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    rng = np.random.default_rng(194)
    reference = rng.random((height, width, 3), dtype=np.float32)
    edited = reference.copy()
    edited[:, width // 2 :, 0] *= 0.9

    def compared() -> Comparison:
        return settled(Comparison.of(reference, edited, config, "Display P3 - Display", data_range=1.0))

    measured = benchmark(compared)
    assert measured.perceptual.shape == (height, width, 1)
    assert 0.0 < measured.measures[Metric.FLIP] < 1.0
