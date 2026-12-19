"""Benchmarks of `rasm.rendering.batch.queue`: saved render queues decoded, frame steps expanded, and one progress poll decoded into its remaining renders and forecast."""

import datetime
from functools import partial
import hashlib

import msgspec
import numpy
import pytest

from rasm.rendering.batch.queue import FixedCamera, Forecast, Frames, FrameTime, Job, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderQueue
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, traced

# --- [CONSTANTS] ------------------------------------------------------------------------

_JOBS = (pytest.param((100, 8), id="jobs=100-frames=8"), pytest.param((100, 24), id="jobs=100-frames=24"), pytest.param((2000, 8), id="jobs=2000-frames=8"))
_NOW = datetime.datetime(2026, 12, 1, 12, tzinfo=datetime.UTC)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.fixture(params=_JOBS)
def queue(request: pytest.FixtureRequest) -> RenderQueue:
    """Build paired source and temporal jobs over the selected frame range."""
    jobs, count = request.param
    frames = Frames(start=1, end=count, step=1)
    camera = FixedCamera(camera="MainCamera")
    numbers = tuple(frames.numbers)
    return RenderQueue(
        jobs=tuple(
            Job(
                file=f"/bench/scenes/shot_{index:04d}.blend",
                digest=hashlib.sha256(f"shot-{index:04d}".encode()).digest(),
                scene="Scene",
                engine="CYCLES",
                samples=64 if index % 2 == 0 else 16,
                pixels=(1920, 1080),
                frames=frames,
                camera=camera,
                output_root=f"/bench/out/shot_{index:04d}",
                outputs={},
                passes=("Combined",),
                prerequisites=(index - 1,) if index % 2 else (),
                raw_frames=numbers if index % 2 == 0 and index + 1 < jobs else (),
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


def test_render_queue_decoded(benchmark: BenchmarkFixture, queue: RenderQueue) -> None:
    """Measures a saved queue decoded and validated, prerequisites sorted and raw sources checked."""
    run = partial(RENDER_QUEUE_DECODER.decode, msgspec.json.encode(queue))
    assert benchmark(run) == queue
    benchmark.extra_info |= {"digest": queue.stem, **traced(run), **counted(run, calls=4)}


def test_render_queue_steps(benchmark: BenchmarkFixture, queue: RenderQueue) -> None:
    """Measures the job and frame of every render expanded in job order."""

    def run() -> tuple[tuple[int, int], ...]:
        return queue.steps

    steps = benchmark(run)
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(steps, dtype=numpy.int64)), **counted(run, calls=4)}


def test_progress_forecast(benchmark: BenchmarkFixture, queue: RenderQueue) -> None:
    """Measures one poll for a partially rendered queue whose first frame in each job pays setup time."""
    steps = queue.steps
    done = len(steps) // 3
    progress = Progress(
        queue=queue.key, marks=tuple(FrameTime(job=job, frame=frame, elapsed=datetime.timedelta(seconds=20 + job % 7 + 15 * (frame == queue.jobs[job].frames.start))) for job, frame in steps[:done])
    )
    run = partial(_polled, msgspec.json.encode(progress), queue)
    remaining, forecast = benchmark(run)
    assert remaining == steps[done:]
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(remaining, dtype=numpy.int64)), "forecast_seconds": forecast.left.total_seconds(), **traced(run), **counted(run, calls=4)}
