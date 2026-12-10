"""Benchmarks for `rasm_imaging` exposure metering, histograms, waveforms, and studio `Lighting` estimation."""

from expression import Some
import numpy as np
import pytest
from rasm_imaging import Histogram, Lighting, Meter, Samples
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.images import digest_array, hdr_plate, ocio_config
from fixtures.lighting import studio_lighting_plate

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,strided",
    [pytest.param(256, 256, False, id="easy-256x256-contiguous"), pytest.param(1080, 1920, False, id="hard-1920x1080-contiguous"), pytest.param(540, 960, True, id="strided-960x540-roi")],
)
def test_bench_samples_meter_histogram_and_waveform(benchmark: BenchmarkFixture, height: int, width: int, *, strided: bool) -> None:
    """Measures `Samples.of`, `Meter.stops`, `Histogram.of`, and `Samples.waveform` across contiguous and strided RGBA plates."""
    config = ocio_config()
    plane = hdr_plate(height, width, channels=4, strided=strided)
    meter = Meter(low=10.0, high=90.0, center_weight=0.5)

    def run() -> tuple[float, int, np.ndarray]:
        samples = settled(Samples.of(config, plane))
        (stops,) = settled(meter.stops(config, plane)).to_list()
        hist = settled(Histogram.of(config, plane, clip=Some((0.0, 1.0))))
        waveform = samples.waveform((64, 128))
        return float(stops), int(hist.counts.sum()), waveform

    stops, count_sum, waveform = benchmark(run)
    assert np.isfinite(stops)
    assert count_sum > 0
    assert waveform.shape == (4, 128, 64)
    assert len(digest_array(waveform)) == 16


@pytest.mark.parametrize("height,width", [pytest.param(256, 256, id="easy-256x256"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_lighting_estimation(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures `Lighting().read` key/fill/rim direction, contrast, and palette clustering across SD and HD HDR plates."""
    config = ocio_config()
    plane = studio_lighting_plate(height, width)
    lighting = Lighting()

    (reading,) = benchmark(lambda: settled(lighting.read(config, plane)).to_list())
    assert reading.mean_luminance > 0.0
    assert reading.contrast > 0.0
    assert len(digest_array(np.asarray((*reading.key, *reading.fill, *reading.direction), dtype=np.float64))) == 16
