"""Commands of the render queue: send a plan, resume, stop and inspect a run, and take part in one from this machine."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
import datetime
from functools import cached_property, partial
from itertools import groupby
from pathlib import Path
from types import MappingProxyType
from typing import ClassVar, Final, TYPE_CHECKING

import bpy
from expression import Error, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator, with_service
from rasm.addons.operators.results import Finished
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.registration.registries import CliCommand
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.preferences import Preference
from rasm.blend_files.packing import Pack, pack
from rasm.blend_files.paths import external_files
from rasm.blend_files.session import save_blend
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.files import RecordFile, Update
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render.capture.results import RENDERS
from rasm.render.execution.preflight import file_audit, Preflight, preflight, templated
from rasm.render.execution.render import NATIVE_RENDERER, Renderer
from rasm.render.files.controls import FileOutputs
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.queues.jobs import prepared
from rasm.render.queues.plans import Dispatch, JobScope, Plan, PLAN_DECODER, ranged, scene_of, usual_frames
from rasm.render.queues.preferences import QueuePreferences, SentPlan
from rasm.render.queues.progress import no_trailing, Observed, PlanFile, PrepareArguments, QUEUES, RunCommand
from rasm.render.queues.queue import Dispatcher
from rasm.render.queues.temporal import FollowUp
from rasm.render.queues.worker import commanded, RenderFrames, worked
from rasm.render.resolution.controls import FrameSize
from rasm.render.sets.controls import RenderSet
from rasm.render.view_layers.selection import layer_of
from rasm.render_jobs.queues.files import QueueFile, Watched
from rasm.render_jobs.queues.jobs import RenderQueue
from rasm.render_jobs.queues.notices import due_notice, Failed, Notice, Test
from rasm.render_jobs.queues.progress import Progress, Status
from rasm.render_jobs.workers.supervision import PowerOff, Run, supervise
from rasm.render_jobs.workers.targets import JobFile, MachinePool, Renderon, Submission, Target

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ICONS: Final[Mapping[Status, "rna_enums.IconItems"]] = MappingProxyType({Status.SUCCEEDED: "CHECKMARK", Status.FAILED: "ERROR", Status.RENDERING: "RENDER_ANIMATION", Status.WAITING: "TIME"})

# --- [TYPES] ----------------------------------------------------------------------------


class QueueRun[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render queue of an extension: the commands that send and follow one, a panel with its progress, and preferences for its machines.

    Attributes:
        sets: Scenes and layers a queue can render together.
        render: Renderer of each frame.
        temporal: Second delivery of each job, made from its frames and those beside them.
        planning: Changes a plan before the dialog counts its frames and before it is sent.
        preparing: Takes the place of `planning` for the plan that is sent, for work too slow to do while a dialog opens.
    """

    sets: RenderSet[C]
    render: Renderer = NATIVE_RENDERER
    temporal: FollowUp | None = None
    planning: Callable[[Addon, Plan], Outcome[Plan]] | None = None
    preparing: Callable[[Addon, Plan], Outcome[Plan]] | None = None
    sent: ClassVar[Attachment[SentPlan]] = Attachment(key="queue", form=SentPlan, owner=bpy.types.WindowManager, text=True)
    key: ClassVar[Identifier] = "render_queue"

    # --- [COMMANDS]

    @cached_property
    def send(self) -> Operator[Dispatch]:
        """Command that plans and sends a queue, its dialog counting what the choices render."""

        def summary(call: Call[Dispatch]) -> Outcome[str]:
            def counts(scope: JobScope) -> Outcome[tuple[int, int]]:
                return scene_of(scope.scene).map(lambda scene: (len(numbers := (scope.frames or ranged(scene)).numbers), len(set(scope.raw_frames).difference(numbers))))

            def described(preferences: QueuePreferences, frames: tuple[tuple[int, int], ...]) -> str:
                delivery = sum(count for count, _ in frames)
                extra = sum(count for _, count in frames)
                rendered = f"{delivery} stills" if delivery == len(frames) else f"{len(frames)} jobs, {delivery} frames"
                return "\n".join((type(preferences.target).__name__, rendered, *((f"{extra} additional temporal source renders",) if extra else ())))

            def planned(dispatcher: Dispatcher) -> Outcome[tuple[tuple[int, int], ...]]:
                plan = dispatcher.planned(call.context, call.properties, datetime.datetime.now(datetime.UTC), sending=False)
                return plan.bind(lambda held: accumulated(map(counts, held.scopes)))

            return self.bound(call.addon).bind(lambda dispatcher: combined(dispatcher.preference.read(call.addon), planned(dispatcher)).map(described))

        return Operator.of(
            Dispatch,
            icon="RENDER_ANIMATION",
            condition=Preflight.condition,
            options=frozenset(),
            invoke=Popup[Dispatch].dialog(message=summary, fields=("scope", "frames", "tile")),
            seed=lambda _properties, _event, _addon: option.of_optional(bpy.context.scene).map(lambda scene: {"frames": usual_frames(scene).name}).default_value({}),
        )(with_service(self.bound, dispatch))

    def _command(self, step: "Callable[[Dispatcher, Call], Outcome[Finished]]", icon: "rna_enums.IconItems") -> Operator:
        return Operator.of(icon=icon, options=frozenset())(with_service(self.bound, step))

    @cached_property
    def resume(self) -> Operator:
        """Command that renders what is left of the last queue."""
        return self._command(resume, "PLAY")

    @cached_property
    def stop(self) -> Operator:
        """Command that stops the last queue on every machine."""
        return self._command(stop, "CANCEL")

    @cached_property
    def open_log(self) -> Operator:
        """Command that opens the log of the last queue."""
        return self._command(open_log, "TEXT")

    @cached_property
    def keep_on(self) -> Operator:
        """Command that calls off the shutdown after a queue."""
        return self._command(cancel_shutdown, "QUIT")

    @cached_property
    def pack(self) -> Operator:
        """Command that packs the file with all it reads beside the outputs."""
        return self._command(pack_blend, "PACKAGE")

    @cached_property
    def test_notice(self) -> Operator:
        """Command that posts a test notice."""
        return self._command(post_test_notice, "INFO")

    # --- [BINDING]

    def bound(self, addon: Addon) -> Outcome[Dispatcher]:
        """Binds dispatcher to identity stores, render sets, routing, render, planning, and queue preference."""
        return combined(self.sets.bound(addon), FileOutputs.bound(addon), QueueRun.sent.bound(addon)).map(
            lambda sets, routing, run: Dispatcher(addon, QUEUES[addon], sets, routing, run, self.render, self.planning, self.preparing, self.preference, self.temporal)
        )

    @staticmethod
    def runs(addon: Addon, /) -> tuple[Watched, ...]:
        """Returns the last queue sent from the open file as its machines left it, none before one of them has written something."""
        return tuple(run for held in QUEUES[addon].observed.to_list() for run in held.run.to_list())

    @staticmethod
    def icon(addon: Addon, scene: bpy.types.Scene, /) -> "Option[rna_enums.IconItems]":
        """Returns the icon of what the last queue did with a scene."""
        states = (run.progress.job(run.queue, key) for run in QueueRun.runs(addon) for key, job in run.queue.keyed.items() if job.scene == scene.name)
        return option.of_optional(next(states, None)).map(lambda state: ICONS[state.status])

    @staticmethod
    def output_status(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
        """States the format, depth and file name a queued render writes."""
        for scene in context_member(context, bpy.types.Scene).to_option().to_list():
            settings = scene.render.image_settings
            template = ScenePaths.attachment.read(addon, scene).map(lambda held: held.template).default_value("")
            named = bpy.types.UILayout.enum_item_name(settings, "file_format", settings.file_format)
            yield " · ".join(filter(None, (named, f"{settings.color_depth}-bit", template)))

    def submit(self, addon: Addon, plan: Plan, /) -> Outcome[None]:
        """Sends a plan a script built, as the dialog sends its own."""
        return self.bound(addon).bind(lambda dispatcher: submit_plan(dispatcher, plan)).map(lambda _: None)

    @staticmethod
    def cli(dispatcher: Dispatcher) -> tuple[CliCommand[PrepareArguments], CliCommand[Run], CliCommand[tuple[str, ...]], CliCommand[RenderFrames]]:
        """Returns `prepare`, `supervise`, `work`, and `render` command rows."""
        return (
            CliCommand(key=RunCommand.PREPARE, decoder=msgspec.json.Decoder(PrepareArguments), run=partial(prepared, dispatcher)),
            CliCommand(key=RunCommand.SUPERVISE, decoder=msgspec.json.Decoder(Run), run=partial(supervised, dispatcher)),
            CliCommand.native(RunCommand.WORK, partial(worked, dispatcher)),
            CliCommand(key=RunCommand.RENDER, decoder=msgspec.json.Decoder(RenderFrames), run=partial(commanded, dispatcher)),
        )

    # --- [SECTIONS]

    def draw_progress(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        """Draws the last queue from the extension's cached observation alone: a bar with its text and the share of its work done, why a job failed, and the button that renders what is left."""

        def rendered(run: Watched, stale: datetime.timedelta) -> tuple[str, float]:
            queue, progress, machines = run.queue, run.progress, run.machines(stale)
            title = next((queue.keyed[task.job].title for task in progress.remaining(queue)), None)
            finish = progress.forecast(queue, datetime.datetime.now(datetime.UTC)).map(lambda moment: f"finishing {moment.astimezone():%H:%M}").to_list()
            on = (f"{len(machines)} machines",) if len(machines) > 1 else ()
            return " · ".join((*option.of_optional(title).to_list(), label(run.status(stale)), *on, *(finish if machines else ()))), progress.done(queue)

        def issued(sent: Submission) -> tuple[str, float]:
            exported = (isinstance(sent.target, JobFile) and sent.target.command is None) or (isinstance(sent.target, Renderon) and sent.target.executable is None)
            status = bpy.app.translations.pgettext_iface("Exported") if exported else bpy.app.translations.pgettext_iface("Submitted")
            return " · ".join((label(type(sent.target).__name__), status, sent.file)), 0.0

        def work(held: Observed, stale: datetime.timedelta) -> tuple[str, float]:
            match held.sent, held.refused:
                case Some(sent), _:
                    return (
                        held.run
                        .filter(lambda run: bool(run.progress.machines or run.progress.finished or isinstance(sent.target, MachinePool)))
                        .map(partial(rendered, stale=stale))
                        .default_with(partial(issued, sent))
                    )
                case _, (message, *_):
                    return message, 0.0
                case _:
                    return bpy.app.translations.pgettext_iface("Preparing"), 0.0

        runs = (
            addon.log
            .to_option(self.preference.read(addon))
            .map(lambda preferences: tuple(work(held, preferences.settings.machine_timeout) for held in QUEUES[addon].observed.to_list()))
            .default_value(())
        )
        for text, done in runs:
            layout.progress(text=text, translate=False, factor=done)
        for run in self.runs(addon):
            for key, job in run.queue.keyed.items():
                state = run.progress.job(run.queue, key)
                if state.status is Status.FAILED:
                    layout.label_multiline(text=f"{job.title}: {'. '.join(state.reasons)}", translate=False, icon=ICONS[state.status])
            if run.progress.ending in {Status.FAILED, Status.CANCELLED}:
                Button(self.resume, text="Render What Is Left").draw(layout, context, addon)

    @property
    def panel(self) -> Panel:
        """Queue panel: dispatch, run progress read from session state at draw, and run controls, the queue registering what the progress reads."""
        return Panel(
            key=self.key,
            items=(
                Button(self.send),
                Layout(self.draw_progress, prerequisites=(self,)),
                Layout.row(*(Button(command, text="") for command in (self.resume, self.stop, self.open_log, self.keep_on, self.pack)), align=True),
            ),
            default_closed=True,
        )

    @cached_property
    def preference(self) -> Preference[QueuePreferences]:
        """Queue preferences with a notice test after the fields."""
        return Preference(self.key, QueuePreferences, items=(Button(self.test_notice),))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers queue state, render sets, framing, output routing, and the renderer."""
        return (self.sent, QUEUES, *self.sets.prerequisites, *FileOutputs.prerequisites, RENDERS)

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Registers commands and the queue observation started after each registration and file load."""
        return self.bound(addon).map(
            lambda dispatcher: (
                QUEUES,
                *self.cli(dispatcher),
                self.send,
                self.resume,
                self.stop,
                self.open_log,
                self.keep_on,
                self.pack,
                self.test_notice,
                self.preference,
                Startup(dispatcher.watched),
                Handler(bpy.app.handlers.exit_pre, lambda _save: dispatcher.state.close()),
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def dispatch(dispatcher: Dispatcher, call: Call[Dispatch]) -> Outcome[Finished]:
    """Plan render jobs and prepare their files in a background process before submission."""
    planned = dispatcher.planned(call.context, call.properties, datetime.datetime.now(datetime.UTC), sending=True)
    return planned.bind(partial(submit_plan, dispatcher))


def submit_plan(dispatcher: Dispatcher, plan: Plan, /) -> Outcome[Finished]:
    """Audits every job of a plan, then prepares their files in a background process and sends them where the preferences say."""
    context, addon = bpy.context, dispatcher.addon
    day = plan.moment.astimezone().date()

    def audited(scope: JobScope, scene: bpy.types.Scene) -> Outcome[None]:
        frames = scope.frames or ranged(scene)
        gaps = (next(run) for missing, run in groupby(frames.numbers, key=lambda frame: scope.camera.at(frame).is_none()) if missing)
        bindings = (*(("job camera", name) for name in option.of_optional(scope.camera.camera).to_list()), *((f"marker at frame {marker.frame}", marker.camera) for marker in scope.camera.markers))
        return combined(
            accumulated((
                *(Error(Fault.of(Reason.ABSENT, scene, member=frame)) for frame in gaps),
                *(
                    option
                    .of_optional(bpy.data.objects.get(name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.objects, member=name))
                    .bind(lambda found, binding=binding: typed(bpy.types.Camera, binding, found.data))
                    for binding, name in bindings
                ),
            )),
            ScenePaths.path(addon, scene, day=day).bind(partial(templated, scene=scene, frames=frames, layer=scope.layer)),
            Ok(None) if scope.layer is None else layer_of(scene, scope.layer).map(lambda _: None),
            FrameSize.framing(addon, scene).bind(lambda framing: preflight(scene, framing=framing)),
        ).map(lambda *_: None)

    def sent(preferences: QueuePreferences, manager: bpy.types.WindowManager, host_preferences: bpy.types.Preferences) -> Outcome[Finished]:
        return combined(file_audit(), shared_files(preferences.target), accumulated(scene_of(scope.scene).bind(partial(audited, scope)) for scope in plan.scopes)).bind(
            lambda *_: launched(dispatcher, plan, preferences, manager, host_preferences.filepaths.render_output_directory)
        )

    return (
        combined(dispatcher.preference.read(addon), context_member(context, bpy.types.WindowManager), context_member(context, bpy.types.Preferences))
        .bind(sent)
        .bind(lambda done: dispatcher.watched().map(lambda _: done))
    )


def shared_files(target: Target, /) -> Outcome[None]:
    """Refuses every file the open one reads that a machine mounting the drive elsewhere would not find: one outside the shared folder, or one a linked library names by an absolute path."""
    if not isinstance(target, MachinePool) or not target.roots:
        return Ok(None)
    fixed: dict[tuple[str, str], None] = {}

    def visited(owner: bpy.types.ID, path: str, _meta: bpy.types.BlendDataPathMeta) -> None:
        if owner.library is not None and not path.startswith("//"):
            fixed[owner.library.filepath, path] = None

    bpy.data.file_path_foreach(visited)
    return combined(
        target.shared(bpy.data.filepath, *(file.path for file in external_files(caches=True))),
        accumulated(Error(Fault.of(Reason.OUTSIDE, library, path, member="paths relative to it, for machines that mount the drive elsewhere")) for library, path in fixed),
    ).map(lambda *_: None)


def launched(dispatcher: Dispatcher, plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager, output_directory: str) -> Outcome[Finished]:
    addon, state = dispatcher.addon, dispatcher.state
    host, queued = state.host, dispatcher.queued.struct(manager)
    stem = content_hash(Plan, plan).hex()
    arguments = PrepareArguments(plan=stem, target=preferences.target, source=bpy.data.filepath, output_directory=output_directory)

    def captured(capture: Path) -> Outcome[Finished]:
        with ExitStack() as rollback:
            rollback.callback(addon.log.logging_faults(arguments.released))
            rollback.callback(addon.log.logging_faults(write), queued, {"plan": queued.plan})
            child = (
                save_blend(capture, copy=True, compress=True)
                .bind(lambda _: RecordFile(path=host.files.folder / stem / PlanFile.PLAN, decoder=PLAN_DECODER).write(plan))
                .bind(lambda _: host.files.prune(lambda keys: (stem, *tuple(key for key in keys if key != stem)[: preferences.kept - 1])))
                .bind(lambda _: write(queued, {"plan": stem}))
                .bind(lambda _: host.launch(host.argv(("--command", addon.identifier(RunCommand.PREPARE)), arguments, file=str(capture)), detached=True))
            )
            return commit(child, rollback).map(partial(state.started, arguments)).map(reported)

    def reported(_: None) -> Finished:
        addon.log.logger.info("Plan sent", plan=stem, jobs=len(plan.scopes))
        return Finished(reports=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {addon.log.folder}"),))

    return arguments.capture.to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.data, member="source blend")).bind(lambda capture: state.cancel().bind(lambda _: captured(capture)))


# --- [RUNS]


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

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: ScenePaths.path(dispatcher.addon, scene, day=moment.date())).bind(started)


def post_test_notice(dispatcher: Dispatcher, call: Call) -> Outcome[Finished]:
    """Posts a test notice to the listener topic."""
    return dispatcher.preference.read(call.addon).bind(lambda preferences: dispatcher.posted(preferences.listener, Test())).map(lambda _: Finished(reports=(("INFO", "Notice posted"),)))


# --- [SUPERVISION]


def supervised(dispatcher: Dispatcher, run: Run, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders a saved queue on this machine, sleep held off while the preferences keep it awake, posting the notices its own work calls for."""
    addon, host = dispatcher.addon, dispatcher.state.host

    def rendered(preferences: QueuePreferences) -> Outcome[int]:
        def posted(notice: Notice) -> None:
            addon.log.logging_faults(dispatcher.posted)(preferences.listener, notice).to_optional()

        def changed(queue: RenderQueue, update: Update[Progress]) -> None:
            seq.iter(posted)(due_notice(queue, update.before, update.after, datetime.datetime.now(datetime.UTC)).to_list())

        def refused(faults: Faults) -> Outcome[Progress]:
            if faults[0].reason is not Reason.LOCKED:
                posted(Failed(job=host.machine, reason=" ".join(fault.message for fault in faults)))
            return Error(faults)

        ended = supervise(run, host, changed=changed, awake=preferences.awake, power_off=PowerOff() if preferences.shutdown else None)
        return ended.or_else_with(refused).map(lambda progress: int(progress.ending is Status.FAILED))

    return no_trailing(RunCommand.SUPERVISE, trailing).bind(lambda _: dispatcher.preference.read(addon)).bind(rendered)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueRun"]
