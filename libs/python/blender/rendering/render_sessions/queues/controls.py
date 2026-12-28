"""Controls and inspects the current render queue."""

import datetime
from pathlib import Path

import bpy
from expression import Error, Ok

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty
from rasm.addons.commands.results import Done
from rasm.blend_files.storage.packing import Pack, packing
from rasm.datablocks.operators import called
from rasm.datablocks.rna.paths import rooted
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_jobs.queues.control import Request
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.notices import Test
from rasm.render_jobs.queues.progress import Ending, Liveness, Progress
from rasm.render_jobs.workers.supervision import Run
from rasm.render_outputs.paths.templates import OutputPath
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.preferences import QueuePreferences

# --- [OPERATIONS] -----------------------------------------------------------------------


def resume(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Renders the remaining frames of a stopped, failed, or canceled queue."""

    def resent(held: tuple[Run, RenderQueue, Progress, datetime.datetime, bool], preferences: QueuePreferences) -> Outcome[Done]:
        run, queue, progress, beat, active = held
        host = dispatcher.state.host
        phase = progress.phase(beat, datetime.datetime.now(datetime.UTC), preferences.stale, owned=active)
        resumable = Liveness.STOPPED, Ending.FAILED, Ending.CANCELLED
        return (
            run.started(queue, host).map(lambda log: Done(notes=(("INFO", log),)))
            if phase in resumable
            else Error(Fault.of(Reason.OUTSIDE, run.progress(queue, host).path, phase.name, member=", ".join(value.name for value in resumable)))
        )

    return combined(dispatcher.local_run(call.context), dispatcher.preference.read(call.identity)).bind(resent).bind(lambda done: dispatcher.watched().map(lambda _: done))


def stop(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Stops the queue, terminates any in-flight preparation subprocess, and cancels active renders."""
    state = dispatcher.state

    def requested() -> Outcome[Done]:
        return dispatcher.local_run(call.context).bind(lambda held: held[2].requested(Request.STOP).map(lambda _: Done(notes=(("INFO", f"Stop requested for {held[0].stem}"),))))

    match state.preparing:
        case arguments, _:

            def selected(manager: bpy.types.WindowManager) -> Outcome[Done]:
                if dispatcher.queued.struct(manager).plan != arguments.plan:
                    return requested()
                return state.cancel().bind(lambda stopped: stopped.map(lambda record: Ok(Done(notes=tuple(("INFO", message) for message in record.messages)))).default_with(requested))

            return rooted(bpy.types.WindowManager, call.context).bind(selected)
        case None:
            return requested()


def open_log(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Opens the render log of the last sent queue, else the folder holding the logs of the `prepare` command its plan ran."""

    def opened(_plan: str) -> Outcome[Done]:
        log = (
            dispatcher.state.observed
            .bind(lambda held: held.sent)
            .bind(lambda record: record.local(dispatcher.state.host))
            .map(lambda run: dispatcher.state.host.files.path(run.stem, RunFile.LOG))
            .default_value(call.identity.telemetry.logs)
        )
        return called(bpy.ops.wm.path_open, {"filepath": str(log)}).map(lambda _: Done())

    return (
        rooted(bpy.types.WindowManager, call.context)
        .bind(lambda manager: dispatcher.queued.struct(manager).dispatched.to_result_with(lambda: Fault.of(Reason.ABSENT, dispatcher.queued, member="plan")))
        .bind(opened)
    )


def cancel_shutdown(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Cancels the shutdown scheduled after the local queue."""
    return dispatcher.local_run(call.context).bind(lambda held: held[2].requested(Request.CANCEL_SHUTDOWN).map(lambda _: Done(notes=(("INFO", "Shutdown canceled"),))))


def pack(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Pack the saved blend file and its dependencies beside the render outputs."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()

    def started(path: OutputPath) -> Outcome[Done]:
        target = path.base / "packs" / f"{Path(bpy.data.filepath).stem}_{moment:%Y%m%d-%H%M%S}"

        def finished(packed: Outcome[Pack]) -> Outcome[None]:
            def recorded(held: Pack) -> Outcome[None]:
                call.identity.telemetry.logger.info("Asset pack written", blend=str(held.blend), files=held.transferred)
                return accumulated(Error((found,)) for found in held.skipped).map(lambda _: None)

            return packed.bind(recorded)

        return packing(target, finished).bind(call.identity.scheduler.queued).map(lambda _: Done(notes=(("INFO", f"Packing into {target}"),)))

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: dispatcher.routing.pathed.path(scene, moment.date())).bind(started)


def post_test_notice(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Posts a test notice to the listener topic."""
    return dispatcher.preference.read(call.identity).bind(lambda preferences: dispatcher.posted(preferences.listener, Test())).map(lambda _: Done(notes=(("INFO", "Notice posted"),)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
