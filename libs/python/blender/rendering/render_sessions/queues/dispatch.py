"""Registers queue commands and submits plans for background preparation."""

from collections.abc import Callable
from contextlib import ExitStack
import datetime
from functools import cached_property, partial
from itertools import groupby
from pathlib import Path
from typing import ClassVar, TYPE_CHECKING

import bpy

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Startup
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator, with_service
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.registration.registries import CliCommand
from rasm.addons.settings.text import TextRecord
from rasm.blend_files.storage.sessions import saved
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.editors.elements.preferences import Preference
from rasm.editors.layout import buttons, containers, rows
from rasm.editors.layout.rows import FUNCTIONS
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import FixedCamera, MarkedCamera, RenderFrames
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import Program, RunCommand
from rasm.render_jobs.workers.supervision import Run
from rasm.render_jobs.workers.targets import JobFile, Renderon
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.view_layers.selection import layer_of
from rasm.render_sessions.execution.preflight import file_audit, Preflight, preflight_scene, templated
from rasm.render_sessions.execution.render import NativeRenderer, Renderer
from rasm.render_sessions.queues.controls import cancel_shutdown, open_log, pack, post_test_notice, resume, stop
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.files import prepared
from rasm.render_sessions.queues.follow_up import Temporal
from rasm.render_sessions.queues.plans import Dispatch, JobScope, Plan, PLAN_DECODER, ranged, scene_of
from rasm.render_sessions.queues.preferences import Queued, QueuePreferences
from rasm.render_sessions.queues.progress import Observed, QUEUES
from rasm.render_sessions.queues.records import PrepareArguments, Sent
from rasm.render_sessions.queues.supervision import supervised
from rasm.render_sessions.queues.worker import commanded, worked
from rasm.render_sessions.setups.sets import RenderSet

# --- [TYPES] ----------------------------------------------------------------------------


class QueueRun[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render queue commands, status timer, section with its progress row, and the preference its setup commands sit beside, each frame running through `render` and each plan revised through `planning`."""

    sets: RenderSet[C]
    render: Renderer = NativeRenderer()
    planning: Option[Callable[[Addon, Plan], Outcome[Plan]]] = NOTHING
    preparing: Option[Callable[[Addon, Plan], Outcome[Plan]]] = NOTHING
    temporal: Option[Temporal] = NOTHING
    record: ClassVar[TextRecord[Queued]] = TextRecord(key="queue", form=Queued)
    key: ClassVar[Identifier] = "render_queue"

    # --- [COMMANDS]

    @cached_property
    def dispatching(self) -> Operator[Dispatch]:
        """Dispatch command binding its dispatcher on call, its dialog summarizing the plan above the scope."""

        def summary(call: Call[Dispatch]) -> Outcome[str]:
            def counts(scope: JobScope) -> Outcome[tuple[int, int]]:
                return scene_of(scope.scene).map(lambda scene: (len(numbers := ranged(scene).numbers), len(set(scope.raw_frames).difference(numbers))))

            def described(preferences: QueuePreferences, frames: tuple[tuple[int, int], ...]) -> str:
                delivery = sum(count for count, _ in frames)
                extra = sum(count for _, count in frames)
                return "\n".join((type(preferences.target).__name__, f"{len(frames)} jobs, {delivery} delivery frames", *((f"{extra} additional temporal source renders",) if extra else ())))

            def planned(dispatcher: Dispatcher) -> Outcome[tuple[tuple[int, int], ...]]:
                plan = dispatcher.planned(call.context, call.properties, datetime.datetime.now(datetime.UTC), revising=dispatcher.planning)
                return plan.bind(lambda held: accumulated(map(counts, held.scopes)))

            return self.bound(call.addon).bind(lambda dispatcher: combined(dispatcher.preference.read(call.addon), planned(dispatcher)).map(described))

        return Operator.of(Dispatch, icon="RENDER_ANIMATION", condition=Preflight.condition, options=frozenset(), invoke=Popup[Dispatch].dialog(message=summary, fields=("scope",)))(
            with_service(self.bound, dispatch)
        )

    @cached_property
    def controls(self) -> tuple[Operator, ...]:
        """Run control and packing commands in section order."""
        steps: tuple[tuple[Callable[[Dispatcher, Call], Outcome[Finished]], rna_enums.IconItems], ...] = (
            (resume, "PLAY"),
            (stop, "CANCEL"),
            (open_log, "TEXT"),
            (cancel_shutdown, "QUIT"),
            (pack, "PACKAGE"),
        )
        return tuple(Operator.of(icon=icon, options=frozenset())(with_service(self.bound, step)) for step, icon in steps)

    @cached_property
    def notice_test(self) -> Operator:
        """Notice delivery test in preferences."""
        return Operator.of(icon="INFO", options=frozenset())(with_service(self.bound, post_test_notice))

    # --- [BINDING]

    def bound(self, addon: Addon) -> Outcome[Dispatcher]:
        """Binds dispatcher to identity stores, render sets, routing, render, planning, and queue preference."""
        return combined(self.sets.bound(addon), FrameSize().bound(addon), RoutingRow.bound(addon), QueueRun.record.attachment.bound(addon)).map(
            lambda sets, size, routing, run: Dispatcher(
                addon, QUEUES[addon], sets, size, routing, run, self.render, self.planning, self.preparing.or_else(self.planning), self.preference, self.temporal
            )
        )

    @staticmethod
    def cli(dispatcher: Dispatcher) -> tuple[CliCommand[PrepareArguments], CliCommand[Run | Program], CliCommand[tuple[str, ...]], CliCommand[RenderFrames]]:
        """Returns `prepare`, `supervise`, `work`, and `render` command rows."""
        return (
            CliCommand(key=RunCommand.PREPARE, decoder=msgspec.json.Decoder(PrepareArguments), run=partial(prepared, dispatcher)),
            CliCommand(key=RunCommand.SUPERVISE, decoder=msgspec.json.Decoder[Run | Program](Run | Program), run=partial(supervised, dispatcher)),
            CliCommand.native(RunCommand.WORK, partial(worked, dispatcher)),
            CliCommand(key=RunCommand.RENDER, decoder=msgspec.json.Decoder(RenderFrames), run=partial(commanded, dispatcher)),
        )

    # --- [SECTIONS]

    def progressed(self, addon: Addon, _context: bpy.types.Context) -> tuple[rows.Keywords, ...]:
        """Progress bar keywords per run from the extension's cached observation alone, its text and fraction of items done."""
        now = datetime.datetime.now(datetime.UTC)

        def local(sent: Sent, progress: Progress, *, alive: bool) -> tuple[str, float]:
            phase = progress.phase(alive=alive)
            remaining = next((sent.queue.jobs[part].title for part, _ in progress.remaining(sent.queue)), None)
            finish = progress.forecast(sent.queue, now).bind(lambda forecast: forecast.finish).map(lambda moment: f"finishing {moment.astimezone():%H:%M}").to_list()
            return " · ".join((*option.of_optional(remaining).to_list(), label(phase.name.lower()), *finish)), float(progress.done(sent.queue))

        def issued(sent: Sent) -> tuple[str, float]:
            exported = (isinstance(sent.target, JobFile) and sent.target.command is None) or (isinstance(sent.target, Renderon) and sent.target.executable is None)
            status = bpy.app.translations.pgettext_iface("Exported") if exported else bpy.app.translations.pgettext_iface("Submitted")
            return " · ".join((label(type(sent.target).__name__), status, *sent.issued)), 0.0

        def work(held: Observed, stale: datetime.timedelta) -> tuple[str, float]:
            match held.sent, held.refused:
                case Some(sent), _:
                    return held.progress.map(lambda pair: local(sent, pair[0], alive=held.alive(stale, now))).default_with(partial(issued, sent))
                case _, (message, *_):
                    return message, 0.0
                case _:
                    return bpy.app.translations.pgettext_iface("Preparing"), 0.0

        runs = addon.log.to_option(self.preference.read(addon)).map(lambda preferences: tuple(work(held, preferences.stale) for held in QUEUES[addon].observed.to_list())).default_value(())
        return tuple({"text": text, "factor": done} for text, done in runs)

    @property
    def section(self) -> Section:
        """Queue section: dispatch, run progress read from session state at draw, and run controls, the queue registering what the progress reads."""
        return Section(
            key=self.key,
            rows=(
                buttons.OperatorButton(target=self.dispatching),
                rows.Layout(builder=Some(lambda addon: Ok((Label(text=partial(self.progressed, addon), function=FUNCTIONS["progress"]),))), prerequisites=(self,)),
                rows.Layout(rows=tuple(buttons.OperatorButton(target=command, keywords={"text": ""}) for command in self.controls), container=Some(containers.aligned)),
            ),
        )

    @cached_property
    def preference(self) -> Preference[QueuePreferences]:
        """Queue preferences with a notice test after the fields."""
        return Preference(key=self.key, form=QueuePreferences, rows=(buttons.OperatorButton(target=self.notice_test),))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers queue state, render sets, framing, output routing, and the renderer."""
        return (self.record, QUEUES, *self.sets.prerequisites, FrameSize.attachment, *RoutingRow.prerequisites, *self.render.prerequisites)

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Registers commands and the queue observation started after each registration and file load."""
        return self.bound(addon).map(
            lambda dispatcher: (
                QUEUES,
                *self.cli(dispatcher),
                self.dispatching,
                *self.controls,
                self.notice_test,
                self.preference,
                Startup(dispatcher.watched),
                Handler(bpy.app.handlers.exit_pre, lambda _save: dispatcher.state.close()),
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def dispatch(dispatcher: Dispatcher, call: Call[Dispatch]) -> Outcome[Finished]:
    """Plan render jobs and prepare their files in a background process before submission."""
    context, addon, moment = call.context, call.addon, datetime.datetime.now(datetime.UTC)
    day = moment.astimezone().date()
    pathed = dispatcher.routing.pathed

    def audited(scope: JobScope, scene: bpy.types.Scene) -> Outcome[None]:
        frames = ranged(scene)
        match scope.camera:
            case MarkedCamera(camera=camera, markers=markers) as bound:
                gaps = tuple(next(run) for missing, run in groupby(frames.numbers, key=lambda frame: bound.at(frame).is_none()) if missing)
                bindings = (*(("scene camera", name) for name in option.of_optional(camera).to_list()), *((f"marker at frame {marker.frame}", marker.camera) for marker in markers))
            case FixedCamera(camera=camera):
                gaps, bindings = (), (("fixed camera", camera),)
        return combined(
            accumulated((
                *(Error(Fault.of(Reason.ABSENT, scene, member=frame)) for frame in gaps),
                *(
                    option
                    .of_optional(bpy.data.objects.get(name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.objects, member=name))
                    .bind(lambda found: typed(bpy.types.Camera, binding, found.data))
                    for binding, name in bindings
                ),
            )),
            pathed.path(scene, day).bind(partial(templated, scene=scene, frames=frames, layer=scope.layer)),
            option.of_optional(scope.layer).map(lambda name: layer_of(scene, name).map(lambda _: None)).default_value(Ok(None)),
            preflight_scene(scene, framing=dispatcher.framed.read(scene)),
        ).map(lambda *_: None)

    def planned(plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager, host_preferences: bpy.types.Preferences) -> Outcome[Finished]:
        return combined(file_audit(), accumulated(scene_of(scope.scene).bind(partial(audited, scope)) for scope in plan.scopes)).bind(
            lambda *_: launched(dispatcher, plan, preferences, manager, host_preferences.filepaths.render_output_directory)
        )

    return (
        combined(
            dispatcher.planned(context, call.properties, moment, revising=dispatcher.preparing),
            dispatcher.preference.read(addon),
            context_member(context, bpy.types.WindowManager),
            context_member(context, bpy.types.Preferences),
        )
        .bind(planned)
        .bind(lambda done: dispatcher.watched().map(lambda _: done))
    )


def launched(dispatcher: Dispatcher, plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager, output_directory: str) -> Outcome[Finished]:
    addon, state = dispatcher.addon, dispatcher.state
    host, queued = state.host, dispatcher.queued.struct(manager)
    stem = content_hash(Plan, plan).hex()
    arguments = PrepareArguments(plan=stem, target=preferences.target, source=bpy.data.filepath, output_directory=output_directory)

    def captured(capture: Path) -> Outcome[Finished]:
        with ExitStack() as rollback:
            rollback.callback(addon.log.logging_faults(arguments.released))
            rollback.callback(addon.log.logging_faults(assigned), queued, {("plan",): queued.plan})
            child = (
                saved(capture, bpy.ops.wm.save_as_mainfile, copy=True, compress=True, relative_remap=True)
                .bind(lambda _: RecordFile(path=host.files.path(stem, RunFile.PLAN), decoder=PLAN_DECODER).write(plan))
                .bind(lambda _: host.files.pruned(lambda keys: (stem, *tuple(key for key in keys if key != stem)[: preferences.kept - 1])))
                .bind(lambda _: assigned(queued, {("plan",): stem}))
                .bind(lambda _: host.launch(host.argv(RunCommand.PREPARE, arguments, file=str(capture)), detached=True))
            )
            return commit(child, rollback).map(partial(state.started, arguments)).map(reported)

    def reported(_: None) -> Finished:
        addon.log.logger.info("Plan sent", plan=stem, jobs=len(plan.scopes))
        return Finished(reports=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {addon.log.folder}"),))

    return arguments.capture.to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.data, member="source blend")).bind(lambda capture: state.cancel().bind(lambda _: captured(capture)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueRun"]
