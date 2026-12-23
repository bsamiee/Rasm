"""Recovery of unfinished movie renders."""

from collections.abc import Callable
from datetime import timedelta
from functools import partial

import msgspec
import pytest

from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import Job, RenderQueue
from rasm.render_jobs.workers.commands import HostCommands
from rasm.render_jobs.workers.supervision import LocalMachine, Run, supervise
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.enable_socket
def test_whole_output_retry_restarts_movie_after_partial_receipt(make_job: partial[Job], frame_worker: Callable[[str], HostCommands]) -> None:
    """Retry the entire movie even if the previous worker acknowledged some frames."""
    queue = RenderQueue(jobs=(make_job(whole_output=True),), blender="test", extension="test")
    host = frame_worker("""
attempt = Path("attempt.json")
first = not attempt.exists()
attempt.write_bytes(msgspec.json.encode(render(1 if first else None)))
raise SystemExit(139 if first else 0)
""")
    run = Run(queue=str(host.files.path(queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=1))

    complete = settled(supervise(run, queue, host, timedelta(seconds=1)))

    assert msgspec.json.decode((host.files.folder / "attempt.json").read_bytes(), type=tuple[tuple[int, int], ...]) == queue.steps
    assert tuple((mark.job, mark.frame) for mark in complete.marks) == queue.steps
