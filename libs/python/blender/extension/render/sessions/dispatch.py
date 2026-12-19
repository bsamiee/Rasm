"""Render queue registration, dispatch, background preparation, frame execution, supervision, and optional asset packing."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
import datetime
from functools import cached_property, partial
from hashlib import file_digest
import importlib
from itertools import groupby
from pathlib import Path
import posixpath
from string import Formatter
import subprocess
import time
from types import ModuleType
from typing import ClassVar, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Seq, seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Faults, joined, Outcome, paired, Reason, typed
from rasm.records.fields import label
from rasm.records.stores import content_hash, RecordFile, removed
from rasm.rendering.batch import supervision
from rasm.rendering.batch.control import leased, Request
from rasm.rendering.batch.host import Program, RunCommand, RunFile
from rasm.rendering.batch.notices import Cancelled, Completed, Estimated, Failed, Started, Test
from rasm.rendering.batch.power import awake, shutdown
from rasm.rendering.batch.processes import reaped
from rasm.rendering.batch.queue import Ending, FixedCamera, FrameTime, Job, Liveness, MarkedCamera, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderFrames, RenderQueue
from rasm.rendering.batch.supervision import Run, supervise
from rasm.rendering.batch.targets import JobFile, Renderon
from rasm.rendering.outputs import NumberKey, Output

from ...commands.invocations import Popup
from ...commands.native import called
from ...commands.operators import BoundBody, Call, confirmed, Done, Empty, Operator
from ...data.ids.references import IdName
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, Startup
from ...data.lifecycle.registries import CliCommand
from ...data.rna.paths import rna, rooted, struct_at
from ...data.rna.snapshots import assigned, Snapshot
from ...files.sessions import saved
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
from ..outputs.paths import OutputPath
from ..outputs.results import RENDER_ORIGINS
from .engine import Tile
from .execution import native, Render, RenderCall, samples
from .planning import (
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
    Refused,
    REFUSED_DECODER,
    reserved,
    scene_of,
    Sent,
    SENT_DECODER,
    Temporal,
)
from .preflight import file_audit, Preflight, preflight_scene, templated
from .raw import RawStore
from .sets import RenderSet

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

    from ...files.packing import Pack, Packing

# --- [SERVICES] -------------------------------------------------------------------------


class QueueRun[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render queue commands, status timer, section with its progress row, and the preference its setup commands sit beside, each frame running through `render` and each plan revised through `planning`."""

    # --- [STATE]

    sets: RenderSet[C]
    render: Render = native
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
            def counted(plan: Plan, preferences: QueuePreferences) -> Outcome[tuple[str, ...]]:
                def counted_frames(frames: tuple[range, ...]) -> tuple[str, ...]:
                    extra = sum(len(set(scope.raw_frames).difference(numbers)) for scope, numbers in zip(plan.scopes, frames))
                    return (
                        type(preferences.target).__name__,
                        f"{len(plan.scopes)} jobs, {sum(map(len, frames))} delivery frames",
                        *((f"{extra} additional temporal source renders",) if extra else ()),
                    )

                return accumulated(scene_of(scope.scene).map(lambda scene: ranged(scene).numbers) for scope in plan.scopes).map(counted_frames)

            return joined(counted, dispatcher.planned(context, properties, datetime.datetime.now(datetime.UTC), revising=dispatcher.planning), dispatcher.preference.read(dispatcher.identity))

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
            remaining, phase = progress.remaining(sent.queue), progress.phase(beat, now, stale, owned=active)
            finish = progress.forecast(sent.queue, now).bind(lambda forecast: forecast.finish).map(lambda moment: f"finishing {moment.astimezone():%H:%M}").to_list()
            return " · ".join((*(sent.queue.jobs[part].title for part, _ in remaining[:1]), label(phase.name.lower()), *finish)), float(progress.done(sent.queue))

        def issued(sent: Sent) -> tuple[str, float]:
            exported = (isinstance(sent.target, JobFile) and sent.target.command is None) or (isinstance(sent.target, Renderon) and sent.target.executable is None)
            status = bpy.app.translations.pgettext_iface("Exported") if exported else bpy.app.translations.pgettext_iface("Submitted")
            return " · ".join((label(type(sent.target).__name__), status, *sent.issued)), 0.0

        def work(held: Observed, stale: datetime.timedelta) -> tuple[tuple[str, float], ...]:
            return held.sent.map(lambda sent: (held.progress.map(lambda pair: local(sent, pair[0], pair[1], stale, active=held.active)).default_with(partial(issued, sent)),)).default_with(
                lambda: () if held.refused else ((bpy.app.translations.pgettext_iface("Preparing"), 0.0),)
            )

        runs = (
            identity.telemetry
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
            preflight_scene(scene),
        ).map(lambda _: None)

    def written(plan: Plan, preferences: QueuePreferences, manager: bpy.types.WindowManager) -> Outcome[Done]:
        stem = content_hash(Plan, plan).hex()
        host = dispatcher.host
        arguments = PrepareArguments(plan=stem, target=preferences.target, source=bpy.data.filepath)
        queued = dispatcher.queued.struct(manager)

        def captured(capture: Path) -> Outcome[Done]:
            with ExitStack() as cleanup:

                def staged(_: None) -> Outcome[Path]:
                    cleanup.callback(lambda: identity.telemetry.faulted(arguments.released()))
                    return saved(capture, bpy.ops.wm.save_as_mainfile, copy=True, compress=True, relative_remap=True)

                def submitted(_: Path) -> Outcome[Done]:
                    with ExitStack() as restore:

                        def started(child: subprocess.Popen[bytes]) -> Done:
                            dispatcher.state.started(arguments, child)
                            restore.pop_all()
                            cleanup.pop_all()
                            identity.telemetry.logger.info("Plan sent", plan=stem, jobs=len(plan.scopes))
                            return Done(notes=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {identity.telemetry.logs}"),))

                        restore.callback(lambda: identity.telemetry.faulted(assigned(queued, {("plan",): prior})))
                        return assigned(queued, {("plan",): stem}).bind(lambda _: host.launch(host.argv(RunCommand.PREPARE, arguments, Some(str(capture))), detached=True)).map(started)

                prior = queued.plan
                return (
                    catch(capture.parent.mkdir, exception=OSError)()
                    .map_error(partial(Fault.of, Reason.UNWRITABLE, capture.parent))
                    .bind(staged)
                    .bind(lambda _: RecordFile(path=host.path(stem, RunFile.PLAN), decoder=PLAN_DECODER).written(plan))
                    .bind(lambda record: host.pruned(lambda keys: (stem, *tuple(key for key in keys if key != stem)[: preferences.kept - 1])).map(lambda _: record))
                    .bind(submitted)
                )

        return arguments.capture.to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.data, member="source blend")).bind(captured)

    return joined(
        lambda planned, preference, window_manager: paired(file_audit(), accumulated(scene_of(scope.scene).bind(partial(audited, scope)) for scope in planned.scopes)).bind(
            lambda _: written(planned, preference, window_manager)
        ),
        dispatcher.planned(context, call.properties, moment, revising=dispatcher.preparing),
        dispatcher.preference.read(identity),
        rooted(bpy.types.WindowManager, context),
    ).bind(lambda done: dispatcher.watched().map(lambda _: done))


# --- [PREPARATION]


def prepared(dispatcher: Dispatcher, arguments: PrepareArguments, trailing: tuple[str, ...]) -> Outcome[int]:
    """Writes each scope's job file, sends the queue, and stores the `Sent` record beside the plan, a `Refused` record on a fault."""
    capture = arguments.capture.default_with(lambda: Path(bpy.data.filepath))
    source = option.of_optional(arguments.source).map(Path)

    def job(scope: JobScope, plan: Plan, part: int) -> Outcome[Job]:
        day = plan.moment.astimezone().date()

        def written(scene: bpy.types.Scene, path: OutputPath, pixels: tuple[int, int]) -> Outcome[Job]:
            layers = used(scene)
            camera = (scope.camera.camera,) if isinstance(scope.camera, FixedCamera) else ()
            name = " ".join(bpy.path.clean_name(held) for held in (scope.scene, *option.of_optional(scope.layer).to_list(), *camera))
            take = f" v{scope.version}" if scope.raw_frames or scope.raw_source is not None else ""
            snapshot_root = option.of_optional(bpy.data.project).map(lambda current: Path(current.root_path)).filter(lambda root: not path.base.resolve().is_relative_to(root.resolve()))
            file = snapshot_root.default_value(path.base) / "snapshots" / arguments.plan / f"{part}_{name}{take}.blend"
            outputs = (
                option
                .of_optional(scope.layer)
                .map(Ok)
                .default_with(lambda: rooted(bpy.types.ViewLayer, bpy.context).map(lambda active: active.name))
                .bind(lambda layer: accumulated(path.text(layer, output) for output in Output))
                .map(lambda texts: dict(zip(Output, (posixpath.join(path.root, text) for text in texts))))
            )
            passes = tuple(
                sorted({rna(descriptor.path) for held in layers for _, descriptor in PassFlags.of().every for owner in struct_at(held, descriptor.owner).to_list() if bool(descriptor.read(owner))})
            )
            counts = tuple(count for held in layers for count in samples(scene, held).to_list())

            def made(saved_file: Path, texts: dict[Output, str], digest: bytes) -> Job:
                return Job(
                    file=str(saved_file),
                    digest=digest,
                    scene=scene.name,
                    layer=scope.layer,
                    engine=scene.render.engine,
                    frames=ranged(scene),
                    camera=scope.camera,
                    pixels=pixels,
                    samples=sum(counts) if counts and len(counts) == len(layers) else None,
                    output_root=str(path.base),
                    outputs=texts,
                    passes=passes,
                    prerequisites=scope.prerequisites,
                    raw_frames=scope.raw_frames,
                    raw_source=scope.raw_source,
                    snapshot_root=snapshot_root.map(str).to_optional(),
                )

            def recorded(saved_file: Path) -> Outcome[Job]:
                digest = catch(blend_digest, exception=OSError)(saved_file).map_error(partial(Fault.of, Reason.UNREADABLE, saved_file))
                return combined(partial(made, saved_file), outputs, digest)

            snapshots.callback(lambda: dispatcher.identity.telemetry.faulted(removed(file)))
            return saved(file, bpy.ops.wm.save_as_mainfile, copy=True, compress=True, relative_remap=True).bind(recorded)

        def opened(scene: bpy.types.Scene) -> Outcome[Job]:
            with bpy.context.temp_override(scene=scene):
                camera = (
                    Snapshot
                    .of(bpy.types.Scene, {("camera",): IdName(name=scope.camera.camera), **{("timeline_markers", index, "camera"): None for index in range(len(scene.timeline_markers))}})
                    .apply(scene)
                    .outcome
                    if isinstance(scope.camera, FixedCamera)
                    else Ok(None)
                )
                values = option.of_optional(scope.values).map(lambda snapshot: snapshot.apply(scene).outcome).default_value(Ok(None))

                def placed(path: OutputPath) -> Outcome[OutputPath]:
                    version = scope.version
                    selected = msgspec.structs.replace(path, fields=msgspec.structs.replace(path.fields, numbers={**path.fields.numbers, NumberKey.VERSION: version})) if version is not None else path
                    return dispatcher.routing.placed(scene, selected.copied)

                def routed(path: OutputPath) -> OutputPath:
                    formatter = Formatter()
                    managed = dispatcher.routing.held(scene).to_optional()
                    effects = nested(entry.node_group for entry in scene.compositor_effects if entry.enable_for_render and entry.node_group is not None and entry.node_group != managed)

                    def scope_output(node: bpy.types.CompositorNodeOutputFile) -> None:
                        templates = catch(lambda: (*formatter.parse(node.directory), *formatter.parse(node.file_name)), exception=ValueError)().default_value(())
                        match ("blend_name", "", None) in ((field, spec, conversion) for _, field, spec, conversion in templates):
                            case False:
                                node.directory = posixpath.join(node.directory, "{blend_name}")
                            case True:
                                pass

                    seq.iter(scope_output)(node for tree in effects for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))
                    return path

                def located(active: bpy.types.ViewLayer, uses: tuple[tuple[bpy.types.ViewLayer, bool], ...]) -> Outcome[Job]:
                    seq.iter(assign_use)(uses)
                    with bpy.context.temp_override(view_layer=active):
                        return (
                            dispatcher.framed
                            .grown(scene)
                            .bind(lambda framed: dispatcher.routing.pathed.path(scene, day, source).bind(placed).map(lambda path: (routed(path) if scope.raw_source is not None else path, framed[1])))
                            .bind(lambda parts: written(scene, *parts))
                        )

                chosen = (
                    option
                    .of_optional(scope.layer)
                    .map(lambda name: layer_of(scene, name).map(lambda found: (found, solo_uses(found))))
                    .default_with(lambda: rooted(bpy.types.ViewLayer, bpy.context).map(lambda active: (active, ())))
                )
                return paired(camera, values, chosen).bind(lambda parts: located(*parts[2]))

        return called(bpy.ops.wm.open_mainfile, {"filepath": str(capture)}).bind(lambda _: scene_of(scope.scene)).bind(opened)

    def sent(jobs: tuple[Job, ...]) -> Outcome[Sent]:
        queue = RenderQueue(jobs=jobs, blender=bpy.app.version_string, extension=dispatcher.identity.manifest.version)
        snapshots.pop_all()

        def recorded(issued: str) -> Outcome[Sent]:
            dispatcher.identity.telemetry.logger.info("Queue sent", issued=issued)
            record = Sent(queue=queue, target=arguments.target, issued=(issued,))
            return RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER).written(record).map(lambda _: record)

        return arguments.target.sent(queue, dispatcher.host).bind(recorded)

    def planned(plan: Plan) -> Outcome[tuple[Job, ...]]:
        pending = (
            reserved(plan, dispatcher.routing.pathed, source=source)
            if dispatcher.temporal.is_none() or all(not scope.prerequisites or scope.raw_source is not None for scope in plan.scopes)
            else Error(Fault.of(Reason.OUTSIDE, capture, member="dispatch a new temporal queue from the source blend file"))
        )
        return pending.bind(lambda held: accumulated(job(scope, held, part) for part, scope in enumerate(held.scopes)))

    def refused(faults: Faults) -> Outcome[Sent]:
        record = Refused(messages=tuple(fault.message for fault in faults))
        return RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.REFUSED), decoder=REFUSED_DECODER).written(record).bind(lambda _: Error(faults))

    with ExitStack() as cleanup, ExitStack() as snapshots:
        cleanup.callback(lambda: dispatcher.identity.telemetry.faulted(arguments.released()))
        return leased(
            dispatcher.host.lease(arguments.plan),
            lambda: (
                no_trailing(RunCommand.PREPARE, trailing)
                .bind(lambda _: RecordFile(path=dispatcher.host.path(arguments.plan, RunFile.PLAN), decoder=PLAN_DECODER).read())
                .bind(planned)
                .bind(sent)
                .or_else_with(refused)
                .map(lambda _: 0)
            ),
        )


# --- [RENDERING]


def render_frames[T](
    dispatcher: Dispatcher,
    scene: bpy.types.Scene,
    numbers: tuple[int, ...],
    consumed: Callable[[int, datetime.timedelta], Outcome[T]],
    base: Option[Path] = NOTHING,
    *,
    layer: Option[str] = NOTHING,
    raw: Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]] | None = None,
) -> Outcome[tuple[T, ...]]:
    """Renders and consumes each frame through the call's own frame range."""

    def frame(number: int) -> Outcome[T]:
        started = time.monotonic()
        call = RenderCall(animation=True, layer=layer, frame_start=Some(number), frame_end=Some(number), review=False, raw=raw)
        return dispatcher.render(dispatcher.identity, scene, call).bind(lambda _: consumed(number, datetime.timedelta(seconds=time.monotonic() - started)))

    def step(remaining: Iterator[int] | None) -> Option[tuple[Outcome[T], Iterator[int] | None]]:
        match remaining:
            case None:
                return NOTHING
            case _:
                return option.of_optional(next(remaining, None)).map(frame).map(lambda rendered: (rendered, remaining if rendered.is_ok() else None))

    return (
        job_path(dispatcher, scene)
        .bind(lambda original: base.map(lambda root: dispatcher.routing.placed(scene, original.rerooted(root)).map(lambda _: None)).default_value(Ok(None)))
        .bind(lambda _: accumulated(Seq.unfold(step, iter(numbers))))
    )


def commanded(dispatcher: Dispatcher, arguments: Run | RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
    """Renders pending queue frames or the requested scene frames under an output root."""

    def rendered(run: Run) -> Outcome[tuple[FrameTime, ...]]:
        identity = dispatcher.identity

        def ran(queue: RenderQueue, preferences: QueuePreferences) -> Outcome[tuple[FrameTime, ...]]:
            key = run.key_for(queue, dispatcher.host)
            records = RecordFile(path=dispatcher.host.path(key.hex(), RunFile.PROGRESS), decoder=PROGRESS_DECODER)
            holding = frozenset(part for part, job in enumerate(queue.jobs) if job.frames.numbers)

            def finished(progress: Progress, mark: FrameTime) -> Outcome[FrameTime]:
                before = frozenset(held.job for held in progress.marks[:-1])
                job = queue.jobs[mark.job]

                def cleared(scene: bpy.types.Scene) -> Outcome[None]:
                    return (
                        Ok(None)
                        if not scene.render.use_compositing and (job.raw_frames or job.raw_source is not None)
                        else job_path(dispatcher, scene).bind(lambda path: path.removed(scene, job.frames.numbers))
                    )

                def posted(_: Path) -> FrameTime:
                    seq.iter(lambda forecast: identity.telemetry.faulted(dispatcher.posted(preferences.listener, Estimated(forecast=forecast))))(
                        progress.forecast(queue, datetime.datetime.now(datetime.UTC)).to_list() if holding.difference(before) == {mark.job} else ()
                    )
                    return mark

                cleanup = Ok(None) if progress.unfinished(job, mark.job) else scene_of(job.scene).bind(cleared)
                return cleanup.bind(lambda _: records.written(progress)).map(posted)

            def appended(mark: FrameTime) -> Outcome[FrameTime]:
                return records.read().bind(lambda held: finished(msgspec.structs.replace(held, marks=(*held.marks, mark)), mark))

            def runs(progress: Progress) -> Outcome[tuple[FrameTime, ...]]:
                match progress.awaiting(queue):
                    case ((part, _), *_) as steps:
                        job = queue.jobs[part]
                        match job.raw_source:
                            case None if job.prerequisites and dispatcher.temporal.is_some():
                                return Error(Fault.of(Reason.OUTSIDE, job.file, member="dispatch a new temporal queue from the source blend file"))
                            case None:
                                raw = Ok(RawStore(job=job, identity=identity).available if job.raw_frames else None)
                            case producer:
                                raw = dispatcher.temporal.to_result_with(lambda: Fault.of(Reason.ABSENT, job.file, member="temporal reconstruction")).map(
                                    lambda held: RawStore(job=queue.jobs[producer], identity=identity).following(held)
                                )
                        return joined(
                            lambda scene, raw_source: render_frames(
                                dispatcher,
                                scene,
                                tuple(frame for _, frame in steps),
                                lambda frame, elapsed: appended(FrameTime(job=part, frame=frame, elapsed=elapsed)),
                                layer=option.of_optional(job.layer),
                                raw=raw_source,
                            ),
                            scene_of(job.scene),
                            raw,
                        )
                    case _:
                        return Ok(())

            return supervision.worked(run, key, dispatcher.host, lambda: records.read().bind(runs))

        return joined(ran, RecordFile(path=Path(run.queue), decoder=RENDER_QUEUE_DECODER).read(), dispatcher.preference.read(identity))

    match arguments:
        case Run():
            return no_trailing(RunCommand.RENDER, trailing).bind(lambda _: rendered(arguments)).map(lambda _: 0)
        case RenderFrames(scene=name, frames=numbers):
            match trailing:
                case (output_root,):
                    return scene_of(name).bind(lambda scene: render_frames(dispatcher, scene, numbers, lambda _frame, _elapsed: Ok(None), Some(Path(output_root)))).map(lambda _: 0)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))


# --- [SUPERVISION]


def supervised(dispatcher: Dispatcher, run: Run | Program, trailing: tuple[str, ...]) -> Outcome[int]:
    """Supervises local render processes, sleep held off while the preferences keep the machine awake, posting notices, or runs another program under its run key to its exit."""
    identity, host = dispatcher.identity, dispatcher.host

    def ran(local: Run, queue: RenderQueue, preferences: QueuePreferences) -> Outcome[Progress]:
        key = local.key_for(queue, host)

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
            identity.telemetry.reported(dispatcher.posted)(preferences.listener, Failed(job=key.hex(), reason=" ".join(fault.message for fault in faults))).to_optional()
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
        case Run(queue=file) as local:
            return (
                no_trailing(RunCommand.SUPERVISE, trailing)
                .bind(lambda _: paired(RecordFile(path=Path(file), decoder=RENDER_QUEUE_DECODER).read(), dispatcher.preference.read(identity)))
                .bind(lambda pair: ran(local, *pair))
                .map(lambda _: 0)
            )


# --- [RUN_CONTROL]


def resume(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Renders the remaining frames of a stopped, failed, or canceled queue."""

    def resent(run: LocalRun, preferences: QueuePreferences) -> Outcome[Done]:
        phase = run.progress.phase(run.beat, datetime.datetime.now(datetime.UTC), preferences.stale, owned=run.active)
        resumable = Liveness.STOPPED, Ending.FAILED, Ending.CANCELLED
        return (
            run.command.started(run.queue, dispatcher.host).map(partial(reaped, Done(notes=(("INFO", str(dispatcher.host.path(run.command.stem, RunFile.LOG))),))))
            if phase in resumable
            else Error(Fault.of(Reason.OUTSIDE, dispatcher.host.path(run.command.stem, RunFile.PROGRESS), phase.name, member=", ".join(value.name for value in resumable)))
        )

    return joined(resent, dispatcher.local_run(call.context), dispatcher.preference.read(call.identity)).bind(lambda done: dispatcher.watched().map(lambda _: done))


def stop(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Stops the queue, terminates any in-flight preparation subprocess, and cancels active renders."""

    def preparing(faults: Faults) -> Outcome[Done]:
        match dispatcher.state.preparing:
            case Some((plan, _)) if dispatcher.state.terminate_preparing():
                record = Refused(messages=("Preparation stopped",))
                return RecordFile(path=dispatcher.host.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).written(record).map(lambda _: Done(notes=(("INFO", record.messages[0]),)))
            case _:
                return Error(faults)

    return (
        dispatcher
        .local_run(call.context)
        .bind(lambda run: run.progress.requested(Request.STOP).map(lambda _: Done(notes=(("INFO", f"Stop requested for {run.command.stem}"),))))
        .or_else_with(preparing)
    )


def open_log(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Opens the render log of the last sent queue, else the folder holding the logs of the `prepare` command its plan ran."""

    def opened(_plan: str) -> Outcome[Done]:
        log = (
            dispatcher.state.observed
            .bind(lambda held: held.sent)
            .bind(lambda record: record.local(dispatcher.host))
            .map(lambda run: dispatcher.host.path(run.stem, RunFile.LOG))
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
    return dispatcher.local_run(call.context).bind(lambda run: run.progress.requested(Request.CANCEL_SHUTDOWN).map(lambda _: Done(notes=(("INFO", "Shutdown canceled"),))))


# --- [SETUP]


def pack(dispatcher: Dispatcher, call: Call[Empty]) -> Outcome[Done]:
    """Starts packing the saved session file and dependencies via optional `rasm-extension[pack]` (`files.packing.Packing`)."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()

    def started(module: ModuleType, target: Path) -> Outcome[Done]:
        service: type[Packing] = module.Packing

        def finished(packed: Outcome["Pack"]) -> Outcome[None]:
            return packed.bind(lambda held: accumulated(Error((found,)) for found in held.skipped).map(lambda _: None))

        return service.started(target, Path(bpy.data.filepath).parent, finished).bind(call.identity.scheduler.queued).map(lambda _: Done(notes=(("INFO", f"Packing into {target}"),)))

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
