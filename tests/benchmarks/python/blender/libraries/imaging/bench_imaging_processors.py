"""Benchmarks of `rasm.imaging.color.processors`: plates formed for a display view, and captured working-space color converted to a canonical scene space through the interchange role with OCIO processor caches cold and warm."""

from collections.abc import Callable
from functools import partial

from expression import Option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import captured_scene_source, converted, converted_image, DisplayView, REC709_SCENE
from rasm.imaging.files.images import ImageFile
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [OPERATIONS] -----------------------------------------------------------------------


def _converted(config: PyOpenColorIO.Config, file: ImageFile, source: Option[PyOpenColorIO.Processor], /) -> ImageFile:
    return settled(converted_image(config, REC709_SCENE, file, source=source))


def _cleared(config: PyOpenColorIO.Config, /) -> None:
    PyOpenColorIO.ClearAllCaches()
    config.clearProcessorCache()


def _checked(config: PyOpenColorIO.Config, converted_file: ImageFile, plate: NDArray[numpy.float32], /) -> str:
    assert converted_file.colorspace == config.getCanonicalName(REC709_SCENE)
    numpy.testing.assert_allclose(
        converted_file.pixels, settled(converted(config, PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=REC709_SCENE), plate)), atol=1e-4, rtol=1e-5
    )
    return digest_array(converted_file.pixels)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_display_view_form(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32]) -> None:
    """Measures a plate formed for the config's default display and view through the viewing pipeline, matching OCIO's own display-view transform."""
    display = ocio_config.getDefaultDisplay()
    view = DisplayView(display=display, view=ocio_config.getDefaultView(display))
    run: Callable[[], NDArray[numpy.float32]] = lambda: settled(view.form(ocio_config, plate))
    formed = benchmark(run)
    expected = settled(converted(ocio_config, PyOpenColorIO.DisplayViewTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, display=view.display, view=view.view), plate))
    numpy.testing.assert_allclose(formed, expected, atol=1e-5)
    benchmark.extra_info |= {"digest": digest_array(formed), **counted(run, calls=4)}


def test_converted_image_cold(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32]) -> None:
    """Measures a conversion whose processor OCIO builds again, every processor and file cache cleared before each round."""
    file = ImageFile(pixels=plate, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    run: Callable[[], ImageFile] = partial(_converted, ocio_config, file, settled(captured_scene_source(ocio_config, file.colorspace)))
    benchmark.extra_info["digest"] = _checked(ocio_config, benchmark.pedantic(run, setup=partial(_cleared, ocio_config), rounds=30, warmup_rounds=1), plate)


def test_converted_image_warm(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32]) -> None:
    """Measures a conversion whose processor the config's cache already holds, the CPU pass alone."""
    file = ImageFile(pixels=plate, colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR)
    run: Callable[[], ImageFile] = partial(_converted, ocio_config, file, settled(captured_scene_source(ocio_config, file.colorspace)))
    benchmark.extra_info |= {"digest": _checked(ocio_config, benchmark(run), plate), **counted(run, calls=4)}
