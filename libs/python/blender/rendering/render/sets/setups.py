"""Setups of a render set: what one keeps of a member scene, as a preset, and writes to the others."""

from collections.abc import Mapping
from functools import cached_property, partial
from typing import ClassVar, Protocol

import bpy
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Content
from rasm.addons.layout.presets import PresetList
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.presets import Preset
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.render.sets.locks import Locks, SETTING_LOCKS
from rasm.render.sets.members import KEY, Members
from rasm.render.view_layers.selection import layer_of

# --- [TYPES] ----------------------------------------------------------------------------


class Capture[C: msgspec.Struct](Protocol):
    """What a render set keeps of a member scene as a setup, writes back, and draws above its member lists."""

    @property
    def preset(self) -> Preset[C]:
        """Setup presets of the record a capture decodes as."""
        ...

    def captured(self, members: Members, scene: bpy.types.Scene, /) -> Outcome[C]:
        """Captures a member scene."""
        ...

    def projected(self, members: Members, scene: bpy.types.Scene, recipe: C, current: C, /) -> Outcome[tuple[C, C]]:
        """Returns the sparse writes and the projected capture of a recipe over a scene's current capture, its locks kept."""
        ...

    def applied(self, members: Members, scene: bpy.types.Scene, sparse: C, /) -> Outcome[None]:
        """Writes sparse values to a member scene."""
        ...

    def rows(self, members: Members, setups: PresetList[C], /) -> tuple[Content, ...]:
        """Rows drawn above the member lists, over the presets of its setups."""
        ...


class CategorySettings(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of a render set's categories on one scene, and on each of its view layers by name."""

    scene: Snapshot
    layers: Mapping[str, Snapshot]


class SettingSetups(msgspec.Struct, frozen=True, dict=True):
    """Setups of the settings alone, which leave out every setting a person locked."""

    key: ClassVar[Identifier] = KEY

    @cached_property
    def preset(self) -> Preset[CategorySettings]:
        """Setup presets of the settings."""
        return Preset(key=self.key, decoder=msgspec.json.Decoder(CategorySettings))

    @staticmethod
    def captured(members: Members, scene: bpy.types.Scene, /) -> Outcome[CategorySettings]:
        """Reads the settings of a scene and its view layers."""
        layers = members.selected(bpy.types.ViewLayer)
        return combined(
            Snapshot.capture(scene, members.selected(bpy.types.Scene)),
            accumulated(Snapshot.capture(layer, layers).map(lambda snapshot: (layer.name, snapshot)) for layer in scene.view_layers) if layers else Ok(()),
        ).map(lambda held, found: CategorySettings(scene=held, layers=dict(found)))

    @staticmethod
    def projected(members: Members, scene: bpy.types.Scene, recipe: CategorySettings, current: CategorySettings, /) -> Outcome[tuple[CategorySettings, CategorySettings]]:
        """Returns what a setup changes on the scene and on its unlocked view layers present in both, and the settings after it."""

        def held(locks: Locks) -> Outcome[tuple[CategorySettings, CategorySettings]]:
            layers = tuple(layer for layer in members.unlocked(scene.view_layers) if layer.name in recipe.layers and layer.name in current.layers)
            return combined(
                recipe.scene.projected(scene, current.scene, locks.of()),
                accumulated(recipe.layers[layer.name].projected(layer, current.layers[layer.name], locks.of(layer.name)).map(lambda pair: (layer.name, pair)) for layer in layers),
            ).map(
                lambda scene_pair, layer_pairs: (
                    CategorySettings(scene=scene_pair[0], layers={name: pair[0] for name, pair in layer_pairs}),
                    CategorySettings(scene=scene_pair[1], layers={**current.layers, **{name: pair[1] for name, pair in layer_pairs}}),
                )
            )

        return SETTING_LOCKS.read(members.addon, scene).bind(held)

    @staticmethod
    def applied(_members: Members, scene: bpy.types.Scene, sparse: CategorySettings, /) -> Outcome[None]:
        """Writes settings to a scene and its view layers, an absent fault for a layer the scene no longer holds."""
        layers = sparse.scene.apply(scene).outcome.bind(lambda _: accumulated(layer_of(scene, name).bind(lambda layer: snapshot.apply(layer).outcome) for name, snapshot in sparse.layers.items()))
        return layers.map(lambda _: None)

    @staticmethod
    def rows(_members: Members, _setups: PresetList[CategorySettings], /) -> tuple[Content, ...]:
        """Draws nothing above the member lists."""
        return ()


# --- [OPERATIONS] -----------------------------------------------------------------------


def setup_presets[C: msgspec.Struct](members: Members, capture: Capture[C], /) -> PresetList[C]:
    """Returns the setups of a capture, those the active scene holds already marked, each applied to every unlocked member scene it changes."""

    def current(_addon: Addon, context: bpy.types.Context) -> Outcome[C]:
        return context_member(context, bpy.types.Scene).bind(partial(capture.captured, members))

    def planned(recipes: tuple[C, ...], scene: bpy.types.Scene) -> Outcome[tuple[tuple[C, bool], ...]]:
        """Returns what each setup would write to a scene, and whether that changes it."""
        return capture.captured(members, scene).bind(lambda held: accumulated(capture.projected(members, scene, recipe, held).map(lambda pair: (pair[0], pair[1] != held)) for recipe in recipes))

    def matched(_addon: Addon, context: bpy.types.Context, recipes: tuple[C, ...]) -> Outcome[tuple[bool, ...]]:
        return context_member(context, bpy.types.Scene).bind(partial(planned, recipes)).map(lambda plans: tuple(not changes for _, changes in plans))

    def applied(_addon: Addon, context: bpy.types.Context, recipe: C) -> Outcome[OperatorResult]:
        def wrote(scenes: tuple[bpy.types.Scene, ...], plans: tuple[tuple[tuple[C, bool], ...], ...]) -> Outcome[OperatorResult]:
            edits = tuple(capture.applied(members, scene, sparse) for scene, ((sparse, changes),) in zip(scenes, plans, strict=True) if changes)
            return Finished.of(edits, unchanged="Unlocked render set members match setup" if plans else "Every render set member is locked")

        def edited(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[OperatorResult]:
            return accumulated(map(partial(planned, (recipe,)), scenes)).bind(partial(wrote, scenes))

        return members.member_scenes(context).bind(lambda scenes: edited(members.unlocked(scenes)))

    return PresetList(preset=capture.preset, current=current, apply=applied, matches=matched)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Capture", "CategorySettings", "SettingSetups"]
