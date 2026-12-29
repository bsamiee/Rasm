"""Queue notifications sent to ntfy."""

from contextlib import nullcontext
import datetime
from email.utils import parsedate_to_datetime
from itertools import chain
from typing import Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import httpx2
import msgspec
from opentelemetry.instrumentation.httpx import HTTPX2ClientInstrumentor
from tenacity import retry_if_result, RetryCallState, Retrying, stop_after_attempt, stop_before_delay, wait_exponential_jitter

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count
from rasm.render_jobs.queues.jobs import RenderQueue
from rasm.render_jobs.queues.progress import Progress, Status

# --- [TYPES] ----------------------------------------------------------------------------


class Notice(msgspec.Struct, frozen=True, kw_only=True):
    """Message, title, priority and tags posted together to any ntfy topic."""

    title: str
    message: str
    priority: int = 3
    tags: tuple[str, ...] = ()

    @classmethod
    def started(cls, *, jobs: int, frames: int) -> Self:
        """Announces a fresh run."""
        return cls(title="Render Started", message=f"{frames} frames in {jobs} jobs", tags=("racehorse",))

    @classmethod
    def estimated(cls, *, left: datetime.timedelta, finish: datetime.datetime) -> Self:
        """States the time remaining and forecast finish."""
        return cls(title="Render Estimated", message=f"{_whole(left)} left, done at {finish:%H:%M}", tags=("hourglass",))

    @classmethod
    def completed(cls, *, frames: int, elapsed: datetime.timedelta) -> Self:
        """Summarizes a successful run."""
        return cls(title="Render Completed", message=f"{frames} frames, {_whole(elapsed)} of rendering", tags=("white_check_mark",))

    @classmethod
    def cancelled(cls, *, frames: int) -> Self:
        """States how many frames finished before the stop."""
        return cls(title="Render Cancelled", message=f"Stopped after {frames} frames", priority=4, tags=("warning",))

    @classmethod
    def failed(cls, *, job: str, reason: str) -> Self:
        """Names what failed and why."""
        return cls(title="Render Failed", message=f"{job} · {reason}", priority=5, tags=("x",))

    @classmethod
    def test(cls) -> Self:
        """Confirms notification setup."""
        return cls(title="Render Test", message="Render queue notifications configured")

    @classmethod
    def due(cls, queue: RenderQueue, before: Progress, after: Progress, now: datetime.datetime, /) -> Option[Self]:
        """Announces the first task taken, the first forecast covering every job, or the end of a run."""
        match before.ending, after.ending:
            case _, None if any(after.machines.values()) and not any(before.machines.values()) and not after.finished:
                return Some(cls.started(jobs=len(queue.jobs), frames=sum(map(queue.frames, queue.tasks()))))
            case _, None if after.finished.keys() >= queue.keyed.keys() and queue.keyed.keys() - before.finished.keys():
                return after.forecast(queue, now).map(lambda finish: cls.estimated(left=finish - now, finish=finish.astimezone()))
            case None, Status.SUCCEEDED:
                return Some(cls.completed(frames=after.frames(queue), elapsed=after.elapsed))
            case None, Status.CANCELLED:
                return Some(cls.cancelled(frames=after.frames(queue)))
            case None, Status.FAILED:
                keys = dict.fromkeys(task.job for task in after.remaining(queue))
                reasons = dict.fromkeys(chain.from_iterable(after.job(queue, key).reasons for key in keys))
                return Some(cls.failed(job=", ".join(queue.keyed[key].title for key in keys), reason="; ".join(reasons)))
            case _:
                return NOTHING


class Listener(msgspec.Struct, frozen=True, kw_only=True):
    """ntfy server and topic with a timeout per attempt and a deadline for starting retries."""

    url: str = "https://ntfy.sh"
    topic: str | None = None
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

    def publish(self, notice: Notice, *, client: httpx2.Client | None = None, attempts: Count = 6) -> Outcome[None]:
        """Posts to a configured topic, retrying rate limits and temporary outages until the deadline or attempt limit."""
        if self.topic is None:
            return Ok(None)
        payload = {"topic": self.topic, **msgspec.structs.asdict(notice)}
        attempted = Retrying(
            stop=stop_after_attempt(attempts) | stop_before_delay(self.deadline),
            retry=retry_if_result(lambda response: response.status_code in {httpx2.codes.TOO_MANY_REQUESTS, httpx2.codes.SERVICE_UNAVAILABLE}),
            wait=_awaited,
            retry_error_callback=lambda state: state.outcome and state.outcome.result(),
        )
        managed = nullcontext(client) if client is not None else httpx2.Client(timeout=self.timeout.total_seconds())
        try:
            with managed as active:
                if client is None:
                    HTTPX2ClientInstrumentor.instrument_client(active)
                attempted(active.post, f"{self.url.rstrip('/')}/", json=payload).raise_for_status()
        except (httpx2.RequestError, httpx2.HTTPStatusError) as error:
            return Error(Fault.of(Reason.FAILED, str(error.request.url), error))
        return Ok(None)


# --- [OPERATIONS] -----------------------------------------------------------------------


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

__all__ = ["Listener", "Notice"]
