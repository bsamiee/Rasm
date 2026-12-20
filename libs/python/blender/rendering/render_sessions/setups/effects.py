"""Render setup capture, projection through locks, and preset application."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
from types import GenericAlias
from typing import Protocol

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.commands.results import Answer, tallied, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.settings.presets import Preset
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.recipes import applied, projected, recorded, Valued
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.paths import RnaPath, rooted
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.galleries import PresetGallery
from rasm.editors.layout.presets import Listing
from rasm.editors.layout.rows import RowContent
from rasm.records.faults import accumulated, combined, Outcome, paired
from rasm.records.fields import Name
from rasm.records.stores import content_hash
from rasm.render_outputs.view_layers.selection import layer_of
from rasm.render_sessions.setups.locks import ENTRY_LOCKS, Locks, SCENE_HOLDER, SETTING_LOCKS, WHOLE
from rasm.render_sessions.setups.members import KEY, Members

# --- [TYPES] ----------------------------------------------------------------------------


class Capture[C: msgspec.Struct](Protocol):
    """What a render set captures from a member scene, writes back as a setup, and draws above its member lists."""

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

    def rows(self, members: "Members", scope: "SetupScope[C]", /) -> tuple[RowContent, ...]:
        """Rows drawn above the member lists."""
        ...


class CategorySettings(msgspec.Struct, frozen=True, kw_only=True):
    """Category settings of one scene and of each of its view layers."""

    scene: Snapshot
    layers: Mapping[str, Snapshot]


class EffectSetup[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Category settings of a scene and its view layers, and the compositor entries it holds by name in stack order."""

    settings: CategorySettings
    effects: Mapping[Name, Valued[Entry[R]]]


class EffectSetups(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Capture of category settings on a scene and its view layers with owned compositor entries, keeping setting and entry locks."""

    effects: SceneEffects
    tile: Option[Callable[[Identity, bpy.types.Scene, Key, tuple[Valued[Entry], ...]], Option[int]]] = NOTHING

    @cached_property
    def preset(self) -> Preset[EffectSetup]:
        """Setup presets of the setup record over the offered effect records."""
        return Preset(key=KEY, decoder=msgspec.json.Decoder(GenericAlias(EffectSetup, (self.effects.form,))))

    def captured(self, members: Members, scene: bpy.types.Scene, /) -> Outcome[EffectSetup]:
        """Captures scene and view layer category settings and owned entries."""
        layers = members.selected(bpy.types.ViewLayer)
        return combined(
            lambda capture, layer_captures, effects: EffectSetup(settings=CategorySettings(scene=capture, layers=dict(layer_captures)), effects=effects),
            Snapshot.capture(scene, Some(members.selected(bpy.types.Scene))),
            accumulated(Snapshot.capture(layer, Some(layers)).map(lambda snapshot: (layer.name, snapshot)) for layer in scene.view_layers) if layers else Ok(()),
            recorded(self.effects, members.identity, scene),
        )

    @staticmethod
    def projected(members: Members, scene: bpy.types.Scene, recipe: EffectSetup, current: EffectSetup, /) -> Outcome[tuple[EffectSetup, EffectSetup]]:
        """Projects recipe settings over current ones on the scene and its unlocked view layers present in both, and recipe entries over current ones, setting and entry locks kept."""

        def held(locks: Locks[RnaPath]) -> Outcome[tuple[CategorySettings, CategorySettings]]:
            layers = tuple(layer for layer in members.unlocked(scene.view_layers) if layer.name in recipe.settings.layers and layer.name in current.settings.layers)
            return combined(
                lambda scene_pair, layer_pairs: (
                    CategorySettings(scene=scene_pair[0], layers={name: pair[0] for name, pair in layer_pairs}),
                    CategorySettings(scene=scene_pair[1], layers={**current.settings.layers, **{name: pair[1] for name, pair in layer_pairs}}),
                ),
                recipe.settings.scene.projected(scene, current.settings.scene, locks.of(SCENE_HOLDER)),
                accumulated(recipe.settings.layers[layer.name].projected(layer, current.settings.layers[layer.name], locks.of(layer.name)).map(lambda pair: (layer.name, pair)) for layer in layers),
            )

        return combined(
            lambda settings, locked: (
                EffectSetup(settings=settings[0], effects=recipe.effects),
                EffectSetup(settings=settings[1], effects=projected(current.effects, recipe.effects, locked=locked.whole(WHOLE), fields=locked.held)),
            ),
            SETTING_LOCKS.read(members.identity, scene).bind(held),
            ENTRY_LOCKS.read(members.identity, scene),
        )

    def applied(self, members: Members, scene: bpy.types.Scene, sparse: EffectSetup, /) -> Outcome[None]:
        """Writes sparse scene and view layer settings, absent fault for a layer the scene no longer holds, and sparse entries, locked entries and fields kept."""
        return paired(
            sparse.settings.scene.apply(scene).outcome.bind(
                lambda _: accumulated(layer_of(scene, name).bind(lambda layer: snapshot.apply(layer).outcome) for name, snapshot in sparse.settings.layers.items())
            ),
            ENTRY_LOCKS.read(members.identity, scene).bind(lambda locks: applied(self.effects, members.identity, scene, sparse.effects, locked=locks.whole(WHOLE), fields=locks.held)),
        ).map(lambda _: None)

    def rows(self, _members: Members, scope: "SetupScope[EffectSetup]", /) -> tuple[RowContent, ...]:
        """Draws setup presets as tiles above the member lists while a tile source is given."""
        return tuple(PresetGallery(listing=scope.listing, tile=partial(self.tiled, tile)) for tile in self.tile.to_list())

    def tiled(self, tile: Callable[[Identity, bpy.types.Scene, Key, tuple[Valued[Entry], ...]], Option[int]], identity: Identity, context: bpy.types.Context | None, setup: EffectSetup) -> Option[int]:
        """Returns the icon of the preview-enabled entries a setup projects over the context scene's entries, locks kept."""

        def shown_entries(scene: bpy.types.Scene, current: Mapping[Name, Valued[Entry]], locks: Locks[Key]) -> Option[int]:
            entries = tuple(held for held in projected(current, setup.effects, locked=locks.whole(WHOLE), fields=locks.held).values() if Enabled.PREVIEW in held.enables)
            return tile(identity, scene, f"{KEY}_{content_hash(EffectSetups, setup).hex()}", entries)

        return (
            option
            .of_optional(context)
            .bind(lambda held: rooted(bpy.types.Scene, held).to_option())
            .bind(lambda scene: paired(recorded(self.effects, identity, scene), ENTRY_LOCKS.read(identity, scene)).to_option().bind(lambda parts: shown_entries(scene, *parts)))
        )


class SetupScope[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
    """Setup recipes of a render set's capture over its unlocked member scenes."""

    members: Members
    capture: Capture[C]

    @property
    def listing(self) -> Listing[C]:
        """Setup preset actions with matches against the active scene."""
        return Listing(preset=self.capture.preset, current=self.current, matches=self.matched, applied=self.applied)

    def current(self, context: bpy.types.Context) -> Outcome[C]:
        """Captures active scene, substituting no source."""
        return rooted(bpy.types.Scene, context).bind(lambda scene: self.capture.captured(self.members, scene))

    def matched(self, context: bpy.types.Context, recipes: tuple[C, ...]) -> Outcome[tuple[bool, ...]]:
        """Answers per recipe whether projecting it leaves the active scene unchanged."""
        return rooted(bpy.types.Scene, context).bind(
            lambda scene: self.capture.captured(self.members, scene).bind(
                lambda held: accumulated(self.capture.projected(self.members, scene, recipe, held).map(lambda pair: pair[1] == held) for recipe in recipes)
            )
        )

    def applied(self, context: bpy.types.Context, recipe: C) -> Outcome[Answer]:
        """Applies recipe to each unlocked member scene it changes."""

        def planned(scene: bpy.types.Scene) -> Outcome[Option[tuple[bpy.types.Scene, C]]]:
            return self.capture.captured(self.members, scene).bind(
                lambda held: self.capture.projected(self.members, scene, recipe, held).map(lambda pair: Some((scene, pair[0])) if pair[1] != held else NOTHING)
            )

        def wrote(plans: tuple[Option[tuple[bpy.types.Scene, C]], ...]) -> Outcome[Answer]:
            changing = tuple(plan for held in plans for plan in held.to_list())
            match changing, plans:
                case (), ():
                    return Ok(Unchanged(reason="Every render set member is locked"))
                case (), _:
                    return Ok(Unchanged(reason="Unlocked render set members match setup"))
                case _:
                    return tallied(tuple(self.capture.applied(self.members, scene, sparse) for scene, sparse in changing))

        return self.members.member_scenes(context).bind(lambda scenes: accumulated(map(planned, self.members.unlocked(scenes)))).bind(wrote)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Capture", "CategorySettings", "EffectSetup", "EffectSetups", "SetupScope"]
