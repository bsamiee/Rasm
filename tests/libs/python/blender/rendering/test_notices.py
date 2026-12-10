"""Queue notice fields, endpoint validation, and delivery through an ntfy listener."""

from collections.abc import Callable, Iterator, Sequence
from datetime import datetime, timedelta, UTC
from email.utils import format_datetime
import re
import socket
from threading import Event, Thread
from typing import Annotated

from expression import Error, NOTHING, Ok, Some
import httpx2
from hypothesis import example, given, strategies
import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest

from rasm_records import Fault, Outcome, Reason
from rasm_rendering import Cancelled, Completed, Endpoint, Estimated, Failed, Forecast, Listener, Notice, published, Started, Test
from rasm_testing import raised
from rasm_testing.hosting import Answer, Hosted, Received

# --- [TYPES] ----------------------------------------------------------------------------

type Server = Callable[[Iterator[Answer]], tuple[str, Sequence[Received]]]

# --- [MODELS] ---------------------------------------------------------------------------


class _Publish(msgspec.Struct, frozen=True, kw_only=True):
    """JSON publish of the ntfy documentation's "Publish as JSON" table, priority 1 (min) to 5 (max)."""

    topic: str
    title: str
    message: str
    tags: tuple[str, ...]
    priority: Annotated[int, msgspec.Meta(ge=1, le=5)] = 3


# --- [OPERATIONS] -----------------------------------------------------------------------


def _status_fault(outcome: Outcome[None], /) -> int:
    match outcome:
        case Error((Fault(reason=Reason.FAILED, cause=httpx2.HTTPStatusError(response=response)),)):
            return response.status_code
        case _:
            pytest.fail(f"expected FAILED HTTPStatusError fault, got {outcome}", pytrace=False)


# --- [VALIDATION]


@pytest.mark.parametrize("url", ["", "ftp://ntfy.sh", "file:///tmp/ntfy", "ws://127.0.0.1:8080", "http://", "https:///topic", "http://[::1"])
def test_endpoint_refuses_non_http_or_hostless_urls(url: str) -> None:
    """Endpoint accepts only syntactically valid HTTP or HTTPS URLs with a non-empty host."""
    with pytest.raises(ValueError, match=f"^{re.escape(url)}$"):
        Endpoint(url=url)


@pytest.mark.parametrize(
    "timeout, deadline",
    [
        (timedelta(0), timedelta(seconds=10)),
        (timedelta(seconds=-1), timedelta(seconds=10)),
        (timedelta(seconds=10), timedelta(0)),
        (timedelta(seconds=10), timedelta(seconds=-1)),
    ],
)
def test_endpoint_refuses_nonpositive_durations(timeout: timedelta, deadline: timedelta) -> None:
    """Endpoint requires strictly positive timeout and retry deadline durations."""
    with pytest.raises(ValueError, match="timedelta"):
        Endpoint(url="https://ntfy.sh", timeout=timeout, deadline=deadline)


# --- [FORMATTING]


@pytest.mark.parametrize(
    "notice, expected",
    [
        (Started(jobs=3, frames=48), _Publish(topic="studio", title="Render Started", message="48 frames in 3 jobs", priority=3, tags=("racehorse",))),
        (
            Estimated(forecast=Forecast(left=timedelta(minutes=5, seconds=12, microseconds=900_000), finish=NOTHING)),
            _Publish(topic="studio", title="Render Estimated", message="0:05:12 left", priority=3, tags=("hourglass",)),
        ),
        (
            Completed(frames=48, elapsed=timedelta(minutes=2, seconds=3, microseconds=400_000)),
            _Publish(topic="studio", title="Render Completed", message="48 frames in 0:02:03", priority=3, tags=("white_check_mark",)),
        ),
        (Cancelled(frames=19), _Publish(topic="studio", title="Render Cancelled", message="Stopped after 19 frames", priority=4, tags=("warning",))),
        (Failed(job="Scene 7-31", reason="exit 139"), _Publish(topic="studio", title="Render Failed", message="Scene 7-31 · exit 139", priority=5, tags=("x",))),
        (Test(), _Publish(topic="studio", title="Render Test", message="Render queue notifications configured", priority=3, tags=())),
    ],
)
def test_every_notice_variant_posts_its_ntfy_json_publish(hosted: Hosted, notice: Notice, expected: _Publish) -> None:
    """Every notice variant posts one JSON object to `/` with its expected title, message, priority, and tags."""
    url, received = hosted(lambda _: Answer(headers={"content-type": "application/json"}, body=b'{"id":"a1","event":"message"}'))
    assert published(Listener(server=Endpoint(url=url), topic="studio"), notice) == Ok(None)
    (request,) = received
    assert (request.method, request.path, request.headers["content-type"]) == ("POST", "/", "application/json")
    assert msgspec.json.decode(request.body, type=_Publish) == expected


def test_estimated_notice_formats_local_finish_clock_time() -> None:
    """An Estimated notice with a finish instant appends its local HH:MM clock time."""
    finish = datetime(2026, 6, 15, 14, 37, 45, tzinfo=UTC)
    notice = Estimated(forecast=Forecast(left=timedelta(minutes=1, seconds=30, microseconds=500_000), finish=Some(finish)))
    assert notice.message == f"0:01:30 left, done at {finish.astimezone():%H:%M}"


@given(elapsed=strategies.timedeltas(min_value=timedelta(), max_value=timedelta(days=3)))
@example(elapsed=timedelta(seconds=59, microseconds=999_999))
@example(elapsed=timedelta(days=1, microseconds=1))
def test_a_duration_is_stated_in_the_whole_seconds_already_passed(elapsed: timedelta) -> None:
    """Elapsed and remaining time read as a whole-second duration at most the one held and less than a second under it."""
    for message in (Completed(frames=48, elapsed=elapsed).message, Estimated(forecast=Forecast(left=elapsed, finish=NOTHING)).message):
        stated = re.search(r"(?:(\d+) days?, )?(\d+):(\d{2}):(\d{2})(\.\d+)?", message)
        assert stated is not None, message
        days, hours, minutes, seconds, fraction = stated.groups()
        rendered = timedelta(days=int(days or 0), hours=int(hours), minutes=int(minutes), seconds=int(seconds))
        assert (fraction, rendered <= elapsed < rendered + timedelta(seconds=1)) == (None, True), message


# --- [DELIVERY_AND_RETRIES]


def test_a_listener_without_a_topic_sends_no_request(hosted: Hosted) -> None:
    """A listener holding no topic succeeds and its server receives nothing."""
    url, received = hosted(lambda _: Answer())
    assert published(Listener(server=Endpoint(url=url)), Test()) == Ok(None)
    assert received == []


@pytest.mark.parametrize("status", [400, 428, 430, 500, 502, 504])
def test_a_refused_notice_is_one_fault_sent_once(server: Server, status: int) -> None:
    """Non-retryable HTTP errors return the response as a fault after one attempt."""
    url, received = server(iter([Answer(status=status, headers={"retry-after": "0"})]))
    assert _status_fault(published(Listener(server=Endpoint(url=url), topic="studio"), Test())) == status
    assert len(received) == 1


@pytest.mark.parametrize("status", [429, 503])
def test_a_busy_server_retries_with_identical_payload(server: Server, status: int) -> None:
    """Zero-second Retry-After on 429 or 503 retries immediately with the exact same request."""
    url, received = server(iter([Answer(status=status, headers={"retry-after": "0"})]))
    assert published(Listener(server=Endpoint(url=url, deadline=timedelta(milliseconds=500)), topic="studio"), Test()) == Ok(None)
    first, second = received
    assert (first.method, first.path, first.body) == (second.method, second.path, second.body)


@pytest.mark.parametrize("status", [429, 503])
def test_numeric_retry_after_past_deadline_aborts_without_sleeping(server: Server, status: int) -> None:
    """A numeric Retry-After exceeding the deadline stops retries before sleeping and returns the first refusal."""
    url, received = server(iter([Answer(status=status, headers={"retry-after": "5"})]))
    assert _status_fault(published(Listener(server=Endpoint(url=url, deadline=timedelta(seconds=3)), topic="studio"), Test())) == status
    assert len(received) == 1


@pytest.mark.parametrize("past", ["Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994"])
def test_a_retry_after_date_in_the_past_retries_at_once(server: Server, past: str) -> None:
    """A past Retry-After in any RFC 9110 HTTP-date format parses as zero wait and retries immediately."""
    url, received = server(iter([Answer(status=503, headers={"retry-after": past})]))
    endpoint = Endpoint(url=url, deadline=timedelta(milliseconds=500))
    assert published(Listener(server=endpoint, topic="studio"), Test()) == Ok(None)
    assert len(received) == 2


def test_future_retry_after_date_past_deadline_aborts_without_sleeping(server: Server) -> None:
    """A future HTTP-date Retry-After exceeding the deadline aborts after one attempt rather than falling back to short jitter."""
    future = format_datetime(datetime.now(UTC) + timedelta(seconds=60), usegmt=True)
    url, received = server(iter([Answer(status=503, headers={"retry-after": future})]))
    assert _status_fault(published(Listener(server=Endpoint(url=url, deadline=timedelta(seconds=5)), topic="studio"), Test())) == 503
    assert len(received) == 1


@pytest.mark.parametrize("header", [{}, {"retry-after": ""}, {"retry-after": "not-a-date"}, {"retry-after": "-1"}, {"retry-after": "0.5"}])
def test_malformed_or_absent_retry_after_falls_back_to_exponential_wait(server: Server, header: dict[str, str]) -> None:
    """Missing or non-RFC Retry-After headers fall back to >= 1s exponential jitter, exceeding a 50ms deadline immediately."""
    url, received = server(iter([Answer(status=503, headers=header)]))
    assert _status_fault(published(Listener(server=Endpoint(url=url, deadline=timedelta(milliseconds=50)), topic="studio"), Test())) == 503
    assert len(received) == 1


def test_a_server_that_stays_busy_receives_six_attempts(server: Server) -> None:
    """Persistent 503 responses exhaust all six attempts and return the final response as a fault."""
    headers = {"retry-after": "0"}
    url, received = server(iter([Answer(status=503, headers=headers)] * 5 + [Answer(status=429, headers=headers)]))
    assert _status_fault(published(Listener(server=Endpoint(url=url), topic="studio"), Test())) == 429
    assert len(received) == 6


def test_a_notice_carries_the_current_trace(hosted: Hosted) -> None:
    """A notice posted inside a sampled span sends its trace ID and sampled flag in traceparent."""
    url, received = hosted(lambda _: Answer())
    with TracerProvider(shutdown_on_exit=False).get_tracer("suite").start_as_current_span("render") as span:
        raised(published(Listener(server=Endpoint(url=url), topic="studio"), Test()))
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
        try:
            outcome = published(Listener(server=Endpoint(url=f"http://127.0.0.1:{port}", timeout=timedelta(milliseconds=50)), topic="studio"), Test())
            with pytest.raises(httpx2.ReadTimeout):
                raised(outcome)
            assert accepted.is_set()
        finally:
            release.set()
            peer.join(timeout=5)


@pytest.mark.enable_socket
def test_a_notice_to_a_closed_port_is_a_connect_fault() -> None:
    """A closed port produces a ConnectError fault."""
    with socket.socket() as unused:
        unused.bind(("127.0.0.1", 0))
        port = unused.getsockname()[1]
    outcome = published(Listener(server=Endpoint(url=f"http://127.0.0.1:{port}", timeout=timedelta(seconds=1)), topic="studio"), Test())
    with pytest.raises(httpx2.ConnectError):
        raised(outcome)


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def server(hosted: Hosted) -> Server:
    """Hosts the given replies in order, then replies with 200."""
    return lambda answers: hosted(lambda _: next(answers, Answer()))
