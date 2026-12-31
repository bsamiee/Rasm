"""Preferences of a machine for the queues it sends and renders: where they go, how machines share them, notices and power."""

import datetime
from functools import partial
import shlex
import threading
from typing import Annotated, Final

import bpy
from expression import Error
from expression.extra.result import catch

from rasm.addons.layout.buttons import Button
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import PropertyCollection
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.queues.notices import Listener, Notice
from rasm.render_jobs.workers.supervision import RunSettings
from rasm.render_jobs.workers.targets import JobFile, Machine, MachinePool, Renderon, Target

# --- [VALUES] ---------------------------------------------------------------------------

TARGET_CHOICES: Final = enum_items(Target)
DEFAULT_TARGET: Final = TARGET_CHOICES[0][4]

DEFAULTS: Final = RunSettings()
ONLINE_ACCESS: Final = Equals(descriptor=Descriptor(root=bpy.types.Preferences, owner="system", prop=bpy.types.PreferencesSystem.bl_rna.properties["use_online_access"]))

# --- [TYPES] ----------------------------------------------------------------------------


class QueueMachine(bpy.types.PropertyGroup):
    """Another machine that renders queues."""

    name: Annotated[str, bpy.props.StringProperty(name="Command", description="Program that runs a shell line on the machine, as in ssh render-01")]
    use: Annotated[bool, bpy.props.BoolProperty(name="Use", description="Render on this machine too", default=True)]
    blender: Annotated[str, bpy.props.StringProperty(name="Blender", description="Blender program on the machine, the path of this one when empty")]


class QueuePreferences(bpy.types.PropertyGroup):
    """Where queues go, how machines share them, notices and power."""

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
    here: Annotated[bool, bpy.props.BoolProperty(name="This Machine", description="Render on this machine", default=True)]
    machines: Annotated[
        PropertyCollection[QueueMachine],
        bpy.props.CollectionProperty(type=QueueMachine, name="Other Machines", description="Machines a queue starts on beside this one, with the same extension installed"),
    ]
    roots: Annotated[
        str,
        bpy.props.StringProperty(
            name="Shared Folders", description="Folder the machines share, at each place one of them mounts it, separated by semicolons, as in /Volumes/show; /mnt/show. Empty where all use one path"
        ),
    ]
    scout_frames: Annotated[int, bpy.props.IntProperty(name="Scout Frames", description="Frames of each job rendered before the rest of any", min=0, default=DEFAULTS.scout_frames)]
    retries: Annotated[int, bpy.props.IntProperty(name="Retries", description="Restarts of a crashed render before a machine gives up its frame", min=0, default=DEFAULTS.retries)]
    task_timeout: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Task Timeout", description="Longest time a frame or tile may take before its render counts as hung, no limit at 0", subtype="TIME_ABSOLUTE", min=0.0, max=threading.TIMEOUT_MAX
        ),
    ]
    executable: Annotated[str, bpy.props.StringProperty(name="B-Renderon", description="B-Renderon program, queue file alone when empty", subtype="FILE_PATH")]
    blender: Annotated[str, bpy.props.StringProperty(name="B-Renderon Blender", description="B-Renderon name of rendering Blender", default=Renderon().blender)]
    folder: Annotated[str, bpy.props.StringProperty(name="Job Folder", description="Job file folder, the one of the jobs when empty", subtype="DIR_PATH")]
    command: Annotated[str, bpy.props.StringProperty(name="Command", description="Program taking job file path, job file alone when empty", subtype="FILE_PATH")]
    server: Annotated[str, bpy.props.StringProperty(name="Notice Server", description="ntfy server", default=Listener().url)]
    topic: Annotated[str, bpy.props.StringProperty(name="Notice Topic", description="Topic devices subscribe to, no notices when empty")]
    awake: Annotated[bool, bpy.props.BoolProperty(name="Keep Awake", description="Prevent sleep while queue renders", default=True)]
    shutdown: Annotated[bool, bpy.props.BoolProperty(name="Shut Down", description="Shut down one minute after the last queue this machine renders has finished")]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Heartbeat",
            description="Seconds between looks of a machine at the queue",
            subtype="TIME_ABSOLUTE",
            min=datetime.timedelta.resolution.total_seconds(),
            max=threading.TIMEOUT_MAX,
            default=DEFAULTS.interval.total_seconds(),
        ),
    ]
    misses: Annotated[
        int, bpy.props.IntProperty(name="Missed Heartbeats", description="Missed heartbeats before the frames of a machine go to others", min=2, default=DEFAULTS.machine_timeout // DEFAULTS.interval)
    ]
    kept: Annotated[
        int, bpy.props.IntProperty(name="Queues Kept", description="Newest queues whose job files, runs and logs stay. One that has not finished stays as well", min=1, max=1000, default=16)
    ]

    @property
    def target(self) -> Target:
        """Target with its configured settings."""
        match self.kind:
            case Renderon.__name__:
                return Renderon(executable=self.executable or None, blender=self.blender)
            case JobFile.__name__:
                return JobFile(folder=bpy.path.abspath(self.folder) or None, command=bpy.path.abspath(self.command) or None)
            case _:
                others = tuple(Machine(command=words, blender=row.blender or None) for row in self.machines if row.use and (words := tuple(shlex.split(row.name))))
                roots = tuple(root for text in self.roots.split(";") if (root := text.strip())) if others else ()
                return MachinePool(machines=(*((Machine(),) if self.here or not others else ()), *others), roots=roots, settings=self.settings)

    @property
    def settings(self) -> RunSettings:
        """How the machines of a run share its work, one that misses its heartbeats losing its frames to others."""
        interval = datetime.timedelta(seconds=self.interval)
        limit = datetime.timedelta(seconds=self.task_timeout) or None
        return RunSettings(scout_frames=self.scout_frames, retries=self.retries, task_timeout=limit, interval=interval, machine_timeout=interval * self.misses)

    def post(self, notice: Notice, /) -> Outcome[None]:
        """Posts a notice to the topic, nothing without one. A topic needs online access, which the system preferences and `--offline-mode` decide."""
        if self.topic and not bpy.app.online_access:
            return Error(Fault.of(BlenderReason.REQUIRED, ONLINE_ACCESS.message))
        listener = catch(Listener, exception=ValueError)(url=self.server, topic=self.topic or None).map_error(partial(Fault.of, Reason.INVALID, f"Notice Server {self.server!r}"))
        return listener.bind(lambda held: held.publish(notice))


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(icon="INFO", options=frozenset())
def post_test_notice(call: Call) -> Outcome[Finished]:
    """Post a test notice to the topic."""
    return QUEUE_PREFERENCES.read(call.addon).bind(lambda preferences: preferences.post(Notice.test())).map(lambda _: Finished(reports=(("INFO", "Notice posted"),)))


# --- [COMPOSITION] ----------------------------------------------------------------------

QUEUE_PREFERENCES: Final = Attachment(key="render_queue", form=QueuePreferences, owner=bpy.types.AddonPreferences, items=(Button(post_test_notice),))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["post_test_notice"]
