"""Status of a queue, which its panel reads again for every redraw while machines finish frames."""

import datetime
import hashlib
from pathlib import Path

import msgspec

from rasm.render_jobs.queues.files import QueueFiles
from rasm.render_jobs.queues.jobs import Frames, Job, JobCamera, RenderQueue, Task
from rasm.render_jobs.queues.progress import Progress, Rendered
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_render_progress_poll(benchmark: BenchmarkFixture, tmp_path: Path) -> None:
    """Read the queue and its run and forecast 48 shots of 120 frames, a third finished, a third begun and a third waiting."""
    shots, count, camera = 48, 120, JobCamera(camera="Camera")
    start, step = 1001, 2
    frames = Frames(start=start, end=start + (count - 1) * step, step=step)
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
                frames=frames,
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
            Rendered(frame=frame, tile=None, elapsed=datetime.timedelta(seconds=samples[shot] + 45 * (index == 0)), machine="render-01") for index, frame in enumerate(frames.numbers[:done])
        )
        for shot, done in enumerate(completed)
        if done
    }
    file = settled(QueueFiles(folder=tmp_path).record(queue))
    settled(file.progress.write(Progress(finished=finished)))
    now = datetime.datetime(2026, 12, 1, 12, tzinfo=datetime.UTC)

    def poll() -> tuple[tuple[Task, ...], datetime.datetime]:
        watched = settled(file.watch())
        (finish,) = watched.progress.forecast(watched.queue, now).to_list()
        return watched.progress.remaining(watched.queue), finish

    remaining, finish = benchmark(poll)
    expected = tuple(Task(job=queue.keys[shot], frame=frame) for shot, done in enumerate(completed) for frame in frames.numbers[done:])
    left = datetime.timedelta(seconds=sum((count - done) * cost for done, cost in zip(completed, samples, strict=True)))
    assert remaining == expected
    assert abs(finish - now - left) < datetime.timedelta(milliseconds=1)
    benchmark.extra_info.update(digest=digest_bytes(msgspec.json.encode(remaining)), **traced(poll))
