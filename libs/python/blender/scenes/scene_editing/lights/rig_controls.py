"""Add-on controls for placing rigs and generating their reference images."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from functools import partial
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.callbacks import DepsgraphHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.settings.attachments import Attached
from rasm.datablocks.evaluation.updates import updated
from rasm.datablocks.ids.blocks import released
from rasm.datablocks.ids.marks import Mark
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.rna.enums import choices, enum_choices
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.rna.writes import written
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.image_data.pixels.conversion import lighting
from rasm.image_data.sources.tags import Tag
from rasm.lighting.references.distributions import Gel, ReferenceDistribution
from rasm.lighting.references.images import ReferenceImage
from rasm.lighting.references.presets import REFERENCES
from rasm.lighting.rigs.layouts import Arranged
from rasm.lighting.rigs.presets import RIGS
from rasm.nodes.controls.images import Generated
from rasm.rasters.sampling.tiles import SEED_BOUND
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.fields import label, Retention
from rasm.records.stores import content_hash
from rasm.scene_editing.lights.rig_placement import RigSetup
from rasm.scene_editing.lights.rigs import (
    active_rig,
    LIGHT_DATA,
    place_rig,
    REFERENCE_IMAGE,
    refresh_rig,
    RIG_COLLECTION,
    RIG_EMPTY,
    RIG_LIGHTS,
    RIG_SETTINGS,
    rig_state,
    rig_target,
    RIG_WORLD,
    RigState,
)
from rasm.scene_editing.objects.selection import active_object
from rasm.scene_editing.worlds.environment import reverted

# --- [MODELS] --------------------------------------------------------------------------


class RigPick(bpy.types.PropertyGroup):
    """Catalog rig name."""

    name: Annotated[str, bpy.props.EnumProperty(name="Rig", description="Catalog rig", items=choices((name, name, "") for name in RIGS))]


class ReferencePick(bpy.types.PropertyGroup):
    """Reference recipe name from catalog."""

    name: Annotated[str, bpy.props.EnumProperty(name="Reference", items=choices((name, name, label(family.name.lower())) for name, (family, _) in REFERENCES.items()))]


class ReferenceDraw(bpy.types.PropertyGroup):
    """Reference seed and color distribution."""

    distribution: Annotated[str, bpy.props.EnumProperty(name="Distribution", items=enum_choices(ReferenceDistribution), default=ReferenceDistribution.BALANCED.name)]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", min=0, max=SEED_BOUND)]


class GelPick(bpy.types.PropertyGroup):
    """Gel name for reference tint."""

    name: Annotated[str, bpy.props.EnumProperty(name="Gel", items=enum_choices(Gel))]


class LightRig(msgspec.Struct, frozen=True, kw_only=True):
    """Rig settings, placement commands and reference image controls."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Register the rig controls and refresh lights when a reference image changes."""
        with identity.scheduler.deferred(refresh_rig) as deferred:

            def referenced(_: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                touched = frozenset(block.original for update in updates if (block := update.id) is not None)

                def placed(attached: Attached[RigSetup]) -> None:
                    seq.iter(lambda rig: deferred(Handle.of(rig), identity))(rig for rig, _ in RIG_EMPTY.held(identity.manifest.id) if attached.struct(rig).reference in touched)

                return RIG_SETTINGS.bound(identity).map(placed)

            yield (
                RIG_SETTINGS,
                RIG_EMPTY,
                RIG_LIGHTS,
                LIGHT_DATA,
                RIG_COLLECTION,
                RIG_WORLD,
                REFERENCE_IMAGE,
                DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.Image,), referenced)),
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


# --- [OPERATIONS] ----------------------------------------------------------------------


def restated[T: bpy.types.PropertyGroup](call: Call[T], change: Callable[[bpy.types.Object, RigSetup, RigState], Outcome[RigState]]) -> Outcome[Done]:
    """Writes the state a change derives from the resolved rig's setup and state."""
    return (
        rooted(bpy.types.ViewLayer, call.context)
        .bind(lambda layer: active_rig(layer, call.identity))
        .bind(lambda rig: joined(lambda setup, held: change(rig, setup, held[1]).bind(lambda state: held[0].write(rig, state)), RIG_SETTINGS.read(call.identity, rig), rig_state(call.identity, rig)))
        .map(lambda _: Done())
    )


def referenced_image(recipe: Callable[[RigState], ReferenceImage], holder: bpy.types.Object, setup: RigSetup, state: RigState, identity: Identity) -> Outcome[RigState]:
    """Renders the recipe into the rig's owned scene-linear reference image, removing unused reference images, returning the state holding the recipe."""
    chosen_recipe = recipe(state)
    config = PyOpenColorIO.GetCurrentConfig()
    return (
        Generated(
            ownership=REFERENCE_IMAGE,
            content=content_hash(RigState, chosen_recipe, config.getCacheID().encode(), arrays=(numpy.asarray(setup.size, dtype=numpy.int64),)),
            name=f"{holder.name} Reference",
            plane=lambda: chosen_recipe.plane(setup.size).map(Some),
            tag=Tag(space=Some(PyOpenColorIO.ROLE_SCENE_LINEAR), view_as_render=Some(True)),
        )
        .acquire(identity.manifest.id, of=Some(holder))
        .bind(lambda image: written(setup, ("reference",), image.to_optional()))
        .bind(lambda _: REFERENCE_IMAGE.removed(identity.manifest.id))
        .map(lambda _: msgspec.structs.replace(state, recipe=chosen_recipe))
    )


# --- [OPERATORS] -----------------------------------------------------------------------


@Operator.of(Empty)
def rig_place(call: Call[Empty]) -> Outcome[Done]:
    """Places the rig about the active object, or about the target of the active rig empty."""
    return (
        rooted(bpy.types.ViewLayer, call.context)
        .bind(active_object)
        .bind(lambda item: rig_target(call.identity, item))
        .bind(lambda target: place_rig(target, RIG_EMPTY.found(call.identity.manifest.id, of=Some(target)), call.context, call.identity))
        .map(lambda lights: Done(notes=(("INFO", f"Placed {len(lights)} lights"),)))
    )


@Operator.of(RigPick, invoke=Some(Popup.search()), primary=Some("name"))
def rig_pick(call: Call[RigPick]) -> Outcome[Done]:
    """Sets the resolved rig's layout from the catalog."""
    return restated(call, lambda _rig, _setup, state: Ok(msgspec.structs.replace(state, rig=RIGS[call.properties.name])))


@Operator.of(Empty)
def rig_arrange(call: Call[Empty]) -> Outcome[Done]:
    """Converts the resolved rig's matched lights to the arranged lights its reference reading derives."""

    def arranged(rig: bpy.types.Object, setup: RigSetup, state: RigState) -> Outcome[RigState]:
        if isinstance(state.rig.layout, Arranged):
            return Ok(state)
        return (
            lighting(setup.reference, PyOpenColorIO.GetCurrentConfig())
            .bind(state.rig.arranged)
            .bind(lambda arranged: arranged.to_result_with(lambda: Fault.of(Reason.ABSENT, rig, member="reference")))
            .map(lambda arranged: msgspec.structs.replace(state, rig=msgspec.structs.replace(state.rig, layout=arranged)))
        )

    return restated(call, arranged)


@Operator.of(Empty)
def rig_remove(call: Call[Empty]) -> Outcome[Done]:
    """Removes the resolved rig's lights, empty, and collection."""
    return joined(
        lambda rig, scene: (
            reverted(RIG_WORLD, scene, call.identity)
            .bind(
                lambda _: released((
                    *RIG_LIGHTS.serving(call.identity.manifest.id, rig),
                    rig,
                    *(held for target in Mark.read(call.identity.manifest.id, rig).bind(lambda mark: mark.of).to_list() for held in RIG_COLLECTION.serving(call.identity.manifest.id, target)),
                ))
            )
            .bind(lambda count: accumulated((LIGHT_DATA.removed(call.identity.manifest.id), REFERENCE_IMAGE.removed(call.identity.manifest.id))).map(lambda counts: count + sum(counts)))
        ),
        rooted(bpy.types.ViewLayer, call.context)
        .bind(lambda layer: active_rig(layer, call.identity))
        .filter_with(lambda rig: RIG_EMPTY.marked(call.identity.manifest.id, rig).is_some(), lambda rig: Fault.of(Reason.ABSENT, rig, member=RIG_EMPTY.key)),
        rooted(bpy.types.Scene, call.context),
    ).map(lambda count: Done(notes=(("INFO", f"Removed {count} rig data-blocks"),)))


@Operator.of(ReferencePick, invoke=Some(Popup.search()), primary=Some("name"))
def rig_reference_pick(call: Call[ReferencePick]) -> Outcome[Done]:
    """Renders a catalog reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda _: REFERENCES[call.properties.name][1], identity=call.identity))


@Operator.of(ReferenceDraw, invoke=Some(Popup.properties()))
def rig_reference_draw(call: Call[ReferenceDraw]) -> Outcome[Done]:
    """Draws a seeded reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda _: ReferenceImage.drawn(ReferenceDistribution[call.properties.distribution], call.properties.seed), identity=call.identity))


@Operator.of(GelPick, invoke=Some(Popup.search()), primary=Some("name"))
def rig_reference_gel(call: Call[GelPick]) -> Outcome[Done]:
    """Tints the reference with a catalog gel."""
    return restated(call, partial(referenced_image, lambda state: msgspec.structs.replace(state.recipe, tint=Gel[call.properties.name].value), identity=call.identity))


@Operator.of(Empty)
def rig_reference_apply(call: Call[Empty]) -> Outcome[Done]:
    """Renders the edited reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda state: state.recipe, identity=call.identity))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "GelPick",
    "LightRig",
    "ReferenceDraw",
    "ReferencePick",
    "RigPick",
    "rig_arrange",
    "rig_pick",
    "rig_place",
    "rig_reference_apply",
    "rig_reference_draw",
    "rig_reference_gel",
    "rig_reference_pick",
    "rig_remove",
]
