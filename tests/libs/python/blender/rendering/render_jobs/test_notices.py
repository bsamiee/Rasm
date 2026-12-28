"""Queue notice fields, endpoint validation, and delivery through an ntfy listener."""

from collections.abc import Callable, Iterator, Sequence
from contextlib import ExitStack
from datetime import datetime, timedelta, UTC
from email.utils import format_datetime
from functools import partial
import re
import socket
from threading import Event, Thread

from expression import NOTHING, Ok, Some
import httpx2
from hypothesis import example, given, strategies
import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.render_jobs.queues.inventory import Job, RenderQueue, Task
from rasm.render_jobs.queues.notices import Cancelled, Completed, due_notice, Endpoint, Estimated, Failed, Listener, Notice, publish, Started, Test
from rasm.render_jobs.queues.progress import Ending, Forecast, Progress, Refusal, Rendered
from rasm.testing.hosting import Answer, Hosted, Received
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------

type Server = Callable[[Iterator[Answer]], tuple[str, Sequence[Received]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _status_fault(outcome: Outcome[None], /) -> int:
    fault, *extra = refused(outcome, Reason.FAILED, cause=httpx2.HTTPStatusError)
    assert not extra
    assert isinstance(fault.cause, httpx2.HTTPStatusError)
    return fault.cause.response.status_code


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def server(hosted: Hosted) -> Server:
    """Hosts the given replies in order, then replies with 200."""
    return lambda answers: hosted(lambda _: next(answers, Answer()))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [VALIDATION]


@pytest.mark.parametrize("url", ["", "ftp://ntfy.sh", "file:///tmp/ntfy", "ws://127.0.0.1:8080", "http://", "https:///topic", "http://[::1"])
def test_endpoint_refuses_non_http_or_hostless_urls(url: str) -> None:
    """Endpoint accepts only syntactically valid HTTP or HTTPS URLs with a non-empty host."""
    with pytest.raises(ValueError, match=f"^{re.escape(url)}$"):
        Endpoint(url=url)


@pytest.mark.parametrize(
    "timeout, deadline", [(timedelta(0), timedelta(seconds=10)), (timedelta(seconds=-1), timedelta(seconds=10)), (timedelta(seconds=10), timedelta(0)), (timedelta(seconds=10), timedelta(seconds=-1))]
)
def test_endpoint_refuses_nonpositive_durations(timeout: timedelta, deadline: timedelta) -> None:
    """Endpoint requires strictly positive timeout and retry deadline durations."""
    with pytest.raises(ValueError, match="timedelta"):
        Endpoint(url="https://ntfy.sh", timeout=timeout, deadline=deadline)


# --- [CAUSES]


def test_each_change_of_a_run_calls_for_one_notice_at_most(make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """The first machine, the first time measured on every job and the end are told, and nothing between."""
    queue = make_queue(jobs=(make_job(scene="Movie", whole_output=True), make_job(scene="Broken"), make_job(scene="Last")))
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


# --- [FORMATTING]


@pytest.mark.parametrize(
    "notice, title, message, priority, tags",
    [
        (Started(jobs=3, frames=48), "Render Started", "48 frames in 3 jobs", 3, ["racehorse"]),
        (Estimated(forecast=Forecast(left=timedelta(minutes=5, seconds=12, microseconds=900_000), finish=NOTHING)), "Render Estimated", "0:05:12 left", 3, ["hourglass"]),
        (Completed(frames=48, elapsed=timedelta(minutes=2, seconds=3, microseconds=400_000)), "Render Completed", "48 frames, 0:02:03 of rendering", 3, ["white_check_mark"]),
        (Cancelled(frames=19), "Render Cancelled", "Stopped after 19 frames", 4, ["warning"]),
        (Failed(job="Scene 7-31", reason="exit 139"), "Render Failed", "Scene 7-31 · exit 139", 5, ["x"]),
        (Test(), "Render Test", "Render queue notifications configured", 3, []),
    ],
)
def test_every_notice_variant_posts_its_ntfy_json_publish(hosted: Hosted, notice: Notice, title: str, message: str, priority: int, tags: list[str]) -> None:
    """Every notice variant posts one JSON object to `/` with its expected title, message, priority, and tags."""
    url, received = hosted(lambda _: Answer(headers={"content-type": "application/json"}, body=b'{"id":"a1","event":"message"}'))
    assert publish(Listener(server=Endpoint(url=url), topic="studio"), notice) == Ok(None)
    (request,) = received
    assert (request.method, request.path, request.headers["content-type"]) == ("POST", "/", "application/json")
    assert msgspec.json.decode(request.body, type=dict[str, str | int | list[str]]) == {"topic": "studio", "title": title, "message": message, "priority": priority, "tags": tags}


def test_estimated_notice_formats_local_finish_clock_time() -> None:
    """An Estimated notice with a finish instant appends its local HH:MM clock time."""
    finish = datetime(2026, 6, 15, 14, 37, 45, tzinfo=UTC)
    notice = Estimated(forecast=Forecast(left=timedelta(minutes=1, seconds=30, microseconds=500_000), finish=Some(finish)))
    assert notice.message == f"0:01:30 left, done at {finish.astimezone():%H:%M}"


@pytest.mark.parametrize("kind", [Completed, Estimated])
@given(elapsed=strategies.timedeltas(min_value=timedelta(), max_value=timedelta(days=3)))
@example(elapsed=timedelta(seconds=59, microseconds=999_999))
@example(elapsed=timedelta(days=1, microseconds=1))
def test_a_duration_is_stated_in_the_whole_seconds_already_passed(kind: type[Completed] | type[Estimated], elapsed: timedelta) -> None:
    """Elapsed and remaining time read as a whole-second duration at most the one held and less than a second under it."""
    message = Completed(frames=48, elapsed=elapsed).message if kind is Completed else Estimated(forecast=Forecast(left=elapsed, finish=NOTHING)).message
    stated = re.search(r"(?:(\d+) days?, )?(\d+):(\d{2}):(\d{2})(\.\d+)?", message)
    assert stated is not None, message
    days, hours, minutes, seconds, fraction = stated.groups()
    rendered = timedelta(days=int(days or 0), hours=int(hours), minutes=int(minutes), seconds=int(seconds))
    assert (fraction, rendered <= elapsed < rendered + timedelta(seconds=1)) == (None, True), message


# --- [DELIVERY]


def test_a_listener_without_a_topic_sends_no_request(hosted: Hosted) -> None:
    """A listener holding no topic succeeds and its server receives nothing."""
    url, received = hosted(lambda _: Answer())
    assert publish(Listener(server=Endpoint(url=url)), Test()) == Ok(None)
    assert received == []


@pytest.mark.parametrize(
    "status, header, deadline",
    [
        *((status, {"retry-after": "0"}, 5.0) for status in (400, 428, 430, 500, 502, 504)),
        *((status, {"retry-after": "5"}, 3.0) for status in (429, 503)),
        (503, {"retry-after": format_datetime(datetime(9999, 1, 1, tzinfo=UTC), usegmt=True)}, 5.0),
        *((503, header, 0.05) for header in ({}, {"retry-after": ""}, {"retry-after": "not-a-date"}, {"retry-after": "-1"}, {"retry-after": "0.5"})),
    ],
)
def test_refusals_without_a_permitted_retry_return_the_first_response(server: Server, status: int, header: dict[str, str], deadline: float) -> None:
    """Non-retryable status, a delay exceeding deadline, or invalid/missing Retry-After with too little time sends once."""
    url, received = server(iter([Answer(status=status, headers=header)]))
    assert _status_fault(publish(Listener(server=Endpoint(url=url, deadline=timedelta(seconds=deadline)), topic="studio"), Test())) == status
    assert len(received) == 1


@pytest.mark.parametrize("status, retry_after", [(429, "0"), (503, "0"), (503, "Sun, 06 Nov 1994 08:49:37 GMT"), (503, "Sunday, 06-Nov-94 08:49:37 GMT"), (503, "Sun Nov 6 08:49:37 1994")])
def test_busy_server_retries_immediately_with_identical_payload(server: Server, status: int, retry_after: str) -> None:
    """Zero Retry-After and a past date in each RFC 9110 format on a busy server retry the same request immediately."""
    url, received = server(iter([Answer(status=status, headers={"retry-after": retry_after})]))
    assert publish(Listener(server=Endpoint(url=url, deadline=timedelta(milliseconds=500)), topic="studio"), Test()) == Ok(None)
    first, second = received
    assert (first.method, first.path, first.body) == (second.method, second.path, second.body)


def test_a_server_that_stays_busy_receives_six_attempts(server: Server) -> None:
    """Persistent 503 responses exhaust all six attempts and return the final response as a fault."""
    headers = {"retry-after": "0"}
    url, received = server(iter([Answer(status=503, headers=headers)] * 5 + [Answer(status=429, headers=headers)]))
    assert _status_fault(publish(Listener(server=Endpoint(url=url), topic="studio"), Test())) == 429
    assert len(received) == 6


def test_a_notice_carries_the_current_trace(hosted: Hosted) -> None:
    """A notice posted inside a sampled span sends its trace ID and sampled flag in traceparent."""
    url, received = hosted(lambda _: Answer())
    with TracerProvider(shutdown_on_exit=False).get_tracer("suite").start_as_current_span("render") as span:
        settled(publish(Listener(server=Endpoint(url=url), topic="studio"), Test()))
    (request,) = received
    stated = re.fullmatch(rf"00-{span.get_span_context().trace_id:032x}-[0-9a-f]{{16}}-([0-9a-f]{{2}})", request.headers["traceparent"])
    assert stated
    assert int(stated[1], 16) & 1


@pytest.mark.enable_socket
def test_a_gated_stalled_server_produces_a_read_timeout_fault() -> None:
    """A peer accepting a connection and holding on an event gate triggers ReadTimeout and releases cleanly."""
    accepted = Event()
    release = Event()
    with socket.create_server(("127.0.0.1", 0)) as listener:
        port = listener.getsockname()[1]

        def stall() -> None:
            connection, _ = listener.accept()
            with connection:
                connection.recv(4096)
                accepted.set()
                release.wait()

        peer = Thread(target=stall)
        peer.start()
        with ExitStack() as cleanup:
            cleanup.callback(peer.join, timeout=5)
            cleanup.callback(release.set)
            outcome = publish(Listener(server=Endpoint(url=f"http://127.0.0.1:{port}", timeout=timedelta(milliseconds=50)), topic="studio"), Test())
            assert len(refused(outcome, Reason.FAILED, cause=httpx2.ReadTimeout)) == 1
            assert accepted.is_set()


def test_a_notice_publishes_via_injected_mock_transport_without_sockets() -> None:
    """Passing an injected `httpx2.MockTransport` delivers notices with zero network sockets."""
    seen: list[httpx2.Request] = []

    def handler(request: httpx2.Request) -> httpx2.Response:
        seen.append(request)
        return httpx2.Response(200, json={"id": "mock1", "event": "message"})

    transport = httpx2.MockTransport(handler)
    assert publish(Listener(server=Endpoint(url="https://ntfy.example"), topic="studio"), Test(), transport=transport) == Ok(None)
    (request,) = seen
    assert (request.method, request.url.path) == ("POST", "/")
    assert msgspec.json.decode(request.content, type=dict[str, str | int | list[str]])["topic"] == "studio"


@pytest.mark.enable_socket
def test_a_notice_to_a_closed_port_is_a_connect_fault() -> None:
    """A closed port produces a ConnectError fault."""
    with socket.socket() as unused:
        unused.bind(("127.0.0.1", 0))
        port = unused.getsockname()[1]
    outcome = publish(Listener(server=Endpoint(url=f"http://127.0.0.1:{port}", timeout=timedelta(seconds=1)), topic="studio"), Test())
    assert len(refused(outcome, Reason.FAILED, cause=httpx2.ConnectError)) == 1
