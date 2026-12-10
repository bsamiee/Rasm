"""Benchmarks for `rasm_rendering` queue serialization/step planning and NREL SPA annual solar geometry."""

import datetime
import hashlib
import math

import msgspec
import numpy as np
import numpy.typing as npt
import pytest

from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm_rendering import FixedCamera, Frames, Job, RENDER_QUEUE_DECODER, RenderQueue, Site, SunPosition

# --- [CONSTANTS] ------------------------------------------------------------------------

_STUDIO_SITE = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _synthetic_render_queue(job_count: int, frames_per_job: int, /) -> RenderQueue:
    """Builds a deterministic multi-job `RenderQueue` with chained temporal prerequisites."""
    frame_numbers = tuple(range(1, frames_per_job + 1))
    jobs = tuple(
        Job(
            file=f"/bench/scenes/shot_{index:04d}.blend",
            digest=hashlib.sha256(f"shot-{index:04d}".encode()).digest(),
            scene="Scene",
            engine="CYCLES",
            samples=64 if index % 2 == 0 else 16,
            pixels=(1920, 1080),
            frames=Frames(start=1, end=frames_per_job, step=1),
            camera=FixedCamera(camera="MainCamera"),
            output_root=f"/bench/out/shot_{index:04d}",
            outputs={},
            passes=("Combined",),
            prerequisites=(index - 1,) if index % 2 else (),
            raw_frames=frame_numbers if index % 2 == 0 and index + 1 < job_count else (),
            raw_source=index - 1 if index % 2 else None,
        )
        for index in range(job_count)
    )
    return RenderQueue(jobs=jobs, blender="5.4.0", extension="0.1.0")


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("job_count,frames_per_job", [pytest.param(100, 8, id="easy-100-jobs"), pytest.param(2000, 24, id="hard-2000-jobs")])
def test_bench_render_queue_encode_decode_and_steps(benchmark: BenchmarkFixture, job_count: int, frames_per_job: int) -> None:
    """Measures `RenderQueue` JSON round-trip (`RENDER_QUEUE_DECODER`) and dependency-ordered step enumeration."""
    queue = _synthetic_render_queue(job_count, frames_per_job)

    def run() -> tuple[RenderQueue, tuple[tuple[int, int], ...]]:
        encoded = msgspec.json.encode(queue)
        decoded = RENDER_QUEUE_DECODER.decode(encoded)
        return decoded, decoded.steps

    decoded, steps = benchmark(run)
    assert decoded == queue
    assert len(decoded.jobs) == job_count
    assert steps == tuple((index, frame) for index in range(job_count) for frame in range(1, frames_per_job + 1))
    benchmark.extra_info["digest"] = digest_array(np.asarray(steps, dtype=np.int64))


@pytest.mark.parametrize("hours", [pytest.param(24, id="easy-24h-day"), pytest.param(8760, id="hard-8760h-annual")])
def test_bench_solar_nrel_spa_positions(benchmark: BenchmarkFixture, hours: int) -> None:
    """Measures `SunPosition.at(site, timestamps).apparent()` across diurnal (24h) vs annual (8760h) solar sweeps."""
    start = datetime.datetime(2026, 1, 1, 0, 0, tzinfo=datetime.UTC).timestamp()
    timestamps = start + 3600.0 * np.arange(hours, dtype=np.float64)

    def run() -> tuple[npt.NDArray[np.float64], npt.NDArray[np.float64], npt.NDArray[np.float64]]:
        pos = SunPosition.at(_STUDIO_SITE, timestamps).apparent()
        return pos.azimuth, pos.elevation, pos.vectors

    azimuth, elevation, vectors = benchmark(run)
    assert azimuth.shape == (hours,)
    assert elevation.shape == (hours,)
    assert vectors.shape == (hours, 3)
    assert np.all(np.isfinite(vectors))
    np.testing.assert_allclose(np.linalg.norm(vectors, axis=-1), 1.0, atol=1e-10)
    np.testing.assert_allclose(vectors[..., 2], np.sin(elevation), atol=1e-10)
    assert np.ptp(elevation) > 0.5
    benchmark.extra_info["digest"] = digest_array(vectors)
