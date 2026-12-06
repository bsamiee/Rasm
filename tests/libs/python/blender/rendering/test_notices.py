"""Queue notice fields and delivery through an ntfy listener."""

from collections.abc import Callable, Iterator, Sequence
from datetime import datetime, timedelta, UTC
from email.utils import format_datetime
import re
import socket
from typing import Annotated

from expression import Error, NOTHING, Ok
import httpx2
from hypothesis import example, given, strategies
import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest

from rasm.records import Fault, Outcome
from rasm.rendering import Completed, Endpoint, Estimated, Failed, Forecast, Listener, published, Test
from rasm.testing import raised
from rasm.testing.hosting import Answer, Hosted, Received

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


def test_a_notice_is_one_ntfy_json_publish_on_the_root_url(hosted: Hosted) -> None:
    """A failure notice posts one JSON object of the ntfy form to the root URL under the topic, its message naming the job and reason it holds."""
    url, received = hosted(lambda _: Answer(headers={"content-type": "application/json"}, body=b'{"id":"a1","event":"message"}'))
    assert published(Listener(server=Endpoint(url=url), topic="studio"), Failed(job="Scene 7-31", reason="exit 139")) == Ok(None)
    (request,) = received
    publish = msgspec.json.decode(request.body, type=_Publish)
    assert (request.method, request.path, request.headers["content-type"]) == ("POST", "/", "application/json")
    assert publish == _Publish(topic="studio", title="Render Failed", message="Scene 7-31 · exit 139", priority=5, tags=("x",))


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


def test_a_listener_without_a_topic_sends_no_request(hosted: Hosted) -> None:
    """A listener holding no topic succeeds and its server receives nothing."""
    url, received = hosted(lambda _: Answer())
    assert published(Listener(server=Endpoint(url=url)), Test()) == Ok(None)
    assert received == []


def _refusal(outcome: Outcome[None], /) -> int:
    match outcome:
        case Error((Fault(cause=httpx2.HTTPStatusError(response=response)),)):
            return response.status_code
        case _:
            pytest.fail(f"no status refusal: {outcome}")


@pytest.mark.parametrize("status", [428, 430, 502, 504])
def test_a_refused_notice_is_one_fault_sent_once(server: Server, status: int) -> None:
    """Other HTTP errors return the response as a fault after one attempt."""
    url, received = server(iter([Answer(status=status, headers={"retry-after": "0"})]))
    assert _refusal(published(Listener(server=Endpoint(url=url), topic="studio"), Test())) == status
    assert len(received) == 1


@pytest.mark.parametrize("status", [429, 503])
def test_a_busy_server_retries_the_notice_after_its_retry_after_delay(server: Server, status: int) -> None:
    """The server's one-second delay applies before the same notice is posted again."""
    url, received = server(iter([Answer(status=status, headers={"retry-after": "1"})]))
    assert published(Listener(server=Endpoint(url=url), topic="studio"), Test()) == Ok(None)
    first, second = received
    assert (first.method, first.path, first.body) == (second.method, second.path, second.body)
    assert second.at - first.at >= timedelta(seconds=1)


@pytest.mark.parametrize("past", ["Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994"])
def test_a_retry_after_date_in_the_past_retries_the_notice_at_once(server: Server, past: str) -> None:
    """A past Retry-After in any HTTP-date form allows an immediate retry."""
    url, received = server(iter([Answer(status=503, headers={"retry-after": past})]))
    endpoint = Endpoint(url=url, deadline=timedelta(milliseconds=900))
    assert published(Listener(server=endpoint, topic="studio"), Test()) == Ok(None)
    assert len(received) == 2


def test_a_retry_after_date_in_the_future_defers_the_request(hosted: Hosted) -> None:
    """The second request arrives on or after the server's HTTP-date."""
    reopen = datetime.now(UTC).replace(microsecond=0) + timedelta(seconds=3)
    arrivals: list[datetime] = []

    def answering(_: Received) -> Answer:
        arrivals.append(datetime.now(UTC))
        return Answer(status=503, headers={"retry-after": format_datetime(reopen, usegmt=True)}) if len(arrivals) == 1 else Answer()

    url, received = hosted(answering)
    assert published(Listener(server=Endpoint(url=url), topic="studio"), Test()) == Ok(None)
    first, second = arrivals
    assert len(received) == 2
    assert first < reopen <= second


def test_a_server_that_stays_busy_receives_six_attempts(server: Server) -> None:
    """Persistent 503 responses exhaust all six attempts and return the final response as a fault."""
    headers = {"retry-after": "0"}
    url, received = server(iter([Answer(status=503, headers=headers)] * 5 + [Answer(status=429, headers=headers)]))
    assert _refusal(published(Listener(server=Endpoint(url=url), topic="studio"), Test())) == 429
    assert len(received) == 6


def test_a_retry_past_the_deadline_leaves_the_first_refusal(server: Server) -> None:
    """A server delay past the deadline leaves the first 503 as the outcome."""
    url, received = server(iter([Answer(status=503, headers={"retry-after": "5"})]))
    assert _refusal(published(Listener(server=Endpoint(url=url, deadline=timedelta(seconds=3)), topic="studio"), Test())) == 503
    assert len(received) == 1


def test_a_notice_carries_the_current_trace(hosted: Hosted) -> None:
    """A notice posted inside a sampled span sends its trace ID and sampled flag in traceparent."""
    url, received = hosted(lambda _: Answer())
    with TracerProvider(shutdown_on_exit=False).get_tracer("suite").start_as_current_span("render") as span:
        raised(published(Listener(server=Endpoint(url=url), topic="studio"), Test()))
    (request,) = received
    stated = re.fullmatch(rf"00-{span.get_span_context().trace_id:032x}-[0-9a-f]{{16}}-([0-9a-f]{{2}})", request.headers["traceparent"])
    assert stated
    assert int(stated[1], 16) & 1


def test_a_notice_answer_past_the_timeout_is_a_read_fault(hosted: Hosted) -> None:
    """A response arriving after the socket timeout produces a ReadTimeout fault."""
    url, received = hosted(lambda _: Answer(delay=timedelta(seconds=1)))
    outcome = published(Listener(server=Endpoint(url=url, timeout=timedelta(milliseconds=250)), topic="studio"), Test())
    with pytest.raises(httpx2.ReadTimeout):
        raised(outcome)
    assert len(received) == 1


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
