"""Scene compositor effects, operator registration and automatic updates."""

from collections.abc import Generator
from contextlib import contextmanager
from functools import cached_property

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.color.working_space import WORKING_SPACE
from rasm.compositing.effects import scene_settings
from rasm.compositing.effects.camera_inputs import FRAMING
from rasm.compositing.effects.catalog import EffectCatalog, Owned
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.nodes.trees.traversal import dependent_trees
from rasm.records.faults import accumulated, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class SceneEffects(EffectCatalog, frozen=True, kw_only=True):
    """Install a catalog's commands and keep its scene entries synchronized."""

    @cached_property
    def commands(self) -> EffectCommands:
        """Commands and menus bound to this catalog."""
        return EffectCommands(catalog=self)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Yields effects, commands, menus, handlers, and subscriptions."""

        def kept(scene: bpy.types.Scene, source: Option[bpy.types.Scene] = NOTHING, groups: frozenset[int] = frozenset()) -> Outcome[bool]:
            def rewritten(held: Owned) -> Outcome[bool]:
                reading = source.map(lambda evaluated: held.row.named(addon, evaluated, held.entry.name)).default_value(Ok(held.entry))
                return reading.bind(lambda entry: held.row.structure(addon, entry)).bind(
                    lambda record: (
                        held.row.rebuilt(addon, scene, held.entry, record, source=source)
                        if source.is_some() or record.record.requested is not None or any(group.session_uid in groups for group in option.of_optional(held.entry.node_group).to_list())
                        else held.row.refreshed(addon, scene, held.entry)
                    )
                )

            return Ok(False) if scene.session_uid in EXECUTING[addon] else accumulated(rewritten(held) for held in self.owned(addon, scene)).map(any)

        def refreshed_scene(scene: bpy.types.Scene, groups: frozenset[int]) -> Outcome[Option[str]]:
            return (
                Ok(NOTHING)
                if scene.session_uid in EXECUTING[addon]
                else self.refreshed(addon, scene).bind(lambda changed: kept(scene, groups=groups).map(lambda wrote: Some("Refresh Effects") if changed | wrote else NOTHING))
            )

        def loaded() -> Outcome[None]:
            return accumulated(
                self.refreshed(addon, scene).bind(lambda _: kept(scene)).bind(lambda _: accumulated(scene_settings.hold(addon, scene, row.kind, row.holds) for row in self.held(addon, scene)))
                for scene in bpy.data.scenes
            ).map(lambda _: None)

        def evaluated(scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> Outcome[None]:
            return kept(scene, option.of_optional(graph.scene_eval)).map(lambda _: None)

        reads = tuple(dict.fromkeys((*FRAMING.reads, *(read for row in self.rows for read in row.reads))))

        def resolve(handle: IdReference[bpy.types.Scene], groups: frozenset[int]) -> Outcome[Option[str]]:
            return handle.resolve().bind(lambda scene: refreshed_scene(scene, groups))

        with addon.scheduler.deferred(resolve) as defer:

            def groups_using(changed: tuple[bpy.types.ID, ...]) -> frozenset[int]:
                return frozenset(tree.session_uid for tree in dependent_trees(changed, bpy.types.CompositorNodeTree))

            def schedule(scenes: tuple[bpy.types.Scene, ...], groups: frozenset[int] = frozenset()) -> Outcome[None]:
                seq.iter(lambda scene: defer(IdReference.of(scene), groups))(scenes)
                return Ok(None)

            def edited(scene: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                changed = tuple(original for update in updates if (source := update.id) is not None and isinstance(original := source.original, bpy.types.Image | bpy.types.CompositorNodeTree))
                groups = groups_using(changed)
                peers = (target for target in bpy.data.scenes if target != scene and any(entry.node_group and entry.node_group.session_uid in groups for entry in target.compositor_effects))
                return schedule((scene, *peers), groups)

            yield Ok((
                WORKING_SPACE,
                *self.rows,
                self.commands,
                Handler(bpy.app.handlers.load_post, loaded),
                Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Scene, bpy.types.Action, bpy.types.CompositorNodeTree, bpy.types.Image), edited)),
                Handler(bpy.app.handlers.frame_change_post, evaluated),
                *(Subscription(owner, (setting.identifier,), lambda: schedule(tuple(bpy.data.scenes))) for owner, setting in reads),
                Subscription(bpy.types.Image, ("alpha_mode", "use_half_precision"), lambda: schedule(tuple(bpy.data.scenes), groups_using(tuple(bpy.data.images)))),
            ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SceneEffects"]
