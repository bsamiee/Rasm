"""What a run tells the people who wait for it, and its delivery through an ntfy server."""

from collections.abc import Callable
from datetime import datetime, timedelta, UTC
from email.utils import format_datetime
from threading import Event

from expression import Ok
import httpx2
import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.queues.inventory import RenderQueue, Task
from rasm.render_jobs.queues.notices import Cancelled, Completed, due_notice, Endpoint, Estimated, Failed, Listener, Notice, publish, Started, Test
from rasm.render_jobs.queues.progress import Ending, Progress, Refusal, Rendered
from rasm.testing.hosting import Answer, Hosted, Received
from rasm.testing.outcomes import refused

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CAUSES]


def test_each_change_of_a_run_calls_for_one_notice_at_most(make_queue: Callable[..., RenderQueue]) -> None:
    """The first machine, the first time measured on every job and the end are told, and nothing between."""
    queue = make_queue({"scene": "Movie", "whole_output": True}, {"scene": "Broken"}, {"scene": "Last"})
    now = datetime(2026, 6, 1, tzinfo=UTC)
    movie, broken, *_, last = queue.tasks(1)

    def change(before: Progress, *tasks: Task, machine: str = "A", refusals: tuple[Refusal, ...] = ()) -> tuple[Progress, Notice | None]:
        rendered = {task: Rendered(frame=task.frame, tile=None, elapsed=timedelta(seconds=2), machine=machine) for task in tasks}
        after = before.advanced(queue, machine, rendered=rendered, refusals=refusals, room=1, lead_frames=1)
        return after, due_notice(queue, before, after, now).to_optional()

    run, started = change(Progress())
    assert started == Started(jobs=3, frames=9)
    run, joined = change(run, machine="B")
    run, first = change(run, movie)
    run, second = change(run, broken, machine="B")
    assert (joined, first, second) == (None, None, None)
    run, measured = change(run, *(task for task in queue.tasks() if task.job == last.job))
    assert isinstance(measured, Estimated)
    refusals = tuple(Refusal(job=broken.job, machine=name, reason="no camera") for name in "AB")
    ended, failed = change(change(run, refusals=refusals[:1])[0], machine="B", refusals=refusals[1:])
    assert (ended.ending, failed) == (Ending.FAILED, Failed(job="Broken 1-3", reason="A: no camera; B: no camera"))
    assert change(ended)[1] is None
    assert change(run.stopped().left("B"))[1] == Cancelled(frames=7)
    assert change(ended.resumed(), *ended.remaining(queue))[1] == Completed(frames=9, elapsed=timedelta(seconds=14))


# --- [DELIVERY]


@pytest.mark.parametrize("url, timeout", [("ftp://ntfy.sh", 10), ("http://", 10), ("http://[::1", 10), ("https://ntfy.sh", 0)])
def test_an_endpoint_nobody_can_post_to_is_refused(url: str, timeout: int) -> None:
    """Another scheme, no host, a broken host and no time to answer each name what was given."""
    with pytest.raises(ValueError, match=r"^\w+://|timedelta\(0\)"):
        Endpoint(url=url, timeout=timedelta(seconds=timeout))


@pytest.mark.parametrize("status, retry_after", [(429, "0"), (503, "Sun Nov 6 08:49:37 1994")])
def test_a_busy_server_gets_the_same_message_again_in_the_trace_of_the_run(hosted: Hosted, status: int, retry_after: str) -> None:
    """Ntfy reads one JSON object at its root, and RFC 9110 lets a server state seconds or a date without a zone."""
    answers = iter((Answer(status=status, headers={"retry-after": retry_after}),))
    url, received = hosted(lambda _: next(answers, Answer()))
    server, notice = Endpoint(url=url, deadline=timedelta(seconds=0.9)), Completed(frames=48, elapsed=timedelta(minutes=2, seconds=3, microseconds=400_000))
    with TracerProvider(shutdown_on_exit=False).get_tracer("suite").start_as_current_span("render") as span:
        assert publish(Listener(server=server), notice) == Ok(None)
        assert publish(Listener(server=server, topic="studio"), notice) == Ok(None)
    first, again = received
    assert first == msgspec.structs.replace(again, headers=first.headers)
    assert (first.method, first.path, first.headers["content-type"]) == ("POST", "/", "application/json")
    message = {"topic": "studio", "title": "Render Completed", "message": "48 frames, 0:02:03 of rendering", "priority": 3, "tags": ["white_check_mark"]}
    assert msgspec.json.decode(first.body) == message
    assert {request.headers["traceparent"].split("-")[1] for request in received} == {f"{span.get_span_context().trace_id:032x}"}


@pytest.mark.parametrize(
    "status, retry_after, deadline",
    [(500, "0", 5.0), (429, "5", 3.0), (503, format_datetime(datetime(9999, 1, 1, tzinfo=UTC), usegmt=True), 5.0), (503, "soon", 0.9)],
    ids=["not busy", "seconds", "date", "nothing to read"],
)
def test_a_refusal_that_waiting_cannot_change_in_time_comes_back_at_once(hosted: Hosted, status: int, retry_after: str, deadline: float) -> None:
    """Only a busy server is asked again, and only where the moment it states, or a second where it states none, lies before the deadline."""
    url, received = hosted(lambda _: Answer(status=status, headers={"retry-after": retry_after}))
    (fault,) = refused(publish(Listener(server=Endpoint(url=url, deadline=timedelta(seconds=deadline)), topic="studio"), Test()), Reason.FAILED, cause=httpx2.HTTPStatusError)
    assert isinstance(fault.cause, httpx2.HTTPStatusError)
    assert (fault.cause.response.status_code, len(received)) == (status, 1)


def test_a_server_that_never_answers_is_a_fault(hosted: Hosted) -> None:
    """A machine that tells of its run waits no longer than the timeout."""
    release = Event()

    def held(_: Received) -> Answer:
        release.wait()
        return Answer()

    url, received = hosted(held)
    try:
        refused(publish(Listener(server=Endpoint(url=url, timeout=timedelta(seconds=0.5)), topic="studio"), Test()), Reason.FAILED, cause=httpx2.ReadTimeout)
        assert len(received) == 1
    finally:
        release.set()
