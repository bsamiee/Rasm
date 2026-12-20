"""Saved render queues decoded, frame steps expanded, and one progress poll decoded into its remaining renders and forecast."""

import datetime
from functools import partial
import hashlib

import msgspec
import numpy
import pytest

from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job, RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.queues.progress import Forecast, FrameTime, Progress, PROGRESS_DECODER
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, traced

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.fixture(params=((50, 8), (50, 24), (1000, 8)), ids=lambda workload: f"jobs={2 * workload[0]}-frames={workload[1]}")
def queue(request: pytest.FixtureRequest) -> RenderQueue:
    """Build paired source and temporal jobs over the selected frame range."""
    workload: tuple[int, int] = request.param
    pairs, count = workload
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
                samples=samples,
                pixels=(1920, 1080),
                frames=frames,
                camera=camera,
                output_root=f"/bench/out/shot_{index:04d}",
                outputs={},
                passes=("Combined",),
                prerequisites=prerequisites,
                raw_frames=raw_frames,
                raw_source=next(iter(prerequisites), None),
            )
            for producer in range(0, 2 * pairs, 2)
            for index, samples, raw_frames, prerequisites in ((producer, 64, numbers, ()), (producer + 1, 16, (), (producer,)))
        ),
        blender="5.4.0",
        extension="0.1.0",
    )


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
    marks = tuple(FrameTime(job=job, frame=frame, elapsed=datetime.timedelta(seconds=20 + job % 7 + 15 * (frame == queue.jobs[job].frames.start))) for job, frame in steps[:done])
    saved = msgspec.json.encode(Progress(queue=queue.key, marks=marks))
    now = datetime.datetime(2026, 12, 1, 12, tzinfo=datetime.UTC)

    def poll() -> tuple[tuple[tuple[int, int], ...], Forecast]:
        held = PROGRESS_DECODER.decode(saved)
        (forecast,) = held.forecast(queue, now).to_list()
        return held.remaining(queue), forecast

    remaining, forecast = benchmark(poll)
    assert remaining == steps[done:]
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray(remaining, dtype=numpy.int64)), "forecast_seconds": forecast.left.total_seconds(), **traced(poll), **counted(poll, calls=4)}
