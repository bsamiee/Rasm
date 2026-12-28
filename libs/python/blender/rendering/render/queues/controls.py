"""Controls and inspects the current render queue."""

import datetime
from pathlib import Path

import bpy
from expression import Error, Ok, option

from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Finished
from rasm.blend_files.packing import Pack, pack
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.render.paths.templates import OutputPath
from rasm.render.queues.queue import Dispatcher
from rasm.render_jobs.queues.files import QueueFile, Watched
from rasm.render_jobs.queues.notices import Test
from rasm.render_jobs.workers.targets import MachinePool, Submission

# --- [OPERATIONS] -----------------------------------------------------------------------


def resume(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Renders what is left of a queue on its machines, starting those that have left it."""

    def resumed(held: tuple[Submission, QueueFile, Watched]) -> Outcome[Finished]:
        sent, file, run = held
        if not run.progress.remaining(run.queue):
            return Error(Fault.of(Reason.ABSENT, file.path, member="frames left to render"))
        started = sent.target.resume(file, dispatcher.state.host) if isinstance(sent.target, MachinePool) else file.resume().map(lambda _: sent)
        return started.map(lambda submission: Finished(reports=(("INFO", submission.file), *(("WARNING", message) for message in submission.away))))

    return dispatcher.current(call.context).bind(resumed).bind(lambda done: dispatcher.watched().map(lambda _: done))


def stop(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Stops the queue on every machine that renders it, or its preparation while that runs."""
    state = dispatcher.state

    def requested() -> Outcome[Finished]:
        return dispatcher.current(call.context).bind(lambda held: held[1].stop().map(lambda _: Finished(reports=(("INFO", f"Stop requested for {held[1].key}"),))))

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
    """Opens this machine's log of the last sent queue, the folder with those of others where it renders none, or the logs of the `prepare` command its plan ran."""

    def opened(_plan: str) -> Outcome[Finished]:
        log = (
            dispatcher.state.observed
            .bind(lambda held: held.sent)
            .bind(lambda sent: option.of_optional(sent.queue))
            .map(lambda file: own if (own := file.log(dispatcher.state.host.machine)).is_file() else file.folder)
            .default_value(call.addon.log.folder)
        )
        return call_operator(bpy.ops.wm.path_open, {"filepath": str(log)}).map(lambda _: Finished())

    return (
        context_member(call.context, bpy.types.WindowManager)
        .bind(lambda manager: dispatcher.queued.struct(manager).dispatched.to_result_with(lambda: Fault.of(Reason.ABSENT, dispatcher.queued, member="plan")))
        .bind(opened)
    )


def cancel_shutdown(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Calls off the shutdown of the machines that would follow the queue."""
    return dispatcher.current(call.context).bind(lambda held: held[1].keep_on()).map(lambda _: Finished(reports=(("INFO", "Shutdown canceled"),)))


def pack_blend(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Packs the saved blend file and its dependencies beside the render outputs."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()

    def started(path: OutputPath) -> Outcome[Finished]:
        target = path.base / "packs" / f"{Path(bpy.data.filepath).stem}_{moment:%Y%m%d-%H%M%S}"

        def finished(packed: Outcome[Pack]) -> Outcome[None]:
            def recorded(held: Pack) -> Outcome[None]:
                call.addon.log.logger.info("Asset pack written", blend=str(held.blend), files=held.transferred)
                return accumulated(Error((found,)) for found in held.skipped).map(lambda _: None)

            return packed.bind(recorded)

        return pack(target).bind(lambda job: call.addon.scheduler.run(job.then(finished))).map(lambda _: Finished(reports=(("INFO", f"Packing into {target}"),)))

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: dispatcher.routing.pathed.path(scene, moment.date())).bind(started)


def post_test_notice(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Posts a test notice to the listener topic."""
    return dispatcher.preference.read(call.addon).bind(lambda preferences: dispatcher.posted(preferences.listener, Test())).map(lambda _: Finished(reports=(("INFO", "Notice posted"),)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
