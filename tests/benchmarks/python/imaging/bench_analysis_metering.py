"""Benchmarks for `rasm_imaging` exposure metering, histograms, waveforms, and studio `Lighting` estimation."""

from expression import Some
import numpy as np
import numpy.typing as npt
import PyOpenColorIO
import pytest

from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture
from rasm_imaging import Histogram, Lighting, Meter, Samples

# --- [OPERATIONS] -----------------------------------------------------------------------


def _studio_lighting_plate(height: int, width: int, /) -> npt.NDArray[np.float32]:
    """Builds a synthetic studio lighting HDR plate with key highlight, fill gradient, and dark shadow pocket."""
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    key = np.exp(-(((x - 0.72) ** 2) / 0.03 + ((y - 0.28) ** 2) / 0.04)) * 2.4
    fill = 0.08 + 0.22 * (1.0 - x) + 0.10 * y
    rim = np.exp(-(((x - 0.18) ** 2) / 0.015 + ((y - 0.80) ** 2) / 0.02)) * 1.1
    r = (fill * 1.05 + key * 1.15 + rim * 0.85).astype(np.float32)
    g = (fill * 1.00 + key * 1.00 + rim * 0.95).astype(np.float32)
    b = (fill * 0.95 + key * 0.82 + rim * 1.25).astype(np.float32)
    return np.stack((r, g, b), axis=-1)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,strided",
    [pytest.param(256, 256, False, id="easy-256x256-contiguous"), pytest.param(1080, 1920, False, id="hard-1920x1080-contiguous"), pytest.param(540, 960, True, id="strided-960x540-roi")],
)
def test_bench_samples_meter_histogram_and_waveform(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, height: int, width: int, *, strided: bool) -> None:
    """Measures `Samples.of`, `Meter.stops`, `Histogram.of`, and `Samples.waveform` across contiguous and strided RGBA plates."""
    plane = synthetic_hdr_grid(height, width, channels=4, strided=strided, seed=42)
    meter = Meter(low=10.0, high=90.0, center_weight=0.5)

    def run() -> tuple[float, Histogram, npt.NDArray[np.float64]]:
        samples = settled(Samples.of(ocio_config, plane))
        (stops,) = settled(meter.stops(ocio_config, plane)).to_list()
        hist = settled(Histogram.of(ocio_config, plane, clip=Some((0.0, 1.0))))
        waveform = samples.waveform((64, 128))
        return float(stops), hist, waveform

    stops, histogram, waveform = benchmark(run)
    assert np.isfinite(stops)
    covered = int(np.count_nonzero(plane[..., 3] > 0.0))
    assert histogram.counts.sum() == covered
    np.testing.assert_array_equal(histogram.channels.sum(axis=1), np.full(3, covered))
    assert waveform.shape == (4, 128, 64)
    np.testing.assert_array_equal(waveform.sum(axis=(1, 2)), np.full(4, covered))
    benchmark.extra_info["digest"] = digest_array(waveform)


@pytest.mark.parametrize("height,width", [pytest.param(256, 256, id="easy-256x256"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_lighting_estimation(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, height: int, width: int) -> None:
    """Measures `Lighting().read` key/fill/rim direction, contrast, and palette clustering across SD and HD HDR plates."""
    plane = _studio_lighting_plate(height, width)
    lighting = Lighting()

    (reading,) = benchmark(lambda: settled(lighting.read(ocio_config, plane)).to_list())
    assert reading.mean_luminance > 0.0
    assert reading.contrast > 0.0
    assert np.all(np.isfinite(reading.key))
    assert np.all(np.isfinite(reading.fill))
    assert reading.key.mean() > reading.fill.mean() > reading.ambient.mean() > 0.0
    assert 0.0 < np.linalg.norm(reading.direction) <= 1.0
    benchmark.extra_info["digest"] = digest_array(np.asarray((*reading.key, *reading.fill, *reading.direction), dtype=np.float64))
