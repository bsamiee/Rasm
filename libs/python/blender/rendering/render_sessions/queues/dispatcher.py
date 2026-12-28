"""Binds a Blender render queue to its scene, settings, and run state."""

from collections.abc import Callable
import datetime

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.settings.attachments import Attached
from rasm.compositing.render_layers.routing import PassRouting
from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rooted
from rasm.editors.elements.preferences import Preference
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import RenderQueue
from rasm.render_jobs.queues.notices import Listener, Notice, published
from rasm.render_jobs.queues.progress import observed, Progress
from rasm.render_jobs.workers.supervision import LocalMachine, Run
from rasm.render_jobs.workers.targets import JobFile
from rasm.render_outputs.framing.overscan import Framed
from rasm.render_sessions.execution.render import Render
from rasm.render_sessions.queues.follow_up import Temporal
from rasm.render_sessions.queues.plans import Dispatch, Plan, plan_scenes
from rasm.render_sessions.queues.preferences import Queued, QueuePreferences
from rasm.render_sessions.queues.progress import Observed, QueueState
from rasm.render_sessions.queues.records import Refused, REFUSED_DECODER, Sent, SENT_DECODER
from rasm.render_sessions.setups.members import Members
from rasm.render_sessions.staging.render import StagedRender

# --- [TYPES] ----------------------------------------------------------------------------


class Dispatcher(msgspec.Struct, frozen=True):
    """Bound queue dependencies and session state."""

    identity: Identity
    state: QueueState
    members: Members
    framed: Framed
    routing: PassRouting
    queued: Attached[Queued]
    render: Render | StagedRender
    planning: Option[Callable[[Identity, Plan], Outcome[Plan]]]
    preparing: Option[Callable[[Identity, Plan], Outcome[Plan]]]
    preference: Preference[QueuePreferences]
    temporal: Option[Temporal] = NOTHING

    # --- [REQUESTS]

    @staticmethod
    def connected() -> Outcome[None]:
        """Requires `bpy.app.online_access`, set by preferences and `--offline-mode`."""
        online = Setting(descriptor=Descriptor(root=bpy.types.Preferences, owner=("system",), prop=bpy.types.PreferencesSystem.bl_rna.properties["use_online_access"]))
        return Ok(None) if bpy.app.online_access else Error(Fault.of(HostReason.REQUIRED, online.message))

    @staticmethod
    def posted(listener: Outcome[Listener], notice: Notice) -> Outcome[None]:
        """Posts notice to the listener the preferences hold, requiring online access for an enabled topic."""
        return listener.bind(lambda held: (Dispatcher.connected() if held.topic is not None else Ok(None)).bind(lambda _: published(held, notice)))

    def planned(self, context: bpy.types.Context, dispatch: Dispatch, moment: datetime.datetime, *, revising: Option[Callable[[Identity, Plan], Outcome[Plan]]]) -> Outcome[Plan]:
        """Plans native scenes and applies the selected queue phase."""
        return plan_scenes(context, dispatch, moment, self.members).bind(lambda plan: revising.map(lambda revise: revise(self.identity, plan)).default_value(Ok(plan)))

    # --- [OBSERVATION]

    def observation(self, context: bpy.types.Context) -> Outcome[Option[Observed]]:
        """Reads the selected plan's submission and persisted frame receipts."""
        host = self.state.host

        def progress(sent: Sent) -> Outcome[tuple[Option[tuple[Progress, datetime.datetime]], bool]]:
            match sent.target, sent.issued:
                case LocalMachine(), _:
                    target, owned = host, True
                case JobFile(), (file,):
                    target, owned = host.beside(file), False
                case _:
                    return Ok((NOTHING, False))
            key = sent.queue.key
            stem = key.hex()
            return observed(target.files.progress(stem).path).map(lambda receipt: (receipt.filter(lambda pair: pair[0].queue == key), owned and target.files.active(stem)))

        def read(plan: str) -> Outcome[Observed]:
            return combined(
                RecordFile(path=host.files.path(plan, RunFile.SENT), decoder=SENT_DECODER).found(), RecordFile(path=host.files.path(plan, RunFile.REFUSED), decoder=REFUSED_DECODER).found()
            ).bind(
                lambda sent, refused: (
                    sent
                    .map(progress)
                    .default_value(Ok((NOTHING, False)))
                    .map(lambda held: Observed(plan=plan, sent=sent, progress=held[0], active=held[1], refused=refused.map(lambda item: item.messages).default_value(())))
                )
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

        return combined(self.observation(bpy.context), self.preference.read(self.identity)).bind(refreshed)

    def tick(self) -> float | None:
        """Host timer body refreshing the observation each second, stopping once no dispatched run is pending."""
        return 1.0 if self.identity.telemetry.reported(self.ticked)().default_value(value=False) else None

    def watched(self) -> Outcome[None]:
        """Observes a dispatched run until nothing it dispatched is pending, the session state holding the one timer."""
        self.state.watched(self.tick)
        return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dispatcher"]
