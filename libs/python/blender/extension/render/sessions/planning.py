"""Render plans, temporal follow-up jobs, and queue observations."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
import copy
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain, product
from pathlib import Path
import subprocess
import threading
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import portalocker

from rasm.imaging.analysis.temporal import TemporalFrame
from rasm.records.faults import accumulated, Fault, Faults, joined, Outcome, paired, Reason
from rasm.records.stores import content_hash, RecordFile, removed
from rasm.rendering.batch.control import leased
from rasm.rendering.batch.host import HostCommands, RunCommand, RunFile
from rasm.rendering.batch.notices import Endpoint, Listener, Notice, published
from rasm.rendering.batch.processes import terminate_child
from rasm.rendering.batch.queue import Ending, FixedCamera, Frames, JobCamera, MarkedCamera, Marker, observed, Progress, RenderQueue
from rasm.rendering.batch.supervision import LocalMachine, Run
from rasm.rendering.batch.targets import JobFile, Renderon, Target
from rasm.rendering.outputs import NumberKey, OutputName, TextKey

from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Resource
from ...data.rna.conditions import Setting
from ...data.rna.descriptors import Descriptor
from ...data.rna.enums import case_choices, enum_choices
from ...data.rna.paths import rooted
from ...data.rna.snapshots import Snapshot, SNAPSHOT_DECODER
from ...errors import HostReason
from ...nodes.trees import nested
from ...settings.attachments import Attached, Attachment
from ...settings.presets import Preset
from ...ui.elements.panels import Preference
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ..layers.passes import layer_of, used
from ..layers.routing import PassRouting
from ..outputs.framing import Framed
from ..outputs.paths import OutputPath, Pathed, ScenePaths
from .execution import Render
from .members import Members

# --- [TYPES] ----------------------------------------------------------------------------

type Temporal = Callable[[Identity, bpy.types.Scene, TemporalFrame, TemporalFrame | None, TemporalFrame | None], Outcome[NDArray[numpy.float32]]]


class RenderScope(Enum):
    """Dispatch render scope."""

    SETS = auto()
    SCENE = auto()
    LAYER = auto()
    CAMERAS = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

TARGET_CHOICES: Final = case_choices(Target)
DEFAULT_TARGET: Final = TARGET_CHOICES[0][4]

# --- [MODELS] ---------------------------------------------------------------------------


class Dispatch(bpy.types.PropertyGroup):
    """Dispatch dialog options."""

    scope: Annotated[str, bpy.props.EnumProperty(name="Render", description="Scope queue renders", items=enum_choices(RenderScope))]


class FollowUpSettings(bpy.types.PropertyGroup):
    """Scene controls for a second delivery using adjacent native frames."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Enabled", description="Queue temporal denoise after the regular delivery")]


class VersionReservations(msgspec.Struct, frozen=True, kw_only=True):
    """Next unclaimed takes by output name and fixed template fields."""

    next: Mapping[str, int] = MappingProxyType({})


class JobScope(msgspec.Struct, frozen=True, kw_only=True):
    """Planned job render scope: the scene values its job file takes before writing, and the plan positions of scopes whose frames it reads."""

    scene: str
    camera: JobCamera
    layer: str | None = None
    values: Snapshot | None = None
    prerequisites: tuple[int, ...] = ()
    version: int | None = None
    raw_frames: tuple[int, ...] = ()
    raw_source: int | None = None


class Plan(msgspec.Struct, frozen=True, kw_only=True):
    """Ordered job scopes and dispatch time."""

    moment: datetime.datetime
    scopes: tuple[JobScope, ...]


class Refused(msgspec.Struct, frozen=True, kw_only=True):
    """Fault messages `prepare` stopped on."""

    messages: tuple[str, ...]


class PrepareArguments(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key and target `prepare` command reads."""

    plan: str
    target: Target
    source: str | None = None

    @property
    def capture(self) -> Option[Path]:
        """Location of the captured file beside the authored blend."""
        return option.of_optional(self.source).map(lambda source: Path(source).with_name(f".{self.plan}") / Path(source).name)

    def released(self) -> Outcome[None]:
        """Removes the captured blend and its temporary directory."""

        def release(directory: Path) -> Outcome[None]:
            match catch(directory.rmdir, exception=OSError)():
                case Ok() | Error(error=FileNotFoundError()):
                    return Ok(None)
                case Error(error):
                    return Error(Fault.of(Reason.UNWRITABLE, directory, error))

        return self.capture.map(lambda file: removed(file).bind(lambda _: release(file.parent))).default_value(Ok(None))


class Sent(msgspec.Struct, frozen=True, kw_only=True):
    """Sent queue with target and issued paths."""

    queue: RenderQueue
    target: Target
    issued: tuple[str, ...]

    def local(self, host: HostCommands) -> Option[Run]:
        """Local supervisor arguments derived from the recorded log path."""
        match self.target, self.issued:
            case LocalMachine() as target, (log,):
                return Some(Run(queue=str(host.path(Path(log).stem, RunFile.QUEUE)), target=target))
            case _:
                return NOTHING


class Queued(bpy.types.PropertyGroup):
    """Key of the last dispatched plan, stored in the file text record, empty before the first dispatch."""

    plan: Annotated[str, bpy.props.StringProperty(name="Plan", description="Content key of the dispatched plan")]

    @property
    def dispatched(self) -> Option[str]:
        """Plan key, `Nothing` before the first dispatch."""
        return Some(self.plan).filter(bool)


class QueuePreferences(bpy.types.PropertyGroup):
    """Queue preferences for targets, notices, power, and progress polling."""

    kind: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Target",
            description="Where queue renders",
            items=TARGET_CHOICES,
            default=DEFAULT_TARGET,
            get_transform=lambda _owner, value, _is_set: next((number for _, _, _, _, number in TARGET_CHOICES if number == value), DEFAULT_TARGET),
        ),
    ]
    retries: Annotated[int, bpy.props.IntProperty(name="Retries", description="Restarts of crashed render from remaining frames", min=0, default=LocalMachine().retries)]
    sampled: Annotated[bool, bpy.props.BoolProperty(name="Sampled", description="Render first two frames of each ready job before others", default=LocalMachine().sampled)]
    executable: Annotated[str, bpy.props.StringProperty(name="B-Renderon", description="B-Renderon program, queue file alone when empty", subtype="FILE_PATH")]
    blender: Annotated[str, bpy.props.StringProperty(name="B-Renderon Blender", description="B-Renderon name of rendering Blender", default=Renderon().blender)]
    folder: Annotated[str, bpy.props.StringProperty(name="Job Folder", description="Job file folder, extension folder when empty", subtype="DIR_PATH")]
    command: Annotated[str, bpy.props.StringProperty(name="Command", description="Program taking job file path, job file alone when empty", subtype="FILE_PATH")]
    server: Annotated[str, bpy.props.StringProperty(name="Notice Server", description="ntfy server", default=Listener().server.url)]
    topic: Annotated[str, bpy.props.StringProperty(name="Notice Topic", description="Topic devices subscribe to, no notices when empty")]
    awake: Annotated[bool, bpy.props.BoolProperty(name="Keep Awake", description="Prevent sleep while queue renders", default=True)]
    shutdown: Annotated[bool, bpy.props.BoolProperty(name="Shut Down", description="Shut down one minute after queue finishes")]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Heartbeat", description="Seconds between progress record touches", subtype="TIME_ABSOLUTE", min=float(numpy.finfo(numpy.float32).tiny), max=threading.TIMEOUT_MAX, default=3.0
        ),
    ]
    misses: Annotated[int, bpy.props.IntProperty(name="Missed Heartbeats", description="Missed heartbeats before run reads as stopped", min=2, default=10)]
    kept: Annotated[int, bpy.props.IntProperty(name="Runs Kept", description="Newest plans and queues whose run files and logs stay in extension folder", min=1, max=1000, default=16)]

    @property
    def target(self) -> Target:
        """Target with its configured settings."""
        match self.kind:
            case Renderon.__name__:
                return Renderon(executable=self.executable or None, blender=self.blender)
            case JobFile.__name__:
                return JobFile(folder=self.folder or None, command=self.command or None)
            case _:
                return LocalMachine(retries=self.retries, sampled=self.sampled)

    @property
    def listener(self) -> Outcome[Listener]:
        """Notice server and topic, an `INVALID` fault for a server address outside an `http` or `https` URL naming a host."""
        return (
            catch(Endpoint, exception=ValueError)(url=self.server)
            .map_error(partial(Fault.of, Reason.INVALID, f"Notice Server {self.server!r}"))
            .map(lambda server: Listener(server=server, topic=self.topic or None))
        )

    @property
    def stale(self) -> datetime.timedelta:
        """Heartbeat age past which a run reads as stopped."""
        return datetime.timedelta(seconds=self.interval * self.misses)


class Observed(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key, sent record, refusals, and local progress the timer last read."""

    plan: str
    sent: Option[Sent]
    progress: Option[tuple[Progress, datetime.datetime]]
    active: bool = False
    refused: tuple[str, ...] = ()

    def unrecorded(self, exited: Option[int], /) -> Option[Faults]:
        """Fault of a `prepare` that exited before writing its sent or refused record, its exit read before this observation."""
        return exited.filter(lambda _: self.sent.is_none() and not self.refused).map(lambda code: Fault.of(Reason.FAILED, RunCommand.PREPARE, (code, (RunFile.SENT, RunFile.REFUSED))))


class LocalRun(msgspec.Struct, frozen=True, kw_only=True):
    """Observed local supervisor, progress record, and last heartbeat."""

    command: Run
    queue: RenderQueue
    progress: Progress
    beat: datetime.datetime
    active: bool


# --- [CODECS] ---------------------------------------------------------------------------

PLAN_DECODER: Final = msgspec.json.Decoder(Plan)
REFUSED_DECODER: Final = msgspec.json.Decoder(Refused)
SENT_DECODER: Final = msgspec.json.Decoder(Sent)

# --- [SERVICES] -------------------------------------------------------------------------


class FollowUp[G: FollowUpSettings](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Plans temporal deliveries and binds the reconstruction to the job scene's settings."""

    key: Key
    form: type[G]
    blended: Callable[[G, TemporalFrame, TemporalFrame | None, TemporalFrame | None], Outcome[NDArray[numpy.float32]]]

    @cached_property
    def settings(self) -> Attachment[G]:
        """Scene settings for this follow-up."""
        return Attachment(key=self.key, form=self.form, owner=bpy.types.Scene)

    @cached_property
    def section(self) -> Section:
        """Scene settings and presets."""
        return Section(key=self.key, store=Some(Store(attachment=self.settings, presets=Some(Preset(key=self.key, decoder=SNAPSHOT_DECODER)))))

    def blended_frame(self, identity: Identity, scene: bpy.types.Scene, center: TemporalFrame, previous: TemporalFrame | None, following: TemporalFrame | None) -> Outcome[NDArray[numpy.float32]]:
        """Reconstructs the current layer and view from the available neighbors."""
        return self.settings.read(identity, scene).bind(lambda settings: self.blended(settings, center, previous, following))

    def planned(self, identity: Identity, plan: Plan) -> Outcome[Plan]:
        """Declares producer and delivery scopes without writing authored scene data."""
        day = plan.moment.astimezone().date()

        def validated(scene: bpy.types.Scene, scope: JobScope) -> Outcome[tuple[bpy.types.PointCache, ...]]:
            frames = ranged(scene)
            names = cameras_of(scope.camera)
            unfit = tuple(
                name
                for name in names
                if name not in scene.objects or not isinstance(optics := scene.objects[name].data, bpy.types.Camera) or optics.type not in {"PERSP", "ORTHO"} or optics.stereo.use_spherical_stereo
            )
            strips = (strip for editor in option.of_optional(scene.sequence_editor).to_list() for strip in editor.strips if not strip.mute and not isinstance(strip, bpy.types.SoundStrip))

            def baked(cache_item: bpy.types.PointCache) -> bool:
                return cache_item.is_baked and cache_item.frame_start <= frames.start <= frames.end <= cache_item.frame_end

            def simulated(owner: str, modifier: bpy.types.Modifier) -> tuple[Outcome[bpy.types.PointCache], ...]:
                match modifier:
                    case bpy.types.ClothModifier(point_cache=cache_item) | bpy.types.SoftBodyModifier(point_cache=cache_item):
                        return (Ok(cache_item),)
                    case bpy.types.DynamicPaintModifier(canvas_settings=bpy.types.DynamicPaintCanvasSettings(canvas_surfaces=surfaces)):
                        return tuple(Ok(surface.point_cache) for surface in surfaces)
                    case bpy.types.NodesModifier(node_group=bpy.types.NodeTree() as group) if not any(
                        isinstance(node, bpy.types.GeometryNodeSimulationOutput) for tree in nested((group,)) for node in tree.nodes
                    ):
                        return ()
                    case bpy.types.FluidModifier(domain_settings=bpy.types.FluidDomainSettings()) | bpy.types.NodesModifier(node_group=bpy.types.NodeTree()):
                        return (Error(Fault.of(Reason.OUTSIDE, owner, modifier.name, member="temporal simulation with reproducible random access")),)
                    case _:
                        return ()

            return (
                Ok(unfit)
                .filter_with(lambda refused: bool(names) and not refused, partial(Fault.of, Reason.OUTSIDE, scene, member="temporal perspective or orthographic camera"))
                .map(lambda _: scene.render)
                .filter_with(
                    lambda render: render.engine in {"CYCLES", "BLENDER_EEVEE"}, lambda render: Fault.of(Reason.OUTSIDE, scene, render.engine, member="temporal renderer with a native Vector pass")
                )
                .filter_with(lambda render: not render.use_motion_blur, lambda _: Fault.of(Reason.UNMET, scene, member="Motion Blur off for the temporal Vector pass"))
                .filter_with(
                    lambda _: not scene.render.use_sequencer or all(strip.left_handle > frames.end or strip.right_handle <= frames.start for strip in strips),
                    lambda _: Fault.of(Reason.UNMET, scene, member="temporal render without active video sequencer output"),
                )
                .bind(lambda _: Ok(used(scene)) if scope.layer is None else layer_of(scene, scope.layer).map(lambda layer: (layer,)))
                .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, scene, member="temporal view layer"))
                .map(lambda layers: dict.fromkeys(obj for layer in layers for obj in layer.objects if not obj.hide_render))
                .bind(
                    lambda objects: accumulated(
                        outcome.filter_with(baked, lambda _: Fault.of(Reason.UNMET, owner, member="temporal simulation cache baked over the scene range"))
                        for owner, outcome in (
                            *((scene.name, Ok(world.point_cache)) for world in option.of_optional(scene.rigidbody_world).to_list() if world.enabled),
                            *((obj.name, Ok(particle.point_cache)) for obj in objects for particle in obj.particle_systems),
                            *((obj.name, held) for obj in objects for modifier in obj.modifiers if modifier.show_render for held in simulated(obj.name, modifier)),
                        )
                    )
                )
            )

        def scoped(index: int, scope: JobScope, scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            match self.settings.read(identity, scene).map(lambda settings: settings.enabled):
                case Ok(True):
                    frames = ranged(scene)
                    return (
                        validated(scene, scope)
                        .bind(lambda _: ScenePaths().bound(identity))
                        .bind(lambda pathed: pathed.path(scene, day))
                        .filter_with(lambda path: NumberKey.VERSION in path.name.keys, lambda _: Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))
                        .map(
                            lambda _: (
                                copy.replace(scope, raw_frames=tuple(sorted({held for frame in frames.numbers for held in (frame, *neighbors(frames, scope.camera, frame)) if held is not None}))),
                                copy.replace(scope, raw_source=index, prerequisites=(index,)),
                            )
                        )
                    )
                case outcome:
                    return outcome.map(lambda _: (scope,))

        return accumulated(scene_of(scope.scene).bind(partial(scoped, index, scope)) for index, scope in enumerate(plan.scopes)).map(
            lambda groups: copy.replace(plan, scopes=(*(group[0] for group in groups), *chain.from_iterable(group[1:] for group in groups)))
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires the scene settings."""
        return (self.settings,)


class QueueState:
    """Last queue observation, its native timer, and the preparation process with guaranteed cleanup on exit/cancel."""

    __slots__ = ("capture", "identity", "observed", "preparing", "watching")

    def __init__(self, identity: Identity) -> None:
        """Holds no observation, timer, or process."""
        self.identity = identity
        self.observed: Option[Observed] = NOTHING
        self.watching: Option[Callable[[], float | None]] = NOTHING
        self.preparing: Option[tuple[str, subprocess.Popen[bytes]]] = NOTHING
        self.capture: Option[PrepareArguments] = NOTHING

    def started(self, arguments: PrepareArguments, process: subprocess.Popen[bytes]) -> subprocess.Popen[bytes]:
        """Holds the dispatched plan key with its native preparation process, reaping any prior unfinished preparation child."""
        self.terminate_preparing()
        self.preparing = Some((arguments.plan, process))
        self.capture = Some(arguments)
        return process

    def terminate_preparing(self) -> bool:
        """Terminates and reaps any active background preparation child, returning True when a live process was stopped."""
        preparing, self.preparing = self.preparing, NOTHING
        stopped = preparing.filter(lambda held: held[1].poll() is None).map(lambda held: terminate_child(held[1], owned=True))
        self.released_capture()
        return stopped.default_value(value=False)

    def released_capture(self) -> None:
        """Removes consumed preparation input."""
        seq.iter(lambda capture: self.identity.telemetry.faulted(capture.released()))(self.capture.to_list())
        self.capture = NOTHING

    def exited(self) -> Option[tuple[str, int]]:
        """Plan key and native preparation exit status once its process ends."""
        exited = self.preparing.bind(lambda held: option.of_optional(held[1].poll()).map(lambda code: (held[0], code)))
        match exited:
            case Some():
                self.released_capture()
                self.preparing = NOTHING
            case _:
                pass
        return exited

    @classmethod
    @contextmanager
    def held(cls, identity: Identity) -> Generator[Self]:
        """Yields fresh state, stopping its observation timer and reaping any active preparation process at scope exit."""
        state = cls(identity)
        with ExitStack() as scope:
            scope.callback(state.terminate_preparing)
            scope.callback(state.unwatched)
            yield state

    def watched(self, tick: Callable[[], float | None]) -> None:
        """Starts the observation timer unless one runs, the timer stopping itself once nothing is pending."""
        match self.watching.filter(bpy.app.timers.is_registered):
            case Some():
                return
            case _:
                self.watching = Some(tick)
                bpy.app.timers.register(tick, first_interval=1.0, persistent=True)

    def unwatched(self) -> None:
        """Stops the observation timer while the host holds it."""
        seq.iter(bpy.app.timers.unregister)(self.watching.filter(bpy.app.timers.is_registered).to_list())


QUEUES: Final = Resource[QueueState](made=QueueState.held)


class Dispatcher(msgspec.Struct, frozen=True):
    """Bound queue dependencies and session state."""

    # --- [STATE]

    identity: Identity
    state: QueueState
    members: Members
    framed: Framed
    routing: PassRouting
    queued: Attached[Queued]
    render: Render
    planning: Option[Callable[[Identity, Plan], Outcome[Plan]]]
    preparing: Option[Callable[[Identity, Plan], Outcome[Plan]]]
    preference: Preference[QueuePreferences]
    temporal: Option[Temporal] = NOTHING

    # --- [ACCESS]

    @property
    def host(self) -> HostCommands:
        """Run commands of the running binary over the extension's `runs` folder, each run log written under the extension's log settings by the program this process records as."""
        return HostCommands(
            binary=bpy.app.binary_path, folder=str(self.identity.folder / "runs"), commands={command: self.identity.identifier(command) for command in RunCommand}, logs=self.identity.telemetry.handler
        )

    @staticmethod
    def connected() -> Outcome[None]:
        """Requires `bpy.app.online_access`, set by preferences and `--offline-mode`."""
        online = Setting(descriptor=Descriptor(root=bpy.types.Preferences, owner=("system",), prop=bpy.types.PreferencesSystem.bl_rna.properties["use_online_access"]))
        return Ok(None) if bpy.app.online_access else Error(Fault.of(HostReason.REQUIRED, online.message))

    @staticmethod
    def posted(listener: Outcome[Listener], notice: Notice) -> Outcome[None]:
        """Posts notice to the listener the preferences hold, requiring online access for an enabled topic."""
        return listener.bind(lambda held: (Dispatcher.connected() if held.topic is not None else Ok(None)).bind(lambda _: published(held, notice)))

    # --- [PLANNING]

    def planned(self, context: bpy.types.Context, dispatch: Dispatch, moment: datetime.datetime, *, revising: Option[Callable[[Identity, Plan], Outcome[Plan]]]) -> Outcome[Plan]:
        """Plans scene scopes through the supplied declaration or preparation phase."""

        def marked(scene: bpy.types.Scene) -> MarkedCamera:
            return MarkedCamera(
                camera=option.of_optional(scene.camera).map(lambda camera: camera.name).to_optional(),
                markers=tuple(
                    Marker(frame=marker.frame, camera=camera.name)
                    for marker in sorted(scene.timeline_markers, key=lambda marker: marker.frame)
                    for camera in option.of_optional(marker.camera).to_list()
                    if not camera.hide_render
                ),
            )

        def reached(scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            match RenderScope[dispatch.scope]:
                case RenderScope.SETS:
                    return self.members.rendered(context).map(
                        lambda members: tuple(JobScope(scene=held.name, layer=layer.map(lambda value: value.name).to_optional(), camera=marked(held)) for held, layer in members)
                    )
                case RenderScope.SCENE:
                    return Ok((JobScope(scene=scene.name, camera=marked(scene)),))
                case RenderScope.LAYER:
                    return rooted(bpy.types.ViewLayer, context).map(lambda layer: (JobScope(scene=scene.name, layer=layer.name, camera=marked(scene)),))
                case RenderScope.CAMERAS:
                    return Ok(tuple(JobScope(scene=scene.name, camera=FixedCamera(camera=camera.name)) for camera in context.selected_objects if isinstance(camera.data, bpy.types.Camera)))

        return (
            rooted(bpy.types.Scene, context)
            .bind(reached)
            .bind(lambda scopes: Ok(Plan(moment=moment, scopes=scopes)) if scopes else Error(Fault.of(Reason.ABSENT, context, member=dispatch.scope)))
            .bind(lambda plan: revising.map(lambda revise: revise(self.identity, plan)).default_value(Ok(plan)))
        )

    # --- [OBSERVATION]

    def observation(self, context: bpy.types.Context) -> Outcome[Option[Observed]]:
        """Reads sent record and local progress, `Nothing` sent before `prepare` writes it."""

        def local(run: Run) -> Outcome[tuple[Option[tuple[Progress, datetime.datetime]], bool]]:
            return observed(self.host.path(run.stem, RunFile.PROGRESS)).map(lambda progress: (progress.filter(lambda pair: pair[0].queue.hex() == run.stem), self.host.active(run.stem)))

        def read(plan: str) -> Outcome[Observed]:
            found: Outcome[Option[Sent]] = RecordFile(path=self.host.path(plan, RunFile.SENT), decoder=SENT_DECODER).found()
            refused: Outcome[Option[Refused]] = RecordFile(path=self.host.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).found()
            return joined(
                lambda sent_record, refused_record: (
                    sent_record
                    .bind(lambda record: record.local(self.host))
                    .map(local)
                    .default_value(Ok((NOTHING, False)))
                    .map(lambda held: Observed(plan=plan, sent=sent_record, progress=held[0], active=held[1], refused=refused_record.map(lambda item: item.messages).default_value(())))
                ),
                found,
                refused,
            )

        return rooted(bpy.types.WindowManager, context).bind(lambda manager: self.queued.struct(manager).dispatched.map(lambda plan: read(plan).map(Some)).default_value(Ok(NOTHING)))

    def local_run(self, context: bpy.types.Context) -> Outcome[LocalRun]:
        """Reads the current local run, absent fault without local progress."""

        def local(held: Observed, sent: Sent) -> Option[LocalRun]:
            return sent.local(self.host).bind(lambda run: held.progress.map(lambda pair: LocalRun(command=run, queue=sent.queue, progress=pair[0], beat=pair[1], active=held.active)))

        return self.observation(context).bind(
            lambda found: found.bind(lambda held: held.sent.bind(partial(local, held))).to_result_with(lambda: Fault.of(Reason.ABSENT, self.queued, member=RunFile.PROGRESS))
        )

    def ticked(self) -> Outcome[bool]:
        """Refreshes progress, clears successful run files, logs recorded preparation refusals, and reports recordless preparation exits, answering whether a run remains pending."""
        state = self.state
        exited = state.exited()

        def acted(fresh: Option[Observed]) -> Outcome[bool]:
            prior = state.observed
            crashed = fresh.bind(lambda now: exited.filter(lambda held: held[0] == now.plan).bind(lambda held: now.unrecorded(Some(held[1]))))
            current = fresh.map(
                lambda now: msgspec.structs.replace(
                    now,
                    progress=now.progress.or_else_with(
                        lambda: prior.bind(lambda last: last.progress).filter(
                            lambda pair: now.sent.bind(lambda sent: sent.local(self.host)).filter(lambda run: run.stem == pair[0].queue.hex()).is_some()
                        )
                    ),
                    refused=crashed.map(lambda faults: tuple(fault.message for fault in faults)).default_value(now.refused),
                )
            )
            state.observed = current
            seq.iter(self.identity.telemetry.logged)(Fault.of(HostReason.REFUSED, RunCommand.PREPARE, " ".join(messages)) for messages in fresh.map(lambda now: now.refused).filter(bool).to_list())
            ended = current.bind(lambda held: held.progress).bind(lambda pair: option.of_optional(pair[0].ending))
            pending = (
                current
                .filter(lambda held: not held.refused)
                .map(lambda held: held.sent.map(lambda sent: isinstance(sent.target, LocalMachine) and (held.active or ended.is_none())).default_value(value=True))
                .default_value(value=False)
            )
            return paired(
                fresh
                .filter(lambda now: not now.active)
                .filter(lambda now: now.progress.filter(lambda pair: pair[0].ending is Ending.SUCCEEDED).is_some())
                .bind(lambda now: now.sent.bind(lambda sent: sent.local(self.host)))
                .map(lambda run: self.host.clear(run.stem))
                .default_value(Ok(None)),
                crashed.map(Error).default_value(Ok(None)),
            ).map(lambda _: pending)

        return self.observation(bpy.context).bind(acted)

    def tick(self) -> float | None:
        """Host timer body refreshing the observation each second, stopping once no dispatched run is pending."""
        return 1.0 if self.identity.telemetry.reported(self.ticked)().default_value(value=False) else None

    def watched(self) -> Outcome[None]:
        """Observes a dispatched run until nothing it dispatched is pending, the session state holding the one timer."""
        self.state.watched(self.tick)
        return Ok(None)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SCENES]


def scene_of(name: str) -> Outcome[bpy.types.Scene]:
    """Returns the scene a planned scope or job names, absent fault once it is gone."""
    return catch(lambda: bpy.data.scenes[name], exception=KeyError)().map_error(partial(Fault.of, Reason.ABSENT, bpy.data.scenes, member=name))


def ranged(scene: bpy.types.Scene) -> Frames:
    """Returns inclusive frame range and step of scene."""
    return Frames(start=scene.frame_start, end=scene.frame_end, step=scene.frame_step)


# --- [TEMPORAL]


def reserved(plan: Plan, pathed: Pathed, *, source: Option[Path] = NOTHING) -> Outcome[Plan]:
    """Reserves each queued take and its temporal companion before writing snapshots."""
    day = plan.moment.astimezone().date()

    def claimed(scope: JobScope, scene: bpy.types.Scene, path: OutputPath) -> Outcome[Option[int]]:
        keys = path.name.keys

        def written_ledger(ledger: RecordFile[VersionReservations], found: VersionReservations) -> Outcome[Option[int]]:
            fixed = keys - {TextKey.DATE}
            layers = tuple(layer.name for layer in used(scene)) if scope.layer is None else (scope.layer,)
            varied = (tuple((key, name) for name in names) for key, names in ((TextKey.CAMERA, cameras_of(scope.camera)), (TextKey.LAYER, layers)) if names and key in keys)
            floors = {
                content_hash(OutputName, path.name, tuple(sorted((key, value) for key, value in fields.texts.items() if key in fixed))).hex(): copy.replace(path, fields=fields).next_version(scene)
                for row in product(*varied)
                for fields in (copy.replace(path.fields, texts={**path.fields.texts, **dict(row)}),)
            }
            floor = scope.version if scope.version is not None else path.fields.numbers.get(NumberKey.VERSION, 1)
            version = max(floor, *floors.values(), *(found.next.get(key, 1) for key in floors))
            return ledger.written(VersionReservations(next={**found.next, **dict.fromkeys(floors, version + 1 + bool(scope.raw_frames))})).map(lambda _: Some(version))

        match NumberKey.VERSION in keys, scope.raw_frames:
            case True, _:
                ledger = RecordFile(path=path.base.resolve() / "snapshots" / ".versions.json", decoder=msgspec.json.Decoder(VersionReservations))
                return leased(
                    ledger.path.with_suffix(".lock"),
                    lambda: ledger.found().map(lambda held: held.default_with(VersionReservations)).bind(partial(written_ledger, ledger)),
                    flags=portalocker.LockFlags.EXCLUSIVE,
                )
            case _, ():
                return Ok(NOTHING)
            case _:
                return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))

    return (
        Ok(plan.scopes)
        .filter_with(
            lambda scopes: {scope.raw_source for scope in scopes} <= {None, *(index for index, scope in enumerate(scopes) if scope.raw_frames)},
            lambda _: Fault.of(Reason.INVALID, plan, member="temporal producer position"),
        )
        .bind(
            lambda scopes: accumulated(
                scene_of(scope.scene).bind(lambda scene: pathed.path(scene, day, source).bind(partial(claimed, scope, scene))) if scope.raw_source is None else Ok(NOTHING) for scope in scopes
            )
        )
        .map(
            lambda takes: copy.replace(
                plan,
                scopes=tuple(
                    takes[source].map(lambda take: copy.replace(scope, version=take + (source != index))).default_value(scope)
                    for index, scope in enumerate(plan.scopes)
                    for source in (index if scope.raw_source is None else scope.raw_source,)
                ),
            )
        )
    )


def neighbors(frames: Frames, camera: JobCamera, frame: int) -> tuple[int | None, int | None]:
    """Returns immediate scene-frame neighbors on the same side of every camera cut."""
    before, current, after = (camera.at(held) if isinstance(camera, MarkedCamera) else NOTHING for held in (frame - 1, frame, frame + 1))
    return frame - 1 if frame > frames.start and before == current else None, frame + 1 if frame < frames.end and after == current else None


def cameras_of(bound: JobCamera) -> tuple[str, ...]:
    """Camera names the planned render can evaluate in any frame."""
    match bound:
        case FixedCamera(camera=name) | MarkedCamera(camera=str(name), markers=()):
            return (name,)
        case MarkedCamera(markers=markers):
            return tuple(dict.fromkeys(marker.camera for marker in markers))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "PLAN_DECODER",
    "QUEUES",
    "REFUSED_DECODER",
    "SENT_DECODER",
    "Dispatch",
    "Dispatcher",
    "FollowUp",
    "FollowUpSettings",
    "JobScope",
    "LocalRun",
    "Observed",
    "Plan",
    "PrepareArguments",
    "QueuePreferences",
    "Queued",
    "Refused",
    "Sent",
    "Temporal",
    "neighbors",
    "ranged",
    "reserved",
    "scene_of",
]
