"""Controls and inspects the current render queue."""

import datetime
from pathlib import Path

import bpy
from expression import Error, Ok
from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Finished
from rasm.blend_files.storage.packing import Pack, packing
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.render_jobs.queues.control import Request
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.notices import Test
from rasm.render_jobs.queues.progress import Ending, Liveness, Progress
from rasm.render_jobs.workers.supervision import Run
from rasm.render_outputs.paths.templates import OutputPath
from rasm.render_sessions.queues.dispatcher import Dispatcher

# --- [OPERATIONS] -----------------------------------------------------------------------


def resume(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Renders the remaining frames of a stopped, failed, or canceled queue."""

    def resent(held: tuple[Run, RenderQueue, Progress, datetime.datetime, bool]) -> Outcome[Finished]:
        run, queue, progress, _, active = held
        host = dispatcher.state.host
        phase = progress.phase(alive=active)
        resumable = Liveness.STOPPED, Ending.FAILED, Ending.CANCELLED
        return (
            run.started(queue, host).map(lambda log: Finished(reports=(("INFO", log),)))
            if phase in resumable
            else Error(Fault.of(Reason.OUTSIDE, run.progress(queue, host).path, phase.name, member=", ".join(value.name for value in resumable)))
        )

    return dispatcher.local_run(call.context).bind(resent).bind(lambda done: dispatcher.watched().map(lambda _: done))


def stop(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Stops the queue, terminates any in-flight preparation subprocess, and cancels active renders."""
    state = dispatcher.state

    def requested() -> Outcome[Finished]:
        return dispatcher.local_run(call.context).bind(lambda held: held[2].requested(Request.STOP).map(lambda _: Finished(reports=(("INFO", f"Stop requested for {held[0].stem}"),))))

    match state.preparing:
        case arguments, _:

            def selected(manager: bpy.types.WindowManager) -> Outcome[Finished]:
                if dispatcher.queued.struct(manager).plan != arguments.plan:
                    return requested()
                return state.cancel().bind(lambda stopped: stopped.map(lambda record: Ok(Finished(reports=tuple(("INFO", message) for message in record.messages)))).default_with(requested))

            return context_member(call.context, bpy.types.WindowManager).bind(selected)
        case None:
            return requested()


def open_log(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Opens the render log of the last sent queue, else the folder holding the logs of the `prepare` command its plan ran."""

    def opened(_plan: str) -> Outcome[Finished]:
        log = (
            dispatcher.state.observed
            .bind(lambda held: held.sent)
            .bind(lambda record: record.local(dispatcher.state.host))
            .map(lambda run: dispatcher.state.host.files.path(run.stem, RunFile.LOG))
            .default_value(call.addon.log.folder)
        )
        return call_operator(bpy.ops.wm.path_open, {"filepath": str(log)}).map(lambda _: Finished())

    return (
        context_member(call.context, bpy.types.WindowManager)
        .bind(lambda manager: dispatcher.queued.struct(manager).dispatched.to_result_with(lambda: Fault.of(Reason.ABSENT, dispatcher.queued, member="plan")))
        .bind(opened)
    )


def cancel_shutdown(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Cancels the shutdown scheduled after the local queue."""
    return dispatcher.local_run(call.context).bind(lambda held: held[2].requested(Request.CANCEL_SHUTDOWN).map(lambda _: Finished(reports=(("INFO", "Shutdown canceled"),))))


def pack(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Pack the saved blend file and its dependencies beside the render outputs."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()

    def started(path: OutputPath) -> Outcome[Finished]:
        target = path.base / "packs" / f"{Path(bpy.data.filepath).stem}_{moment:%Y%m%d-%H%M%S}"

        def finished(packed: Outcome[Pack]) -> Outcome[None]:
            def recorded(held: Pack) -> Outcome[None]:
                call.addon.log.logger.info("Asset pack written", blend=str(held.blend), files=held.transferred)
                return accumulated(Error((found,)) for found in held.skipped).map(lambda _: None)

            return packed.bind(recorded)

        return packing(target, finished).bind(call.addon.scheduler.run).map(lambda _: Finished(reports=(("INFO", f"Packing into {target}"),)))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: dispatcher.routing.pathed.path(scene, moment.date())).bind(started)


def post_test_notice(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Posts a test notice to the listener topic."""
    return dispatcher.preference.read(call.addon).bind(lambda preferences: dispatcher.posted(preferences.listener, Test())).map(lambda _: Finished(reports=(("INFO", "Notice posted"),)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
