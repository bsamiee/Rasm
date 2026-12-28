"""Takes part in render queues on this machine and sends their notices."""

import datetime
from functools import partial
from pathlib import Path

from expression import Error
from expression.collections import seq

from rasm.records.faults import Faults, Outcome, Reason
from rasm.records.files import Update
from rasm.render.queues.preferences import QueuePreferences
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.records import no_trailing
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.notices import due_notice, Failed, Notice
from rasm.render_jobs.queues.progress import Ending, Progress
from rasm.render_jobs.workers.commands import Program, RunCommand
from rasm.render_jobs.workers.power import awake, shutdown
from rasm.render_jobs.workers.supervision import PowerOff, Run, supervise

# --- [OPERATIONS] -----------------------------------------------------------------------


def supervised(dispatcher: Dispatcher, run: Run | Program, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders a saved queue on this machine, sleep held off while the preferences keep it awake, posting the notices its own work calls for, or runs another program to its exit."""
    addon, host = dispatcher.addon, dispatcher.state.host

    def rendered(run: Run, preferences: QueuePreferences) -> Outcome[int]:
        def posted(notice: Notice) -> None:
            addon.log.logging_faults(dispatcher.posted)(preferences.listener, notice).to_optional()

        def changed(queue: RenderQueue, update: Update[Progress]) -> None:
            seq.iter(posted)(due_notice(queue, update.before, update.after, datetime.datetime.now(datetime.UTC)).to_list())

        def refused(faults: Faults) -> Outcome[Progress]:
            if faults[0].reason is not Reason.LOCKED:
                posted(Failed(job=host.machine, reason=" ".join(fault.message for fault in faults)))
            return Error(faults)

        operation = partial(supervise, run, host, changed=changed, power_off=PowerOff(delay=datetime.timedelta(minutes=1), perform=shutdown) if preferences.shutdown else None)
        return (awake(operation) if preferences.awake else operation()).or_else_with(refused).map(lambda progress: int(progress.ending is Ending.FAILED))

    match run:
        case Program(log=log, argv=argv):
            return no_trailing(RunCommand.SUPERVISE, trailing).bind(lambda _: host.run(Path(log), argv)).map(lambda _: 0)
        case Run():
            return no_trailing(RunCommand.SUPERVISE, trailing).bind(lambda _: dispatcher.preference.read(addon)).bind(partial(rendered, run))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
