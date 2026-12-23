"""Schedule preview renders on Blender's timer and dependency graph events."""

from collections.abc import Generator, Hashable, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import takewhile
from time import perf_counter
from typing import Annotated, ClassVar

import bpy
from expression import Ok
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, SceneHandler, Subscription, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.datablocks.evaluation.updates import updated
from rasm.editors.elements.preferences import Preference
from rasm.records.faults import Outcome
from rasm.render_sessions.capture.results import INTERMEDIATES
from rasm.render_sessions.previews.pending import Feed, PENDING, PendingPreviews, PreviewJob
from rasm.render_sessions.previews.revisions import REVISIONS

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewBudget(bpy.types.PropertyGroup):
    """Preview renders allowed per step and time before starting another one."""

    count: Annotated[int, bpy.props.IntProperty(name="Renders per Step", description="Previews one queue step renders at most", min=1, soft_max=8, default=2)]
    span: Annotated[
        float, bpy.props.FloatProperty(name="Step Time", description="Seconds within which a queue step starts another render", subtype="TIME_ABSOLUTE", min=0.0, soft_max=1.0, default=0.25)
    ]


class PreviewQueue(msgspec.Struct, frozen=True, kw_only=True):
    """Event-driven preview queue with no idle timer."""

    debounce: ClassVar[float] = 0.03
    preference: ClassVar[Preference[PreviewBudget]] = Preference(key="preview_queue", form=PreviewBudget)

    @classmethod
    def arm(cls, identity: Identity, backlog: PendingPreviews) -> None:
        """Starts the timer when a producer needs a read."""
        if not backlog.dirty or (backlog.timer is not None and bpy.app.timers.is_registered(backlog.timer)):
            return

        def step() -> float | None:
            match cls().ticked(identity):
                case None:
                    backlog.timer = None
                    return None
                case interval:
                    return interval

        backlog.timer = step
        bpy.app.timers.register(step, first_interval=cls.debounce)

    @classmethod
    def invalidate(cls, identity: Identity, *, scene: bpy.types.Scene | None = None, feed: Feed | None = None) -> None:
        """Retires affected feed generations and schedules a fresh demand read."""
        if scene is not None:
            REVISIONS[identity].advance(scene)
        backlog = PENDING[identity]
        backlog.bump_generation(feed)
        cls.arm(identity, backlog)

    @classmethod
    def forced(cls, identity: Identity, places: Iterable[Hashable], *, feed: Feed) -> None:
        """Allows failed demands at the given locations to run again."""
        backlog, dropped = PENDING[identity], frozenset(places)
        backlog.failed = {place: key for place, key in backlog.failed.items() if place[0] != feed or place[1] not in dropped}
        cls.invalidate(identity, feed=feed)

    def ticked(self, identity: Identity) -> float | None:
        """Refreshes dirty feeds and runs a bounded batch of eligible jobs."""
        context, backlog, settle = bpy.context, PENDING[identity], identity.telemetry.settled
        match context.window_manager:
            case bpy.types.WindowManager(is_interface_locked=False) as manager:
                reads = tuple((feed, (feed, generation)) for feed, generation in backlog.generations.items() if feed in backlog.dirty)
                refreshed = tuple((feed, token, settle(feed(identity, context)).default_value(())) for feed, token in reads if backlog.is_current(token))
                backlog.merged(tuple((feed, jobs) for feed, token, jobs in refreshed if backlog.is_current(token)))
                playing = any(window.screen.is_animation_playing for window in manager.windows)
                start = perf_counter()
                budget = settle(self.preference.read(identity))

                def executed(row: tuple[tuple[Feed, Hashable], PreviewJob] | None) -> None:
                    if row is None:
                        return
                    place, job = row
                    del backlog.jobs[place]
                    token = place[0], backlog.generations[place[0]]
                    if settle(job.run()).is_none() and backlog.is_current(token):
                        backlog.failed[place] = job.key

                seq.iter(executed)(
                    takewhile(
                        lambda row: row is not None,
                        (
                            min(backlog.runnable(playing=playing), key=lambda row: row[1].rank, default=None)
                            for limits in budget.to_list()
                            for _ in takewhile(lambda index: index == 0 or perf_counter() - start < limits.span, range(limits.count))
                        ),
                    )
                )
                return self.debounce if backlog.dirty or (budget.is_some() and next(backlog.runnable(playing=playing), None) is not None) else None
            case bpy.types.WindowManager():
                return self.debounce if backlog.dirty or backlog.jobs else None
            case _:
                return None

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Subscribes to changes in the native render and file lifecycle."""

        def on_scene(scene: bpy.types.Scene, *_updates: object) -> Outcome[None]:
            if scene.session_uid not in INTERMEDIATES[identity]:
                self.invalidate(identity, scene=scene)
            return Ok(None)

        def on_global_event() -> Outcome[None]:
            REVISIONS[identity].advance()
            self.invalidate(identity)
            return Ok(None)

        def on_view() -> Outcome[None]:
            self.invalidate(identity)
            return Ok(None)

        editor = bpy.types.SpaceImageEditor
        return (
            PENDING,
            REVISIONS,
            INTERMEDIATES,
            self.preference,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), on_scene)),
            *(
                SceneHandler(handlers=handlers, body=on_scene)
                for handlers in (
                    bpy.app.handlers.render_complete,
                    bpy.app.handlers.render_cancel,
                    bpy.app.handlers.render_post,
                    bpy.app.handlers.frame_change_post,
                    bpy.app.handlers.animation_playback_post,
                )
            ),
            *(UnitHandler(handlers=handlers, body=on_global_event) for handlers in (bpy.app.handlers.load_post, bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
            *Subscription.on(editor, "image", "render_scene", "render_slot", "render_stage", "render_display_compositor", body=on_view),
        )


class PreviewFeed(msgspec.Struct, frozen=True, kw_only=True):
    """Producer registered with the preview queue for its acquisition lifetime."""

    feed: Feed

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declares the queue serving the producer."""
        return (PreviewQueue(),)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Registers the producer for the acquired lifetime."""
        backlog = PENDING[identity]
        with ExitStack() as scope:
            backlog.register_feed(self.feed)
            scope.callback(backlog.unregister_feed, self.feed)
            PreviewQueue.arm(identity, backlog)
            yield ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PreviewBudget", "PreviewFeed", "PreviewQueue"]
