"""Binds a Blender render queue to its scene, settings, and run state."""

from collections.abc import Callable
import datetime
from functools import partial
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
from rasm.render.files.routing import PassRouting
from rasm.render.queues.plans import Dispatch, Plan, plan_scenes
from rasm.render.queues.preferences import Queued, QueuePreferences
from rasm.render.queues.progress import Observed, QueueState
from rasm.render.queues.records import Refused, REFUSED_DECODER
from rasm.render.queues.temporal import Temporal
from rasm.render.resolution.overscan import Framed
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
    framed: Framed
    routing: PassRouting
    queued: Attached[Queued]
    render: Renderer
    planning: Option[Callable[[Addon, Plan], Outcome[Plan]]]
    preparing: Option[Callable[[Addon, Plan], Outcome[Plan]]]
    preference: Preference[QueuePreferences]
    temporal: Option[Temporal] = NOTHING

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

    def planned(self, context: bpy.types.Context, dispatch: Dispatch, moment: datetime.datetime, *, revising: Option[Callable[[Addon, Plan], Outcome[Plan]]]) -> Outcome[Plan]:
        """Plans native scenes and applies the selected queue phase."""
        return plan_scenes(context, dispatch, moment, self.members).bind(lambda plan: revising.map(lambda revise: revise(self.addon, plan)).default_value(Ok(plan)))

    # --- [OBSERVATION]

    def observation(self, context: bpy.types.Context) -> Outcome[Option[Observed]]:
        """Reads where the selected plan went, and its run on whatever machines render it. A run whose drive is away stays as it was last read."""
        state = self.state
        beside = QueueFiles(folder=Path(bpy.data.filepath).absolute().parent / "snapshots")

        def watched(plan: str, sent: Submission) -> Outcome[Option[Watched]]:
            earlier = state.observed.filter(lambda held: held.plan == plan).bind(lambda held: held.run)
            return Ok(NOTHING) if sent.queue is None else sent.queue.watch(earlier.to_optional()).map(Some).or_else_with(lambda _: Ok(earlier))

        def submitted(plan: str) -> Outcome[Option[Submission]]:
            def found(files: QueueFiles) -> Outcome[Option[Submission]]:
                return RecordFile(path=files.path(plan, RunFile.SENT), decoder=SUBMISSION_DECODER).found()

            return found(state.host.files).bind(lambda here: Ok(here) if here.is_some() else found(beside))

        def read(plan: str) -> Outcome[Observed]:
            return combined(submitted(plan), RecordFile(path=state.host.files.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).found()).bind(
                lambda sent, refused: (
                    sent
                    .map(partial(watched, plan))
                    .default_value(Ok(NOTHING))
                    .map(lambda run: Observed(plan=plan, sent=sent, run=run, refused=refused.map(lambda item: item.messages).default_value(())))
                )
            )

        return context_member(context, bpy.types.WindowManager).bind(lambda manager: self.queued.struct(manager).dispatched.map(lambda plan: read(plan).map(Some)).default_value(Ok(NOTHING)))

    def current(self, context: bpy.types.Context) -> Outcome[tuple[Submission, QueueFile, Watched]]:
        """Reads the queue of the selected plan with its run."""
        return self.observation(context).bind(
            lambda found: next(
                (Ok((sent, file, run)) for held in found.to_list() for sent in held.sent.to_list() for file in option.of_optional(sent.queue).to_list() for run in held.run.to_list()),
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
                    return Ok(fresh.map(lambda held: held.next(preferences.settings.silence)).default_value(value=False))

        return combined(self.observation(bpy.context), self.preference.read(self.addon)).bind(refreshed)

    def tick(self) -> float | None:
        """Host timer body refreshing the observation each second, stopping once no dispatched run is pending."""
        return 1.0 if self.addon.log.logging_faults(self.ticked)().default_value(value=False) else None

    def watched(self) -> Outcome[None]:
        """Observes a dispatched run until nothing it dispatched is pending, the session state holding the one timer."""
        self.state.watched(self.tick)
        return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dispatcher"]
