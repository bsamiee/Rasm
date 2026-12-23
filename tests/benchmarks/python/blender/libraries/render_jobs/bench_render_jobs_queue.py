"""A queue supervisor's status poll while render frames finish."""

import datetime
import hashlib
from pathlib import Path

from expression import Some
import msgspec
import pytest

from rasm.render_jobs.queues.inventory import FixedCamera, Frames, Job, RenderQueue
from rasm.render_jobs.queues.progress import Forecast, FrameTime, observed, Progress
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("shots,count", [(12, 48), (48, 120)], ids=("shots=12-frames=48", "shots=48-frames=120"))
def test_render_progress_poll(benchmark: BenchmarkFixture, tmp_path: Path, shots: int, count: int) -> None:
    """Read the progress file and forecast a mix of finished, active and queued shots."""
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
    marks = tuple(
        FrameTime(job=shot, frame=frame, elapsed=datetime.timedelta(seconds=samples[shot] + 45 * (index == 0))) for shot, done in enumerate(completed) for index, frame in enumerate(frames[:done])
    )
    path = tmp_path / "progress.json"
    path.write_bytes(msgspec.json.encode(Progress(queue=queue.key, marks=marks)))
    now = datetime.datetime(2026, 12, 1, 12, tzinfo=datetime.UTC)

    def poll() -> tuple[tuple[tuple[int, int], ...], Forecast]:
        ((progress, _),) = settled(observed(path)).to_list()
        (forecast,) = progress.forecast(queue, now).to_list()
        return progress.remaining(queue), forecast

    remaining, forecast = benchmark(poll)
    expected = tuple((shot, frame) for shot, done in enumerate(completed) for frame in frames[done:])
    left = datetime.timedelta(seconds=sum(samples[shot] for shot, _ in expected))
    assert remaining == expected
    assert forecast.left == left
    assert forecast.finish == Some(now + left)
    benchmark.extra_info.update(digest=digest_bytes(msgspec.json.encode(remaining)), **counted(poll, calls=4), **traced(poll))
