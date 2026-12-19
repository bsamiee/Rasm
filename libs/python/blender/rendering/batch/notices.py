"""Queue notices posted to ntfy with optional client/transport injection for zero-socket tests."""

from contextlib import nullcontext
import datetime
from email.utils import parsedate_to_datetime
from typing import ClassVar, override

from expression import Error, Ok, option
from expression.extra.result import catch
import httpx2
import msgspec
from opentelemetry.instrumentation.httpx import HTTPX2ClientInstrumentor
from tenacity import retry_if_result, RetryCallState, Retrying, stop_after_attempt, stop_before_delay, wait_exponential_jitter

from rasm.records.faults import Fault, Outcome, Reason

from .queue import Forecast

# --- [TYPES] ----------------------------------------------------------------------------

type Notice = Started | Estimated | Completed | Cancelled | Failed | Test

# --- [MODELS] ---------------------------------------------------------------------------


class Endpoint(msgspec.Struct, frozen=True, kw_only=True):
    """ntfy server address, timeout for an attempt, and deadline for starting retries."""

    url: str
    timeout: datetime.timedelta = datetime.timedelta(seconds=10)
    deadline: datetime.timedelta = datetime.timedelta(minutes=1)

    def __post_init__(self) -> None:
        """Validates an HTTP or HTTPS URL with a host and positive durations."""
        match catch(httpx2.URL, exception=httpx2.InvalidURL)(self.url):
            case Error(error):
                raise ValueError(self.url) from error
            case Ok(address):
                match address.scheme in {"http", "https"} and bool(address.host), min(self.timeout, self.deadline) > datetime.timedelta():
                    case False, _:
                        raise ValueError(self.url)
                    case True, False:
                        raise ValueError(self.timeout, self.deadline)
                    case True, True:
                        pass


class Listener(msgspec.Struct, frozen=True, kw_only=True):
    """ntfy server and the topic devices subscribe to, no notices when the topic is absent."""

    server: Endpoint = Endpoint(url="https://ntfy.sh")
    topic: str | None = None


class Posted(msgspec.Struct, frozen=True, kw_only=True):
    """Notice case base holding the ntfy priority and tags a case leaves at their defaults, its message the case template over the case fields."""

    priority: ClassVar[int] = 3
    tags: ClassVar[tuple[str, ...]] = ()
    template: ClassVar[str]

    @property
    def message(self) -> str:
        """Case template filled with the case fields, durations in whole seconds."""
        return self.template.format_map({key: whole(value) if isinstance(value, datetime.timedelta) else value for key, value in msgspec.structs.asdict(self).items()})


class Started(Posted, frozen=True, kw_only=True):
    """Fresh run started."""

    tags = ("racehorse",)
    template = "{frames} frames in {jobs} jobs"
    jobs: int
    frames: int


class Estimated(Posted, frozen=True, kw_only=True):
    """First forecast over every job."""

    tags = ("hourglass",)
    forecast: Forecast

    @property
    @override
    def message(self) -> str:
        """Time left and the local finish clock time."""
        return f"{whole(self.forecast.left)} left{self.forecast.finish.map(lambda moment: f', done at {moment.astimezone():%H:%M}').default_value('')}"


class Completed(Posted, frozen=True, kw_only=True):
    """Run finished."""

    tags = ("white_check_mark",)
    template = "{frames} frames in {elapsed}"
    frames: int
    elapsed: datetime.timedelta


class Cancelled(Posted, frozen=True, kw_only=True):
    """Run stopped by user."""

    priority = 4
    tags = ("warning",)
    template = "Stopped after {frames} frames"
    frames: int


class Failed(Posted, frozen=True, kw_only=True):
    """Run ended by fault."""

    priority = 5
    tags = ("x",)
    template = "{job} · {reason}"
    job: str
    reason: str


class Test(Posted, frozen=True, kw_only=True):
    """Test post to listener."""

    template = "Render queue notifications configured"


class Publication(msgspec.Struct, frozen=True, kw_only=True):
    """Notice in ntfy JSON publish form."""

    topic: str
    title: str
    message: str
    priority: int
    tags: tuple[str, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def whole(span: datetime.timedelta) -> datetime.timedelta:
    """Truncates a duration down to whole seconds."""
    return span - span % datetime.timedelta(seconds=1)


def awaited(state: RetryCallState, /) -> float:
    """Returns the delay from Retry-After or the jittered exponential wait."""
    stated = option.of_optional(state.outcome).map(lambda outcome: outcome.result().headers.get("retry-after", "")).default_value("")
    return (
        float(stated)
        if stated.isdecimal()
        else catch(parsedate_to_datetime, exception=ValueError)(stated)
        .map(lambda moment: max((moment.replace(tzinfo=moment.tzinfo or datetime.UTC) - datetime.datetime.now(datetime.UTC)).total_seconds(), 0.0))
        .default_with(lambda _: wait_exponential_jitter()(state))
    )


def published(listener: Listener, notice: Notice, *, client: httpx2.Client | None = None, transport: httpx2.BaseTransport | None = None) -> Outcome[None]:
    """Posts a notice when the listener holds a topic and retries server replies of 429 or 503.

    Callers may inject a prebuilt `client` (not closed by `published`) or a custom `transport`
    (such as `httpx2.MockTransport`) for zero-socket delivery tests.

    Returns:
        `Ok(None)` when posted or when no topic is configured, else a `FAILED` fault.
    """
    match listener.topic:
        case None:
            return Ok(None)
        case topic:
            publication = Publication(topic=topic, title=f"Render {type(notice).__name__}", message=notice.message, priority=notice.priority, tags=notice.tags)
    payload = msgspec.structs.asdict(publication)
    server = listener.server
    attempted = Retrying(
        stop=stop_after_attempt(6) | stop_before_delay(server.deadline.total_seconds()),
        retry=retry_if_result(lambda response: response.status_code in {httpx2.codes.TOO_MANY_REQUESTS, httpx2.codes.SERVICE_UNAVAILABLE}),
        wait=awaited,
        retry_error_callback=lambda state: state.outcome and state.outcome.result(),
    )
    managed = nullcontext(client) if client is not None else httpx2.Client(base_url=server.url, timeout=server.timeout.total_seconds(), transport=transport)
    try:
        with managed as active:
            if client is None:
                HTTPX2ClientInstrumentor.instrument_client(active)
            target = "/" if str(active.base_url) else server.url
            attempted(active.post, target, json=payload).raise_for_status()
    except (httpx2.RequestError, httpx2.HTTPStatusError) as error:
        return Error(Fault.of(Reason.FAILED, str(error.request.url), error))
    return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cancelled", "Completed", "Endpoint", "Estimated", "Failed", "Listener", "Notice", "Started", "Test", "published"]
