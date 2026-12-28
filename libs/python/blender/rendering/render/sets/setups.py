"""Setups of a render set: what one keeps of a member scene, as a preset, and writes to the others."""

from collections.abc import Mapping
from functools import cached_property
from typing import ClassVar, Protocol

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Content
from rasm.addons.layout.presets import PresetList
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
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

    def captured(self, members: "Members", scene: bpy.types.Scene, /) -> Outcome[C]:
        """Captures a member scene."""
        ...

    def projected(self, members: "Members", scene: bpy.types.Scene, recipe: C, current: C, /) -> Outcome[tuple[C, C]]:
        """Returns the sparse writes and the projected capture of a recipe over a scene's current capture, its locks kept."""
        ...

    def applied(self, members: "Members", scene: bpy.types.Scene, sparse: C, /) -> Outcome[None]:
        """Writes sparse values to a member scene."""
        ...

    def rows(self, members: "Members", scope: "SetupScope[C]", /) -> tuple[Content, ...]:
        """Rows drawn above the member lists."""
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
    def rows(_members: Members, _scope: "SetupScope[CategorySettings]", /) -> tuple[Content, ...]:
        """Draws nothing above the member lists."""
        return ()


class SetupScope[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
    """Setup recipes of a render set's capture over its unlocked member scenes."""

    members: Members
    capture: Capture[C]

    @property
    def listing(self) -> PresetList[C]:
        """Setup preset actions with matches against the active scene."""
        return PresetList(preset=self.capture.preset, current=self.current, apply=self.applied, matches=self.matched)

    def current(self, _addon: Addon, context: bpy.types.Context) -> Outcome[C]:
        """Captures active scene, substituting no source."""
        return context_member(context, bpy.types.Scene).bind(lambda scene: self.capture.captured(self.members, scene))

    def matched(self, _addon: Addon, context: bpy.types.Context, recipes: tuple[C, ...]) -> Outcome[tuple[bool, ...]]:
        """Answers per recipe whether projecting it leaves the active scene unchanged."""
        return context_member(context, bpy.types.Scene).bind(
            lambda scene: self.capture.captured(self.members, scene).bind(
                lambda held: accumulated(self.capture.projected(self.members, scene, recipe, held).map(lambda pair: pair[1] == held) for recipe in recipes)
            )
        )

    def applied(self, _addon: Addon, context: bpy.types.Context, recipe: C) -> Outcome[OperatorResult]:
        """Applies recipe to each unlocked member scene it changes."""

        def planned(scene: bpy.types.Scene) -> Outcome[Option[tuple[bpy.types.Scene, C]]]:
            return self.capture.captured(self.members, scene).bind(
                lambda held: self.capture.projected(self.members, scene, recipe, held).map(lambda pair: Some((scene, pair[0])) if pair[1] != held else NOTHING)
            )

        def wrote(plans: tuple[Option[tuple[bpy.types.Scene, C]], ...]) -> Outcome[OperatorResult]:
            changing = tuple(plan for held in plans for plan in held.to_list())
            match changing, plans:
                case (), ():
                    return Ok(Cancelled(reason="Every render set member is locked"))
                case (), _:
                    return Ok(Cancelled(reason="Unlocked render set members match setup"))
                case _:
                    return Finished.of(tuple(self.capture.applied(self.members, scene, sparse) for scene, sparse in changing))

        return self.members.member_scenes(context).bind(lambda scenes: accumulated(map(planned, self.members.unlocked(scenes)))).bind(wrote)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Capture", "CategorySettings", "SettingSetups", "SetupScope"]
