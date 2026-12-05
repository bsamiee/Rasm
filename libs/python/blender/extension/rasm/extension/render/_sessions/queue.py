"""Render queue registration, dispatch, progress, and controls."""

from collections.abc import Callable
import datetime
from functools import cached_property, partial
from itertools import groupby
from pathlib import Path
from typing import ClassVar, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.extension.commands.invocations import Popup
from rasm.extension.commands.operators import BoundBody, Call, called, confirmed, Done, Empty, Operator
from rasm.extension.data._lifecycle.identity import Identity, Key
from rasm.extension.data._lifecycle.registration import Acquisitions, CliCommand, Declaration, Startup
from rasm.extension.data._rna.paths import rooted
from rasm.extension.data._rna.snapshots import assigned
from rasm.extension.files._sessions import Pack, Packing, saved
from rasm.extension.render._outputs.framing import FrameSize
from rasm.extension.render._outputs.results import RENDER_ORIGINS
from rasm.extension.render._sessions.plans import (
    Dispatch,
    Dispatcher,
    JobScope,
    LocalRun,
    Observed,
    Plan,
    PLAN_DECODER,
    PrepareArguments,
    Queued,
    QueuePreferences,
    QUEUES,
    ranged,
    scene_of,
    Sent,
    templated,
)
from rasm.extension.render._sessions.preflight import file_audit, Preflight
from rasm.extension.render._sessions.renders import native, Render
from rasm.extension.render._sessions.runs import commanded, prepared, supervised
from rasm.extension.render._sessions.sets import RenderSet
from rasm.extension.render._view_layers.passes import layer_of
from rasm.extension.render._view_layers.routing import RoutingRow
from rasm.extension.settings._attachments import TextRecord
from rasm.extension.ui._elements.panels import Preference
from rasm.extension.ui._layout import rows
from rasm.extension.ui._layout.rows import FUNCTIONS, Label
from rasm.extension.ui._layout.sections import Section
from rasm.records import accumulated, content_hash, Fault, Outcome, paired, Reason, RecordFile, typed
from rasm.rendering import (
    Cancelled,
    Ending,
    FixedCamera,
    Liveness,
    LocalMachine,
    MarkedCamera,
    Program,
    Progress,
    PROGRESS_DECODER,
    RenderFrames,
    Run,
    RunCommand,
    RunFile,
    shutdown_cancelled,
    spawned,
    supervision,
    Test,
)

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [SERVICES] -------------------------------------------------------------------------


class QueueRun[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render queue commands, status timer, section with its progress row, and the preference its setup commands sit beside, each frame running through `render` and each plan revised through `planning`."""

    # --- [STATE]

    sets: RenderSet[C]
    render: Render = native
    planning: Option[Callable[[Identity, Plan], Outcome[Plan]]] = NOTHING
    preparing: Option[Callable[[Identity, Plan], Outcome[Plan]]] = NOTHING
    record: ClassVar[TextRecord[Queued]] = TextRecord(key="queue", form=Queued)
    key: ClassVar[Key] = "render_queue"

    # --- [COMMANDS]

    @cached_property
    def dispatching(self) -> Operator[Dispatch]:
        """Dispatch command binding its dispatcher on call, its dialog summarizing the plan above the scope."""

        def summary(dispatcher: Dispatcher, context: bpy.types.Context, properties: Dispatch) -> Outcome[tuple[str, ...]]:
            def counted(plan: Plan, preferences: QueuePreferences) -> Outcome[tuple[str, ...]]:
                return accumulated(scene_of(scope.scene).map(lambda scene: len(ranged(scene).numbers)) for scope in plan.scopes).map(
                    lambda frames: (type(preferences.target).__name__, f"{len(plan.scopes)} jobs, {sum(frames)} frames")
                )

            return paired(dispatcher.planned(context, properties, datetime.datetime.now(datetime.UTC), revising=dispatcher.planning), dispatcher.preference.read(dispatcher.identity)).bind(
                lambda pair: counted(*pair)
            )

        return Operator.of(
            Dispatch,
            icon=Some("RENDER_ANIMATION"),
            condition=Some(Preflight.condition),
            options=frozenset(),
            invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))),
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
        return paired(self.sets.bound(identity), FrameSize().bound(identity), RoutingRow.bound(identity), QueueRun.record.attachment.bound(identity)).map(
            lambda parts: Dispatcher(identity, QUEUES[identity], *parts, self.render, self.planning, self.preparing.or_else(self.planning), self.preference)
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

        def local(sent: Sent, progress: Progress, beat: datetime.datetime, stale: datetime.timedelta) -> tuple[str, float]:
            remaining, phase = progress.remaining(sent.queue), progress.phase(beat, now, stale)
            finish = progress.forecast(sent.queue, now).bind(lambda forecast: forecast.finish).map(lambda moment: f"finishing {moment.astimezone():%H:%M}").to_list()
            return " · ".join((*(sent.queue.jobs[part].title for part, _ in remaining[:1]), bpy.path.display_name(phase.name.lower()), *finish)), float(progress.done(sent.queue))

        def work(held: Observed, stale: datetime.timedelta) -> tuple[tuple[str, float], ...]:
            return held.sent.map(
                lambda sent: (
                    held.progress.map(lambda pair: local(sent, *pair, stale)).default_with(
                        lambda: (" ".join((type(sent.target).__name__, *sent.issued)), 0.0 if isinstance(sent.target, LocalMachine) else 1.0)
                    ),
                )
            ).default_with(lambda: () if held.refused else ((bpy.app.translations.pgettext_iface("Preparing"), 0.0),))

        runs = (
            identity.reports
            .settled(self.preference.read(identity))
            .map(lambda preferences: tuple(row for held in QUEUES[identity].observed.to_list() for row in work(held, preferences.stale)))
            .default_value(())
        )
        return tuple({"text": text, "factor": done} for text, done in runs)

    @property
    def section(self) -> Section:
        """Queue section: dispatch, run progress read from session state at draw, and run controls, the queue registering what the progress reads."""
        return Section(
            key=self.key,
            rows=(
                rows.OperatorButton(target=self.dispatching),
                rows.Layout(builder=Some(lambda identity: Ok((Label(text=partial(self.progressed, identity), function=FUNCTIONS["progress"]),))), prerequisites=(self,)),
                rows.Layout(rows=tuple(rows.OperatorButton(target=command, keywords={"text": ""}) for command in self.controls), container=Some(rows.aligned)),
            ),
        )

    @cached_property
    def preference(self) -> Preference[QueuePreferences]:
        """Queue preferences with a notice test after the fields."""
        return Preference(key=self.key, form=QueuePreferences, rows=(rows.OperatorButton(target=self.notice_test),))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Queue store, session state, and render productions with render set, frame size, and routing bindings read."""
        return (self.record, QUEUES, RENDER_ORIGINS, *self.sets.prerequisites, FrameSize.attachment, *RoutingRow.prerequisites)

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Registers commands and the queue observation started after each registration and file load."""
        return self.bound(identity).map(lambda dispatcher: (QUEUES, *self.cli(dispatcher), self.dispatching, *self.controls, self.notice_test, self.preference, Startup(body=dispatcher.watched)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DISPATCH]


def dispatch(dispatcher: Dispatcher, call: Call[Dispatch]) -> Outcome[Done]:
    """Audits the file, then every scope's cameras, output path, and named view layer, plans jobs, writes their files in a background process, and sends the queue to its target."""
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
        return paired(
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
            pathed.path(scene, day).bind(partial(templated, scope=scope, scene=scene, frames=frames)),
            option.of_optional(scope.layer).map(lambda name: layer_of(scene, name).map(lambda _: None)).default_value(Ok(None)),
        ).map(lambda _: None)

    def written(plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager) -> Outcome[Done]:
        stem = content_hash(Plan, plan).hex()
        return (
            accumulated(scene_of(scope.scene) for scope in plan.scopes)
            .bind(lambda scenes: accumulated(pathed.took(scene, day) for scene in dict.fromkeys(scenes)))
            .bind(lambda _: RecordFile(path=dispatcher.host.path(stem, RunFile.PLAN), decoder=PLAN_DECODER).written(plan))
            .bind(lambda _: dispatcher.host.pruned(lambda keys: keys[: preferences.kept]))
            .bind(lambda _: assigned(dispatcher.queued.struct(manager), {("plan",): stem}))
            .bind(lambda _: saved(Path(bpy.data.filepath), bpy.ops.wm.save_mainfile))
            .bind(lambda source: spawned(dispatcher.host.argv(RunCommand.PREPARE, PrepareArguments(plan=stem, target=preferences.target), Some(str(source))), detached=True))
            .map(partial(dispatcher.state.started, stem))
            .map(lambda _: identity.reports.logger.info("Plan sent", plan=stem, jobs=len(plan.scopes)))
            .map(lambda _: Done(notes=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {identity.reports.logs}"),)))
        )

    return (
        paired(dispatcher.planned(context, call.properties, moment, revising=dispatcher.preparing), dispatcher.preference.read(identity), rooted(bpy.types.WindowManager, context))
        .bind(lambda parts: paired(file_audit(), accumulated(scene_of(scope.scene).bind(partial(audited, scope)) for scope in parts[0].scopes)).bind(lambda _: written(*parts)))
        .bind(lambda done: dispatcher.watched().map(lambda _: done))
    )


# --- [RUN_CONTROL]


def resume(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Renders the remaining frames of a stopped, failed, or canceled queue."""

    def resent(run: LocalRun, preferences: QueuePreferences) -> Outcome[Done]:
        phase = run.progress.phase(run.beat, datetime.datetime.now(datetime.UTC), preferences.stale)
        resumable = Liveness.STOPPED, Ending.FAILED, Ending.CANCELLED
        return (
            run.command.started(run.queue, dispatcher.host).map(lambda _: Done(notes=(("INFO", str(dispatcher.host.path(run.command.stem, RunFile.LOG))),)))
            if phase in resumable
            else Error(Fault.of(Reason.OUTSIDE, dispatcher.host.path(run.command.stem, RunFile.PROGRESS), phase.name, member=", ".join(value.name for value in resumable)))
        )

    return paired(dispatcher.local_run(), dispatcher.preference.read(call.identity)).bind(lambda pair: resent(*pair)).bind(lambda done: dispatcher.watched().map(lambda _: done))


def stop(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Stops the queue and its renders."""

    def halted(run: LocalRun, preferences: QueuePreferences) -> Outcome[Done]:
        def ended(_: None) -> Outcome[Done]:
            persisted = RecordFile(path=dispatcher.host.path(run.command.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER).revised(lambda held: msgspec.structs.replace(held, ending=Ending.CANCELLED))
            return paired(persisted, dispatcher.posted(preferences.listener, Cancelled(frames=len(run.progress.marks)))).map(lambda _: Done(notes=(("INFO", f"Stopped {run.command.stem}"),)))

        return supervision.stop(run.progress).bind(ended)

    return paired(dispatcher.local_run(), dispatcher.preference.read(call.identity)).bind(lambda pair: halted(*pair))


def open_log(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Opens the render log of the last sent queue, else the folder holding the logs of the `prepare` command its plan ran."""

    def opened(_plan: str) -> Outcome[Done]:
        log = (
            dispatcher.state.observed
            .bind(lambda held: held.sent)
            .bind(lambda record: record.local(dispatcher.host))
            .map(lambda run: dispatcher.host.path(run.stem, RunFile.LOG))
            .default_value(call.identity.reports.logs)
        )
        return called(bpy.ops.wm.path_open, {"filepath": str(log)}).map(lambda _: Done())

    return (
        rooted(bpy.types.WindowManager, call.context)
        .bind(lambda manager: dispatcher.queued.struct(manager).dispatched.to_result_with(lambda: Fault.of(Reason.ABSENT, dispatcher.queued, member="plan")))
        .bind(opened)
    )


def cancel_shutdown(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Cancels the shutdown scheduled after the local queue."""

    def cancelling(run: LocalRun, preferences: QueuePreferences) -> Outcome[Done]:
        return shutdown_cancelled(run.progress).map(lambda _: Done(notes=(("INFO", "Shutdown canceled"),))) if preferences.shutdown else Error(Fault.of(Reason.ABSENT, preferences, member="shutdown"))

    return paired(dispatcher.local_run(), dispatcher.preference.read(call.identity)).bind(lambda pair: cancelling(*pair))


# --- [SETUP]


def pack(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Starts packing the saved session file and every dependency under the render output folder, blend paths rewritten to the pack, the reports queue stepping it."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()

    def finished(pack: Outcome[Pack]) -> Outcome[None]:
        return pack.bind(lambda held: accumulated(Error((found,)) for found in held.skipped).map(lambda _: None))

    def started(target: Path) -> Outcome[Done]:
        return Packing.started(target, Path(bpy.data.filepath).parent, finished).bind(call.identity.reports.queued).map(lambda _: Done(notes=(("INFO", f"Packing into {target}"),)))

    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: dispatcher.routing.pathed.path(scene, moment.date()))
        .bind(lambda path: started(path.base / "packs" / f"{Path(bpy.data.filepath).stem}_{moment:%Y%m%d-%H%M%S}"))
    )


def post_test_notice(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Posts a test notice to the listener topic."""
    return dispatcher.preference.read(call.identity).bind(lambda preferences: dispatcher.posted(preferences.listener, Test())).map(lambda _: Done(notes=(("INFO", "Notice posted"),)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueRun", "cancel_shutdown", "dispatch", "open_log", "pack", "post_test_notice", "resume", "stop"]
