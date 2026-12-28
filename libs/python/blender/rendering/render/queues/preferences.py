"""Native storage and preferences for render queue dispatch."""

import datetime
from functools import partial
import shlex
import threading
from typing import Annotated, Final

import bpy
from expression import Option, Some
from expression.extra.result import catch
import numpy

from rasm.datablocks.rna.enums import enum_items
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.queues.notices import Listener
from rasm.render_jobs.workers.supervision import RunSettings
from rasm.render_jobs.workers.targets import JobFile, Machine, MachinePool, Renderon, Target

# --- [VALUES] ---------------------------------------------------------------------------

TARGET_CHOICES: Final = enum_items(Target)

DEFAULT_TARGET: Final = TARGET_CHOICES[0][4]

# --- [TYPES] ----------------------------------------------------------------------------


class SentPlan(bpy.types.PropertyGroup):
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
    here: Annotated[bool, bpy.props.BoolProperty(name="This Machine", description="Render on this machine", default=True)]
    machines: Annotated[
        str,
        bpy.props.StringProperty(
            name="Other Machines", description="Programs that each run a shell line on another machine with the same file paths, separated by semicolons, as in ssh render-01; ssh render-02"
        ),
    ]
    machine_blender: Annotated[str, bpy.props.StringProperty(name="Their Blender", description="Blender program on the other machines, the path of this one when empty")]
    roots: Annotated[
        str,
        bpy.props.StringProperty(
            name="Shared Folders", description="Folder the machines share, at each place one of them mounts it, separated by semicolons, as in /Volumes/show; /mnt/show. Empty where all use one path"
        ),
    ]
    scout_frames: Annotated[int, bpy.props.IntProperty(name="Scout Frames", description="Frames of each job rendered before the rest of any", min=0, default=RunSettings().scout_frames)]
    retries: Annotated[int, bpy.props.IntProperty(name="Retries", description="Restarts of a crashed render before a machine gives up its frame", min=0, default=RunSettings().retries)]
    task_timeout: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Task Timeout", description="Longest time a frame or tile may take before its render counts as hung, no limit at 0", subtype="TIME_ABSOLUTE", min=0.0, max=threading.TIMEOUT_MAX
        ),
    ]
    executable: Annotated[str, bpy.props.StringProperty(name="B-Renderon", description="B-Renderon program, queue file alone when empty", subtype="FILE_PATH")]
    blender: Annotated[str, bpy.props.StringProperty(name="B-Renderon Blender", description="B-Renderon name of rendering Blender", default=Renderon().blender)]
    folder: Annotated[str, bpy.props.StringProperty(name="Job Folder", description="Job file folder, extension folder when empty", subtype="DIR_PATH")]
    command: Annotated[str, bpy.props.StringProperty(name="Command", description="Program taking job file path, job file alone when empty", subtype="FILE_PATH")]
    server: Annotated[str, bpy.props.StringProperty(name="Notice Server", description="ntfy server", default=Listener().url)]
    topic: Annotated[str, bpy.props.StringProperty(name="Notice Topic", description="Topic devices subscribe to, no notices when empty")]
    awake: Annotated[bool, bpy.props.BoolProperty(name="Keep Awake", description="Prevent sleep while queue renders", default=True)]
    shutdown: Annotated[bool, bpy.props.BoolProperty(name="Shut Down", description="Shut down one minute after queue finishes")]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Heartbeat",
            description="Seconds between looks of a machine at the queue",
            subtype="TIME_ABSOLUTE",
            min=float(numpy.finfo(numpy.float32).tiny),
            max=threading.TIMEOUT_MAX,
            default=RunSettings().interval.total_seconds(),
        ),
    ]
    misses: Annotated[int, bpy.props.IntProperty(name="Missed Heartbeats", description="Missed heartbeats before the frames of a machine go to others", min=2, default=10)]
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
                others = tuple(Machine(command=words, blender=self.machine_blender or None) for command in self.machines.split(";") if (words := tuple(shlex.split(command))))
                roots = tuple(root for text in self.roots.split(";") if (root := text.strip())) if others else ()
                return MachinePool(machines=(*((Machine(),) if self.here or not others else ()), *others), roots=roots, settings=self.settings)

    @property
    def settings(self) -> RunSettings:
        """How the machines of a run share its work, one that misses its heartbeats losing its frames to others."""
        interval = datetime.timedelta(seconds=self.interval)
        limit = datetime.timedelta(seconds=self.task_timeout) or None
        return RunSettings(scout_frames=self.scout_frames, retries=self.retries, task_timeout=limit, interval=interval, machine_timeout=interval * self.misses)

    @property
    def listener(self) -> Outcome[Listener]:
        """Notice server and topic, an `INVALID` fault for a server address outside an `http` or `https` URL naming a host."""
        return catch(Listener, exception=ValueError)(url=self.server, topic=self.topic or None).map_error(partial(Fault.of, Reason.INVALID, f"Notice Server {self.server!r}"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
