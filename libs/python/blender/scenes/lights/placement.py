"""A rig standing in a scene: its lamps, cards and even sky, which each later call changes where they stand."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import auto
from functools import partial
import math
from typing import Final

import bpy
from bpy_extras.io_utils import axis_conversion
from expression import Error, Ok, option
from expression.extra.result import catch
from mathutils import Matrix, Quaternion, Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.screens.areas import AreaQuery, EditorArea
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.evaluation.arrays import frame_delta
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.blocks import build_id, remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence, property_identifier
from rasm.datablocks.ids.scopes import descendants
from rasm.datablocks.objects.collections import create_collection
from rasm.datablocks.objects.creation import acquire_object, create_object
from rasm.datablocks.objects.geometry import bound_corners, write_mesh
from rasm.datablocks.objects.state import ObjectState, StackEntry
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import read_image
from rasm.lighting_design.rigs.placement import Background, PlacedCard, PlacedLight, PlacedRig, Rig
from rasm.lighting_design.rigs.presets import Matched
from rasm.lights.emitters import light_group
from rasm.lights.linking import link_light, LINK_SETS, Linked, RECEIVERS, unlink_light
from rasm.lights.photometry import write_light
from rasm.lights.surfaces import show_surface
from rasm.nodes.expressions.values import Expr, Input, mix
from rasm.nodes.groups.graphs import Graph
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.analysis.lighting import Lighting
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import WorkingSpace
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Positive
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

UPRIGHT: Final = Matrix.Rotation(math.pi / 2.0, 4, "X").freeze()

RIG_EMPTY: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig", persistence=Persistence.USED)
RIG_COLLECTION: Final[Ownership[bpy.types.Collection]] = Ownership(kind=bpy.types.Collection, key="rig", persistence=Persistence.USED)
RIG_WORLD: Final[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="rig", persistence=Persistence.USED)
RIG_LIGHTS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_light", persistence=Persistence.USED)
LIGHT_DATA: Final[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="rig", persistence=Persistence.USED, single=False)
RIG_CARDS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_card", persistence=Persistence.USED)
CARD_MESH: Final[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="rig_card", persistence=Persistence.USED, single=False)
CARD_MATERIAL: Final[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="rig_card", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class RigFocus(DescribedEnum):
    """Middle of a rig."""

    BOUNDS = auto(), "Midpoint of the evaluated bounds of what the rig lights"
    ORIGIN = auto(), "Origin of the target"
    BONE = auto(), "Head of a pose bone of an armature target"
    CURSOR = auto(), "3D cursor"


class RigAxes(DescribedEnum):
    """What the angles of a rig are counted from."""

    CAMERA = auto(), "Scene camera"
    VIEW = auto(), "3D view"
    TARGET = auto(), "Target, seen from its -Y"
    WORLD = auto(), "World, seen from -Y"


class StandingRig(msgspec.Struct, frozen=True, kw_only=True):
    """Objects of a rig in a scene. Moving or turning `center` takes its lamps and cards along."""

    center: bpy.types.Object
    lights: tuple[bpy.types.Object, ...]
    cards: tuple[bpy.types.Object, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RIGS]


def place_rig(
    scene: bpy.types.Scene,
    rig: Rig,
    /,
    *,
    namespace: str,
    target: bpy.types.Object | None = None,
    reach: float | None = None,
    pose: Matrix | None = None,
    receivers: Iterable[Linked] | None = None,
    gel: Rgb = (1.0, 1.0, 1.0),
    center: bpy.types.Object | None = None,
    scope: ExitStack | None = None,
) -> Outcome[StandingRig]:
    """Stands a rig in a scene, or changes the one the namespace already stands there.

    Args:
        scene: Scene the lamps, the cards and the sky go in.
        rig: Lamps, cards and sky by angle, in lux and stops.
        namespace: Name the rig's data-blocks are stored under.
        target: Object the rig lights and follows, with its children. Everything that shades and shows in the scene when left out.
        reach: Meters from the middle of the rig to the edge of what it lights, measured when left out.
        pose: Middle of the rig, its axes the camera's right, up and back. Left out, it is measured with the reach, and stands in the world's middle seen from -Y where the reach is stated.
        receivers: Objects the lamps alone reach. They reach everything when left out.
        gel: Color every lamp and the sky shine through.
        center: Rig to change where its target has several.
        scope: Removes what this call added when it closes.

    Returns:
        Objects of the rig, the lamps in the order the rig states them.
    """
    owner = scene if target is None else target
    name = f"{owner.name} Rig"

    def measure() -> Outcome[tuple[Matrix, float]]:
        layer = next((held for held in scene.view_layers if target is None or held.objects.get(target.name) == target), scene.view_layers[0])
        members = (target, *descendants(target, layer)) if target is not None else tuple(item for item in layer.objects if item.visible_camera and item.visible_shadow and not item.hide_render)

        def frame(depsgraph: bpy.types.Depsgraph) -> Outcome[tuple[Matrix, float]]:
            if pose is None:
                return rig_frame(depsgraph, members, target=target, axes=RigAxes.WORLD if scene.camera is None else RigAxes.CAMERA)
            return object_bounds(depsgraph, members).bind(lambda bounds: rig_reach(bounds, pose.to_translation())).map(lambda held: (pose, held))

        return evaluated_depsgraph(layer).bind(frame)

    def place(at: Matrix, meters: float) -> Outcome[StandingRig]:
        return (
            combined(rig.place(meters, PyOpenColorIO.GetCurrentConfig()), RIG_COLLECTION.acquire(namespace, lambda: create_collection(name, parent=scene.collection), source=owner, scope=rollback))
            .bind(lambda placed, home: place_center(home, at, meters).bind(partial(place_parts, placed.filtered(gel), home)))
            .bind(lambda standing: purge_rigs(namespace).map(lambda _: standing))
        )

    def place_center(home: bpy.types.Collection, at: Matrix, meters: float) -> Outcome[bpy.types.Object]:
        state = ObjectState(
            values={"empty_display_type": "SPHERE", "empty_display_size": meters},
            placement=at,
            constraints={} if target is None else {"Follow": StackEntry(kind="CHILD_OF", values={"target": target, "set_inverse_pending": True})},
        )
        held: Outcome[bpy.types.Object] = Ok(center) if center is not None else RIG_EMPTY.acquire(namespace, lambda: create_object(name, None, home), source=owner, scope=rollback)
        return held.bind(lambda item: state.apply(item).map(lambda _: item))

    def place_parts(placed: PlacedRig, home: bpy.types.Collection, middle: bpy.types.Object) -> Outcome[StandingRig]:
        reached = None if receivers is None else tuple(receivers)
        lights = accumulated(place_light(middle, home, slot, light, namespace, receivers=reached, scope=rollback) for slot, light in enumerate(placed.lights))
        cards = accumulated(place_card(middle, home, slot, card, namespace, scope=rollback) for slot, card in enumerate(placed.cards))
        stale = tuple(
            item
            for row, count in ((RIG_LIGHTS, len(placed.lights)), (RIG_CARDS, len(placed.cards)))
            for item, tag in row.blocks(namespace, source=middle)
            if (count if tag.slot is None else tag.slot) >= count
        )
        return combined(lights, cards, place_sky(scene, placed.background, middle, namespace, scope=rollback)).bind(
            lambda lamps, flags, _: remove_ids(stale).map(lambda _: StandingRig(center=middle, lights=lamps, cards=flags))
        )

    with ExitStack() as rollback:
        frame: Outcome[tuple[Matrix, float]] = measure() if reach is None else Ok((UPRIGHT if pose is None else pose, reach))
        return commit(frame.bind(lambda held: place(*held)), rollback, scope)


def remove_rig(scene: bpy.types.Scene, /, *, namespace: str, target: bpy.types.Object | None = None, center: bpy.types.Object | None = None) -> Outcome[int]:
    """Takes down rigs with their skies, and their collection where nothing else is in it.

    Args:
        scene: Scene the rigs stand in.
        namespace: Name the rigs' data-blocks are stored under.
        target: Object whose rigs go. Those placed without a target go when left out.
        center: One rig to take down in place of all.

    Returns:
        Count of data-blocks removed.
    """
    centers = tuple(held for held, _ in RIG_EMPTY.blocks(namespace, source=scene if target is None else target)) if center is None else (center,)
    parts = frozenset((*centers, *(item for held in centers for row in (RIG_LIGHTS, RIG_CARDS) for item, _ in row.blocks(namespace, source=held))))
    homes = tuple(home for home, _ in RIG_COLLECTION.blocks(namespace) if home.objects and not home.children and parts.issuperset(home.objects))
    return (
        accumulated(place_sky(scene, None, held, namespace) for held in centers)
        .bind(lambda _: remove_ids((*parts, *homes)))
        .bind(lambda count: purge_rigs(namespace).map(lambda purged: count + purged))
    )


def purge_rigs(namespace: str, /) -> Outcome[int]:
    """Removes the lamp data, meshes, materials, worlds and link collections no rig uses any more, and returns their count."""
    return accumulated(row.remove(namespace, unused=True) for row in (LIGHT_DATA, CARD_MESH, CARD_MATERIAL, RIG_WORLD, LINK_SETS[RECEIVERS])).map(sum)


# --- [FRAMES]


def rig_frame(
    depsgraph: bpy.types.Depsgraph,
    members: Iterable[bpy.types.Object],
    /,
    *,
    target: bpy.types.Object | None = None,
    focus: RigFocus = RigFocus.BOUNDS,
    bone: str = "",
    axes: RigAxes = RigAxes.CAMERA,
    view: Quaternion | None = None,
) -> Outcome[tuple[Matrix, float]]:
    """Measures where a rig stands around some objects.

    Args:
        depsgraph: Evaluated state of the scene.
        members: Objects the rig lights.
        target: Object whose origin, bones and axes count. The world stands in for a missing one.
        focus: Middle of the rig.
        bone: Name of the pose bone a bone focus takes.
        axes: What the rig's angles are counted from.
        view: Rotation of a 3D view for view axes, that of the largest open one when left out.

    Returns:
        The `pose` and `reach` that `place_rig` takes.
    """
    scene, evaluated = depsgraph.scene, None if target is None else target.evaluated_get(depsgraph)
    if scene is None:
        return Error(Fault.of(Reason.ABSENT, depsgraph, member="scene"))
    world = Matrix.Identity(4) if evaluated is None else evaluated.matrix_world.copy()

    def middle(bounds: NDArray[numpy.float64]) -> Outcome[Vector]:
        match focus:
            case RigFocus.BOUNDS:
                return Ok(Vector(bounds.mean(axis=0).tolist()))
            case RigFocus.ORIGIN:
                return Ok(world.to_translation())
            case RigFocus.CURSOR:
                return Ok(scene.cursor.location.copy())
            case RigFocus.BONE:
                return (
                    option
                    .of_optional(evaluated)
                    .bind(lambda item: option.of_optional(item.pose))
                    .bind(lambda armature: option.of_optional(armature.bones.get(bone)))
                    .map(lambda held: world @ held.head)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, target or scene, member=bone or "pose bone"))
                )

    def facing(at: EditorArea) -> Outcome[Matrix]:
        match at.area.spaces.active:
            case bpy.types.SpaceView3D(region_3d=bpy.types.RegionView3D(view_rotation=rotation)):
                return Ok(rotation.to_matrix())
            case space:
                return Error(Fault.of(Reason.OUTSIDE, f"{at.area!r}.spaces.active.region_3d", type(space).__name__, member=bpy.types.SpaceView3D))

    def orientation() -> Outcome[Matrix]:
        match axes:
            case RigAxes.CAMERA:
                return (
                    option
                    .of_optional(scene.camera)
                    .map(lambda camera: camera.evaluated_get(depsgraph).matrix_world.to_quaternion().to_matrix())
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member="camera"))
                )
            case RigAxes.VIEW:
                shown = AreaQuery(space=bpy.types.SpaceView3D)
                return Ok(view.to_matrix()) if view is not None else shown.largest(where=lambda at: at.window.view_layer == depsgraph.view_layer).bind(facing)
            case RigAxes.TARGET | RigAxes.WORLD:
                return frame_delta(axis_conversion(to_forward="-Z", to_up="Y"), world.to_quaternion().to_matrix() if axes is RigAxes.TARGET else Matrix.Identity(3))

    def frame(bounds: NDArray[numpy.float64]) -> Outcome[tuple[Matrix, float]]:
        return combined(middle(bounds), orientation()).bind(lambda center, turned: rig_reach(bounds, center).map(lambda reach: (Matrix.LocRotScale(center[:], turned, None).freeze(), reach)))

    return object_bounds(depsgraph, members).bind(frame)


def object_bounds(depsgraph: bpy.types.Depsgraph, members: Iterable[bpy.types.Object], /) -> Outcome[NDArray[numpy.float64]]:
    """Returns the least and the most corner of some objects in the world, with a fault where none has an extent."""
    corners = bound_corners(members, depsgraph)
    return Ok(numpy.stack((corners.min(axis=0), corners.max(axis=0)))) if corners.size else Error(Fault.of(Reason.ABSENT, depsgraph.scene, member="object with an extent to light"))


def rig_reach(bounds: NDArray[numpy.float64], center: Vector, /) -> Outcome[float]:
    """Returns the meters from a point to the farthest corner of some bounds."""
    return converted_value(Positive, f"bounds {bounds.tolist()}", float(numpy.linalg.norm(numpy.abs(bounds - center[:]).max(axis=0))))


# --- [PARTS]


def aim_at(center: bpy.types.Object, location: tuple[float, float, float], values: Mapping[str, Value], /) -> ObjectState:
    """Returns the state of an object at meters from a rig's middle that keeps facing it wherever either moves."""
    aim = {"target": center, "track_axis": "TRACK_NEGATIVE_Z", "up_axis": "UP_Y"}
    return ObjectState(values={**values, "parent": center}, placement=Matrix.Translation(location), constraints={"Aim": StackEntry(kind="TRACK_TO", values=aim)})


def place_light(
    center: bpy.types.Object, home: bpy.types.Collection, slot: int, placement: PlacedLight, namespace: str, /, *, receivers: tuple[Linked, ...] | None = None, scope: ExitStack | None = None
) -> Outcome[bpy.types.Object]:
    """Places one lamp of a rig, or changes the one in its slot, whatever kind either is."""
    name = f"{center.name} {label(placement.light.role.name.lower())}"

    def limit(item: bpy.types.Object) -> Outcome[None]:
        if receivers is None:
            return unlink_light(item, RECEIVERS, center, namespace, scope=scope)
        return link_light(item, RECEIVERS, receivers, center, namespace, replace=True, scope=scope).map(lambda _: None)

    def configure(item: bpy.types.Object, light: bpy.types.Light) -> Outcome[bpy.types.Object]:
        state = aim_at(center, placement.location, {"lightgroup": light_group(item.name)})
        return write_light(light, placement, namespace, scope=scope).bind(lambda _: state.apply(item)).bind(lambda _: limit(item)).map(lambda _: item)

    new_light = partial(bpy.data.lights.new, name, "POINT")
    return acquire_object((RIG_LIGHTS, LIGHT_DATA), name, new_light, home, namespace, source=center, slot=slot, scope=scope).bind(lambda pair: configure(*pair))


def place_card(center: bpy.types.Object, home: bpy.types.Collection, slot: int, placement: PlacedCard, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Object]:
    """Places one flag or bounce of a rig, or changes the one in its slot. It shades and shows in reflections, never to the camera."""
    name, half = f"{center.name} Card", placement.width / 2.0
    corners = numpy.asarray(numpy.array((half, half / placement.card.aspect, 0.0)) * ((-1, -1, 0), (1, -1, 0), (1, 1, 0), (-1, 1, 0)), dtype=numpy.float32)
    surface = Expr(kind=bpy.types.ShaderNodeBsdfDiffuse, inputs=(("Color", (*placement.card.color, 1.0)),), socket="BSDF")

    def configure(item: bpy.types.Object, mesh: bpy.types.Mesh) -> Outcome[bpy.types.Object]:
        state = aim_at(center, placement.location, {"visible_camera": False})
        return write_mesh(mesh, corners, ((0, 1, 2, 3),)).bind(lambda _: show_surface(item, surface, CARD_MATERIAL, namespace, scope=scope)).bind(lambda _: state.apply(item)).map(lambda _: item)

    new_mesh = partial(bpy.data.meshes.new, name)
    return acquire_object((RIG_CARDS, CARD_MESH), name, new_mesh, home, namespace, source=center, slot=slot, scope=scope).bind(lambda pair: configure(*pair))


def place_sky(scene: bpy.types.Scene, sky: Background | None, center: bpy.types.Object, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Shows the even sky of a rig over the scene's world and the skies of other rigs, or takes that sky away again when there is none to show."""
    shown, held, key = scene.world, RIG_WORLD.find(namespace, source=center).to_optional(), property_identifier(namespace, "covered_world")
    name = f"{center.name} Sky"

    def covered(world: bpy.types.World) -> bpy.types.World | None:
        below = world.get(key)
        return below if isinstance(below, bpy.types.World) else None

    def cover(world: bpy.types.World, below: bpy.types.World | None) -> Outcome[None]:
        return bpy_call(world, lambda: world.pop(key, None) if below is None else world.__setitem__(key, below)).map(lambda _: None)

    def show(world: bpy.types.World | None) -> Outcome[None]:
        return write(scene, {"world": world}, scope=scope).map(lambda _: None)

    def uncover(world: bpy.types.World) -> Outcome[None]:
        above = next((other for other, _ in RIG_WORLD.blocks(namespace) if covered(other) == world), None)
        return Ok(None) if above is None else cover(above, covered(world))

    def raise_over(world: bpy.types.World) -> Outcome[None]:
        return Ok(None) if shown == world else uncover(world).bind(lambda _: cover(world, shown)).bind(lambda _: show(world))

    def new_world() -> Outcome[bpy.types.World]:
        return build_id(catch(bpy.data.worlds.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), emptied)

    def fill(background: Background, world: bpy.types.World) -> Outcome[bpy.types.World]:
        tint = (*background.color, 1.0)
        blackbody = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", background.temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor)
        color: Input = tint if background.temperature is None else mix(1.0, blackbody, tint, blend="MULTIPLY")
        surface = Expr.of(bpy.types.ShaderNodeBackground, color, background.strength, socket_type=bpy.types.NodeSocketShader)
        output = Expr(kind=bpy.types.ShaderNodeOutputWorld, inputs=(("Surface", surface),), members={"is_active_output": True})
        return combined(Graph.of(bpy.types.ShaderNodeTree, output), tree_of(world)).bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: world)

    match sky, held:
        case Background(), _:
            return RIG_WORLD.acquire(namespace, new_world, source=center, scope=scope).bind(partial(fill, sky)).bind(raise_over)
        case None, bpy.types.World():
            return show(covered(held)) if shown == held else uncover(held)
        case _:
            return Ok(None)


# --- [PICTURES]


def match_rig(matched: Matched, reference: bpy.types.Image, /, *, working: WorkingSpace | str | None = None) -> Outcome[Rig]:
    """Returns the lamps and sky a matched rig takes from a picture, with a fault where the picture holds no light to read."""
    config = PyOpenColorIO.GetCurrentConfig()
    return (
        read_image(reference, config, working=working)
        .bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace))
        .bind(lambda reading: reading.to_result_with(lambda: Fault.of(Reason.ABSENT, reference, member="light to match")))
        .bind(matched.arrange)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RigAxes", "RigFocus", "StandingRig", "match_rig", "place_rig", "remove_rig", "rig_frame"]
