"""Supervises queue workers and sends render notices."""

import datetime
from functools import partial

from expression import Error

from rasm.records.faults import combined, Faults, Outcome
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.notices import Cancelled, Completed, Failed, Started
from rasm.render_jobs.queues.progress import Ending, Progress
from rasm.render_jobs.workers import supervision
from rasm.render_jobs.workers.commands import Program, RunCommand
from rasm.render_jobs.workers.power import awake, shutdown
from rasm.render_jobs.workers.supervision import Run, supervise
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.preferences import QueuePreferences
from rasm.render_sessions.queues.records import no_trailing

# --- [OPERATIONS] -----------------------------------------------------------------------


def supervised(dispatcher: Dispatcher, run: Run | Program, trailing: tuple[str, ...]) -> Outcome[int]:
    """Supervises local render processes, sleep held off while the preferences keep the machine awake, posting notices, or runs another program under its run key to its exit."""
    identity, host = dispatcher.identity, dispatcher.state.host

    def ran(local: Run, queue: RenderQueue, preferences: QueuePreferences) -> Outcome[Progress]:
        key = queue.stem

        def finished(progress: Progress) -> None:
            frames = queue.frame_count - len(progress.remaining(queue))
            match progress.ending:
                case Ending.CANCELLED:
                    identity.telemetry.faulted(dispatcher.posted(preferences.listener, Cancelled(frames=frames)))
                case Ending.SUCCEEDED:
                    identity.telemetry.faulted(dispatcher.posted(preferences.listener, Completed(frames=frames, elapsed=progress.elapsed)))
                case _:
                    pass

        def failed(faults: Faults) -> Outcome[Progress]:
            identity.telemetry.reported(dispatcher.posted)(preferences.listener, Failed(job=key, reason=" ".join(fault.message for fault in faults))).to_optional()
            return Error(faults)

        def started(progress: Progress) -> None:
            match progress.marks:
                case ():
                    identity.telemetry.reported(dispatcher.posted)(preferences.listener, Started(jobs=len(queue.jobs), frames=queue.frame_count)).to_optional()
                case _:
                    pass

        operation = partial(
            supervise,
            local,
            queue,
            host,
            datetime.timedelta(seconds=preferences.interval),
            started=started,
            finished=finished,
            power_off=supervision.PowerOff(delay=datetime.timedelta(minutes=1), perform=shutdown) if preferences.shutdown else None,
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
