"""Setups of a render set that keep the effects of a scene with its settings."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
from types import GenericAlias

import bpy
from expression import NOTHING, Option, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Content
from rasm.addons.layout.presets import PresetList
from rasm.addons.settings.presets import Preset
from rasm.compositing.effects.catalog import EffectCatalog, merged, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.locks import ENTRY_LOCKS
from rasm.compositing.stacks.looks import Look, SceneLook
from rasm.datablocks.rna.structs import context_member
from rasm.nodes.interfaces.controls import item_key
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier, Name
from rasm.records.hashes import content_hash
from rasm.render.compositor_effects import Enabled
from rasm.render.sets.locks import Locks
from rasm.render.sets.members import Members
from rasm.render.sets.setups import CategorySettings, SettingSetups

# --- [TYPES] ----------------------------------------------------------------------------


class EffectSetup[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Settings of a scene and its view layers, and its effects by name in stack order, in the working space they were kept in."""

    settings: CategorySettings
    effects: Look[SceneLook[R]]


class EffectSetups(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Setups of the settings and effects of a scene, which leave out every setting, effect and input a person locked.

    Attributes:
        catalog: Catalog the effects are from.
        tile: Icon that shows the scene with these effects, by a key of its own. Setups draw as tiles while one is given.
    """

    catalog: EffectCatalog
    tile: Callable[[Addon, bpy.types.Scene, Identifier, tuple[Entry, ...]], Option[int]] | None = None

    @cached_property
    def preset(self) -> Preset[EffectSetup]:
        """Setup presets over the records of the catalog."""
        return Preset(key=SettingSetups.key, decoder=msgspec.json.Decoder(GenericAlias(EffectSetup, (self.catalog.form,))))

    def captured(self, members: Members, scene: bpy.types.Scene, /) -> Outcome[EffectSetup]:
        """Reads the settings and effects of a scene."""
        effects = SceneEffects(scene, self.catalog, members.addon.manifest.id).read()
        return combined(SettingSetups.captured(members, scene), effects).map(lambda settings, held: EffectSetup(settings=settings, effects=Look.of(SceneLook(effects=held))))

    @staticmethod
    def projected(members: Members, scene: bpy.types.Scene, recipe: EffectSetup, current: EffectSetup, /) -> Outcome[tuple[EffectSetup, EffectSetup]]:
        """Returns what a setup changes, and the settings and effects after it."""
        settings = SettingSetups.projected(members, scene, recipe.settings, current.settings)
        return combined(settings, ENTRY_LOCKS.read(members.addon, scene), recipe.effects.converted()).map(
            lambda pair, locks, held: (
                EffectSetup(settings=pair[0], effects=Look.of(held)),
                EffectSetup(settings=pair[1], effects=Look.of(SceneLook(effects=merged(current.effects.content.effects, held.effects, locks.held)))),
            )
        )

    def applied(self, members: Members, scene: bpy.types.Scene, sparse: EffectSetup, /) -> Outcome[None]:
        """Writes settings and effects to a scene. The settings come after what effects hold them at, but first where the scene has to form the picture, as that starts from their view."""

        def finished() -> Outcome[None]:
            effects = SceneEffects(scene, self.catalog, members.addon.manifest.id)
            return combined(ENTRY_LOCKS.read(members.addon, scene), sparse.effects.converted()).bind(lambda locks, held: effects.write(held.effects, locks=locks.held)).map(lambda _: None)

        steps = (finished, partial(SettingSetups.applied, members, scene, sparse.settings))
        unformed = self.catalog.unformed(item_key(type(entry.record)) for entry in sparse.effects.content.effects.values())
        return accumulated(step() for step in (reversed(steps) if unformed else steps)).map(lambda _: None)

    def rows(self, _members: Members, setups: PresetList[EffectSetup], /) -> tuple[Content, ...]:
        """Draws the setups as tiles above the member lists."""
        return () if self.tile is None else (setups.gallery(partial(self._tiled, self.tile)),)

    def _tiled(self, tile: Callable[[Addon, bpy.types.Scene, Identifier, tuple[Entry, ...]], Option[int]], addon: Addon, context: bpy.types.Context | None, setup: EffectSetup) -> Option[int]:
        def shown(scene: bpy.types.Scene, current: Mapping[Name, Entry], locks: Locks, wanted: SceneLook) -> Option[int]:
            entries = tuple(held for held in merged(current, wanted.effects, locks.held).values() if held.enables is None or Enabled.PREVIEW in held.enables)
            return tile(addon, scene, f"{SettingSetups.key}_{content_hash(EffectSetups, setup).hex()}", entries)

        def drawn(scene: bpy.types.Scene) -> Option[int]:
            held = combined(SceneEffects(scene, self.catalog, addon.manifest.id).read(), ENTRY_LOCKS.read(addon, scene), setup.effects.converted())
            return held.map(partial(shown, scene)).to_option().default_value(NOTHING)

        return option.of_optional(context).bind(lambda found: context_member(found, bpy.types.Scene).to_option()).bind(drawn)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectSetups"]
