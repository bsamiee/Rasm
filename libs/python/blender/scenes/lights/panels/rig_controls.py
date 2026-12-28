"""Add-on controls for placing rigs and generating their reference images."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial
import inspect
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO
from rasm.lighting_design.references.images import ReferenceImage

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attached
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.objects.selection import active_object
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import written
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.image_data.settings import ImageSettings
from rasm.lighting_design.references.presets import DISTRIBUTIONS, GELS, REFERENCES
from rasm.lighting_design.rigs.presets import RIGS
from rasm.lights.rig_placement import RigSetup
from rasm.lights.rigs import (
    active_rig,
    CARD_MATERIAL,
    CARD_MESH,
    LIGHT_DATA,
    place_rig,
    REFERENCE_IMAGE,
    refresh_rig,
    RIG_CARDS,
    RIG_COLLECTION,
    RIG_EMPTY,
    RIG_LIGHTS,
    RIG_SETTINGS,
    rig_state,
    rig_target,
    RIG_WORLD,
    RigState,
    stated_rig,
)
from rasm.lights.worlds.environment import reverted
from rasm.nodes.controls.images import Generated
from rasm.rasters.sampling.noise import SEED_BOUND
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class RigPick(bpy.types.PropertyGroup):
    """Catalog rig name."""

    name: Annotated[
        str, bpy.props.EnumProperty(name="Rig", description="Catalog rig", items=enum_items((name, name, (inspect.getdoc(type(rig)) or "").partition("\n")[0]) for name, rig in RIGS.items()))
    ]


class ReferencePick(bpy.types.PropertyGroup):
    """Reference recipe name from catalog."""

    name: Annotated[str, bpy.props.EnumProperty(name="Reference", items=enum_items((name, name, label(family.name.lower())) for name, (family, _) in REFERENCES.items()))]


class ReferenceDraw(bpy.types.PropertyGroup):
    """Reference seed and color distribution."""

    distribution: Annotated[str, bpy.props.EnumProperty(name="Distribution", items=enum_items((name, name, "") for name in DISTRIBUTIONS))]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", min=0, max=SEED_BOUND)]


class GelPick(bpy.types.PropertyGroup):
    """Gel name for reference tint."""

    name: Annotated[str, bpy.props.EnumProperty(name="Gel", items=enum_items((name, name, "") for name in GELS))]


class LightRig(msgspec.Struct, frozen=True, kw_only=True):
    """Rig settings, placement commands and reference image controls."""

    retention: Option[Callable[[Addon], Outcome[Retention]]] = NOTHING

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Register the rig controls and refresh lights when a reference image changes."""
        with addon.scheduler.deferred(refresh_rig) as deferred:

            def referenced(_: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                touched = frozenset(block.original for update in updates if (block := update.id) is not None)

                def placed(attached: Attached[RigSetup]) -> None:
                    seq.iter(lambda rig: deferred(IdReference.of(rig), addon))(rig for rig, _ in RIG_EMPTY.blocks(addon.manifest.id) if attached.struct(rig).reference in touched)

                return RIG_SETTINGS.bound(addon).map(placed)

            yield (
                RIG_SETTINGS,
                RIG_EMPTY,
                RIG_LIGHTS,
                LIGHT_DATA,
                RIG_CARDS,
                CARD_MESH,
                CARD_MATERIAL,
                RIG_COLLECTION,
                RIG_WORLD,
                REFERENCE_IMAGE,
                Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Image,), referenced)),
                self.section(),
                self.references(),
            )

    def section(self) -> Section:
        """Returns active rig setup with the place, pick, arrange, and remove buttons in its header."""
        return Section(
            key="light_rig",
            header=tuple(OperatorButton(target=command) for command in (rig_place, rig_pick, rig_arrange, rig_remove)),
            store=Some(
                Store(
                    attachment=RIG_SETTINGS,
                    host=Some(Member(root=bpy.types.LayerObjects, path=("active",))),
                    retention=self.retention,
                    fields={"reference": lambda member: Property(target=member, control=lambda layout, owner, key: layout.template_ID_preview(owner, key, open="image.open"))},
                )
            ),
        )

    @staticmethod
    def references() -> Section:
        """Returns the reference pick, draw, gel, and apply buttons."""
        commands = (rig_reference_pick, rig_reference_draw, rig_reference_gel, rig_reference_apply)
        return Section(key="rig_reference", rows=tuple(OperatorButton(target=command) for command in commands))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [UPDATES]


def restated[T: bpy.types.PropertyGroup](call: Call[T], change: Callable[[bpy.types.Object, RigSetup, RigState], Outcome[RigState]]) -> Outcome[Finished]:
    """Writes the state a change derives from the resolved rig's setup and state."""
    return (
        context_member(call.context, bpy.types.ViewLayer)
        .bind(lambda layer: active_rig(layer, call.addon))
        .bind(lambda rig: combined(RIG_SETTINGS.read(call.addon, rig), rig_state(call.addon, rig)).bind(lambda setup, held: change(rig, setup, held[1]).bind(lambda state: held[0].write(rig, state))))
        .map(lambda _: Finished())
    )


def referenced_image(recipe: Callable[[RigState], ReferenceImage], holder: bpy.types.Object, setup: RigSetup, state: RigState, addon: Addon) -> Outcome[RigState]:
    """Renders the recipe into the rig's owned scene-linear reference image, removing unused reference images, returning the state holding the recipe."""
    chosen_recipe = recipe(state)
    config = PyOpenColorIO.GetCurrentConfig()
    height = setup.height or setup.size
    return (
        Generated(
            ownership=REFERENCE_IMAGE,
            content=content_hash(RigState, chosen_recipe, config.getCacheID().encode(), arrays=(numpy.asarray((setup.size, height), dtype=numpy.int64),)),
            name=f"{holder.name} Reference",
            pixels=lambda: chosen_recipe.plane(setup.size, height=height).map(Some),
            settings=ImageSettings(colorspace=PyOpenColorIO.ROLE_SCENE_LINEAR, use_view_as_render=True),
        )
        .acquire(addon.manifest.id, source=holder)
        .bind(lambda image: written(setup, ("reference",), image.to_optional()))
        .bind(lambda _: REFERENCE_IMAGE.purge(addon.manifest.id))
        .map(lambda _: msgspec.structs.replace(state, recipe=chosen_recipe))
    )


# --- [COMMANDS]


@Operator.of()
def rig_place(call: Call) -> Outcome[Finished]:
    """Places the rig about the active object, or about the target of the active rig empty."""
    return (
        context_member(call.context, bpy.types.ViewLayer)
        .bind(active_object)
        .bind(lambda item: rig_target(call.addon, item))
        .bind(lambda target: place_rig(target, RIG_EMPTY.find(call.addon.manifest.id, source=Some(target)), call.context, call.addon))
        .map(lambda lights: Finished(reports=(("INFO", f"Placed {len(lights)} lights"),)))
    )


@Operator.of(RigPick, invoke=Popup.search(), primary="name")
def rig_pick(call: Call[RigPick]) -> Outcome[Finished]:
    """Sets the resolved rig from the catalog."""
    return restated(call, lambda _rig, _setup, state: Ok(msgspec.structs.replace(state, rig=RIGS[call.properties.name])))


@Operator.of()
def rig_arrange(call: Call) -> Outcome[Finished]:
    """Replaces the resolved rig's match to its reference with the lamps the match gives."""
    return restated(call, lambda _rig, setup, state: stated_rig(state, setup.reference).map(lambda rig: msgspec.structs.replace(state, rig=rig)))


@Operator.of()
def rig_remove(call: Call) -> Outcome[Finished]:
    """Removes the resolved rig's lights, empty, and collection."""
    return (
        combined(
            context_member(call.context, bpy.types.ViewLayer)
            .bind(lambda layer: active_rig(layer, call.addon))
            .filter_with(lambda rig: RIG_EMPTY.tag(call.addon.manifest.id, rig).is_some(), lambda rig: Fault.of(Reason.ABSENT, rig, member=RIG_EMPTY.key)),
            context_member(call.context, bpy.types.Scene),
        )
        .bind(
            lambda rig, scene: (
                reverted(RIG_WORLD, scene, call.addon)
                .bind(
                    lambda _: remove_ids((
                        *(item for item, _ in RIG_LIGHTS.blocks(call.addon.manifest.id, source=rig)),
                        *(item for item, _ in RIG_CARDS.blocks(call.addon.manifest.id, source=rig)),
                        rig,
                        *(
                            held
                            for target in OwnershipTag.read(call.addon.manifest.id, rig).bind(lambda mark: mark.source).to_list()
                            for held, _ in RIG_COLLECTION.blocks(call.addon.manifest.id, source=target)
                        ),
                    ))
                )
                .bind(lambda count: accumulated(row.purge(call.addon.manifest.id) for row in (LIGHT_DATA, CARD_MESH, CARD_MATERIAL, REFERENCE_IMAGE)).map(lambda counts: count + sum(counts)))
            )
        )
        .map(lambda count: Finished(reports=(("INFO", f"Removed {count} rig data-blocks"),)))
    )


@Operator.of(ReferencePick, invoke=Popup.search(), primary="name")
def rig_reference_pick(call: Call[ReferencePick]) -> Outcome[Finished]:
    """Renders a catalog reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda _: REFERENCES[call.properties.name][1], addon=call.addon))


@Operator.of(ReferenceDraw, invoke=Popup.properties())
def rig_reference_draw(call: Call[ReferenceDraw]) -> Outcome[Finished]:
    """Draws a seeded reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda _: ReferenceImage.from_seed(DISTRIBUTIONS[call.properties.distribution], call.properties.seed), addon=call.addon))


@Operator.of(GelPick, invoke=Popup.search(), primary="name")
def rig_reference_gel(call: Call[GelPick]) -> Outcome[Finished]:
    """Tints the reference with a catalog gel."""
    return restated(call, partial(referenced_image, lambda state: msgspec.structs.replace(state.recipe, tint=GELS[call.properties.name]), addon=call.addon))


@Operator.of()
def rig_reference_apply(call: Call) -> Outcome[Finished]:
    """Renders the edited reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda state: state.recipe, addon=call.addon))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightRig"]
