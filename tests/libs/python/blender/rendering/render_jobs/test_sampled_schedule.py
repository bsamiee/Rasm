"""Interleaving sampled frames and whole movies."""

from functools import partial

from rasm.render_jobs.queues.inventory import Job, RenderQueue
from rasm.render_jobs.workers.supervision import LocalMachine

# --- [TESTS] ----------------------------------------------------------------------------


def test_sampled_schedule_uses_configured_frame_count_and_keeps_movie_together(make_job: partial[Job]) -> None:
    """Respect the sampling interval without splitting a movie across workers."""
    queue = RenderQueue(jobs=(make_job(), make_job(), make_job(whole_output=True), make_job(prerequisites=(0,))), blender="test", extension="test")
    target = LocalMachine(sample_frames=1)

    assert tuple(target.schedule(queue)) == ((0, 1), (1, 1), (2, 1), (2, 2), (2, 3), (0, 2), (0, 3), (3, 1), (1, 2), (1, 3), (3, 2), (3, 3))
