"""Commands of the render queue: send a plan, resume, stop and inspect a run, and take part in one from this machine."""

from collections.abc import Callable, Generator, Iterable, Mapping
import datetime
from functools import cached_property, partial, reduce
from itertools import groupby
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, TYPE_CHECKING

import bpy
from expression import Error, Ok, Option, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Layout
from rasm.addons.lifecycle.callbacks import Startup
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.registration.registries import CliCommand
from rasm.addons.settings.attachments import Attachment
from rasm.blend_files.packing import pack
from rasm.blend_files.paths import external_files
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.image_data.images import awaited_files
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, present, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.files import Update
from rasm.records.progress import continued
from rasm.render.capture.results import RENDERS
from rasm.render.execution.preflight import file_audit, Preflight, preflight, templated
from rasm.render.execution.render import NATIVE_RENDERER, RenderCall, Renderer
from rasm.render.files.controls import FileOutputs
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.jobs import captured_queue
from rasm.render.queues.plans import changed_scopes, JobScope, Plan, plan_scenes, QueueScope, ranged, scene_of, usual_frames
from rasm.render.queues.preferences import post_test_notice, QUEUE_PREFERENCES, QueuePreferences
from rasm.render.queues.sent import PrepareArguments, QUEUES, RunCommand, SentQueue
from rasm.render.queues.temporal import FollowUp
from rasm.render.queues.worker import FrameDelivery, open_batch, RenderFrames
from rasm.render.resolution.controls import FrameSize
from rasm.render.sets.controls import RenderSet
from rasm.render.view_layers.selection import layer_of
from rasm.render_jobs.queues.files import QueueFile, Watched
from rasm.render_jobs.queues.jobs import RenderQueue
from rasm.render_jobs.queues.notices import due_notice, Failed, Notice
from rasm.render_jobs.queues.progress import Progress, Status
from rasm.render_jobs.workers.batches import receive_batch
from rasm.render_jobs.workers.supervision import PowerOff, Run, supervise
from rasm.render_jobs.workers.targets import MachinePool, Submission, Target

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ICONS: Final[Mapping[Status, "rna_enums.IconItems"]] = MappingProxyType({Status.SUCCEEDED: "CHECKMARK", Status.FAILED: "ERROR", Status.RENDERING: "RENDER_ANIMATION", Status.WAITING: "TIME"})

# --- [TYPES] ----------------------------------------------------------------------------


class QueueChoice(bpy.types.PropertyGroup):
    """Queue a command acts on."""

    queue: Annotated[str, bpy.props.StringProperty(name="Queue", description="Key of the queue, the last one sent that the command fits when empty", options={"HIDDEN", "SKIP_SAVE"})]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SENT_QUEUES]


@Operator.of(QueueChoice, icon="PLAY", options=frozenset())
def resume_queue(call: Call[QueueChoice]) -> Outcome[Finished]:
    """Render what is left of a queue on its machines, starting those that have left it."""
    queues = QUEUES[call.addon]

    def resumed(held: SentQueue) -> Outcome[Finished]:
        match held.sent, held.file, held.run:
            case Submission(target=target) as sent, QueueFile() as file, Watched(queue=queue, progress=progress) if progress.remaining(queue):
                started = target.resume(file, queues.host) if isinstance(target, MachinePool) else file.resume().map(lambda _: sent)
                done = started.map(lambda submission: Finished(reports=(("INFO", submission.file), *(("WARNING", message) for message in submission.away))))
                return done.bind(lambda finished: queues.follow(again=held.folder.key).map(lambda _: finished))
            case _:
                return Error(Fault.of(Reason.ABSENT, held.plan.title, member="frames left to render"))

    return queues.chosen(call.properties.queue, lambda held: held.resumable(queues.timeout)).bind(resumed)


@Operator.of(QueueChoice, icon="CANCEL", options=frozenset())
def stop_queue(call: Call[QueueChoice]) -> Outcome[Finished]:
    """Stop a queue on every machine that renders it, or its preparation while that runs."""
    queues = QUEUES[call.addon]

    def stopped(held: SentQueue) -> Outcome[str]:
        match held.file, held.folder.key in queues.preparing:
            case QueueFile() as file, _:
                return file.stop().map(lambda _: f"Stop requested for {held.plan.title}")
            case _, True:
                return queues.cancel(held.folder.key).map(lambda _: f"{held.plan.title} is not sent")
            case _:
                return Error(Fault.of(Reason.ABSENT, held.plan.title, member="run or preparation of this session"))

    asked = queues.chosen(call.properties.queue, lambda held: held.pending(queues.timeout)).bind(stopped)
    return asked.bind(lambda text: queues.follow().map(lambda _: Finished(reports=(("INFO", text),))))


@Operator.of(QueueChoice, icon="TEXT", options=frozenset())
def open_queue_log(call: Call[QueueChoice]) -> Outcome[Finished]:
    """Open this machine's log of a queue, the folder with those of others where it renders none, or the logs of the extension for one that was never sent."""
    queues = QUEUES[call.addon]

    def opened(held: SentQueue) -> Outcome[Finished]:
        file = held.file
        path = call.addon.log.folder if file is None else own if (own := file.log(queues.host.machine)).is_file() else file.folder
        return call_operator(bpy.ops.wm.path_open, {"filepath": str(path)}).map(lambda _: Finished())

    return queues.chosen(call.properties.queue, lambda _: True).bind(opened)


@Operator.of(QueueChoice, icon="QUIT", options=frozenset())
def cancel_shutdown(call: Call[QueueChoice]) -> Outcome[Finished]:
    """Call off the shutdown of the machines that would follow a queue."""

    def kept(held: SentQueue) -> Outcome[Finished]:
        return present(held.plan.title, "run", held.file).bind(lambda file: file.keep_on()).map(lambda _: Finished(reports=(("INFO", "Shutdown canceled"),)))

    return QUEUES[call.addon].chosen(call.properties.queue, lambda held: held.file is not None).bind(kept)


@Operator.of(icon="PACKAGE", options=frozenset())
def pack_blend(call: Call) -> Generator[float, None, Outcome[Finished]]:
    """Pack the saved blend file and its dependencies beside the render outputs."""
    moment = datetime.datetime.now(datetime.UTC).astimezone()
    outputs = context_member(call.context, bpy.types.Scene).bind(lambda scene: ScenePaths.path(call.addon, scene, day=moment.date()))
    target = outputs.map(lambda path: path.base / "packs" / f"{Path(bpy.data.filepath).stem}_{moment:%Y%m%d-%H%M%S}")
    packed = yield from continued(target, lambda path: pack(path, optional=awaited_files().__contains__))
    return packed.map(lambda held: msgspec.structs.replace(Finished.wrote((held.blend,)), skipped=held.skipped))


# --- [AUDIT]


def changed_alone(addon: Addon, plan: Plan, /) -> Outcome[Plan]:
    """Leaves out of a plan what would come out as the queues of this folder last rendered it."""
    queues = QUEUES[addon]
    runs = tuple(held.run for held in (queues.queues or queues.listed(bpy.data.filepath)).values() if held.run is not None)
    changed = changed_scopes(plan.scopes, runs, framing=partial(FrameSize.framing, addon))
    return changed.filter_with(bool, lambda _: Fault.of(Reason.ABSENT, plan.title, member="change since the last finished queue")).map(lambda scopes: msgspec.structs.replace(plan, scopes=scopes))


def audited(addon: Addon, scope: JobScope, day: datetime.date, scene: bpy.types.Scene, /) -> Outcome[None]:
    """Checks what one job names and the scene it renders, before anything is saved."""
    frames = scope.frames or ranged(scene)
    gaps = (next(run) for missing, run in groupby(frames.numbers, key=lambda frame: scope.camera.at(frame).is_none()) if missing)
    bindings = (*(("job camera", name) for name in option.of_optional(scope.camera.camera).to_list()), *((f"marker at frame {marker.frame}", marker.camera) for marker in scope.camera.markers))
    return combined(
        accumulated((
            *(Error(Fault.of(Reason.ABSENT, scene, member=frame)) for frame in gaps),
            *(present(bpy.data.objects, name, bpy.data.objects.get(name)).bind(lambda found, binding=binding: typed(bpy.types.Camera, binding, found.data)) for binding, name in bindings),
        )),
        ScenePaths.path(addon, scene, day=day).bind(partial(templated, scene=scene, frames=frames, layer=scope.layer)),
        Ok(None) if scope.layer is None else layer_of(scene, scope.layer).map(lambda _: None),
        FrameSize.framing(addon, scene).bind(lambda framing: preflight(scene, framing=framing)),
    ).map(lambda *_: None)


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


# --- [SUPERVISION]


def supervised(addon: Addon, run: Run) -> Outcome[int]:
    """Renders a saved queue on this machine, sleep held off while the preferences keep it awake, posting the notices its own work calls for."""
    host = QUEUES[addon].host

    def rendered(preferences: QueuePreferences) -> Outcome[int]:
        def posted(notice: Notice) -> None:
            addon.log.faults(preferences.post(notice))

        def changed(queue: RenderQueue, update: Update[Progress]) -> None:
            seq.iter(posted)(due_notice(queue, update.before, update.after, datetime.datetime.now(datetime.UTC)).to_list())

        def refused(faults: Faults) -> Outcome[Progress]:
            if faults[0].reason is not Reason.LOCKED:
                posted(Failed(job=host.machine, reason=" ".join(fault.message for fault in faults)))
            return Error(faults)

        ended = supervise(run, host, changed=changed, awake=preferences.awake, power_off=PowerOff() if preferences.shutdown else None)
        return ended.or_else_with(refused).map(lambda progress: int(progress.ending is Status.FAILED))

    return QUEUE_PREFERENCES.read(addon).bind(rendered)


# --- [COMPOSITION] ----------------------------------------------------------------------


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
    key: ClassVar[Identifier] = QUEUE_PREFERENCES.key
    preference: ClassVar[Attachment[QueuePreferences]] = QUEUE_PREFERENCES
    resume: ClassVar[Operator[QueueChoice]] = resume_queue
    stop: ClassVar[Operator[QueueChoice]] = stop_queue
    open_log: ClassVar[Operator[QueueChoice]] = open_queue_log
    keep_on: ClassVar[Operator[QueueChoice]] = cancel_shutdown
    pack: ClassVar[Operator] = pack_blend
    test_notice: ClassVar[Operator] = post_test_notice

    # --- [SENDING]

    @cached_property
    def send(self) -> Operator[QueueScope]:
        """Command that plans and sends a queue, its dialog counting what the choices render. An open Edit Mode writes to its data before the dialog compares it, and again before a call without one."""

        def seeded(call: Call[QueueScope], _event: bpy.types.Event) -> Mapping[str, str]:
            call.addon.log.faults(call_operator(bpy.ops.ed.flush_edits, {}))
            return option.of_optional(call.context.scene).map(lambda scene: {"frames": usual_frames(scene).name}).default_value({})

        def summary(call: Call[QueueScope]) -> Outcome[str]:
            def counts(scope: JobScope) -> Outcome[tuple[int, int]]:
                return scene_of(scope.scene).map(lambda scene: (len(numbers := (scope.frames or ranged(scene)).numbers), len(set(scope.raw_frames).difference(numbers))))

            def described(preferences: QueuePreferences, frames: tuple[tuple[int, int], ...]) -> str:
                delivery = sum(count for count, _ in frames)
                extra = sum(count for _, count in frames)
                rendered = f"{delivery} stills" if delivery == len(frames) else f"{len(frames)} jobs, {delivery} frames"
                return "\n".join((type(preferences.target).__name__, rendered, *((f"{extra} additional temporal source renders",) if extra else ())))

            def told(plan: Plan) -> tuple[str, ...]:
                few = 3
                return tuple(f"{scope.title}: {', '.join(names[:few])}{f' and {len(names) - few} more' if len(names) > few else ''}" for scope in plan.scopes if (names := scope.changed))

            def counted(plan: Plan) -> Outcome[str]:
                heading = combined(QUEUE_PREFERENCES.read(call.addon), accumulated(map(counts, plan.scopes))).map(described)
                return heading.map(lambda text: "\n".join((text, *told(plan))))

            return self._planned(call, self.planning).bind(counted)

        @Operator.of(
            QueueScope,
            icon="RENDER_ANIMATION",
            condition=Preflight.condition,
            options=frozenset(),
            invoke=Popup[QueueScope].dialog(message=summary, fields=("scope", "frames", "tile", "changed")),
            seed=seeded,
        )
        def send_queue(call: Call[QueueScope]) -> Outcome[Finished]:
            """Save the file of each job in the background and send them to the machines the preferences name."""

            def sent(plan: Plan) -> Outcome[Finished]:
                return self.submit(call.addon, plan).map(lambda _: Finished(reports=(("INFO", f"{len(plan.scopes)} jobs preparing, logs in {call.addon.log.folder}"),)))

            return call_operator(bpy.ops.ed.flush_edits, {}).bind(lambda _: self._planned(call, self.preparing or self.planning)).bind(sent)

        return send_queue

    def _planned(self, call: Call[QueueScope], revise: Callable[[Addon, Plan], Outcome[Plan]] | None, /) -> Outcome[Plan]:
        """Plans what the dialog asks for, without what is unchanged where it says so, with the second deliveries and what the extension changes."""
        steps = (*((changed_alone,) if call.properties.changed else ()), *(() if self.temporal is None else (self.temporal.planned,)), *(() if revise is None else (revise,)))
        chosen = self.sets.bound(call.addon).bind(partial(plan_scenes, call.context, call.properties))
        return reduce(lambda plan, step: plan.bind(partial(step, call.addon)), steps, chosen)

    @staticmethod
    def submit(addon: Addon, plan: Plan, /) -> Outcome[None]:
        """Audits every job of a plan, one a script built or the dialog's, then prepares their files in a background process and sends them where the preferences say."""
        day = plan.moment.astimezone().date()

        def sent(preferences: QueuePreferences, host: bpy.types.Preferences) -> Outcome[None]:
            jobs = accumulated(scene_of(scope.scene).bind(partial(audited, addon, scope, day)) for scope in plan.scopes)
            return combined(file_audit(), shared_files(preferences.target), jobs).bind(lambda *_: QUEUES[addon].launch(plan, preferences.target, host.filepaths.render_output_directory))

        ready = combined(QUEUE_PREFERENCES.read(addon), context_member(bpy.context, bpy.types.Preferences))
        return ready.bind(sent).bind(lambda _: QUEUES[addon].follow())

    # --- [COMMAND_LINE]

    def cli(self, addon: Addon, /) -> tuple[CliCommand[PrepareArguments], CliCommand[Run], CliCommand[tuple[str, ...]], CliCommand[RenderFrames]]:
        """Returns `prepare`, `supervise`, `work`, and `render` command rows."""

        def delivery() -> FrameDelivery:
            return FrameDelivery(namespace=addon.manifest.id, renderer=self.render, renders=RENDERS[addon])

        def worked(arguments: tuple[str, ...]) -> Outcome[int]:
            temporal = None if self.temporal is None else partial(self.temporal.blended_frame, addon)
            refused = Fault.of(Reason.OUTSIDE, RunCommand.WORK, arguments, member="no arguments")
            return Error(refused) if arguments else receive_batch(partial(open_batch, delivery(), temporal=temporal)).map(lambda _: 0)

        def rendered(arguments: RenderFrames, trailing: tuple[str, ...]) -> Outcome[int]:
            """Renders frames of a scene under the output root given after the record."""

            def placed(scene: bpy.types.Scene, root: Path) -> Outcome[tuple[Path, ...]]:
                ready = ScenePaths.path(addon, scene).bind(lambda path: FileOutputs.set_up(addon, scene, path.under(root)))
                return ready.bind(lambda _: delivery().deliver(scene, RenderCall(frames=arguments.frames), RunCommand.RENDER, frames=len(arguments.frames)))

            match trailing:
                case (root,):
                    return scene_of(arguments.scene).bind(lambda scene: placed(scene, Path(root).absolute())).map(lambda _: 0)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, RunCommand.RENDER, trailing, member="<output root>"))

        return (
            CliCommand(key=RunCommand.PREPARE, decoder=msgspec.json.Decoder(PrepareArguments), run=lambda arguments: QUEUES[addon].prepare(arguments, partial(captured_queue, addon, self.render))),
            CliCommand(key=RunCommand.SUPERVISE, decoder=msgspec.json.Decoder(Run), run=partial(supervised, addon)),
            CliCommand(key=RunCommand.WORK, decoder=Ok, run=worked),
            CliCommand(key=RunCommand.RENDER, decoder=msgspec.json.Decoder(RenderFrames), run=rendered),
        )

    # --- [SECTIONS]

    @staticmethod
    def runs(addon: Addon, /) -> tuple[SentQueue, ...]:
        """Returns every queue sent from the open file and the others of its folder, on whatever machine, as it was last read, the last sent first."""
        return tuple(QUEUES[addon].queues.values())

    @staticmethod
    def icon(addon: Addon, scene: bpy.types.Scene, /) -> "Option[rna_enums.IconItems]":
        """Returns the icon of what the last queue that renders a scene did with it."""
        runs = (held.run for held in QueueRun.runs(addon) if held.run is not None)
        states = (run.progress.job(run.queue, key) for run in runs for key, job in run.queue.keyed.items() if job.scene == scene.name)
        return option.of_optional(next(states, None)).map(lambda state: ICONS[state.status])

    @staticmethod
    def output_status(addon: Addon, context: bpy.types.Context) -> Iterable[str]:
        """States the format, depth and file name a queued render writes."""
        for scene in context_member(context, bpy.types.Scene).to_option().to_list():
            settings = scene.render.image_settings
            template = ScenePaths.attachment.read(addon, scene).map(lambda held: held.template).default_value("")
            named = bpy.types.UILayout.enum_item_name(settings, "file_format", settings.file_format)
            yield " · ".join(filter(None, (named, f"{settings.color_depth}-bit", template)))

    def draw_progress(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        """Draws every queue of the file's folder as it was last read: a bar with its state and the share of its work done, why jobs failed, and the commands that fit it. Finished ones follow."""
        timeout, queues = QUEUES[addon].timeout, self.runs(addon)
        finished = tuple(held for held in queues if held.status(timeout) is Status.SUCCEEDED)
        for held in (held for held in queues if held not in finished):
            fitting = (*((self.stop,) if held.pending(timeout) else ()), *((self.resume,) if held.resumable(timeout) else ()), *((self.open_log,) if held.file is not None else ()))
            text, done = held.described(timeout)
            row = layout.row(align=True)
            row.progress(text=text, translate=False, factor=done)
            for command in fitting:
                Button(OperatorCall(command, {"queue": held.folder.key}), text="").draw(row, context, addon)
            for reason in held.failures(timeout):
                layout.label_multiline(text=reason, translate=False, icon=ICONS[Status.FAILED])
        for held in finished:
            row = layout.row(align=True)
            row.label(text=f"{held.title} · {held.plan.moment.astimezone():%d %b %H:%M}", translate=False, icon=ICONS[Status.SUCCEEDED])
            Button(OperatorCall(self.open_log, {"queue": held.folder.key}), text="").draw(row, context, addon)

    @property
    def panel(self) -> Panel:
        """Panel that sends a queue and lists every one sent, each with the commands that fit it."""
        return Panel(
            key=self.key,
            items=(Button(self.send), Layout(self.draw_progress, prerequisites=(self,)), Layout.row(*(Button(command, text="") for command in (self.keep_on, self.pack)), align=True)),
            default_closed=True,
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers what is read of queues, render sets, framing, output routing, and the renderer."""
        return (QUEUES, *self.sets.prerequisites, *FileOutputs.prerequisites, RENDERS)

    def declarations(self, addon: Addon) -> Declarations:
        """Registers the commands, and reads the queues of each file as it opens."""
        return (*self.cli(addon), self.send, self.resume, self.stop, self.open_log, self.keep_on, self.pack, Startup(QUEUES[addon].follow))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueueRun"]
