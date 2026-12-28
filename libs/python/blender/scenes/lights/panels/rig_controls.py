"""Add-on controls for placing rigs and generating their reference images."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
import inspect
from typing import Annotated, Final

import bpy
from expression import Ok, option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attached
from rasm.addons.settings.presets import Preset
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.objects.selection import active_object
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import written
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.forms import Form
from rasm.editors.interface.panels import Panel
from rasm.editors.interface.presets import PresetList
from rasm.editors.interface.properties import Property
from rasm.image_data.color.management import working_space
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import read_image
from rasm.image_data.settings import ImageSettings
from rasm.lighting_design.references.photographs import lighting_of
from rasm.lighting_design.references.presets import DISTRIBUTIONS, GELS, read_setup, REFERENCES
from rasm.lighting_design.references.setups import ReferenceLighting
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
from rasm.rasters.color.processors import applied, REC709_SCENE, space_processor
from rasm.rasters.sampling.noise import SEED_BOUND
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash
from rasm.records.history import Retention

# --- [TYPES] ----------------------------------------------------------------------------


class RigPick(bpy.types.PropertyGroup):
    """Catalog rig name."""

    name: Annotated[
        str, bpy.props.EnumProperty(name="Rig", description="Catalog rig", items=enum_items((name, name, (inspect.getdoc(type(rig)) or "").partition("\n")[0]) for name, rig in RIGS.items()))
    ]


class ReferencePhotograph(bpy.types.PropertyGroup):
    """Most lamps to find in a photograph."""

    lamps: Annotated[int, bpy.props.IntProperty(name="Lamps", description="Most lamps to find beside the even light", min=0, max=16, default=3)]


class ReferenceDraw(bpy.types.PropertyGroup):
    """Reference seed and color distribution."""

    distribution: Annotated[str, bpy.props.EnumProperty(name="Distribution", items=enum_items((name, name, "") for name in DISTRIBUTIONS))]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", min=0, max=SEED_BOUND)]


class GelPick(bpy.types.PropertyGroup):
    """Gel name for reference tint."""

    name: Annotated[str, bpy.props.EnumProperty(name="Gel", items=enum_items((name, name, "") for name in GELS))]


class LightRig(msgspec.Struct, frozen=True, kw_only=True):
    """Rig settings, placement commands and reference image controls."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None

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
                self.panel,
                self.references,
            )

    @property
    def panel(self) -> Panel:
        """Active rig setup with the place, pick, arrange, and remove buttons in its header."""
        return Panel(
            key="light_rig",
            items=(
                Form(
                    RIG_SETTINGS,
                    host=DataPath(bpy.types.LayerObjects, "active"),
                    retention=self.retention,
                    controls={"reference": lambda member: Property(member, draw=lambda layout, owner, key, _addon: layout.template_ID_preview(owner, key, open="image.open"))},
                ),
            ),
            header=tuple(Button(command) for command in (rig_place, rig_pick, rig_arrange, rig_remove)),
            default_closed=True,
        )

    @property
    def references(self) -> Panel:
        """Menu of stock and saved setups, then the photograph, draw, gel, and apply buttons."""
        commands = (rig_reference_photograph, rig_reference_draw, rig_reference_gel, rig_reference_apply)
        return Panel(key="rig_reference", items=(Button(REFERENCE_SETUPS.menu()), *(Button(command) for command in commands)), default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [UPDATES]


def restated(addon: Addon, context: bpy.types.Context, change: Callable[[bpy.types.Object, RigSetup, RigState], Outcome[RigState]]) -> Outcome[Finished]:
    """Writes the state a change derives from the resolved rig's setup and state."""
    return (
        context_member(context, bpy.types.ViewLayer)
        .bind(lambda layer: active_rig(layer, addon))
        .bind(lambda rig: combined(RIG_SETTINGS.read(addon, rig), rig_state(addon, rig)).bind(lambda setup, held: change(rig, setup, held[1]).bind(lambda state: held[0].write(rig, state))))
        .map(lambda _: Finished())
    )


def relit(addon: Addon, context: bpy.types.Context, lighting: Callable[[RigSetup, RigState], Outcome[ReferenceLighting]]) -> Outcome[Finished]:
    """Renders a setup into the resolved rig's owned reference image, removing unused ones, and keeps the setup in the rig's state."""

    def rendered(holder: bpy.types.Object, setup: RigSetup, state: RigState, recipe: ReferenceLighting, space: str) -> Outcome[RigState]:
        config, height = PyOpenColorIO.GetCurrentConfig(), setup.height or setup.size
        return (
            GeneratedImage(
                ownership=REFERENCE_IMAGE,
                content=content_hash(RigState, recipe, arrays=(numpy.asarray((setup.size, height), dtype=numpy.int64),)),
                name=f"{holder.name} Reference",
                pixels=lambda: combined(space_processor(config, REC709_SCENE, space), recipe.plane(setup.size, height=height)).map(lambda cpu, light: Some(applied(cpu, light))),
                settings=ImageSettings(colorspace=space, use_view_as_render=True),
            )
            .acquire(addon.manifest.id, source=holder)
            .bind(lambda image: written(setup, ("reference",), image.to_optional()))
            .bind(lambda _: REFERENCE_IMAGE.purge(addon.manifest.id))
            .map(lambda _: msgspec.structs.replace(state, recipe=recipe))
        )

    def chosen(holder: bpy.types.Object, setup: RigSetup, state: RigState) -> Outcome[RigState]:
        return combined(lighting(setup, state), working_space().space_name(PyOpenColorIO.GetCurrentConfig())).bind(lambda recipe, space: rendered(holder, setup, state, recipe, space))

    return restated(addon, context, chosen)


def photographed(image: bpy.types.Image | None, lamps: int) -> Outcome[ReferenceLighting]:
    """Finds the setup with the light of the picture a rig reads."""
    return (
        option
        .of_optional(image)
        .to_result_with(lambda: Fault.of(Reason.ABSENT, "Rig", member="reference image"))
        .bind(lambda held: read_image(held, PyOpenColorIO.GetCurrentConfig(), working=REC709_SCENE))
        .bind(lambda file: lighting_of(file.rgba(), lamps=lamps))
    )


def held_reference(addon: Addon, context: bpy.types.Context) -> Outcome[ReferenceLighting]:
    """Reads the setup of the resolved rig."""
    return context_member(context, bpy.types.ViewLayer).bind(lambda layer: active_rig(layer, addon)).bind(lambda rig: rig_state(addon, rig)).map(lambda held: held[1].recipe)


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
    return restated(call.addon, call.context, lambda _rig, _setup, state: Ok(msgspec.structs.replace(state, rig=RIGS[call.properties.name])))


@Operator.of()
def rig_arrange(call: Call) -> Outcome[Finished]:
    """Replaces the resolved rig's match to its reference with the lamps the match gives."""
    return restated(call.addon, call.context, lambda _rig, setup, state: stated_rig(state, setup.reference).map(lambda rig: msgspec.structs.replace(state, rig=rig)))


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


@Operator.of(ReferencePhotograph, invoke=Popup.properties())
def rig_reference_photograph(call: Call[ReferencePhotograph]) -> Outcome[Finished]:
    """Makes a setup with the light of the rig's reference image and renders it in place of that image."""
    return relit(call.addon, call.context, lambda setup, _state: photographed(setup.reference, call.properties.lamps))


@Operator.of(ReferenceDraw, invoke=Popup.properties())
def rig_reference_draw(call: Call[ReferenceDraw]) -> Outcome[Finished]:
    """Draws a seeded reference as the matched rig image."""
    return relit(call.addon, call.context, lambda _setup, _state: Ok(DISTRIBUTIONS[call.properties.distribution].drawn(call.properties.seed)))


@Operator.of(GelPick, invoke=Popup.search(), primary="name")
def rig_reference_gel(call: Call[GelPick]) -> Outcome[Finished]:
    """Tints the reference with a catalog gel."""
    return relit(call.addon, call.context, lambda _setup, state: Ok(msgspec.structs.replace(state.recipe, tint=GELS[call.properties.name])))


@Operator.of()
def rig_reference_apply(call: Call) -> Outcome[Finished]:
    """Renders the edited reference as the matched rig image."""
    return relit(call.addon, call.context, lambda _setup, state: Ok(state.recipe))


# --- [COMPOSITION] ----------------------------------------------------------------------

REFERENCE_SETUPS: Final = PresetList(
    preset=Preset(
        key="reference_lighting",
        decoder=msgspec.json.Decoder(ReferenceLighting),
        stock={title: lighting for title, (_, lighting) in REFERENCES.items()},
        reader=lambda path: read_setup(path).map(lambda named: named[1]),
    ),
    current=held_reference,
    apply=lambda addon, context, lighting: relit(addon, context, lambda _setup, _state: Ok(lighting)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightRig"]
