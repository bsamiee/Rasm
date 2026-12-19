"""Benchmarks of `rasm.rendering.batch.queue`: saved render queues decoded, frame steps expanded, and one progress poll decoded into its remaining renders and forecast."""

from collections import Counter
from collections.abc import Callable
import datetime
from functools import partial
import hashlib
import math
from statistics import fmean

import msgspec
import numpy
import pytest

from rasm.rendering.batch.queue import FixedCamera, Forecast, Frames, FrameTime, Job, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, traced

# --- [CONSTANTS] ------------------------------------------------------------------------

_JOBS = (pytest.param(100, 8, id="jobs=100-frames=8"), pytest.param(100, 24, id="jobs=100-frames=24"), pytest.param(2000, 8, id="jobs=2000-frames=8"))
_NOW = datetime.datetime(2026, 12, 1, 12, tzinfo=datetime.UTC)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _queue(jobs: int, frames: int, /) -> RenderQueue:
    return RenderQueue(
        jobs=tuple(
            Job(
                file=f"/bench/scenes/shot_{index:04d}.blend",
                digest=hashlib.sha256(f"shot-{index:04d}".encode()).digest(),
                scene="Scene",
                engine="CYCLES",
                samples=64 if index % 2 == 0 else 16,
                pixels=(1920, 1080),
                frames=Frames(start=1, end=frames, step=1),
                camera=FixedCamera(camera="MainCamera"),
                output_root=f"/bench/out/shot_{index:04d}",
                outputs={},
                passes=("Combined",),
                prerequisites=(index - 1,) if index % 2 else (),
                raw_frames=tuple(range(1, frames + 1)) if index % 2 == 0 and index + 1 < jobs else (),
                raw_source=index - 1 if index % 2 else None,
            )
            for index in range(jobs)
        ),
        blender="5.4.0",
        extension="0.1.0",
    )


def _polled(saved: bytes, queue: RenderQueue, /) -> tuple[tuple[tuple[int, int], ...], Forecast]:
    progress = PROGRESS_DECODER.decode(saved)
    (forecast,) = progress.forecast(queue, _NOW).to_list()
    return progress.remaining(queue), forecast


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("jobs,frames", _JOBS)
def test_render_queue_decoded(benchmark: BenchmarkFixture, jobs: int, frames: int) -> None:
    """Measures a saved queue decoded and validated, prerequisites sorted and raw sources checked."""
    queue = _queue(jobs, frames)
    run: Callable[[], RenderQueue] = partial(RENDER_QUEUE_DECODER.decode, msgspec.json.encode(queue))
    assert benchmark(run) == queue
    benchmark.extra_info |= {"digest": queue.stem, **traced(run), **counted(run, calls=4)}


@pytest.mark.parametrize("jobs,frames", _JOBS)
def test_render_queue_steps(benchmark: BenchmarkFixture, jobs: int, frames: int) -> None:
    """Measures the job and frame of every render expanded in job order."""
    queue = _queue(jobs, frames)
    run: Callable[[], tuple[tuple[int, int], ...]] = lambda: queue.steps
    steps = benchmark(run)
    assert steps == tuple((index, frame) for index in range(jobs) for frame in range(1, frames + 1))
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(steps, dtype=numpy.int64)), **counted(run, calls=4)}


@pytest.mark.parametrize("jobs,frames", _JOBS)
def test_progress_forecast(benchmark: BenchmarkFixture, jobs: int, frames: int) -> None:
    """Measures one poll for a partially rendered queue whose first frame in each job pays setup time."""
    queue = _queue(jobs, frames)
    done = queue.steps[: len(queue.steps) // 3]
    first_frames = frozenset((index, job.frames.start) for index, job in enumerate(queue.jobs))
    progress = Progress(queue=queue.key, marks=tuple(FrameTime(job=job, frame=frame, elapsed=datetime.timedelta(seconds=20 + job % 7 + 15 * ((job, frame) in first_frames))) for job, frame in done))
    run: Callable[[], tuple[tuple[tuple[int, int], ...], Forecast]] = partial(_polled, msgspec.json.encode(progress), queue)
    remaining, forecast = benchmark(run)
    measured = Counter(job for job, _ in done)
    rates = {job: (20 + job % 7 + 15 * (count == 1)) / queue.jobs[job].weight for job, count in measured.items()}
    unmeasured, left = fmean(rates.values()), Counter(job for job, _ in remaining)
    seconds = math.fsum(left[part] * job.weight * rates.get(part, unmeasured) for part, job in enumerate(queue.jobs))
    assert remaining == queue.steps[len(done) :]
    assert abs(forecast.left - datetime.timedelta(seconds=seconds)) <= datetime.timedelta(microseconds=1)
    assert forecast.finish.to_list() == [_NOW + forecast.left]
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(remaining, dtype=numpy.int64)), **traced(run), **counted(run, calls=4)}
