"""Scene compositor effects, operator registration and automatic updates."""

from collections.abc import Generator
from contextlib import contextmanager
from functools import cached_property

import bpy
from expression import NOTHING, Ok, Option, option, Some

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.compositing.color.working_space import WORKING_SPACE
from rasm.compositing.effects import holds
from rasm.compositing.effects.camera_inputs import FRAMING
from rasm.compositing.effects.catalog import EffectCatalog, Owned
from rasm.compositing.effects.commands import EffectCommands
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.refresh import effect_updates
from rasm.records.faults import accumulated, Outcome


class SceneEffects(EffectCatalog, frozen=True, kw_only=True):
    """Install a catalog's commands and keep its scene entries synchronized."""

    @cached_property
    def commands(self) -> EffectCommands:
        """Commands and menus bound to this catalog."""
        return EffectCommands(catalog=self)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Yields effects, commands, menus, handlers, and subscriptions."""

        def kept(scene: bpy.types.Scene, source: Option[bpy.types.Scene] = NOTHING, groups: frozenset[int] = frozenset()) -> Outcome[bool]:
            def rewritten(held: Owned) -> Outcome[bool]:
                reading = source.map(lambda evaluated: held.row.named(identity, evaluated, held.entry.name)).default_value(Ok(held.entry))
                return reading.bind(lambda entry: held.row.read(identity, entry)).bind(
                    lambda record: (
                        held.row.write(identity, scene, held.entry, record, source=source)
                        if source.is_some() or record.record.requested is not None or any(group.session_uid in groups for group in option.of_optional(held.entry.node_group).to_list())
                        else held.row.refreshed(identity, scene, held.entry)
                    )
                )

            return Ok(False) if scene.session_uid in EXECUTING[identity] else accumulated(rewritten(held) for held in self.owned(identity, scene)).map(any)

        def refreshed_scene(scene: bpy.types.Scene, groups: frozenset[int]) -> Outcome[Option[str]]:
            return (
                Ok(NOTHING)
                if scene.session_uid in EXECUTING[identity]
                else self.refreshed(identity, scene).bind(lambda changed: kept(scene, groups=groups).map(lambda wrote: Some("Refresh Effects") if changed | wrote else NOTHING))
            )

        def loaded() -> Outcome[None]:
            return accumulated(
                self.refreshed(identity, scene).bind(lambda _: kept(scene)).bind(lambda _: accumulated(holds.hold(identity, scene, row.kind, row.holds) for row in self.held(identity, scene)))
                for scene in bpy.data.scenes
            ).map(lambda _: None)

        def evaluated(scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> Outcome[None]:
            return kept(scene, option.of_optional(graph.scene_eval)).map(lambda _: None)

        reads = tuple(dict.fromkeys((*FRAMING.reads, *(read for row in self.rows for read in row.reads))))
        with effect_updates(identity, refreshed_scene, loaded, evaluated, reads) as updates:
            yield Ok((WORKING_SPACE, *self.rows, self.commands, *updates))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["SceneEffects"]
