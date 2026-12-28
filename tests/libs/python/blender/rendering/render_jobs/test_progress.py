"""Frame receipts, resume and forecasting."""

from datetime import datetime, timedelta, UTC
from fractions import Fraction
from functools import partial
from pathlib import Path

from expression import NOTHING, Some
import msgspec

from rasm.records.faults import Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.render_jobs.queues.inventory import Frames, Job, RenderQueue
from rasm.render_jobs.queues.progress import Ending, Forecast, FrameTime, Liveness, observed, Progress, PROGRESS_DECODER
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_progress_resumed_preserves_unfinished_matching_queue_and_resets_otherwise() -> None:
    """Unfinished progress for the same queue resumes its marks and pending steps; succeeded or foreign queues start fresh."""
    key = content_hash(RenderQueue, "q1")
    other = content_hash(RenderQueue, "q2")
    now = datetime.now(UTC)
    marks = (FrameTime(job=0, frame=1, elapsed=timedelta(seconds=2)),)

    assert Progress.resumed(NOTHING, key) == Progress(queue=key)
    pending = ((0, 2),)
    incomplete = tuple(Progress(queue=key, marks=marks, ending=ending, pending=pending) for ending in (None, Ending.FAILED, Ending.CANCELLED))
    assert [Progress.resumed(Some((prior, now)), key) for prior in incomplete] == [Progress(queue=key, marks=marks, pending=pending)] * len(incomplete)
    succeeded = Progress(queue=key, marks=marks, ending=Ending.SUCCEEDED, pending=())
    assert Progress.resumed(Some((succeeded, now)), key) == Progress(queue=key)
    foreign = Progress(queue=other, marks=marks, ending=Ending.FAILED)
    assert Progress.resumed(Some((foreign, now)), key) == Progress(queue=key)


def test_progress_done_remaining_elapsed_and_phase_boundaries(make_job: partial[Job]) -> None:
    """Done ignores out-of-range marks, elapsed sums durations, and phase applies ending, ownership, and stale cutoff."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=1, end=4, step=1)),), blender="5.0", extension="0.1")
    marks = (
        FrameTime(job=0, frame=1, elapsed=timedelta(seconds=2)),
        FrameTime(job=0, frame=3, elapsed=timedelta(seconds=4)),
        FrameTime(job=9, frame=1, elapsed=timedelta(seconds=1)),
        FrameTime(job=0, frame=99, elapsed=timedelta(seconds=1)),
    )
    progress = Progress(queue=queue.key, marks=marks)
    assert progress.elapsed == timedelta(seconds=8)
    assert progress.remaining(queue) == ((0, 2), (0, 4))
    assert progress.done(queue) == Fraction(2, 4)

    now = datetime(2026, 6, 1, 12, 0, 0, tzinfo=UTC)
    stale = timedelta(seconds=30)
    assert progress.phase(now - timedelta(seconds=29), now, stale, owned=False) is Liveness.ACTIVE
    assert progress.phase(now - stale, now, stale, owned=False) is Liveness.STOPPED
    assert progress.phase(now - timedelta(hours=1), now, stale, owned=True) is Liveness.ACTIVE
    finished = msgspec.structs.replace(progress, ending=Ending.CANCELLED)
    assert finished.phase(now, now, stale, owned=True) is Ending.CANCELLED


def test_progress_forecast_drops_warmup_frame_scales_unmeasured_jobs_and_handles_overflow(make_job: partial[Job]) -> None:
    """Forecast drops the first warm-up frame once 2+ frames are measured, scales unmeasured jobs by weight, and handles overflow."""
    job0 = make_job(frames=Frames(start=1, end=4, step=1), pixels=(10, 10), samples=1)
    job1 = make_job(frames=Frames(start=1, end=2, step=1), pixels=(20, 20), samples=1)
    queue = RenderQueue(jobs=(job0, job1), blender="5.0", extension="0.1")
    now = datetime(2026, 6, 1, 12, 0, 0, tzinfo=UTC)

    assert Progress(queue=queue.key).forecast(queue, now) == NOTHING

    single_mark = Progress(queue=queue.key, marks=(FrameTime(job=0, frame=1, elapsed=timedelta(seconds=10)),))
    (single_forecast,) = single_mark.forecast(queue, now).to_list()
    assert single_forecast == Forecast(left=timedelta(seconds=3 * 10 + 2 * 40), finish=Some(now + timedelta(seconds=110)))

    warmed = Progress(
        queue=queue.key,
        marks=(FrameTime(job=0, frame=1, elapsed=timedelta(seconds=999)), FrameTime(job=0, frame=2, elapsed=timedelta(seconds=5)), FrameTime(job=0, frame=3, elapsed=timedelta(seconds=7))),
    )
    (warmed_forecast,) = warmed.forecast(queue, now).to_list()
    assert warmed_forecast == Forecast(left=timedelta(seconds=1 * 6 + 2 * 24), finish=Some(now + timedelta(seconds=54)))

    near_max = datetime(9999, 12, 31, 23, 59, 50, tzinfo=UTC)
    (clipped_finish,) = warmed.forecast(queue, near_max).to_list()
    assert clipped_finish == Forecast(left=timedelta(seconds=54), finish=NOTHING)

    huge_job = make_job(frames=Frames(start=1, end=2, step=1), pixels=(10**9, 10**9), samples=1)
    huge_queue = RenderQueue(jobs=(job0, huge_job), blender="5.0", extension="0.1")
    assert single_mark.forecast(huge_queue, now) == NOTHING


def test_observed_reads_absent_valid_and_corrupt_progress_files(tmp_path: Path) -> None:
    """`observed` returns NOTHING when absent, progress with UTC mtime when valid, and INVALID on corrupt JSON."""
    path = tmp_path / "run.progress.json"
    assert settled(observed(path)) == NOTHING
    progress = Progress(queue=content_hash(RenderQueue, "obs"))
    settled(RecordFile(path=path, decoder=PROGRESS_DECODER).written(progress))
    (loaded, mtime) = settled(observed(path)).to_list()[0]
    assert loaded == progress
    assert mtime.tzinfo is UTC
    path.write_text("{corrupt", encoding="utf-8")
    assert len(refused(observed(path), Reason.INVALID)) == 1
