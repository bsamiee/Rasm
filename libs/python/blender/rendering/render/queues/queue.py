"""Binds a Blender render queue to its scene, settings, and run state."""

from collections.abc import Callable
import datetime
from functools import partial, reduce
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attached
from rasm.addons.settings.preferences import Preference
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.render.execution.renderers import Renderer
from rasm.render.files.controls import PassRouting
from rasm.render.queues.plans import Dispatch, Plan, plan_scenes
from rasm.render.queues.preferences import QueuePreferences, SentPlan
from rasm.render.queues.progress import Observed, QueueState, Refused, REFUSED_DECODER
from rasm.render.queues.temporal import FollowUp
from rasm.render.sets.members import Members
from rasm.render_jobs.queues.files import QueueFile, QueueFiles, RunFile, Watched
from rasm.render_jobs.queues.notices import Listener, Notice, publish
from rasm.render_jobs.workers.targets import Submission, SUBMISSION_DECODER

# --- [TYPES] ----------------------------------------------------------------------------


class Dispatcher(msgspec.Struct, frozen=True):
    """Bound queue dependencies and session state."""

    addon: Addon
    state: QueueState
    members: Members
    routing: PassRouting
    queued: Attached[SentPlan]
    render: Renderer
    planning: Callable[[Addon, Plan], Outcome[Plan]] | None
    preparing: Callable[[Addon, Plan], Outcome[Plan]] | None
    preference: Preference[QueuePreferences]
    temporal: FollowUp | None = None

    # --- [REQUESTS]

    @staticmethod
    def connected() -> Outcome[None]:
        """Requires `bpy.app.online_access`, set by preferences and `--offline-mode`."""
        online = Equals(descriptor=Descriptor(root=bpy.types.Preferences, owner="system", prop=bpy.types.PreferencesSystem.bl_rna.properties["use_online_access"]))
        return Ok(None) if bpy.app.online_access else Error(Fault.of(BlenderReason.REQUIRED, online.message))

    @staticmethod
    def posted(listener: Outcome[Listener], notice: Notice) -> Outcome[None]:
        """Posts notice to the listener the preferences hold, requiring online access for an enabled topic."""
        return listener.bind(lambda held: (Dispatcher.connected() if held.topic is not None else Ok(None)).bind(lambda _: publish(held, notice)))

    def planned(self, context: bpy.types.Context, dispatch: Dispatch, moment: datetime.datetime, *, sending: bool) -> Outcome[Plan]:
        """Plans what the dialog asks for, with the second deliveries and what the extension changes about a plan it counts or sends."""
        revise = self.preparing if sending and self.preparing is not None else self.planning
        steps = (*(() if self.temporal is None else (self.temporal.planned,)), *(() if revise is None else (revise,)))
        return reduce(lambda plan, step: plan.bind(partial(step, self.addon)), steps, plan_scenes(context, dispatch, moment, self.members))

    # --- [OBSERVATION]

    def observation(self, context: bpy.types.Context) -> Outcome[Callable[[], Outcome[Option[Observed]]]]:
        """Returns the read of where the selected plan went and of its run on whatever machines render it. It takes nothing from Blender and can wait for a drive. A run whose drive is away stays as it was last read."""
        state = self.state
        beside, earlier = QueueFiles(folder=Path(bpy.data.filepath).absolute().parent / "snapshots"), state.observed

        def watched(plan: str, sent: Submission) -> Outcome[Option[Watched]]:
            known = earlier.filter(lambda held: held.plan == plan).bind(lambda held: held.run)
            return Ok(NOTHING) if sent.queue is None else sent.queue.watch(known.to_optional()).map(Some).or_else_with(lambda _: Ok(known))

        def submitted(plan: str) -> Outcome[Option[Submission]]:
            def found(files: QueueFiles) -> Outcome[Option[Submission]]:
                return RecordFile(path=files.path(plan, RunFile.SENT), decoder=SUBMISSION_DECODER).found()

            return found(state.host.files).bind(lambda here: Ok(here) if here.is_some() else found(beside))

        def read(plan: str) -> Outcome[Option[Observed]]:
            return combined(submitted(plan), RecordFile(path=state.host.files.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).found()).bind(
                lambda sent, refused: (
                    sent
                    .map(partial(watched, plan))
                    .default_value(Ok(NOTHING))
                    .map(lambda run: Some(Observed(plan=plan, sent=sent, run=run, refused=refused.map(lambda item: item.messages).default_value(()))))
                )
            )

        nothing: Callable[[], Outcome[Option[Observed]]] = lambda: Ok(NOTHING)
        return context_member(context, bpy.types.WindowManager).map(lambda manager: self.queued.struct(manager).dispatched.map(lambda plan: partial(read, plan)).default_value(nothing))

    def current(self, context: bpy.types.Context) -> Outcome[tuple[Submission, QueueFile, Watched]]:
        """Reads the queue of the selected plan with its run."""
        return (
            self
            .observation(context)
            .bind(lambda read: read())
            .bind(
                lambda found: next(
                    (Ok((sent, file, run)) for held in found.to_list() for sent in held.sent.to_list() for file in option.of_optional(sent.queue).to_list() for run in held.run.to_list()),
                    Error(Fault.of(Reason.ABSENT, self.queued, member=RunFile.PROGRESS)),
                )
            )
        )

    def ticked(self) -> Outcome[float | None]:
        """Takes the last read of the current plan and starts the next one beside Blender's main loop, until nothing it sent is pending.

        A preparation that ended without a word is recorded as refused, by a read that started after its end.

        Returns:
            Seconds to the next call, `None` once nothing is pending, or the faults of a read.
        """
        state = self.state
        state.ended = state.ended.or_else_with(state.exited)

        def refreshed(fresh: Option[Observed], ended: Option[tuple[str, int]], preferences: QueuePreferences) -> Outcome[bool]:
            state.ended = NOTHING if ended == state.ended else state.ended
            match fresh, ended:
                case Some(held), Some((plan, code)) if held.plan == plan and held.sent.is_none() and not held.refused:
                    refusal = Refused.preparation(code)
                    state.observed = Some(msgspec.structs.replace(held, refused=refusal.messages))
                    return state.refused(plan, refusal, timeout=datetime.timedelta()).map(lambda _: False)
                case _:
                    state.observed = fresh
                    return Ok(fresh.map(lambda held: held.next(preferences.settings.silence)).default_value(value=False))

        match state.reading:
            case (answer, ended) if not answer.empty():
                state.reading = None
                pending = combined(answer.get(), self.preference.read(self.addon)).bind(lambda fresh, preferences: refreshed(fresh, ended, preferences))
                return pending.map(lambda held: 1.0 if held else None)
            case None:
                return self.observation(bpy.context).map(state.read).map(lambda _: 0.1)
            case _:
                return Ok(0.1)

    def watched(self) -> Outcome[None]:
        """Observes a dispatched run until nothing it dispatched is pending."""
        self.state.watch(self.ticked)
        return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
