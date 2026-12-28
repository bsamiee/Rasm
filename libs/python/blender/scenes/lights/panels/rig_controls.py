"""Controls of a rig: what an add-on stores of it on its empty, placing it anew, and making its reference image."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
import inspect
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from mathutils import Matrix
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.forms import Form
from rasm.addons.layout.presets import PresetList
from rasm.addons.layout.properties import Property
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.addons.settings.presets import Preset
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.ids.scopes import active_object, descendants
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.color import working_space
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import read_image
from rasm.image_data.settings import ImageSettings
from rasm.lighting_design.references.photographs import lighting_of
from rasm.lighting_design.references.presets import DISTRIBUTIONS, GELS, read_setup, REFERENCES
from rasm.lighting_design.references.setups import ReferenceLighting
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.presets import Matched, RIGS
from rasm.lights.linking import LINK_SETS, RECEIVERS
from rasm.lights.placement import (
    CARD_MATERIAL,
    CARD_MESH,
    LIGHT_DATA,
    match_rig,
    place_rig,
    remove_rig,
    RIG_CARDS,
    RIG_COLLECTION,
    RIG_EMPTY,
    rig_frame,
    RIG_LIGHTS,
    RIG_WORLD,
    RigAxes,
    RigFocus,
    StandingRig,
)
from rasm.rasters.color.processors import applied, REC709_SCENE, space_processor
from rasm.rasters.sampling.noise import SEED_BOUND
from rasm.records.faults import combined, Fault, Outcome, Reason, typed
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_IMAGE: Final[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="rig_reference", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class RigSetup(bpy.types.PropertyGroup):
    """Focus, axes, linking, and reference of one rig empty."""

    focus: Annotated[str, bpy.props.EnumProperty(name="Focus", description="Rig center", items=enum_items(RigFocus), default=RigFocus.BOUNDS)]
    bone: Annotated[str, bpy.props.StringProperty(name="Bone", description="Pose bone centering a bone focus")]
    axes: Annotated[str, bpy.props.EnumProperty(name="Axes", description="Azimuth and elevation axes", items=enum_items(RigAxes), default=RigAxes.CAMERA)]
    linked: Annotated[bool, bpy.props.BoolProperty(name="Target Alone", description="Lights reach target and descendants alone")]
    reference: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Reference", description="Image a matched rig reads")]
    size: Annotated[int, bpy.props.IntProperty(name="Reference Width", min=1, default=256)]
    height: Annotated[int, bpy.props.IntProperty(name="Reference Height", description="Height in pixels, zero uses the width", min=0)]


class RigState(msgspec.Struct, frozen=True, kw_only=True):
    """Rig and the lighting its reference image shows."""

    rig: Rig | Matched = Rig()
    reference: ReferenceLighting = REFERENCES["Softbox"][1]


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
                LINK_SETS[RECEIVERS],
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

# --- [LOOKUPS]


def rig_target(addon: Addon, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
    """Resolve the object a rig follows, using the selected object for a new rig."""
    return RIG_EMPTY.tag(addon.manifest.id, item).map(lambda mark: typed(bpy.types.Object, f"{item!r}.target", mark.source)).default_value(Ok(item))


def active_rig(view_layer: bpy.types.ViewLayer, addon: Addon) -> Outcome[bpy.types.Object]:
    """Find the active rig or the one serving the current object."""
    return active_object(view_layer).map(
        lambda item: RIG_EMPTY.tag(addon.manifest.id, item).map(lambda _: item).or_else_with(lambda: RIG_EMPTY.find(addon.manifest.id, source=item)).default_value(item)
    )


def rig_store(addon: Addon) -> RecordProperty[RigState]:
    """Returns the property a rig keeps its settings in."""
    return RecordProperty.of(addon.manifest.id, "rig_state", msgspec.msgpack.Decoder(RigState))


def rig_state(addon: Addon, holder: bpy.types.Object) -> Outcome[tuple[RecordProperty[RigState], RigState]]:
    """Read the rig's settings or initialize its defaults."""
    store = rig_store(addon)
    return store.read(holder).map(lambda found: (store, found.default_with(RigState)))


def keep_or_reset(addon: Addon, holder: bpy.types.Object) -> Outcome[bool]:
    """Gives a rig the default settings where its own can't be read, and returns whether it kept its own."""
    store = rig_store(addon)
    return store.read(holder).map(lambda _: True).or_else_with(lambda _: store.write(holder, RigState()).map(lambda _: False))


def stated_rig(state: RigState, reference: bpy.types.Image | None) -> Outcome[Rig]:
    """Returns the lamps a rig states, or those a matched rig takes from its reference image."""
    match state.rig, reference:
        case Rig() as stated, _:
            return Ok(stated)
        case Matched() as matched, bpy.types.Image():
            return match_rig(matched, reference)
        case _:
            return Error(Fault.of(Reason.ABSENT, "Matched rig", member="reference image"))


# --- [PLACEMENT]


def place_from_settings(target: bpy.types.Object, existing: Option[bpy.types.Object], context: bpy.types.Context, addon: Addon) -> Outcome[tuple[bpy.types.Object, ...]]:
    """Places the rig a target's settings state, or changes an existing one, and takes it all back on failure."""
    source, namespace = existing.default_value(target), addon.manifest.id

    def place(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, attached: Attached[RigSetup], held: tuple[RecordProperty[RigState], RigState], /) -> Outcome[tuple[bpy.types.Object, ...]]:
        store, state = held
        setup, region = attached.struct(source), context.region_data if context.view_layer == layer else None
        members = (target, *descendants(target, layer))
        view = region.view_rotation if isinstance(region, bpy.types.RegionView3D) else None

        def frame(depsgraph: bpy.types.Depsgraph) -> Outcome[tuple[Matrix, float]]:
            return rig_frame(depsgraph, members, target=target, focus=RigFocus(setup.focus), bone=setup.bone, axes=RigAxes(setup.axes), view=view)

        def stand(rig: Rig, at: tuple[Matrix, float]) -> Outcome[StandingRig]:
            pose, reach = at
            return place_rig(scene, rig, namespace=namespace, target=target, reach=reach, pose=pose, receivers=members if setup.linked else None, center=existing.to_optional(), scope=rollback)

        def keep(standing: StandingRig) -> Outcome[tuple[bpy.types.Object, ...]]:
            if existing.is_some():
                return Ok(standing.lights)
            return (
                Snapshot.capture(setup).bind(lambda values: values.apply(attached.struct(standing.center)).outcome).bind(lambda _: store.write(standing.center, state)).map(lambda _: standing.lights)
            )

        return combined(stated_rig(state, setup.reference), evaluated_depsgraph(layer).bind(frame)).bind(stand).bind(keep)

    with ExitStack() as rollback:
        return commit(combined(context_member(context, bpy.types.Scene), context_member(context, bpy.types.ViewLayer), RIG_SETTINGS.bound(addon), rig_state(addon, source)).bind(place), rollback)


def refresh_rig(rig: IdReference[bpy.types.Object], addon: Addon) -> Outcome[Option[str]]:
    """Rebuild an existing rig in a view layer that contains its target."""
    context = bpy.context

    def placed(empty: bpy.types.Object, target: bpy.types.Object, /) -> Outcome[Option[str]]:
        required = {empty, target}
        scene, layer = context.scene, context.view_layer
        current = (scene, layer) if scene is not None and layer is not None and layer.id_data == scene and required.issubset(layer.objects) else None
        selected = current or next(((owner, view) for owner in empty.users_scene for view in owner.view_layers if required.issubset(view.objects)), None)
        if selected is None:
            return Error(Fault.of(Reason.ABSENT, empty, member="view layer containing rig and target"))
        owner, view = selected
        with context.temp_override(scene=owner, view_layer=view):
            return place_from_settings(target, Some(empty), context, addon).map(lambda _: NOTHING)

    return rig.resolve().bind(lambda empty: RIG_EMPTY.tag(addon.manifest.id, empty).map(lambda _: rig_target(addon, empty).bind(partial(placed, empty))).default_value(Ok(NOTHING)))


# --- [UPDATES]


def change_rig(addon: Addon, context: bpy.types.Context, change: Callable[[bpy.types.Object, RigSetup, RigState], Outcome[RigState]]) -> Outcome[Finished]:
    """Writes the state a change derives from the resolved rig's setup and state."""
    return (
        context_member(context, bpy.types.ViewLayer)
        .bind(lambda layer: active_rig(layer, addon))
        .bind(lambda rig: combined(RIG_SETTINGS.read(addon, rig), rig_state(addon, rig)).bind(lambda setup, held: change(rig, setup, held[1]).bind(lambda state: held[0].write(rig, state))))
        .map(lambda _: Finished())
    )


def write_reference(addon: Addon, context: bpy.types.Context, lighting: Callable[[RigSetup, RigState], Outcome[ReferenceLighting]]) -> Outcome[Finished]:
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
            .bind(lambda image: write(setup, {"reference": image.to_optional()}))
            .bind(lambda _: REFERENCE_IMAGE.remove(addon.manifest.id, unused=True))
            .map(lambda _: msgspec.structs.replace(state, reference=recipe))
        )

    def chosen(holder: bpy.types.Object, setup: RigSetup, state: RigState) -> Outcome[RigState]:
        return combined(lighting(setup, state), working_space().space_name(PyOpenColorIO.GetCurrentConfig())).bind(lambda recipe, space: rendered(holder, setup, state, recipe, space))

    return change_rig(addon, context, chosen)


def read_photograph(image: bpy.types.Image | None, lamps: int) -> Outcome[ReferenceLighting]:
    """Finds the setup with the light of the picture a rig reads."""
    return (
        option
        .of_optional(image)
        .to_result_with(lambda: Fault.of(Reason.ABSENT, "Rig", member="reference image"))
        .bind(lambda held: read_image(held, PyOpenColorIO.GetCurrentConfig(), working=REC709_SCENE))
        .bind(lambda file: lighting_of(file.rgba(), lamps=lamps))
    )


def active_reference(addon: Addon, context: bpy.types.Context) -> Outcome[ReferenceLighting]:
    """Reads the setup of the resolved rig."""
    return context_member(context, bpy.types.ViewLayer).bind(lambda layer: active_rig(layer, addon)).bind(lambda rig: rig_state(addon, rig)).map(lambda held: held[1].reference)


# --- [COMMANDS]


@Operator.of()
def rig_place(call: Call) -> Outcome[Finished]:
    """Places the rig about the active object, or about the target of the active rig empty. A rig whose settings can't be read starts from the default ones."""

    def placed(target: bpy.types.Object) -> Outcome[Finished]:
        existing = RIG_EMPTY.find(call.addon.manifest.id, source=target)
        kept = keep_or_reset(call.addon, existing.default_value(target))
        lost = kept.map(lambda held: () if held else (("WARNING", "The settings of the rig could not be read, so it starts from the default ones"),))
        return lost.bind(lambda notes: place_from_settings(target, existing, call.context, call.addon).map(lambda lights: Finished(reports=(("INFO", f"Placed {len(lights)} lights"), *notes))))

    return context_member(call.context, bpy.types.ViewLayer).bind(active_object).bind(lambda item: rig_target(call.addon, item)).bind(placed)


@Operator.of(RigPick, invoke=Popup.search(), primary="name")
def rig_pick(call: Call[RigPick]) -> Outcome[Finished]:
    """Sets the resolved rig from the catalog."""
    return change_rig(call.addon, call.context, lambda _rig, _setup, state: Ok(msgspec.structs.replace(state, rig=RIGS[call.properties.name])))


@Operator.of()
def rig_arrange(call: Call) -> Outcome[Finished]:
    """Replaces the resolved rig's match to its reference with the lamps the match gives."""
    return change_rig(call.addon, call.context, lambda _rig, setup, state: stated_rig(state, setup.reference).map(lambda rig: msgspec.structs.replace(state, rig=rig)))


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
        .bind(lambda rig, scene: remove_rig(scene, namespace=call.addon.manifest.id, center=rig))
        .bind(lambda count: REFERENCE_IMAGE.remove(call.addon.manifest.id, unused=True).map(lambda purged: count + purged))
        .map(lambda count: Finished(reports=(("INFO", f"Removed {count} rig data-blocks"),)))
    )


@Operator.of(ReferencePhotograph, invoke=Popup.properties())
def rig_reference_photograph(call: Call[ReferencePhotograph]) -> Outcome[Finished]:
    """Makes a setup with the light of the rig's reference image and renders it in place of that image."""
    return write_reference(call.addon, call.context, lambda setup, _state: read_photograph(setup.reference, call.properties.lamps))


@Operator.of(ReferenceDraw, invoke=Popup.properties())
def rig_reference_draw(call: Call[ReferenceDraw]) -> Outcome[Finished]:
    """Draws a seeded reference as the matched rig image."""
    return write_reference(call.addon, call.context, lambda _setup, _state: Ok(DISTRIBUTIONS[call.properties.distribution].drawn(call.properties.seed)))


@Operator.of(GelPick, invoke=Popup.search(), primary="name")
def rig_reference_gel(call: Call[GelPick]) -> Outcome[Finished]:
    """Tints the reference with a catalog gel."""
    return write_reference(call.addon, call.context, lambda _setup, state: Ok(msgspec.structs.replace(state.reference, tint=GELS[call.properties.name])))


@Operator.of()
def rig_reference_apply(call: Call) -> Outcome[Finished]:
    """Renders the edited reference as the matched rig image."""
    return write_reference(call.addon, call.context, lambda _setup, state: Ok(state.reference))


# --- [COMPOSITION] ----------------------------------------------------------------------

RIG_SETTINGS: Final[Attachment[RigSetup]] = Attachment(key="rig", form=RigSetup, owner=bpy.types.Object, update=reconciling(bpy.types.Object, refresh_rig))

REFERENCE_SETUPS: Final = PresetList(
    preset=Preset(key="reference_lighting", decoder=lambda path: read_setup(path).map(lambda named: named[1]), stock={title: lighting for title, (_, lighting) in REFERENCES.items()}),
    current=active_reference,
    apply=lambda addon, context, lighting: write_reference(addon, context, lambda _setup, _state: Ok(lighting)),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REFERENCE_IMAGE", "REFERENCE_SETUPS", "RIG_SETTINGS", "LightRig", "RigState", "rig_state"]
