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

from rasm.datablocks.rna.enums import case_choices
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_jobs.queues.notices import Endpoint, Listener
from rasm.render_jobs.workers.supervision import Machine
from rasm.render_jobs.workers.targets import JobFile, Renderon, Target

# --- [VALUES] ---------------------------------------------------------------------------

TARGET_CHOICES: Final = case_choices(Target)

DEFAULT_TARGET: Final = TARGET_CHOICES[0][4]

# --- [TYPES] ----------------------------------------------------------------------------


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
    retries: Annotated[int, bpy.props.IntProperty(name="Retries", description="Restarts of crashed render from remaining frames", min=0, default=Machine().retries)]
    sampled: Annotated[bool, bpy.props.BoolProperty(name="Sampled", description="Render first two frames of each ready job before others", default=Machine().sampled)]
    machine: Annotated[
        str, bpy.props.StringProperty(name="Machine Command", description="Program that runs a shell line on another machine with the same file paths, as in ssh render-01, this machine when empty")
    ]
    machine_blender: Annotated[str, bpy.props.StringProperty(name="Machine Blender", description="Blender program on that machine, the path of this one when empty")]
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
                return Machine(command=tuple(shlex.split(self.machine)), blender=self.machine_blender or None, retries=self.retries, sampled=self.sampled)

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QueuePreferences", "Queued"]
