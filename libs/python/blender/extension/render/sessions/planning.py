"""Render plans, temporal follow-up jobs, and queue observations."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
import copy
import datetime
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain, product, starmap
from pathlib import Path
from shutil import rmtree
import subprocess
import threading
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import portalocker

from rasm.imaging.analysis.temporal import TemporalFrame
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.stores import content_hash, RecordFile, removed
from rasm.rendering.batch.control import leased
from rasm.rendering.batch.host import HostCommands, RunCommand, RunFile
from rasm.rendering.batch.notices import Endpoint, Listener, Notice, published
from rasm.rendering.batch.processes import terminate_child
from rasm.rendering.batch.queue import FixedCamera, Frames, JobCamera, Liveness, MarkedCamera, Marker, observed, Progress, RenderQueue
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
from ...scene.cameras import camera_cuts, view_cameras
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

    @classmethod
    def preparation(cls, code: int | None, /) -> Self:
        """Describes a preparation process that ended without a receipt."""
        message = "Preparation stopped" if code is None else Fault.of(Reason.FAILED, RunCommand.PREPARE, code, member="process exited before recording a result")[0].message
        return cls(messages=(message,))


class PrepareArguments(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key and target `prepare` command reads."""

    plan: str
    target: Target
    source: str | None = None

    @property
    def capture(self) -> Option[Path]:
        """Location of the captured file beside the authored blend."""
        return option.of_optional(self.source).map(lambda source: Path(source).absolute().with_name(f".{self.plan}") / Path(source).name)

    def staging(self, source: Path, /) -> Path:
        """Job snapshots staged at the same depth as their published locations."""
        return source.absolute().parent / "snapshots" / f".{self.plan}"

    def released(self) -> Outcome[None]:
        """Removes the captured blend and its temporary directory."""

        def discard(operation: Callable[[Path], None], path: Path) -> Outcome[None]:
            match catch(operation, exception=OSError)(path):
                case Ok() | Error(error=FileNotFoundError()):
                    return Ok(None)
                case Error(error):
                    return Error(Fault.of(Reason.UNWRITABLE, path, error))

        files = self.capture.to_list()
        directories = (*((Path.rmdir, file.parent) for file in files), *((rmtree, self.staging(Path(source))) for source in option.of_optional(self.source).to_list()))
        return accumulated(chain(map(removed, files), starmap(discard, directories))).map(lambda _: None)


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
                return JobFile(folder=bpy.path.abspath(self.folder) or None, command=bpy.path.abspath(self.command) or None)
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

    def next(self, stale: datetime.timedelta, now: datetime.datetime, /) -> bool:
        """Whether another observation can discover work or a final receipt."""
        match self.sent, self.progress:
            case _, _ if self.refused:
                return False
            case Some(Sent(target=LocalMachine())), Some((progress, beat)):
                return self.active or progress.phase(beat, now, stale, owned=False) is Liveness.ACTIVE
            case Some(Sent(target=Renderon())), _:
                return False
            case Some(Sent(target=JobFile())), Some((progress, _)):
                return progress.ending is None
            case _:
                return True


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

        def scoped(index: int, scope: JobScope, scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            def enabled(settings: G) -> Outcome[tuple[JobScope, ...]]:
                if not settings.enabled:
                    return Ok((scope,))
                frames = ranged(scene)
                nearby = neighbors(frames, scope.camera)

                def split(_: OutputPath) -> tuple[JobScope, ...]:
                    sources = {held for frame in frames.numbers for held in (frame, *nearby(frame)) if held is not None}
                    return copy.replace(scope, raw_frames=tuple(sorted(sources))), copy.replace(scope, raw_source=index, prerequisites=(index,))

                return (
                    temporal_layers(scene, scope, frames)
                    .bind(lambda layers: simulation_caches(scene, layers, frames))
                    .bind(lambda _: ScenePaths().bound(identity))
                    .bind(lambda pathed: pathed.path(scene, day))
                    .filter_with(lambda path: NumberKey.VERSION in path.name.keys, lambda _: Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))
                    .map(split)
                )

            return self.settings.read(identity, scene).bind(enabled)

        return accumulated(scene_of(scope.scene).bind(partial(scoped, index, scope)) for index, scope in enumerate(plan.scopes)).map(
            lambda groups: copy.replace(plan, scopes=(*(group[0] for group in groups), *chain.from_iterable(group[1:] for group in groups)))
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires the scene settings."""
        return (self.settings,)


class QueueState:
    """Last queue observation, its native timer, and the preparation process with guaranteed cleanup on exit/cancel."""

    def __init__(self, identity: Identity) -> None:
        self.identity = identity
        self.host = HostCommands(
            binary=bpy.app.binary_path, folder=str(identity.folder / "runs"), commands={command: identity.identifier(command) for command in RunCommand}, logs=identity.telemetry.handler
        )
        self.observed: Option[Observed] = NOTHING
        self.watching: Callable[[], float | None] | None = None
        self.preparing: tuple[PrepareArguments, subprocess.Popen[bytes]] | None = None

    def started(self, arguments: PrepareArguments, process: subprocess.Popen[bytes]) -> None:
        self.preparing = arguments, process

    def released(self, arguments: PrepareArguments) -> None:
        self.preparing = None
        self.identity.telemetry.faulted(arguments.released())

    def cancel(self) -> Outcome[Option[Refused]]:
        match self.preparing:
            case arguments, process:
                code = process.poll()
                if code is None and not terminate_child(process, owned=True):
                    return Error(Fault.of(Reason.FAILED, RunCommand.PREPARE, process.pid, member="process still running"))
                self.released(arguments)

                def recorded(sent: Option[Sent]) -> Outcome[Option[Refused]]:
                    if sent.is_some():
                        return Ok(NOTHING)
                    return (
                        RecordFile(path=self.host.path(arguments.plan, RunFile.REFUSED), decoder=REFUSED_DECODER)
                        .found()
                        .bind(lambda refused: Ok(refused) if refused.is_some() else self.refused(arguments.plan, Refused.preparation(code)).map(Some))
                    )

                return RecordFile(path=self.host.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER).found().bind(recorded)
            case None:
                return Ok(NOTHING)

    def refused(self, plan: str, refusal: Refused, /) -> Outcome[Refused]:
        return RecordFile(path=self.host.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).written(refusal).map(lambda _: refusal)

    def exited(self) -> Option[tuple[str, int]]:
        match self.preparing:
            case arguments, process if (code := process.poll()) is not None:
                self.released(arguments)
                return Some((arguments.plan, code))
            case _:
                return NOTHING

    def close(self) -> Outcome[None]:
        cancelled = self.cancel()
        match self.watching:
            case tick if tick is not None and bpy.app.timers.is_registered(tick):
                bpy.app.timers.unregister(tick)
        self.watching = None
        return cancelled.map(lambda _: None)

    @classmethod
    @contextmanager
    def held(cls, identity: Identity) -> Generator[Self]:
        state = cls(identity)
        try:
            yield state
        finally:
            identity.telemetry.faulted(state.close())

    def watched(self, tick: Callable[[], float | None]) -> None:
        match self.watching:
            case held if held is not None and bpy.app.timers.is_registered(held):
                return
        self.watching = tick
        bpy.app.timers.register(tick, first_interval=1.0, persistent=True)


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
            cuts = tuple(Marker(frame=frame, camera=camera.name) for frame, camera in camera_cuts(scene))
            return MarkedCamera(camera=None if cuts or scene.camera is None else scene.camera.name, markers=cuts)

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
        """Reads the selected plan's submission and persisted frame receipts."""
        host = self.state.host

        def progress(sent: Sent) -> Outcome[tuple[Option[tuple[Progress, datetime.datetime]], bool]]:
            match sent.local(host), sent.target, sent.issued:
                case Some(run), _, _:
                    owned = True
                case _, JobFile(), (file,):
                    run, owned = Run(queue=file, target=LocalMachine()), False
                case _:
                    return Ok((NOTHING, False))
            target = run.located(host)
            key = run.key_for(sent.queue, target)
            return observed(run.progress(sent.queue, target).path).map(lambda receipt: (receipt.filter(lambda pair: pair[0].queue == key), owned and target.active(key.hex())))

        def read(plan: str) -> Outcome[Observed]:
            return joined(
                lambda sent, refused: (
                    sent
                    .map(progress)
                    .default_value(Ok((NOTHING, False)))
                    .map(lambda held: Observed(plan=plan, sent=sent, progress=held[0], active=held[1], refused=refused.map(lambda item: item.messages).default_value(())))
                ),
                RecordFile(path=host.path(plan, RunFile.SENT), decoder=SENT_DECODER).found(),
                RecordFile(path=host.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).found(),
            )

        return rooted(bpy.types.WindowManager, context).bind(lambda manager: self.queued.struct(manager).dispatched.map(lambda plan: read(plan).map(Some)).default_value(Ok(NOTHING)))

    def local_run(self, context: bpy.types.Context) -> Outcome[tuple[Run, RenderQueue, Progress, datetime.datetime, bool]]:
        """Reads the current local supervisor and its latest receipt."""
        return self.observation(context).bind(
            lambda found: next(
                (
                    Ok((run, sent.queue, progress, beat, held.active))
                    for held in found.to_list()
                    for sent in held.sent.to_list()
                    for run in sent.local(self.state.host).to_list()
                    for progress, beat in held.progress.to_list()
                ),
                Error(Fault.of(Reason.ABSENT, self.queued, member=RunFile.PROGRESS)),
            )
        )

    def ticked(self) -> Outcome[bool]:
        """Observes the current plan and records process exits that produced no receipt."""
        exited = self.state.exited()

        def refreshed(fresh: Option[Observed], preferences: QueuePreferences) -> Outcome[bool]:
            state = self.state
            match fresh, exited:
                case Some(held), Some((plan, code)) if held.plan == plan and held.sent.is_none() and not held.refused:
                    refusal = Refused.preparation(code)
                    state.observed = Some(msgspec.structs.replace(held, refused=refusal.messages))
                    return state.refused(plan, refusal).map(lambda _: False)
                case _:
                    state.observed = fresh
                    now = datetime.datetime.now(datetime.UTC)
                    return Ok(fresh.map(lambda held: held.next(preferences.stale, now)).default_value(value=False))

        return joined(refreshed, self.observation(bpy.context), self.preference.read(self.identity))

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
            selections = tuple(copy.replace(path.fields, texts={**path.fields.texts, **dict(row)}) for row in product(*varied))
            ledger_keys = tuple(content_hash(OutputName, path.name, tuple(sorted((key, value) for key, value in fields.texts.items() if key in fixed))).hex() for fields in selections)
            floor = scope.version if scope.version is not None else path.fields.numbers.get(NumberKey.VERSION, 1)
            version = max(floor, path.next_version(scene, selections=selections), *(found.next.get(key, 1) for key in ledger_keys))
            return ledger.written(VersionReservations(next={**found.next, **dict.fromkeys(ledger_keys, version + 1 + bool(scope.raw_frames))})).map(lambda _: Some(version))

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


def temporal_layers(scene: bpy.types.Scene, scope: JobScope, frames: Frames, /) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
    """Resolves the layers that can provide temporal vector passes for the requested cameras."""
    names = cameras_of(scope.camera)
    cameras = tuple(camera for name in names if (camera := scene.objects.get(name)) is not None)
    render = scene.render
    spherical = render.use_multiview and render.views_format == "STEREO_3D" and render.use_spherical_stereo
    strips = (strip for editor in option.of_optional(scene.sequence_editor).to_list() for strip in editor.strips if not strip.mute and not isinstance(strip, bpy.types.SoundStrip))

    def supported(camera: bpy.types.Object) -> bool:
        optics = camera.data
        return isinstance(optics, bpy.types.Camera) and (optics.type == "ORTHO" or (optics.type == "PERSP" and not (spherical and optics.stereo.use_spherical_stereo)))

    return (
        view_cameras(scene, cameras)
        .filter_with(
            lambda views: bool(names) and len(names) == len(cameras) and all(map(supported, dict.fromkeys(views.values() if views else cameras))),
            partial(Fault.of, Reason.OUTSIDE, scene, member="temporal perspective or orthographic camera"),
        )
        .filter_with(lambda _: render.engine in {"CYCLES", "BLENDER_EEVEE"}, lambda _: Fault.of(Reason.OUTSIDE, scene, render.engine, member="temporal renderer with a native Vector pass"))
        .filter_with(lambda _: not render.use_motion_blur, lambda _: Fault.of(Reason.UNMET, scene, member="Motion Blur off for the temporal Vector pass"))
        .filter_with(
            lambda _: not render.use_sequencer or not any(strip.left_handle <= frames.end and strip.right_handle > frames.start for strip in strips),
            lambda _: Fault.of(Reason.UNMET, scene, member="temporal render without active video sequencer output"),
        )
        .bind(lambda _: Ok(used(scene)) if scope.layer is None else layer_of(scene, scope.layer).map(lambda layer: (layer,)))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, scene, member="temporal view layer"))
    )


def simulation_caches(scene: bpy.types.Scene, layers: Iterable[bpy.types.ViewLayer], frames: Frames, /) -> Outcome[tuple[bpy.types.PointCache, ...]]:
    """Resolves baked point caches for simulations participating in the temporal render."""

    def baked(owner: bpy.types.ID, cache_item: bpy.types.PointCache) -> Outcome[bpy.types.PointCache]:
        return Ok(cache_item).filter_with(
            lambda cache: cache.is_baked and cache.frame_start <= frames.start <= frames.end <= cache.frame_end,
            lambda _: Fault.of(Reason.UNMET, owner.name, member="temporal simulation cache baked over the scene range"),
        )

    def simulated(owner: bpy.types.Object, modifier: bpy.types.Modifier) -> Iterable[Outcome[bpy.types.PointCache]]:
        match modifier:
            case bpy.types.ClothModifier(point_cache=cache_item) | bpy.types.SoftBodyModifier(point_cache=cache_item):
                return (baked(owner, cache_item),)
            case bpy.types.DynamicPaintModifier(canvas_settings=bpy.types.DynamicPaintCanvasSettings(canvas_surfaces=surfaces)):
                return (baked(owner, surface.point_cache) for surface in surfaces)
            case bpy.types.NodesModifier(node_group=bpy.types.NodeTree() as group) if not any(
                isinstance(node, bpy.types.GeometryNodeSimulationOutput) for tree in nested((group,)) for node in tree.nodes
            ):
                return ()
            case bpy.types.FluidModifier(domain_settings=bpy.types.FluidDomainSettings()) | bpy.types.NodesModifier(node_group=bpy.types.NodeTree()):
                return (Error(Fault.of(Reason.OUTSIDE, owner.name, modifier.name, member="temporal simulation with reproducible random access")),)
            case _:
                return ()

    objects = dict.fromkeys(obj for layer in layers for obj in layer.objects if not obj.hide_render)
    return accumulated(
        chain(
            (baked(scene, world.point_cache) for world in option.of_optional(scene.rigidbody_world).to_list() if world.enabled),
            (baked(obj, particle.point_cache) for obj in objects for particle in obj.particle_systems),
            (outcome for obj in objects for modifier in obj.modifiers if modifier.show_render for outcome in simulated(obj, modifier)),
        )
    )


def neighbors(frames: Frames, camera: JobCamera) -> Callable[[int], tuple[int | None, int | None]]:
    """Binds a job's range and camera cuts to a lookup of its immediate temporal neighbors."""
    starts = frozenset(marker.frame for marker in camera.markers) if isinstance(camera, MarkedCamera) else frozenset()
    cuts = starts - {min(starts, default=frames.start)}

    def nearby(frame: int) -> tuple[int | None, int | None]:
        return frame - 1 if frame > frames.start and frame not in cuts else None, frame + 1 if frame < frames.end and frame + 1 not in cuts else None

    return nearby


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
