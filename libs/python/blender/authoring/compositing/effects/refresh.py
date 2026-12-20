"""Compositor refresh subscriptions and dependency graph events."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial

import bpy
from expression import Ok, Option
from expression.collections import seq

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, Subscription, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Declaration
from rasm.datablocks.evaluation.updates import updated
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.rna.paths import Struct
from rasm.nodes.trees.traversal import dependent_trees
from rasm.records.faults import Outcome


@contextmanager
def effect_updates(
    identity: Identity,
    refreshed: Callable[[bpy.types.Scene, frozenset[int]], Outcome[Option[str]]],
    loaded: Callable[[], Outcome[None]],
    evaluated: Callable[[bpy.types.Scene, bpy.types.Depsgraph], Outcome[None]],
    reads: tuple[tuple[type[Struct], bpy.types.Property], ...],
    /,
) -> Generator[tuple[Declaration, ...]]:
    """Owns deferred effect refresh scheduling for the registered extension."""

    def resolve(handle: Handle[bpy.types.Scene], groups: frozenset[int]) -> Outcome[Option[str]]:
        return handle.resolve().bind(lambda scene: refreshed(scene, groups))

    with identity.scheduler.deferred(resolve) as defer:

        def groups_using(changed: tuple[bpy.types.ID, ...]) -> frozenset[int]:
            return frozenset(tree.session_uid for tree in dependent_trees(changed, bpy.types.CompositorNodeTree))

        def schedule(scenes: tuple[bpy.types.Scene, ...], groups: frozenset[int] = frozenset()) -> Outcome[None]:
            seq.iter(lambda scene: defer(Handle.of(scene), groups))(scenes)
            return Ok(None)

        def edited(scene: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            changed = tuple(original for update in updates if (source := update.id) is not None and isinstance(original := source.original, bpy.types.Image | bpy.types.CompositorNodeTree))
            groups = groups_using(changed)
            peers = (target for target in bpy.data.scenes if target != scene and any(entry.node_group and entry.node_group.session_uid in groups for entry in target.compositor_effects))
            return schedule((scene, *peers), groups)

        yield (
            UnitHandler(handlers=bpy.app.handlers.load_post, body=loaded),
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.Scene, bpy.types.Action, bpy.types.CompositorNodeTree, bpy.types.Image), edited)),
            DepsgraphHandler(handlers=bpy.app.handlers.frame_change_post, body=evaluated),
            *(Subscription(owner=owner, setting=setting, body=lambda: schedule(tuple(bpy.data.scenes))) for owner, setting in reads),
            *Subscription.on(bpy.types.Image, "alpha_mode", "use_half_precision", body=lambda: schedule(tuple(bpy.data.scenes), groups_using(tuple(bpy.data.images)))),
        )


__all__ = ["effect_updates"]
