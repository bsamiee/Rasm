"""A rig standing in a scene: its lamps, cards and even sky, which each later call changes where they stand."""

from contextlib import ExitStack
from functools import partial
import math
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Matrix
import msgspec
import numpy
import PyOpenColorIO

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id, remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName, IdReference
from rasm.datablocks.objects.collections import created
from rasm.datablocks.objects.creation import owned_object, spawned
from rasm.datablocks.objects.geometry import shaped
from rasm.datablocks.objects.state import ObjectState, StackEntry
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import assigned, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.lighting_design.rigs.placement import Background, PlacedCard, PlacedLight, PlacedRig, Rig
from rasm.lights.photometry import emitted
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr, mixed, Term
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.ownership import owned
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

UPRIGHT: Final = Matrix.Rotation(math.pi / 2.0, 4, "X").freeze()

LIGHT_TYPE: Final = Descriptor(root=bpy.types.Light, prop=bpy.types.Light.bl_rna.properties["type"])
RIG_EMPTY: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig", persistence=Persistence.USED)
RIG_COLLECTION: Final[Ownership[bpy.types.Collection]] = Ownership(kind=bpy.types.Collection, key="rig", persistence=Persistence.USED)
RIG_WORLD: Final[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="rig", persistence=Persistence.USED, single=False)
RIG_LIGHTS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_light", persistence=Persistence.USED)
LIGHT_DATA: Final[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="rig", persistence=Persistence.USED, single=False)
RIG_CARDS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_card", persistence=Persistence.USED)
CARD_MESH: Final[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="rig_card", persistence=Persistence.USED, single=False)
CARD_MATERIAL: Final[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="rig_card", persistence=Persistence.USED)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RIGS]


def place_rig(
    scene: bpy.types.Scene, rig: Rig, /, *, namespace: str, reach: float, pose: Matrix = UPRIGHT, target: bpy.types.Object | None = None, gel: Rgb = (1.0, 1.0, 1.0), scope: Option[ExitStack] = NOTHING
) -> Outcome[tuple[bpy.types.Object, ...]]:
    """Stands a rig in a scene, or changes the one the namespace already stands there.

    Args:
        scene: Scene the lamps, the cards and the sky go in.
        rig: Lamps, cards and sky by angle, in lux and stops.
        namespace: Name the rig's data-blocks are stored under.
        reach: Meters from the middle of what the rig lights to its edge.
        pose: Middle of the rig, its axes the camera's right, up and back. The world's middle seen from -Y unless given.
        target: Object the rig follows. Each target in a scene has a rig of its own.
        gel: Color every lamp and the sky shine through.
        scope: Removes what this call added when it closes.

    Returns:
        Lamps in the order the rig states them.
    """
    owner = scene if target is None else target
    name, source = f"{owner.name} Rig", Some(owner)
    state = ObjectState(
        values=Some(Snapshot.of(bpy.types.Object, {("empty_display_type",): "SPHERE", ("empty_display_size",): reach})),
        placement=Some(pose),
        constraints=Some(
            {} if target is None else {"Follow": StackEntry(kind="CHILD_OF", values=Some(Snapshot.of(bpy.types.ChildOfConstraint, {("target",): IdName.of(target), ("set_inverse_pending",): True})))}
        ),
    )

    with ExitStack() as rollback:
        undo = Some(rollback)

        def place_center(home: bpy.types.Collection) -> Outcome[bpy.types.Object]:
            return RIG_EMPTY.acquire(namespace, lambda: spawned(name, None, home), source=source, scope=undo).bind(lambda center: state.apply(center).map(lambda _: center))

        def place_parts(placed: PlacedRig, home: bpy.types.Collection, center: bpy.types.Object) -> Outcome[tuple[bpy.types.Object, ...]]:
            lamps = accumulated(place_light(center, home, slot, light, namespace, scope=undo) for slot, light in enumerate(placed.lights))
            cards = accumulated(place_card(center, home, slot, card, namespace, scope=undo) for slot, card in enumerate(placed.cards))
            stale = tuple(
                item
                for row, count in ((RIG_LIGHTS, len(placed.lights)), (RIG_CARDS, len(placed.cards)))
                for item, tag in row.blocks(namespace, source=center)
                if tag.slot.default_value(count) >= count
            )
            return combined(lamps, cards, place_sky(scene, placed.background, namespace, scope=undo)).bind(
                lambda lights, *_: remove_ids(stale).bind(lambda _: purge_rigs(namespace)).map(lambda _: lights)
            )

        def place(placed: PlacedRig) -> Outcome[tuple[bpy.types.Object, ...]]:
            collection = RIG_COLLECTION.acquire(namespace, lambda: created(Some(scene.collection), name), source=source, scope=undo)
            return collection.bind(lambda home: place_center(home).bind(partial(place_parts, placed, home)))

        return commit(rig.place(reach, PyOpenColorIO.GetCurrentConfig()).map(partial(apply_gel, gel)).bind(place), rollback, scope)


def remove_rig(scene: bpy.types.Scene, /, *, namespace: str, target: bpy.types.Object | None = None) -> Outcome[int]:
    """Takes down the rig of a scene or of a target in it, gives the scene its own world back, and returns the count of data-blocks it removed."""
    owner = scene if target is None else target
    centers = tuple(center for center, _ in RIG_EMPTY.blocks(namespace, source=owner))
    parts = (
        *(item for center in centers for row in (RIG_LIGHTS, RIG_CARDS) for item, _ in row.blocks(namespace, source=center)),
        *centers,
        *(home for home, _ in RIG_COLLECTION.blocks(namespace, source=owner)),
    )
    return place_sky(scene, None, namespace).bind(lambda _: remove_ids(parts)).bind(lambda count: purge_rigs(namespace).map(lambda purged: count + purged))


def purge_rigs(namespace: str, /) -> Outcome[int]:
    """Removes the lamp data, meshes, materials and worlds no rig uses any more, and returns their count."""
    return accumulated(row.purge(namespace) for row in (LIGHT_DATA, CARD_MESH, CARD_MATERIAL, RIG_WORLD)).map(sum)


def apply_gel(gel: Rgb, placed: PlacedRig, /) -> PlacedRig:
    """Returns the rig with a color over every lamp and the sky."""

    def through(color: Rgb) -> Rgb:
        return color[0] * gel[0], color[1] * gel[1], color[2] * gel[2]

    return msgspec.structs.replace(
        placed,
        lights=tuple(msgspec.structs.replace(held, light=msgspec.structs.replace(held.light, color=through(held.light.color))) for held in placed.lights),
        background=option.of_optional(placed.background).map(lambda sky: msgspec.structs.replace(sky, color=through(sky.color))).to_optional(),
    )


# --- [PARTS]


def aim_at(center: bpy.types.Object, location: tuple[float, float, float], values: Snapshot, /) -> ObjectState:
    """Returns the state of an object at meters from a rig's middle that keeps facing it wherever either moves."""
    aim = Snapshot.of(bpy.types.TrackToConstraint, {("target",): IdName.of(center), ("track_axis",): "TRACK_NEGATIVE_Z", ("up_axis",): "UP_Y"})
    return ObjectState(parent=Some(IdReference.of(center)), values=Some(values), placement=Some(Matrix.Translation(location)), constraints=Some({"Aim": StackEntry(kind="TRACK_TO", values=Some(aim))}))


def place_light(center: bpy.types.Object, home: bpy.types.Collection, slot: int, placement: PlacedLight, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Object]:
    """Places one lamp of a rig, or changes the one in its slot, whatever kind either is."""
    light, name = placement.light, f"{center.name} {label(placement.light.role.name.lower())}"

    def install(power: float) -> Outcome[bpy.types.Object]:
        kind, values = emitted(placement, power)

        def configure(item: bpy.types.Object, data: bpy.types.Light) -> Outcome[bpy.types.Object]:
            state = aim_at(center, placement.location, Snapshot.of(bpy.types.Object, {("lightgroup",): item.name.replace(".", "_")}))
            return (
                LIGHT_TYPE
                .write(data, kind)
                .bind(lambda _: state.apply(item))
                .bind(lambda _: assigned(data.type_recast(), values))
                .bind(lambda _: Ok(None) if light.normalize else assigned(data.type_recast(), {("energy",): power / data.area(matrix_world=Matrix.Identity(4))}))
                .bind(lambda _: apply_ies(data, light.ies_profile, namespace, scope=scope))
                .map(lambda _: item)
            )

        new_light = partial(bpy.data.lights.new, name, kind)
        return owned_object((RIG_LIGHTS, LIGHT_DATA), name, new_light, home, namespace, of=Some(center), slot=Some(slot), scope=scope).bind(lambda pair: configure(*pair))

    return placement.power.bind(install)


def apply_ies(light: bpy.types.Light, profile: str | None, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Shapes a lamp's beam by the IES file of a fixture, or gives it back an even beam. A node tree someone else made stays as it is."""
    strength: Term = Expr(kind=bpy.types.ShaderNodeTexIES, inputs=(("Strength", 1.0),), members={"mode": "EXTERNAL", "filepath": profile}, socket="Fac") if profile else 1.0
    emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", (1.0, 1.0, 1.0, 1.0)), ("Strength", strength)), socket="Emission")
    output = Expr(kind=bpy.types.ShaderNodeOutputLight, inputs=(("Surface", emission),), members={"is_active_output": True})

    def shape_beam(tree: bpy.types.ShaderNodeTree) -> Outcome[None]:
        return (
            lower_expressions(bpy.types.ShaderNodeTree, output).bind(lambda graph: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: None)
            if profile or owned(tree, namespace)
            else Ok(None)
        )

    return tree_of(light).bind(shape_beam)


def place_card(center: bpy.types.Object, home: bpy.types.Collection, slot: int, placement: PlacedCard, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Object]:
    """Places one flag or bounce of a rig, or changes the one in its slot. It shades and shows in reflections, never to the camera."""
    name, half = f"{center.name} Card", placement.width / 2.0
    corners = numpy.asarray(numpy.array((half, half / placement.card.aspect, 0.0)) * ((-1, -1, 0), (1, -1, 0), (1, 1, 0), (-1, 1, 0)), dtype=numpy.float32)
    surface = Expr(kind=bpy.types.ShaderNodeBsdfDiffuse, inputs=(("Color", (*placement.card.color, 1.0)),), socket="BSDF")
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", surface),), members={"is_active_output": True})

    def new_material() -> Outcome[bpy.types.Material]:
        return build_id(catch(bpy.data.materials.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), emptied)

    def paint(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
        return combined(lower_expressions(bpy.types.ShaderNodeTree, output), tree_of(material)).bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: material)

    def configure(item: bpy.types.Object, mesh: bpy.types.Mesh) -> Outcome[bpy.types.Object]:
        state = aim_at(center, placement.location, Snapshot.of(bpy.types.Object, {("visible_camera",): False}))
        return (
            shaped(mesh, corners, ((0, 1, 2, 3),))
            .bind(lambda _: CARD_MATERIAL.acquire(namespace, new_material, source=Some(item), filled=paint, scope=scope))
            .bind(lambda material: msgspec.structs.replace(state, material_slots=Some((Snapshot.of(bpy.types.MaterialSlot, {("material",): IdName.of(material)}),))).apply(item))
            .map(lambda _: item)
        )

    new_mesh = partial(bpy.data.meshes.new, name)
    return owned_object((RIG_CARDS, CARD_MESH), name, new_mesh, home, namespace, of=Some(center), slot=Some(slot), scope=scope).bind(lambda pair: configure(*pair))


def place_sky(scene: bpy.types.Scene, sky: Background | None, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Shows an even sky in place of the scene's world, or that world again when there is no sky."""
    shown, name = option.of_optional(scene.world), f"{scene.name} Sky"
    held = shown.filter(lambda world: RIG_WORLD.tag(namespace, world).is_some())

    def new_world() -> Outcome[bpy.types.World]:
        return build_id(catch(bpy.data.worlds.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), emptied)

    def fill(background: Background, world: bpy.types.World) -> Outcome[bpy.types.World]:
        gel = (*background.color, 1.0)
        color: Term = (
            gel
            if background.temperature is None
            else mixed(1.0, Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", background.temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor), gel, blend="MULTIPLY")
        )
        surface = Expr.of(bpy.types.ShaderNodeBackground, color, background.strength, socket_type=bpy.types.NodeSocketShader)
        output = Expr(kind=bpy.types.ShaderNodeOutputWorld, inputs=(("Surface", surface),), members={"is_active_output": True})
        return combined(lower_expressions(bpy.types.ShaderNodeTree, output), tree_of(world)).bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: world)

    def show(world: bpy.types.World | None) -> Outcome[None]:
        return written(scene, ("world",), world).map(lambda _: seq.iter(lambda undo: undo.callback(written, scene, ("world",), shown.to_optional()))(scope.to_list()))

    if sky is None:
        return held.bind(lambda world: RIG_WORLD.tag(namespace, world)).map(lambda tag: show(tag.source.to_optional())).default_value(Ok(None))
    return held.map(Ok).default_with(lambda: RIG_WORLD.acquire(namespace, new_world, source=shown, scope=scope)).bind(partial(fill, sky)).bind(show)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["UPRIGHT", "place_rig", "remove_rig"]
