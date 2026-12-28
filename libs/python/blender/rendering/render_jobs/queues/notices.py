"""Queue notifications sent to ntfy."""

from contextlib import nullcontext
import datetime
from email.utils import parsedate_to_datetime
from typing import ClassVar, override

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import httpx2
import msgspec
from opentelemetry.instrumentation.httpx import HTTPX2ClientInstrumentor
from tenacity import retry_if_result, RetryCallState, Retrying, stop_after_attempt, stop_before_delay, wait_exponential_jitter

from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.progress import Ending, Forecast, Progress

# --- [TYPES] ----------------------------------------------------------------------------


class Endpoint(msgspec.Struct, frozen=True, kw_only=True):
    """ntfy server address, timeout for an attempt, and deadline for starting retries."""

    url: str
    timeout: datetime.timedelta = datetime.timedelta(seconds=10)
    deadline: datetime.timedelta = datetime.timedelta(minutes=1)

    def __post_init__(self) -> None:
        """Validates an HTTP or HTTPS URL with a host and positive durations."""
        try:
            address = httpx2.URL(self.url)
        except httpx2.InvalidURL as error:
            raise ValueError(self.url) from error
        if address.scheme not in {"http", "https"} or not address.host:
            raise ValueError(self.url)
        if min(self.timeout, self.deadline) <= datetime.timedelta():
            raise ValueError(self.timeout, self.deadline)


class Listener(msgspec.Struct, frozen=True, kw_only=True):
    """ntfy server and the topic devices subscribe to, no notices when the topic is absent."""

    server: Endpoint = Endpoint(url="https://ntfy.sh")
    topic: str | None = None


class _Posted(msgspec.Struct, frozen=True, kw_only=True):
    """Notice case base holding the ntfy priority and tags a case leaves at their defaults, its message the case template over the case fields."""

    priority: ClassVar[int] = 3
    tags: ClassVar[tuple[str, ...]] = ()
    template: ClassVar[str]

    @property
    def message(self) -> str:
        """Case template filled with the case fields, durations in whole seconds."""
        return self.template.format_map({key: _whole(value) if isinstance(value, datetime.timedelta) else value for key, value in msgspec.structs.asdict(self).items()})


class Started(_Posted, frozen=True, kw_only=True):
    """Fresh run started."""

    tags = ("racehorse",)
    template = "{frames} frames in {jobs} jobs"
    jobs: int
    frames: int


class Estimated(_Posted, frozen=True, kw_only=True):
    """First forecast over every job."""

    tags = ("hourglass",)
    forecast: Forecast

    @property
    @override
    def message(self) -> str:
        """Time left and the local finish clock time."""
        return f"{_whole(self.forecast.left)} left{self.forecast.finish.map(lambda moment: f', done at {moment.astimezone():%H:%M}').default_value('')}"


class Completed(_Posted, frozen=True, kw_only=True):
    """Run finished."""

    tags = ("white_check_mark",)
    template = "{frames} frames, {elapsed} of rendering"
    frames: int
    elapsed: datetime.timedelta


class Cancelled(_Posted, frozen=True, kw_only=True):
    """Run stopped by user."""

    priority = 4
    tags = ("warning",)
    template = "Stopped after {frames} frames"
    frames: int


class Failed(_Posted, frozen=True, kw_only=True):
    """Run ended by fault."""

    priority = 5
    tags = ("x",)
    template = "{job} · {reason}"
    job: str
    reason: str


class Test(_Posted, frozen=True, kw_only=True):
    """Test post to listener."""

    template = "Render queue notifications configured"


type Notice = Started | Estimated | Completed | Cancelled | Failed | Test

# --- [OPERATIONS] -----------------------------------------------------------------------


def due_notice(queue: RenderQueue, before: Progress, after: Progress, now: datetime.datetime, /) -> Option[Notice]:
    """Returns the notice a change of a run calls for: its first machine, the first forecast over every job, or its end."""

    def measured(progress: Progress) -> bool:
        return progress.finished.keys() >= queue.keyed.keys()

    match after.ending:
        case None if after.machines and not before.machines and not after.finished:
            return Some(Started(jobs=len(queue.jobs), frames=sum(map(queue.frames, queue.tasks()))))
        case None if measured(after) and not measured(before):
            return after.forecast(queue, now).map(lambda forecast: Estimated(forecast=forecast))
        case Ending.SUCCEEDED if before.ending is None:
            return Some(Completed(frames=after.frames(queue), elapsed=after.elapsed))
        case Ending.CANCELLED if before.ending is None:
            return Some(Cancelled(frames=after.frames(queue)))
        case Ending.FAILED if before.ending is None:
            jobs = dict.fromkeys(queue.keyed[task.job].title for task in after.remaining(queue))
            return Some(Failed(job=", ".join(jobs), reason="; ".join(dict.fromkeys(f"{refusal.machine}: {refusal.reason}" for refusal in after.refusals))))
        case _:
            return NOTHING


def publish(listener: Listener, notice: Notice, *, client: httpx2.Client | None = None, transport: httpx2.BaseTransport | None = None) -> Outcome[None]:
    """Posts to a configured topic, retrying rate limits and temporary outages until the deadline."""
    match listener.topic:
        case None:
            return Ok(None)
        case topic:
            payload = {"topic": topic, "title": f"Render {type(notice).__name__}", "message": notice.message, "priority": notice.priority, "tags": notice.tags}
    server = listener.server
    attempted = Retrying(
        stop=stop_after_attempt(6) | stop_before_delay(server.deadline.total_seconds()),
        retry=retry_if_result(lambda response: response.status_code in {httpx2.codes.TOO_MANY_REQUESTS, httpx2.codes.SERVICE_UNAVAILABLE}),
        wait=_awaited,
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


def _awaited(state: RetryCallState, /) -> float:
    """Returns the delay from Retry-After or the jittered exponential wait."""
    stated = option.of_optional(state.outcome).map(lambda outcome: outcome.result().headers.get("retry-after", "").strip()).default_value("")
    return (
        float(stated)
        if stated.isdecimal()
        else catch(parsedate_to_datetime, exception=ValueError)(stated)
        .map(lambda moment: max((moment.replace(tzinfo=moment.tzinfo or datetime.UTC) - datetime.datetime.now(datetime.UTC)).total_seconds(), 0.0))
        .default_with(lambda _: wait_exponential_jitter()(state))
    )


def _whole(span: datetime.timedelta) -> datetime.timedelta:
    """Truncates a duration down to whole seconds."""
    return span - span % datetime.timedelta(seconds=1)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cancelled", "Completed", "Endpoint", "Estimated", "Failed", "Listener", "Notice", "Started", "Test", "due_notice", "publish"]
