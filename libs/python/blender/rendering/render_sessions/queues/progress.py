"""Queue preparation processes and cached observations in a Blender session."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
import datetime
import subprocess
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.render_jobs.queues.files import QueueFiles, RunFile
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import HostCommands, RunCommand
from rasm.render_jobs.workers.processes import terminate_child
from rasm.render_jobs.workers.targets import JobFile, Renderon
from rasm.render_sessions.queues.records import PrepareArguments, Refused, REFUSED_DECODER, Sent, SENT_DECODER

# --- [TYPES] ----------------------------------------------------------------------------


class Observed(msgspec.Struct, frozen=True, kw_only=True):
    """Plan key, sent record, refusals, and local progress the timer last read."""

    plan: str
    sent: Option[Sent]
    progress: Option[tuple[Progress, datetime.datetime]]
    active: bool = False
    refused: tuple[str, ...] = ()

    def alive(self, stale: datetime.timedelta, now: datetime.datetime, /) -> bool:
        """Whether a supervisor runs the queue, known by its lease on this machine and by its last heartbeat while it starts or runs elsewhere."""
        return self.active or self.progress.filter(lambda held: now - held[1] < stale).is_some()

    def next(self, stale: datetime.timedelta, now: datetime.datetime, /) -> bool:
        """Whether another observation can discover work or a final receipt."""
        match self.sent, self.progress:
            case _, _ if self.refused:
                return False
            case Some(Sent(target=Renderon())), _:
                return False
            case Some(Sent(target=target)), Some((progress, _)):
                return progress.ending is None and (isinstance(target, JobFile) or self.alive(stale, now))
            case _:
                return True


class QueueState:
    """Last queue observation, its native timer, and the preparation process with guaranteed cleanup on exit/cancel."""

    def __init__(self, identity: Identity) -> None:
        """Start with the queue's local files and no pending preparation or timer."""
        self.identity = identity
        access = "--online-mode" if bpy.app.online_access else "--offline-mode"
        self.host = HostCommands(
            arguments=(access,) if bpy.app.online_access_override else (),
            binary=bpy.app.binary_path,
            files=QueueFiles(folder=identity.folder / "runs"),
            commands={command: identity.identifier(command) for command in RunCommand},
            logs=identity.telemetry.handler,
        )
        self.observed: Option[Observed] = NOTHING
        self.watching: Callable[[], float | None] | None = None
        self.preparing: tuple[PrepareArguments, subprocess.Popen[bytes]] | None = None

    def started(self, arguments: PrepareArguments, process: subprocess.Popen[bytes]) -> None:
        """Track a preparation process until it completes or is cancelled."""
        self.preparing = arguments, process

    def released(self, arguments: PrepareArguments) -> None:
        """Release the preparation belonging to this plan."""
        self.preparing = None
        self.identity.telemetry.faulted(arguments.released())

    def cancel(self) -> Outcome[Option[Refused]]:
        """Stop pending preparation and record a refusal if the worker never accepted the plan."""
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
                        RecordFile(path=self.host.files.path(arguments.plan, RunFile.REFUSED), decoder=REFUSED_DECODER)
                        .found()
                        .bind(lambda refused: Ok(refused) if refused.is_some() else self.refused(arguments.plan, Refused.preparation(code)).map(Some))
                    )

                return RecordFile(path=self.host.files.path(arguments.plan, RunFile.SENT), decoder=SENT_DECODER).found().bind(recorded)
            case None:
                return Ok(NOTHING)

    def refused(self, plan: str, refusal: Refused, /) -> Outcome[Refused]:
        """Record why the plan could not be prepared."""
        return RecordFile(path=self.host.files.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).written(refusal).map(lambda _: refusal)

    def exited(self) -> Option[tuple[str, int]]:
        """Release an exited process and return the plan and exit status."""
        match self.preparing:
            case arguments, process if (code := process.poll()) is not None:
                self.released(arguments)
                return Some((arguments.plan, code))
            case _:
                return NOTHING

    @property
    def timer(self) -> Option[Callable[[], float | None]]:
        """Active Blender timer for this queue."""
        return option.of_optional(self.watching).filter(bpy.app.timers.is_registered)

    def close(self) -> Outcome[None]:
        """Cancel pending preparation and unregister the progress timer."""
        cancelled = self.cancel()
        seq.iter(bpy.app.timers.unregister)(self.timer.to_list())
        self.watching = None
        return cancelled.map(lambda _: None)

    @classmethod
    @contextmanager
    def held(cls, identity: Identity) -> Generator[Self]:
        """Keep preparation and progress state until the add-on unregisters."""
        state = cls(identity)
        try:
            yield state
        finally:
            identity.telemetry.faulted(state.close())

    def watched(self, tick: Callable[[], float | None]) -> None:
        """Start the progress timer if it is idle."""
        if self.timer.is_none():
            bpy.app.timers.register(tick, first_interval=1.0, persistent=True)
            self.watching = tick


# --- [COMPOSITION] ----------------------------------------------------------------------

QUEUES: Final = Resource[QueueState](made=QueueState.held)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Observed", "QueueState"]
