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

from rasm.addons.commands.calls import BoundBody, Call
from rasm.addons.commands.dialogs import confirmed, Popup
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.callbacks import ExitHandler, Startup
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.registries import CliCommand
from rasm.addons.settings.text import TextRecord
from rasm.blend_files.storage.sessions import saved
from rasm.compositing.render_layers.routing import RoutingRow
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import rooted
from rasm.editors.elements.preferences import Preference
from rasm.editors.layout import buttons, containers, rows
from rasm.editors.layout.rows import FUNCTIONS
from rasm.editors.layout.sections import Section
from rasm.editors.layout.text import Label
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.names import label
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import FixedCamera, MarkedCamera, RenderFrames
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import Program, RunCommand
from rasm.render_jobs.workers.supervision import Run
from rasm.render_jobs.workers.targets import JobFile, Renderon
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.view_layers.selection import layer_of
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.preflight import file_audit, Preflight, preflight_scene, templated
from rasm.render_sessions.execution.render import native, Render
from rasm.render_sessions.queues.controls import cancel_shutdown, open_log, pack, post_test_notice, resume, stop
from rasm.render_sessions.queues.dispatcher import Dispatcher
from rasm.render_sessions.queues.files import prepared
from rasm.render_sessions.queues.follow_up import Temporal
from rasm.render_sessions.queues.plans import Dispatch, JobScope, Plan, PLAN_DECODER, ranged, scene_of
from rasm.render_sessions.queues.preferences import Queued, QueuePreferences
from rasm.render_sessions.queues.progress import Observed, QUEUES
from rasm.render_sessions.queues.records import PrepareArguments, Sent
from rasm.render_sessions.queues.supervision import supervised
from rasm.render_sessions.queues.worker import commanded
from rasm.render_sessions.setups.sets import RenderSet
from rasm.render_sessions.staging.render import StagedRender

# --- [TYPES] ----------------------------------------------------------------------------


class QueueRun[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render queue commands, status timer, section with its progress row, and the preference its setup commands sit beside, each frame running through `render` and each plan revised through `planning`."""

    sets: RenderSet[C]
    render: Render | StagedRender = native
    planning: Option[Callable[[Identity, Plan], Outcome[Plan]]] = NOTHING
    preparing: Option[Callable[[Identity, Plan], Outcome[Plan]]] = NOTHING
    temporal: Option[Temporal] = NOTHING
    record: ClassVar[TextRecord[Queued]] = TextRecord(key="queue", form=Queued)
    key: ClassVar[Key] = "render_queue"

    # --- [COMMANDS]

    @cached_property
    def dispatching(self) -> Operator[Dispatch]:
        """Dispatch command binding its dispatcher on call, its dialog summarizing the plan above the scope."""

        def summary(dispatcher: Dispatcher, context: bpy.types.Context, properties: Dispatch) -> Outcome[tuple[str, ...]]:
            def counts(scope: JobScope) -> Outcome[tuple[int, int]]:
                return scene_of(scope.scene).map(lambda scene: (len(numbers := ranged(scene).numbers), len(set(scope.raw_frames).difference(numbers))))

            def described(preferences: QueuePreferences, frames: tuple[tuple[int, int], ...]) -> tuple[str, ...]:
                delivery = sum(count for count, _ in frames)
                extra = sum(count for _, count in frames)
                return (type(preferences.target).__name__, f"{len(frames)} jobs, {delivery} delivery frames", *((f"{extra} additional temporal source renders",) if extra else ()))

            return combined(
                dispatcher.preference.read(dispatcher.identity),
                dispatcher.planned(context, properties, datetime.datetime.now(datetime.UTC), revising=dispatcher.planning).bind(lambda plan: accumulated(map(counts, plan.scopes))),
            ).map(described)

        return Operator.of(
            Dispatch,
            icon=Some("RENDER_ANIMATION"),
            condition=Some(Preflight.condition),
            options=frozenset(),
            invoke=Some(Popup.dialog()),
            draw=Some(partial(confirmed, self.bound, summary, ("scope",))),
        )(BoundBody(self.bound, dispatch))

    @cached_property
    def controls(self) -> tuple[Operator[Empty], ...]:
        """Run control and packing commands in section order."""
        steps: tuple[tuple[Callable[[Dispatcher, Call[Empty]], Outcome[Done]], rna_enums.IconItems], ...] = (
            (resume, "PLAY"),
            (stop, "CANCEL"),
            (open_log, "TEXT"),
            (cancel_shutdown, "QUIT"),
            (pack, "PACKAGE"),
        )
        return tuple(Operator.of(Empty, icon=Some(icon), options=frozenset())(BoundBody(self.bound, step)) for step, icon in steps)

    @cached_property
    def notice_test(self) -> Operator[Empty]:
        """Notice delivery test in preferences."""
        return Operator.of(Empty, icon=Some("INFO"), options=frozenset())(BoundBody(self.bound, post_test_notice))

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[Dispatcher]:
        """Binds dispatcher to identity stores, render sets, routing, render, planning, and queue preference."""
        return combined(self.sets.bound(identity), FrameSize().bound(identity), RoutingRow.bound(identity), QueueRun.record.attachment.bound(identity)).map(
            lambda sets, size, routing, run: Dispatcher(
                identity, QUEUES[identity], sets, size, routing, run, self.render, self.planning, self.preparing.or_else(self.planning), self.preference, self.temporal
            )
        )

    @staticmethod
    def cli(dispatcher: Dispatcher) -> tuple[CliCommand[PrepareArguments], CliCommand[Run | Program], CliCommand[Run | RenderFrames]]:
        """Returns `prepare`, `supervise`, and `render` command rows."""
        return (
            CliCommand(key=RunCommand.PREPARE, decoder=msgspec.json.Decoder(PrepareArguments), run=partial(prepared, dispatcher)),
            CliCommand(key=RunCommand.SUPERVISE, decoder=msgspec.json.Decoder[Run | Program](Run | Program), run=partial(supervised, dispatcher)),
            CliCommand(key=RunCommand.RENDER, decoder=msgspec.json.Decoder[Run | RenderFrames](Run | RenderFrames), run=partial(commanded, dispatcher)),
        )

    # --- [SECTIONS]

    def progressed(self, identity: Identity, _context: bpy.types.Context) -> tuple[rows.Keywords, ...]:
        """Progress bar keywords per run from the extension's cached observation alone, its text and fraction of items done."""
        now = datetime.datetime.now(datetime.UTC)

        def local(sent: Sent, progress: Progress, beat: datetime.datetime, stale: datetime.timedelta, *, active: bool) -> tuple[str, float]:
            phase = progress.phase(beat, now, stale, owned=active)
            remaining = next((job.title for part, job in enumerate(sent.queue.jobs) if progress.unfinished(job, part)), None)
            finish = progress.forecast(sent.queue, now).bind(lambda forecast: forecast.finish).map(lambda moment: f"finishing {moment.astimezone():%H:%M}").to_list()
            return " · ".join((*option.of_optional(remaining).to_list(), label(phase.name.lower()), *finish)), float(progress.done(sent.queue))

        def issued(sent: Sent) -> tuple[str, float]:
            exported = (isinstance(sent.target, JobFile) and sent.target.command is None) or (isinstance(sent.target, Renderon) and sent.target.executable is None)
            status = bpy.app.translations.pgettext_iface("Exported") if exported else bpy.app.translations.pgettext_iface("Submitted")
            return " · ".join((label(type(sent.target).__name__), status, *sent.issued)), 0.0

        def work(held: Observed, stale: datetime.timedelta) -> tuple[str, float]:
            match held.sent, held.refused:
                case Some(sent), _:
                    return held.progress.map(lambda pair: local(sent, pair[0], pair[1], stale, active=held.active or (isinstance(sent.target, JobFile) and now - pair[1] < stale))).default_with(
                        partial(issued, sent)
                    )
                case _, (message, *_):
                    return message, 0.0
                case _:
                    return bpy.app.translations.pgettext_iface("Preparing"), 0.0

        runs = (
            identity.telemetry.settled(self.preference.read(identity)).map(lambda preferences: tuple(work(held, preferences.stale) for held in QUEUES[identity].observed.to_list())).default_value(())
        )
        return tuple({"text": text, "factor": done} for text, done in runs)

    @property
    def section(self) -> Section:
        """Queue section: dispatch, run progress read from session state at draw, and run controls, the queue registering what the progress reads."""
        return Section(
            key=self.key,
            rows=(
                buttons.OperatorButton(target=self.dispatching),
                rows.Layout(builder=Some(lambda identity: Ok((Label(text=partial(self.progressed, identity), function=FUNCTIONS["progress"]),))), prerequisites=(self,)),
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
        renderer = self.render if isinstance(self.render, StagedRender) else RENDER_ORIGINS
        return (self.record, QUEUES, *self.sets.prerequisites, FrameSize.attachment, *RoutingRow.prerequisites, renderer)

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Registers commands and the queue observation started after each registration and file load."""
        return self.bound(identity).map(
            lambda dispatcher: (
                QUEUES,
                *self.cli(dispatcher),
                self.dispatching,
                *self.controls,
                self.notice_test,
                self.preference,
                Startup(body=dispatcher.watched),
                ExitHandler(body=lambda _save: dispatcher.state.close()),
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def dispatch(dispatcher: Dispatcher, call: Call[Dispatch]) -> Outcome[Done]:
    """Plan render jobs and prepare their files in a background process before submission."""
    context, identity, moment = call.context, call.identity, datetime.datetime.now(datetime.UTC)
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

    def planned(plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager, host_preferences: bpy.types.Preferences) -> Outcome[Done]:
        return combined(file_audit(), accumulated(scene_of(scope.scene).bind(partial(audited, scope)) for scope in plan.scopes)).bind(
            lambda *_: launched(dispatcher, plan, preferences, manager, host_preferences.filepaths.render_output_directory)
        )

    return (
        combined(
            dispatcher.planned(context, call.properties, moment, revising=dispatcher.preparing),
            dispatcher.preference.read(identity),
            rooted(bpy.types.WindowManager, context),
            rooted(bpy.types.Preferences, context),
        )
        .bind(planned)
        .bind(lambda done: dispatcher.watched().map(lambda _: done))
    )


def launched(dispatcher: Dispatcher, plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager, output_directory: str) -> Outcome[Done]:
    identity, state = dispatcher.identity, dispatcher.state
    host, queued = state.host, dispatcher.queued.struct(manager)
    stem = content_hash(Plan, plan).hex()
    arguments = PrepareArguments(plan=stem, target=preferences.target, source=bpy.data.filepath, output_directory=output_directory)

    def captured(capture: Path) -> Outcome[Done]:
        with ExitStack() as rollback:
            rollback.callback(identity.telemetry.reported(arguments.released))
            rollback.callback(identity.telemetry.reported(assigned), queued, {("plan",): queued.plan})
            child = (
                saved(capture, bpy.ops.wm.save_as_mainfile, copy=True, compress=True, relative_remap=True)
                .bind(lambda _: RecordFile(path=host.files.path(stem, RunFile.PLAN), decoder=PLAN_DECODER).written(plan))
                .bind(lambda _: host.files.pruned(lambda keys: (stem, *tuple(key for key in keys if key != stem)[: preferences.kept - 1])))
                .bind(lambda _: assigned(queued, {("plan",): stem}))
                .bind(lambda _: host.launch(host.argv(RunCommand.PREPARE, arguments, Some(str(capture))), detached=True))
            )
            return retained(child, rollback).map(partial(state.started, arguments)).map(reported)

    def reported(_: None) -> Done:
        identity.telemetry.logger.info("Plan sent", plan=stem, jobs=len(plan.scopes))
        return Done(notes=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {identity.telemetry.logs}"),))

    return arguments.capture.to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.data, member="source blend")).bind(lambda capture: state.cancel().bind(lambda _: captured(capture)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueRun"]
