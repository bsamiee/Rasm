"""Benchmarks for `rasm_rendering` queue serialization/step planning and NREL SPA annual solar geometry."""

import msgspec
import numpy as np
import pytest
from rasm_rendering import RENDER_QUEUE_DECODER, SunPosition

from conftest import BenchmarkFixture
from fixtures.images import digest_array
from fixtures.lighting import annual_timestamps, STUDIO_SITE, synthetic_render_queue

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("job_count,frames_per_job", [pytest.param(10, 8, id="easy-10-jobs"), pytest.param(200, 24, id="hard-200-jobs")])
def test_bench_render_queue_encode_decode_and_steps(benchmark: BenchmarkFixture, job_count: int, frames_per_job: int) -> None:
    """Measures `RenderQueue` JSON round-trip (`RENDER_QUEUE_DECODER`) and dependency-ordered step enumeration."""
    queue = synthetic_render_queue(job_count, frames_per_job)

    def run() -> tuple[int, int]:
        encoded = msgspec.json.encode(queue)
        decoded = RENDER_QUEUE_DECODER.decode(encoded)
        return len(decoded.jobs), len(decoded.steps)

    jobs_out, steps_out = benchmark(run)
    assert jobs_out == job_count
    assert steps_out == job_count * frames_per_job


@pytest.mark.parametrize("hours", [pytest.param(24, id="easy-24h-day"), pytest.param(8760, id="hard-8760h-annual")])
def test_bench_solar_nrel_spa_positions(benchmark: BenchmarkFixture, hours: int) -> None:
    """Measures `SunPosition.at(site, timestamps).apparent()` across diurnal (24h) vs annual (8760h) solar sweeps."""
    timestamps = annual_timestamps(hours)

    def run() -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        pos = SunPosition.at(STUDIO_SITE, timestamps).apparent()
        return pos.azimuth, pos.elevation, pos.vectors

    azimuth, elevation, vectors = benchmark(run)
    assert azimuth.shape == (hours,)
    assert elevation.shape == (hours,)
    assert vectors.shape == (hours, 3)
    assert np.all(np.isfinite(vectors))
    np.testing.assert_allclose(np.linalg.norm(vectors, axis=-1), 1.0, atol=1e-10)
    assert len(digest_array(vectors)) == 16
