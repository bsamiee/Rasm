"""A watcher's status poll while the machines of a run finish frames."""

import datetime
import hashlib
from pathlib import Path

from expression import Some
import msgspec
import pytest

from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job, RenderQueue, Task
from rasm.render_jobs.queues.progress import Forecast, Progress, Rendered
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("shots,count", [(12, 48), (48, 120)], ids=("shots=12-frames=48", "shots=48-frames=120"))
def test_render_progress_poll(benchmark: BenchmarkFixture, tmp_path: Path, shots: int, count: int) -> None:
    """Read the queue and its run and forecast a mix of finished, active and queued shots."""
    camera = FixedCamera(camera="Camera")
    start, step = 1001, 2
    frames = tuple(range(start, start + count * step, step))
    samples = tuple(16 << (shot % 3) for shot in range(shots))
    queue = RenderQueue(
        jobs=tuple(
            Job(
                file=f"/show/scenes/shot_{index:04d}.blend",
                digest=hashlib.sha256(f"shot-{index:04d}".encode()).digest(),
                scene="Scene",
                engine="CYCLES",
                samples=samples[index],
                pixels=(1920, 1080),
                frames=Frames(start=start, end=frames[-1], step=step),
                camera=camera,
                output_root=f"/show/renders/shot_{index:04d}",
                outputs={},
                passes=("Combined",),
            )
            for index in range(shots)
        ),
        blender="5.4.0",
        extension="0.1.0",
    )
    completed = (count,) * (shots // 3) + (count // 2,) * (shots // 3) + (0,) * (shots // 3)
    finished = {
        queue.keys[shot]: tuple(
            Rendered(frame=frame, tile=None, elapsed=datetime.timedelta(seconds=samples[shot] + 45 * (index == 0)), machine="render-01") for index, frame in enumerate(frames[:done])
        )
        for shot, done in enumerate(completed)
        if done
    }
    file = settled(QueueFiles(folder=tmp_path).record(queue))
    settled(file.progress.write(Progress(finished=finished)))
    now = datetime.datetime(2026, 12, 1, 12, tzinfo=datetime.UTC)

    def poll() -> tuple[tuple[Task, ...], Forecast]:
        watched = settled(file.watch())
        (forecast,) = watched.progress.forecast(watched.queue, now).to_list()
        return watched.progress.remaining(watched.queue), forecast

    remaining, forecast = benchmark(poll)
    expected = tuple(Task(job=queue.keys[shot], frame=frame) for shot, done in enumerate(completed) for frame in frames[done:])
    left = datetime.timedelta(seconds=sum(samples[queue.keys.index(task.job)] for task in expected))
    assert remaining == expected
    assert abs(forecast.left - left) < datetime.timedelta(milliseconds=1)
    assert forecast.finish == Some(now + forecast.left)
    benchmark.extra_info.update(digest=digest_bytes(msgspec.json.encode(remaining)), **counted(poll, calls=4), **traced(poll))
