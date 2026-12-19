"""Benchmarks of `rasm.imaging.color.processors`: plates formed for a display view, and captured working-space color converted to a canonical scene space through the interchange role with OCIO processor caches cold and warm."""

from copy import deepcopy

import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.imaging.color.processors import captured_scene_source, converted, converted_image, DisplayView, REC709_SCENE
from rasm.imaging.files.images import ImageFile
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_display_view_form(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32], display_view: DisplayView) -> None:
    """Measures a plate formed for the config's default display and view through the viewing pipeline, matching OCIO's own display-view transform."""
    formed = settled(benchmark(display_view.form, ocio_config, plate))
    expected = settled(converted(ocio_config, PyOpenColorIO.DisplayViewTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, display=display_view.display, view=display_view.view), plate))
    numpy.testing.assert_allclose(formed, expected, atol=1e-5)
    benchmark.extra_info["digest"] = digest_array(formed)


@pytest.mark.parametrize("warm", [pytest.param(False, id="processor=cold"), pytest.param(True, id="processor=warm")])
def test_converted_image(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32], *, warm: bool) -> None:
    """Convert the same captured source with a populated or fresh destination processor cache."""
    config = deepcopy(ocio_config)
    file = ImageFile(pixels=plate, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    source = settled(captured_scene_source(config, file.colorspace))

    def convert() -> ImageFile:
        return settled(converted_image(config, REC709_SCENE, file, source=source))

    match warm:
        case True:
            convert()
            output = benchmark(convert)
            benchmark.extra_info.update(counted(convert, calls=4))
        case False:
            output = benchmark.pedantic(convert, setup=config.clearProcessorCache, rounds=30, warmup_rounds=1)
    assert output.colorspace == config.getCanonicalName(REC709_SCENE)
    benchmark.extra_info["digest"] = digest_array(output.pixels)
