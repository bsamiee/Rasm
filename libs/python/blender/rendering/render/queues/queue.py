"""Binds a Blender render queue to its scene, settings, and run state."""

from collections.abc import Callable, Mapping
import datetime
from functools import partial, reduce

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render.execution.render import Renderer
from rasm.render.files.controls import PassRouting
from rasm.render.queues.plans import Dispatch, Plan, plan_scenes
from rasm.render.queues.preferences import QueuePreferences
from rasm.render.queues.progress import QueueState, SentQueue
from rasm.render.queues.temporal import FollowUp
from rasm.render.sets.members import Members
from rasm.render_jobs.queues.notices import Listener, Notice, publish

# --- [TYPES] ----------------------------------------------------------------------------


class Dispatcher(msgspec.Struct, frozen=True):
    """Bound queue dependencies and session state."""

    addon: Addon
    state: QueueState
    members: Members
    routing: PassRouting
    render: Renderer
    planning: Callable[[Addon, Plan], Outcome[Plan]] | None
    preparing: Callable[[Addon, Plan], Outcome[Plan]] | None
    preference: Attachment[QueuePreferences]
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

    # --- [SENT_QUEUES]

    def chosen(self, key: str, fits: Callable[[SentQueue], bool], /) -> Outcome[SentQueue]:
        """Reads the queue of a key as it now stands, or the last one sent that fits where no key is given."""
        state = self.state

        def picked(queues: Mapping[str, SentQueue]) -> Outcome[SentQueue]:
            held = queues.get(key) if key else next(filter(fits, queues.values()), None)
            return option.of_optional(held).to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.filepath, member="queue the command fits"))

        return (Ok(state.queues) if state.queues else state.listed(bpy.data.filepath)).bind(picked).bind(state.read)

    def followed(self, *, again: str | None = None) -> Outcome[None]:
        """Reads the queues of the open file until none is pending."""
        return self.preference.read(self.addon).map(lambda preferences: self.state.follow(preferences.settings.machine_timeout, again=again))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
