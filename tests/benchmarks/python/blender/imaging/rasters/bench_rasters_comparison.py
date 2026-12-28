"""Difference a render review measures between a picture and the one before it."""

from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.analysis.comparison import Comparison
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.color.viewing import DisplayView
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_compare_graded_render(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Shows an edited frame through the display view and grades every pixel against the baseline already shown."""
    display = ocio_config.getDefaultDisplay()
    view = DisplayView(display=display, view=ocio_config.getDefaultView(display))
    (space,) = view.display_colorspace(ocio_config).or_else_with(lambda: view.colorspace(ocio_config)).to_list()
    baseline = settled(view.form(ocio_config, render_plate, REC709_SCENE))
    height, width = render_plate.shape[:2]
    crop = (slice(height // 4, 3 * height // 4), slice(width // 2, 3 * width // 4))
    edited = render_plate.copy()
    edited[crop][..., :3] *= numpy.array((1.25, 0.85, 0.75), dtype=numpy.float32)

    def compare() -> Comparison:
        return settled(view.form(ocio_config, edited, REC709_SCENE).bind(partial(Comparison.of, baseline, config=ocio_config, colorspace=space.getName(), data_range=1.0)))

    result = benchmark(compare)
    outside = numpy.ones((height, width), dtype=numpy.bool)
    outside[crop] = False
    assert not result.difference[outside].any()
    assert result.difference[crop].any(axis=-1).mean() > 0.9
    assert result.perceptual[crop].mean() > 10 * result.perceptual[:, : width // 4].mean()
    benchmark.extra_info["digest"] = digest_array(result.perceptual)
