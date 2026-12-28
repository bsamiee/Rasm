"""Supervises queue workers and sends render notices."""

import datetime
from functools import partial

from expression import Error, Option
from expression.collections import seq

from rasm.records.faults import combined, Faults, Outcome
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.notices import Failed, Notice, notice_of
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import Program, RunCommand
from rasm.render_jobs.workers.power import awake, shutdown
from rasm.render_jobs.workers.supervision import PowerOff, Run, supervise
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.preferences import QueuePreferences
from rasm.render_sessions.queues.records import no_trailing

# --- [OPERATIONS] -----------------------------------------------------------------------


def supervised(dispatcher: Dispatcher, run: Run | Program, trailing: tuple[str, ...]) -> Outcome[int]:
    """Supervises local render processes, sleep held off while the preferences keep the machine awake, posting notices, or runs another program under its run key to its exit."""
    identity, host = dispatcher.identity, dispatcher.state.host

    def ran(local: Run, queue: RenderQueue, preferences: QueuePreferences) -> Outcome[Progress]:
        def posted(notice: Notice) -> None:
            identity.telemetry.reported(dispatcher.posted)(preferences.listener, notice).to_optional()

        def changed(prior: Option[Progress], progress: Progress) -> None:
            seq.iter(posted)(notice_of(queue, prior, progress, datetime.datetime.now(datetime.UTC)).to_list())

        def failed(faults: Faults) -> Outcome[Progress]:
            posted(Failed(job=queue.stem, reason=" ".join(fault.message for fault in faults)))
            return Error(faults)

        operation = partial(
            supervise,
            local,
            queue,
            host,
            datetime.timedelta(seconds=preferences.interval),
            changed=changed,
            power_off=PowerOff(delay=datetime.timedelta(minutes=1), perform=shutdown) if preferences.shutdown else None,
        )
        return (awake(operation) if preferences.awake else operation()).or_else_with(failed)

    match run:
        case Program(key=key, argv=argv):
            return no_trailing(RunCommand.SUPERVISE, trailing).bind(lambda _: host.run(key, argv)).map(lambda _: 0)
        case Run() as local:
            return (
                no_trailing(RunCommand.SUPERVISE, trailing)
                .bind(lambda _: combined(local.inventory.read(), dispatcher.preference.read(identity)).outcome)
                .bind(lambda pair: ran(local, *pair))
                .map(lambda _: 0)
            )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
