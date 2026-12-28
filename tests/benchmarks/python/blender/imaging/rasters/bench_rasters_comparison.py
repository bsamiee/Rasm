"""Before/after render review through the configured display view."""

from functools import partial

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.comparison import Comparison, Metric
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.color.viewing import DisplayView
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_compare_graded_render(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32]) -> None:
    """Measure an edited frame against an already displayed baseline, as in Render Review."""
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
    transform = PyOpenColorIO.DisplayViewTransform(src=ocio_config.getCanonicalName(REC709_SCENE), display=view.display, view=view.view)
    cpu = ocio_config.getProcessor(transform).getDefaultCPUProcessor()

    def displayed(plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
        alpha = plane[..., 3:]
        color = numpy.zeros_like(plane[..., :3])
        numpy.divide(plane[..., :3], alpha, out=color, where=alpha > 0)
        cpu.applyRGB(color)
        return color * alpha

    expected = numpy.abs(displayed(render_plate) - displayed(edited))
    numpy.testing.assert_allclose(result.difference, expected, atol=2e-5)
    assert result.measures[Metric.MEAN_ERROR] == pytest.approx(float(expected.mean(dtype=numpy.float64)), abs=2e-6)
    assert result.measures[Metric.RMS_ERROR] == pytest.approx(float(numpy.sqrt(numpy.square(expected, dtype=numpy.float64).mean())), abs=2e-6)
    assert result.perceptual[crop].mean() > 10 * result.perceptual[:, : width // 4].mean()
    assert 0 < result.measures[Metric.FLIP] < 1
    assert 0 < result.measures[Metric.SSIM] < 1
    benchmark.extra_info["digest"] = digest_array(result.perceptual)
