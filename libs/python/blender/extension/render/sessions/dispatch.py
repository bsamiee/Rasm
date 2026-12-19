"""Render queue registration, dispatch, background preparation, frame execution, supervision, and optional asset packing."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
import datetime
from functools import cached_property, partial
from hashlib import file_digest
import importlib
from itertools import groupby
from pathlib import Path
import posixpath
from string import Formatter
import time
from types import ModuleType
from typing import ClassVar, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Faults, joined, Outcome, paired, Reason, typed
from rasm.records.fields import label
from rasm.records.stores import content_hash, RecordFile
from rasm.rendering.batch import supervision
from rasm.rendering.batch.control import leased, Request
from rasm.rendering.batch.host import Program, RunCommand, RunFile
from rasm.rendering.batch.notices import Cancelled, Completed, Estimated, Failed, Started, Test
from rasm.rendering.batch.power import awake, shutdown
from rasm.rendering.batch.queue import Ending, FixedCamera, FrameTime, Job, Liveness, MarkedCamera, Progress, RenderFrames, RenderQueue
from rasm.rendering.batch.supervision import Run, supervise
from rasm.rendering.batch.targets import JobFile, Renderon
from rasm.rendering.outputs import NumberKey, Output

from ...commands.invocations import Popup
from ...commands.native import called
from ...commands.operators import BoundBody, Call, confirmed, Done, Empty, Operator
from ...data.ids.ownership import retained
from ...data.ids.references import IdName
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, each, ExitHandler, Startup
from ...data.lifecycle.registries import CliCommand
from ...data.rna.paths import rna, rooted, struct_at
from ...data.rna.snapshots import assigned
from ...files.sessions import Pending, saved
from ...nodes.trees import nested
from ...settings.text import TextRecord
from ...ui.elements.panels import Preference
from ...ui.layout import rows
from ...ui.layout.rows import FUNCTIONS
from ...ui.layout.sections import Section
from ...ui.layout.text import Label
from ..layers.passes import assign_use, layer_of, PassFlags, solo_uses, used
from ..layers.routing import RoutingRow
from ..outputs.framing import FrameSize
from ..outputs.paths import OutputPath, today
from ..outputs.results import RENDER_ORIGINS
from .engine import Tile
from .execution import native, Render, RenderCall, samples
from .planning import (
    Dispatch,
    Dispatcher,
    JobScope,
    Observed,
    Plan,
    PLAN_DECODER,
    PrepareArguments,
    Queued,
    QueuePreferences,
    QUEUES,
    ranged,
    Refused,
    reserved,
    scene_of,
    Sent,
    SENT_DECODER,
    Temporal,
)
from .preflight import file_audit, Preflight, preflight_scene, templated
from .raw import RawStore
from .sets import RenderSet
from .staging import StagedRender

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

    from ...files.packing import Pack

# --- [SERVICES] -------------------------------------------------------------------------


class QueueRun[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render queue commands, status timer, section with its progress row, and the preference its setup commands sit beside, each frame running through `render` and each plan revised through `planning`."""

    # --- [STATE]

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
                described,
                dispatcher.preference.read(dispatcher.identity),
                dispatcher.planned(context, properties, datetime.datetime.now(datetime.UTC), revising=dispatcher.planning).bind(lambda plan: accumulated(map(counts, plan.scopes))),
            )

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
        return combined(
            lambda sets, size, routing, run: Dispatcher(
                identity, QUEUES[identity], sets, size, routing, run, self.render, self.planning, self.preparing.or_else(self.planning), self.preference, self.temporal
            ),
            self.sets.bound(identity),
            FrameSize().bound(identity),
            RoutingRow.bound(identity),
            QueueRun.record.attachment.bound(identity),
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
        staged = (self.render,) if isinstance(self.render, StagedRender) else ()
        return (self.record, QUEUES, RENDER_ORIGINS, *self.sets.prerequisites, FrameSize.attachment, *RoutingRow.prerequisites, *staged)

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

# --- [HELPERS]


def no_trailing(command: str, trailing: tuple[str, ...]) -> Outcome[None]:
    """Refuses trailing arguments a command takes none of."""
    return Error(Fault.of(Reason.OUTSIDE, command, trailing, member="no trailing arguments")) if trailing else Ok(None)


def job_path(dispatcher: Dispatcher, scene: bpy.types.Scene) -> Outcome[OutputPath]:
    """Returns the output path a scene's job copy holds, absent fault for a scene no job wrote."""
    scope = dispatcher.routing.pathed.stored
    return scope.read(scene).bind(lambda found: found.to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=scope.name)))


def blend_digest(path: Path) -> bytes:
    """Computes SHA-256 digest of a snapshot blend file via stdlib `hashlib.file_digest`."""
    with path.open("rb") as stream:
        return file_digest(stream, "sha256").digest()


# --- [DISPATCH]


def dispatch(dispatcher: Dispatcher, call: Call[Dispatch]) -> Outcome[Done]:
    """Audits the file and Blender 5.4 scene preflight invariants, plans jobs, writes their files in a background process, and sends the queue."""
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
            pathed.path(scene, day).bind(partial(templated, scene=scene, frames=frames, layer=scope.layer)),
            option.of_optional(scope.layer).map(lambda name: layer_of(scene, name).map(lambda _: None)).default_value(Ok(None)),
            preflight_scene(scene, framing=dispatcher.framed.read(scene)),
        ).map(lambda _: None)

    def planned(plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager, host_preferences: bpy.types.Preferences) -> Outcome[Done]:
        return paired(file_audit(), accumulated(scene_of(scope.scene).bind(partial(audited, scope)) for scope in plan.scopes)).bind(
            lambda _: launched(dispatcher, plan, preferences, manager, host_preferences.filepaths.render_output_directory)
        )

    return joined(
        planned,
        dispatcher.planned(context, call.properties, moment, revising=dispatcher.preparing),
        dispatcher.preference.read(identity),
        rooted(bpy.types.WindowManager, context),
        rooted(bpy.types.Preferences, context),
    ).bind(lambda done: dispatcher.watched().map(lambda _: done))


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
                .bind(lambda _: RecordFile(path=host.path(stem, RunFile.PLAN), decoder=PLAN_DECODER).written(plan))
                .bind(lambda _: host.pruned(lambda keys: (stem, *tuple(key for key in keys if key != stem)[: preferences.kept - 1])))
                .bind(lambda _: assigned(queued, {("plan",): stem}))
                .bind(lambda _: host.launch(host.argv(RunCommand.PREPARE, arguments, Some(str(capture))), detached=True))
            )
            return retained(child, rollback).map(partial(state.started, arguments)).map(reported)

    def reported(_: None) -> Done:
        identity.telemetry.logger.info("Plan sent", plan=stem, jobs=len(plan.scopes))
        return Done(notes=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {identity.telemetry.logs}"),))

    return arguments.capture.to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.data, member="source blend")).bind(lambda capture: state.cancel().bind(lambda _: captured(capture)))


# --- [PREPARATION]


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments, trailing: tuple[str, ...]) -> Outcome[int]:
    """Writes each scope's job file and records its submission or refusal."""
    capture = arguments.capture.default_with(lambda: Path(bpy.data.filepath))
    source = Path(arguments.source or bpy.data.filepath).absolute()
    arguments = msgspec.structs.replace(arguments, source=str(source))
    staging = arguments.staging(source)
    host = dispatcher.state.host

    def configure() -> Outcome[None]:
        return (
            option
            .of_optional(arguments.output_directory)
            .map(lambda directory: rooted(bpy.types.Preferences, bpy.context).bind(lambda preferences: assigned(preferences.filepaths, {("render_output_directory",): directory})))
            .default_value(Ok(None))
        )

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        if dispatcher.temporal.is_some() and any(scope.prerequisites and scope.raw_source is None for scope in plan.scopes):
            return Error(Fault.of(Reason.OUTSIDE, capture, member="dispatch a new temporal queue from the source blend file"))
        return reserved(plan, dispatcher.routing.pathed, source=Some(source)).bind(
            lambda held: accumulated(snapshot_job(dispatcher, capture, source, staging, held.moment.astimezone().date(), part, scope) for part, scope in enumerate(held.scopes))
        )

    def sent(jobs: tuple[Job, ...]) -> Outcome[Path]:
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.identity.manifest.version)
        folder = staging.with_name(arguments.plan)
        receipt = RecordFile(path=host.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER)
        return (
            catch(staging.rename, exception=OSError)(folder)
            .map_error(partial(Fault.of, Reason.UNWRITABLE, folder))
            .bind(lambda _: arguments.target.sent(queue, host))
            .bind(lambda issued: receipt.written(Sent(queue=queue, target=arguments.target, issued=(issued,))))
        )

    def refused(faults: Faults) -> Outcome[Path]:
        return dispatcher.state.refused(arguments.plan, Refused(messages=tuple(fault.message for fault in faults))).bind(lambda _: Error(faults))

    def held() -> Outcome[int]:
        with ExitStack() as cleanup:
            cleanup.callback(dispatcher.identity.telemetry.reported(arguments.released))
            return (
                no_trailing(RunCommand.PREPARE, trailing)
                .bind(lambda _: configure())
                .bind(lambda _: RecordFile(path=host.path(arguments.plan, RunFile.PLAN), decoder=PLAN_DECODER).read())
                .bind(planned)
                .bind(sent)
                .or_else_with(refused)
                .map(lambda _: 0)
            )

    return leased(host.lease(arguments.plan), held)


def snapshot_job(dispatcher: Dispatcher, capture: Path, source: Path, staging: Path, day: datetime.date, part: int, scope: JobScope, /) -> Outcome[Job]:
    def opened(scene: bpy.types.Scene) -> Outcome[Job]:
        def located(active: bpy.types.ViewLayer) -> Outcome[Job]:
            seq.iter(assign_use)(solo_uses(active) if scope.layer is not None else ())
            with bpy.context.temp_override(view_layer=active):
                return dispatcher.framed.grown(scene).bind(
                    lambda framing: dispatcher.routing.pathed.path(scene, day, Some(source)).bind(lambda path: write_job(dispatcher, scene, active, source, staging, part, scope, path, framing[1]))
                )

        with bpy.context.temp_override(scene=scene):
            camera = scope.camera
            return (
                option
                .of_optional(scope.values)
                .map(lambda snapshot: snapshot.apply(scene).outcome)
                .default_value(Ok(None))
                .bind(
                    lambda _: (
                        assigned(scene, {("camera",): IdName(name=camera.camera), **{("timeline_markers", index, "camera"): None for index in range(len(scene.timeline_markers))}})
                        if isinstance(camera, FixedCamera)
                        else Ok(None)
                    )
                )
                .bind(lambda _: layer_of(scene, scope.layer) if scope.layer is not None else rooted(bpy.types.ViewLayer, bpy.context))
                .bind(located)
            )

    return called(bpy.ops.wm.open_mainfile, {"filepath": str(capture)}).bind(lambda _: scene_of(scope.scene)).bind(opened)


def write_job(
    dispatcher: Dispatcher, scene: bpy.types.Scene, active: bpy.types.ViewLayer, source: Path, staging: Path, part: int, scope: JobScope, path: OutputPath, pixels: tuple[int, int], /
) -> Outcome[Job]:
    version = scope.version
    numbers = {**path.fields.numbers, NumberKey.VERSION: version} if version is not None else path.fields.numbers
    selected = msgspec.structs.replace(path, fields=msgspec.structs.replace(path.fields, numbers=numbers)).copied
    camera = scope.camera.camera if isinstance(scope.camera, FixedCamera) else None
    name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, scope.layer, camera) if held is not None)
    take = f" v{version}" if scope.raw_frames or scope.raw_source is not None else ""
    file = staging / f"{part}_{name}{take}.blend"

    def routed(placed: OutputPath) -> Outcome[Job]:
        if scope.raw_source is not None:
            scope_effect_outputs(dispatcher, scene)
        layers = used(scene)
        counts = tuple(count for held in layers for count in samples(scene, held).to_list())
        descriptors = PassFlags.of().every
        passes = tuple(sorted({rna(descriptor.path) for held in layers for _, descriptor in descriptors for owner in struct_at(held, descriptor.owner).to_list() if descriptor.read(owner) is True}))

        def inventoried(texts: tuple[str, ...], digest: bytes, *, extension_render: bool) -> Job:
            return Job(
                file=str(staging.with_name(staging.name.removeprefix(".")) / file.name),
                digest=digest,
                scene=scene.name,
                layer=scope.layer,
                engine=scene.render.engine,
                frames=ranged(scene),
                camera=scope.camera,
                pixels=pixels,
                samples=sum(counts) if counts and len(counts) == len(layers) else None,
                output_root=str(placed.base),
                outputs={output: posixpath.join(placed.root, template) for output, template in zip(Output, texts, strict=True)},
                passes=passes,
                whole_output=scene.render.is_movie_format and scene.render.save_output,
                prerequisites=scope.prerequisites,
                raw_frames=scope.raw_frames,
                raw_source=scope.raw_source,
                snapshot_root=str(source.parent) if source.parent != placed.base else None,
                extension_render=extension_render,
            )

        renderer = dispatcher.render
        identity = dispatcher.identity
        staged = renderer.targets(identity, scene).map(bool) if isinstance(renderer, StagedRender) else Ok(renderer is not native)
        extension = staged.bind(lambda required: Ok(True) if required else RENDER_ORIGINS[identity].finishes_animation(scene, identity))
        return extension.bind(
            lambda required: saved(file, bpy.ops.wm.save_as_mainfile, copy=True, compress=True, relative_remap=True).bind(
                lambda written: combined(
                    partial(inventoried, extension_render=required),
                    accumulated(placed.text(active.name, output) for output in Output),
                    catch(blend_digest, exception=OSError)(written).map_error(partial(Fault.of, Reason.UNREADABLE, written)),
                )
            )
        )

    return dispatcher.routing.placed(scene, selected).bind(routed)


def scope_effect_outputs(dispatcher: Dispatcher, scene: bpy.types.Scene, /) -> None:
    formatter = Formatter()
    managed = dispatcher.routing.held(scene).to_optional()
    effects = nested(entry.node_group for entry in scene.compositor_effects if entry.enable_for_render and entry.node_group is not None and entry.node_group != managed)

    def scoped(node: bpy.types.CompositorNodeOutputFile) -> None:
        templates = catch(lambda: (*formatter.parse(node.directory), *formatter.parse(node.file_name)), exception=ValueError)().default_value(())
        if ("blend_name", "", None) not in (piece[1:] for piece in templates):
            node.directory = posixpath.join(node.directory, "{blend_name}")

    seq.iter(scoped)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))


# --- [RENDERING]


def render_frames(
    dispatcher: Dispatcher,
    scene: bpy.types.Scene,
    numbers: tuple[int, ...],
    consumed: Callable[[tuple[int, ...], datetime.timedelta], Outcome[None]] = lambda _frames, _elapsed: Ok(None),
    *,
    base: Path | None = None,
    layer: Option[str] = NOTHING,
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None,
) -> Outcome[None]:
    """Renders a movie as one output or delivers an image sequence frame by frame."""
    call = RenderCall(animation=True, layer=layer, review=False, raw=raw)
    renderer = dispatcher.render.rendered if isinstance(dispatcher.render, StagedRender) else dispatcher.render

    def render(request: RenderCall, batch: tuple[int, ...]) -> Outcome[None]:
        started = time.monotonic()
        return (
            renderer(dispatcher.identity, scene, request)
            .filter_with(lambda status: "FINISHED" in status, lambda status: Fault.of(Reason.FAILED, scene, sorted(status), member="animation render"))
            .bind(lambda _: consumed(batch, datetime.timedelta(seconds=time.monotonic() - started)))
        )

    match scene.render.is_movie_format and scene.render.save_output:
        case True if numbers != tuple(ranged(scene).numbers):
            return Error(Fault.of(Reason.OUTSIDE, scene, numbers, member="the complete movie frame range"))
        case True:
            batches = iter(((call, numbers),))
        case False:
            batches = ((msgspec.structs.replace(call, frame_start=Some(number), frame_end=Some(number)), (number,)) for number in numbers)

    placed = dispatcher.routing.pathed.path(scene, today()).bind(lambda path: dispatcher.routing.placed(scene, path.rerooted(base.absolute()))) if base is not None else Ok(None)
    return placed.bind(lambda _: each(lambda batch: render(*batch), batches))


def commanded(dispatcher: Dispatcher, arguments: Run | RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders pending queue frames or the requested scene frames under an output root."""
    match arguments, trailing:
        case Run() as run, _:
            return (
                no_trailing(RunCommand.RENDER, trailing)
                .bind(lambda _: joined(partial(render_queue, dispatcher, run), run.inventory.read(), dispatcher.preference.read(dispatcher.identity)))
                .map(lambda _: 0)
            )
        case RenderFrames(scene=name, frames=numbers), (output_root,):
            return scene_of(name).bind(lambda scene: render_frames(dispatcher, scene, numbers, base=Path(output_root))).map(lambda _: 0)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


def render_queue(dispatcher: Dispatcher, run: Run, queue: RenderQueue, preferences: QueuePreferences, /) -> Outcome[None]:
    identity = dispatcher.identity
    host = dispatcher.state.host
    records = run.progress(queue, host)

    def append(part: int, frames: tuple[int, ...], elapsed: datetime.timedelta) -> Outcome[None]:
        per_frame = elapsed / len(frames)
        job = queue.jobs[part]

        def store(prior: Progress) -> Outcome[None]:
            progress = msgspec.structs.replace(prior, marks=(*prior.marks, *(FrameTime(job=part, frame=frame, elapsed=per_frame) for frame in frames)))
            completed = not progress.unfinished(job, part)
            cleaned = scene_of(job.scene).bind(partial(clear_render, dispatcher, job)) if completed else Ok(None)
            return cleaned.bind(lambda _: records.written(progress)).map(lambda _: forecast(prior, progress))

        def forecast(prior: Progress, progress: Progress) -> None:
            seen = {held.job for held in prior.marks}
            if part not in seen and len(seen) + 1 == len(queue.jobs):
                seq.iter(lambda held: identity.telemetry.faulted(dispatcher.posted(preferences.listener, Estimated(forecast=held))))(
                    progress.forecast(queue, datetime.datetime.now(datetime.UTC)).to_list()
                )

        return records.read().bind(store)

    def execute(progress: Progress) -> Outcome[None]:
        steps = progress.awaiting(queue)
        match steps:
            case ((part, _), *_):
                job = queue.jobs[part]
                return joined(
                    lambda scene, raw: render_frames(dispatcher, scene, tuple(frame for _, frame in steps), partial(append, part), layer=option.of_optional(job.layer), raw=raw),
                    scene_of(job.scene),
                    replay_source(dispatcher, queue, job),
                )
            case _:
                return Ok(None)

    return supervision.worked(run, queue, host, execute)


def clear_render(dispatcher: Dispatcher, job: Job, scene: bpy.types.Scene, /) -> Outcome[None]:
    return (
        Ok(None)
        if scene.render.is_movie_format or (not scene.render.use_compositing and (job.raw_frames or job.raw_source is not None))
        else job_path(dispatcher, scene).bind(lambda path: path.removed(scene, job.frames.numbers))
    )


def replay_source(dispatcher: Dispatcher, queue: RenderQueue, job: Job, /) -> Outcome[Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None]:
    match job.raw_source:
        case None if job.prerequisites and dispatcher.temporal.is_some():
            return Error(Fault.of(Reason.OUTSIDE, job.file, member="dispatch a new temporal queue from the source blend file"))
        case None:
            return Ok(RawStore(job=job, identity=dispatcher.identity).available if job.raw_frames else None)
        case producer:
            return dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, job.file, member="temporal reconstruction")).map(
                RawStore(job=queue.jobs[producer], identity=dispatcher.identity).following
            )


# --- [SUPERVISION]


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
                no_trailing(RunCommand.SUPERVISE, trailing).bind(lambda _: paired(local.inventory.read(), dispatcher.preference.read(identity))).bind(lambda pair: ran(local, *pair)).map(lambda _: 0)
            )


# --- [RUN_CONTROL]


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

    return joined(resent, dispatcher.local_run(call.context), dispatcher.preference.read(call.identity)).bind(lambda done: dispatcher.watched().map(lambda _: done))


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
            .map(lambda run: dispatcher.state.host.path(run.stem, RunFile.LOG))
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


# --- [SETUP]


def pack(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Starts packing the saved session file and its dependencies through the optional pack extra."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()

    def started(module: ModuleType, target: Path) -> Outcome[Done]:
        packing: Callable[[Path, Callable[[Outcome[Pack]], Outcome[None]]], Outcome[Pending[Pack]]] = module.packing

        def finished(packed: Outcome["Pack"]) -> Outcome[None]:
            def recorded(held: "Pack") -> Outcome[None]:
                call.identity.telemetry.logger.info("Asset pack written", blend=str(held.blend), files=held.transferred)
                return accumulated(Error((found,)) for found in held.skipped).map(lambda _: None)

            return packed.bind(recorded)

        return packing(target, finished).bind(call.identity.scheduler.queued).map(lambda _: Done(notes=(("INFO", f"Packing into {target}"),)))

    return (
        catch(importlib.import_module, exception=ImportError)("...files.packing", __package__)
        .map_error(partial(Fault.of, Reason.UNMET, "Asset packing", member="rasm-extension[pack] optional extra"))
        .bind(
            lambda module: (
                rooted(bpy.types.Scene, call.context)
                .bind(lambda scene: dispatcher.routing.pathed.path(scene, moment.date()))
                .bind(lambda path: started(module, path.base / "packs" / f"{Path(bpy.data.filepath).stem}_{moment:%Y%m%d-%H%M%S}"))
            )
        )
    )


def post_test_notice(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Posts a test notice to the listener topic."""
    return dispatcher.preference.read(call.identity).bind(lambda preferences: dispatcher.posted(preferences.listener, Test())).map(lambda _: Done(notes=(("INFO", "Notice posted"),)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueRun"]
