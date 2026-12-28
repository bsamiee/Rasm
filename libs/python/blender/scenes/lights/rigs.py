"""Place a light rig around a target and track its Blender data-blocks."""

from contextlib import ExitStack
from functools import partial
from itertools import starmap
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Matrix
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.forms import reconciling
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id, remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName, IdReference
from rasm.datablocks.objects.collections import created
from rasm.datablocks.objects.creation import owned_object, spawned
from rasm.datablocks.objects.geometry import shaped
from rasm.datablocks.objects.selection import active_object, descendants
from rasm.datablocks.objects.state import ObjectState, StackEntry
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.images import read_image
from rasm.lighting_design.references.presets import REFERENCES
from rasm.lighting_design.references.setups import ReferenceLighting
from rasm.lighting_design.rigs.layouts import Matched
from rasm.lighting_design.rigs.placement import Background, PlacedCard, PlacedLight, PlacedRig, Rig
from rasm.lights.groups import light_group
from rasm.lights.linking import linked, RECEIVERS
from rasm.lights.photometry import emitted, ies_reconciled
from rasm.lights.rig_placement import rig_frame, RigSetup
from rasm.lights.worlds.backdrops import BackdropSource
from rasm.lights.worlds.environment import reverted, swapped
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.analysis.lighting import Lighting, LightingReading
from rasm.rasters.color.processors import WorkingSpace
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

LIGHT_TYPE: Final = Descriptor(root=bpy.types.Light, prop=bpy.types.Light.bl_rna.properties["type"])
RIG_EMPTY: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig", persistence=Persistence.USED)
RIG_LIGHTS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_light", persistence=Persistence.USED)
LIGHT_DATA: Final[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="rig", persistence=Persistence.USED, single=False)
RIG_CARDS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_card", persistence=Persistence.USED)
CARD_MESH: Final[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="rig_card", persistence=Persistence.USED, single=False)
CARD_MATERIAL: Final[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="rig_card", persistence=Persistence.USED)
RIG_COLLECTION: Final[Ownership[bpy.types.Collection]] = Ownership(kind=bpy.types.Collection, key="rig", persistence=Persistence.USED)
RIG_WORLD: Final[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="rig", persistence=Persistence.USED)
REFERENCE_IMAGE: Final[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="rig_reference", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class RigState(msgspec.Struct, frozen=True, kw_only=True):
    """Rig and reference image stored on the rig's empty."""

    rig: Rig | Matched = Rig()
    recipe: ReferenceLighting = REFERENCES["Softbox"][1]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKUPS]


def rig_target(addon: Addon, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
    """Resolve the object a rig follows, using the selected object for a new rig."""
    return (
        RIG_EMPTY
        .tag(addon.manifest.id, item)
        .map(lambda mark: mark.source.map(partial(typed, bpy.types.Object, f"{item!r}.target")).default_with(lambda: Error(Fault.of(Reason.ABSENT, item, member="target"))))
        .default_value(Ok(item))
    )


def active_rig(view_layer: bpy.types.ViewLayer, addon: Addon) -> Outcome[bpy.types.Object]:
    """Find the active rig or the one serving the current object."""
    return active_object(view_layer).map(
        lambda item: RIG_EMPTY.tag(addon.manifest.id, item).map(lambda _: item).or_else_with(lambda: RIG_EMPTY.find(addon.manifest.id, source=Some(item))).default_value(item)
    )


def rig_state(addon: Addon, holder: bpy.types.Object) -> Outcome[tuple[RecordProperty[RigState], RigState]]:
    """Read the rig's settings or initialize its defaults."""
    store = RecordProperty.of(addon.manifest.id, "rig_state", msgspec.msgpack.Decoder(RigState))
    return store.read(holder).map(lambda found: (store, found.default_with(RigState)))


def stated_rig(state: RigState, reference: bpy.types.Image | None) -> Outcome[Rig]:
    """Returns the lamps a rig states, or those a matched rig reads from its reference image."""
    match state.rig:
        case Rig() as stated:
            return Ok(stated)
        case Matched() as matched:
            measured = option.of_optional(reference).map(lambda image: measure_lighting(image, PyOpenColorIO.GetCurrentConfig())).default_value(Ok(NOTHING))
            return measured.bind(lambda reading: reading.to_result_with(lambda: Fault.of(Reason.ABSENT, "Matched rig", member="reference image"))).bind(matched.arranged)


def measure_lighting(image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures the light in a picture, from which a matched rig takes its lamps, `NOTHING` where the picture holds none."""
    return read_image(image, config, working=working).bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace))


# --- [PLACEMENT]


def place_rig(target: bpy.types.Object, existing: Option[bpy.types.Object], context: bpy.types.Context, addon: Addon) -> Outcome[tuple[bpy.types.Object, ...]]:
    """Place a new rig or update an existing one, undoing object and world changes on failure."""
    source, name = existing.default_value(target), f"{target.name} Rig"

    def placing(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, attached: Attached[RigSetup], held: tuple[RecordProperty[RigState], RigState], /) -> Outcome[tuple[bpy.types.Object, ...]]:
        store, state = held
        setup = attached.struct(source)
        members = (target, *descendants(target, layer))

        def copied(rig: bpy.types.Object) -> Outcome[bpy.types.Object]:
            return Snapshot.capture(setup).bind(lambda values: values.apply(attached.struct(rig)).outcome).bind(lambda _: store.write(rig, state)).map(lambda _: rig)

        def built(frame: tuple[Matrix, float], placed: PlacedRig, /) -> Outcome[tuple[bpy.types.Object, ...]]:
            pose, radius = frame
            rig_state = ObjectState(
                values=Some(Snapshot.of(bpy.types.Object, {("empty_display_type",): "SPHERE", ("empty_display_size",): radius})),
                placement=Some(pose),
                constraints=Some({"Follow": StackEntry(kind="CHILD_OF", values=Some(Snapshot.of(bpy.types.ChildOfConstraint, {("target",): IdName.of(target), ("set_inverse_pending",): True})))}),
            )

            def installed(lights: tuple[tuple[PlacedLight, float], ...], home: bpy.types.Collection) -> Outcome[tuple[bpy.types.Object, ...]]:
                rig = existing.map(Ok).default_with(lambda: RIG_EMPTY.acquire(addon.manifest.id, lambda: spawned(name, None, home), source=Some(target), filled=copied, scope=Some(rollback)))
                return rig.bind(
                    lambda empty: rig_state.apply(empty).bind(lambda _: place_lights(empty, home, target, scene, lights, placed, addon, rollback, receivers=members if setup.linked else None))
                )

            return accumulated(placement.power.map(lambda power: (placement, power)) for placement in placed.lights).bind(
                lambda lights: RIG_COLLECTION.acquire(addon.manifest.id, lambda: created(Some(scene.collection), name), source=Some(target), scope=Some(rollback)).bind(partial(installed, lights))
            )

        def planned(frame: tuple[Matrix, float]) -> Outcome[tuple[bpy.types.Object, ...]]:
            return stated_rig(state, setup.reference).bind(lambda rig: rig.place(frame[1], PyOpenColorIO.GetCurrentConfig())).bind(partial(built, frame))

        return rig_frame(scene, layer, context, target, members, setup).bind(planned)

    with ExitStack() as rollback:
        return commit(combined(context_member(context, bpy.types.Scene), context_member(context, bpy.types.ViewLayer), RIG_SETTINGS.bound(addon), rig_state(addon, source)).bind(placing), rollback)


def place_lights(
    rig: bpy.types.Object,
    home: bpy.types.Collection,
    target: bpy.types.Object,
    scene: bpy.types.Scene,
    lights: tuple[tuple[PlacedLight, float], ...],
    placed: PlacedRig,
    addon: Addon,
    rollback: ExitStack,
    /,
    *,
    receivers: tuple[bpy.types.Object, ...] | None,
) -> Outcome[tuple[bpy.types.Object, ...]]:
    aim = Snapshot.of(bpy.types.TrackToConstraint, {("target",): IdName.of(rig), ("track_axis",): "TRACK_NEGATIVE_Z", ("up_axis",): "UP_Y"})
    parent, origin, scope, namespace = Some(IdReference.of(rig)), Some(rig), Some(rollback), addon.manifest.id
    aimed = Some({"Aim": StackEntry(kind="TRACK_TO", values=Some(aim))})
    stale = tuple(
        block
        for row, count in ((RIG_LIGHTS, len(lights)), (RIG_CARDS, len(placed.cards)))
        for block, mark in row.blocks(namespace)
        if mark.source == origin and mark.slot.default_value(count) >= count
    )

    def light_links(item: bpy.types.Object) -> Outcome[None]:
        if receivers is not None:
            return linked(item, RECEIVERS, receivers, target, addon, replace=True, scope=scope).map(lambda _: None)
        slot = item.light_linking
        return RECEIVERS.write(slot, None).map(lambda prior: prior.map(lambda before: rollback.callback(setattr, slot, RECEIVERS.prop.identifier, before))).map(lambda _: None)

    def installed(slot: int, placement: PlacedLight, power: float) -> Outcome[bpy.types.Object]:
        kind, values = emitted(placement, power)
        name = f"{target.name} {label(placement.light.role.name.lower())}"

        def configured(pair: tuple[bpy.types.Object, bpy.types.Light]) -> Outcome[bpy.types.Object]:
            item, data = pair
            state = ObjectState(
                parent=parent, values=Some(Snapshot.of(bpy.types.Object, {("lightgroup",): light_group(item.name)})), placement=Some(Matrix.Translation(placement.location)), constraints=aimed
            )
            return (
                LIGHT_TYPE
                .write(data, kind)
                .bind(lambda _: state.apply(item))
                .bind(lambda _: assigned(data.type_recast(), values))
                .bind(lambda _: Ok(None) if placement.light.normalize else assigned(data.type_recast(), {("energy",): power / data.area(matrix_world=Matrix.Identity(4))}))
                .bind(lambda _: ies_reconciled(data, placement.light.ies_profile, addon))
                .bind(lambda _: light_links(item))
                .map(lambda _: item)
            )

        return owned_object((RIG_LIGHTS, LIGHT_DATA), name, partial(bpy.data.lights.new, name, kind), home, namespace, of=origin, slot=Some(slot), scope=scope).bind(configured)

    def carded(slot: int, placement: PlacedCard) -> Outcome[bpy.types.Object]:
        name, half = f"{target.name} Card", placement.width / 2.0
        corners = numpy.asarray(numpy.array((half, half / placement.card.aspect, 0.0)) * ((-1, -1, 0), (1, -1, 0), (1, 1, 0), (-1, 1, 0)), dtype=numpy.float32)
        surface = Expr(kind=bpy.types.ShaderNodeBsdfDiffuse, inputs=(("Color", (*placement.card.color, 1.0)),), socket="BSDF")
        output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", surface),), members={"is_active_output": True})

        def made() -> Outcome[bpy.types.Material]:
            return build_id(catch(bpy.data.materials.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), emptied)

        def painted(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
            return (
                combined(lower_expressions(bpy.types.ShaderNodeTree, output), tree_of(material)).bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: material)
            )

        def configured(pair: tuple[bpy.types.Object, bpy.types.Mesh]) -> Outcome[bpy.types.Object]:
            item, mesh = pair
            state = ObjectState(parent=parent, values=Some(Snapshot.of(bpy.types.Object, {("visible_camera",): False})), placement=Some(Matrix.Translation(placement.location)), constraints=aimed)
            return (
                shaped(mesh, corners, ((0, 1, 2, 3),))
                .bind(lambda _: CARD_MATERIAL.acquire(namespace, made, source=Some(item), filled=painted, scope=scope))
                .bind(lambda material: msgspec.structs.replace(state, material_slots=Some((Snapshot.of(bpy.types.MaterialSlot, {("material",): IdName.of(material)}),))).apply(item))
                .map(lambda _: item)
            )

        return owned_object((RIG_CARDS, CARD_MESH), name, partial(bpy.data.meshes.new, name), home, namespace, of=origin, slot=Some(slot), scope=scope).bind(configured)

    def shone(sky: Background) -> Outcome[None]:
        temperature: dict[RnaPath, Value] = {} if sky.temperature is None else {("lighting", "temperature"): sky.temperature}
        values: dict[RnaPath, Value] = {
            ("lighting", "source"): BackdropSource.COLOR.name,
            ("lighting", "color"): sky.color,
            ("lighting", "strength"): sky.strength,
            ("lighting", "use_temperature"): sky.temperature is not None,
            **temperature,
        }
        return swapped(RIG_WORLD, values, scene, addon, scope).map(lambda _: None)

    def backed(items: tuple[bpy.types.Object, ...]) -> Outcome[tuple[bpy.types.Object, ...]]:
        return (
            option
            .of_optional(placed.background)
            .map(shone)
            .default_with(lambda: reverted(RIG_WORLD, scene, addon).map(lambda _: None))
            .bind(lambda _: remove_ids(stale))
            .bind(lambda _: accumulated(row.purge(namespace) for row in (LIGHT_DATA, CARD_MESH, CARD_MATERIAL)))
            .map(lambda _: items)
        )

    lamps = accumulated(installed(slot, placement, power) for slot, (placement, power) in enumerate(lights))
    return combined(lamps, accumulated(starmap(carded, enumerate(placed.cards)))).map(lambda lit, _: lit).bind(backed)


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
            return place_rig(target, Some(empty), context, addon).map(lambda _: NOTHING)

    return rig.resolve().bind(lambda empty: RIG_EMPTY.tag(addon.manifest.id, empty).map(lambda _: rig_target(addon, empty).bind(partial(placed, empty))).default_value(Ok(NOTHING)))


# --- [COMPOSITION] ----------------------------------------------------------------------

RIG_SETTINGS: Final[Attachment[RigSetup]] = Attachment(key="rig", form=RigSetup, owner=bpy.types.Object, update=reconciling(bpy.types.Object, refresh_rig))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIG_SETTINGS", "RigState", "active_rig", "measure_lighting", "place_rig", "refresh_rig", "rig_state", "rig_target", "stated_rig"]
