"""A rig standing in a scene: its lamps, cards and sky, which each later call changes where they stand."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from enum import auto
from functools import partial
from itertools import starmap
import math
from typing import Final, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import axis_conversion
from expression import Error, Ok, option
from mathutils import Matrix, Quaternion, Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.screens.areas import AreaQuery, EditorArea
from rasm.datablocks.collections import create_collection
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.geometry import bound_corners
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence, property_identifier
from rasm.datablocks.ids.scopes import descendants
from rasm.datablocks.objects import acquire_object, create_object, ObjectState
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.rna.writes import StackEntry, write
from rasm.image_data.images import read_image
from rasm.lighting_design.rigs.emitters import Card
from rasm.lighting_design.rigs.placement import Matched, PlacedLight, PlacedRig, Rig
from rasm.lights.emitters import light_group, write_light, write_panel
from rasm.lights.environment import sky_surface, world_output
from rasm.lights.linking import link_light, LINK_SETS, Linked, RECEIVERS, unlink_light
from rasm.nodes.expressions.values import Expr
from rasm.nodes.trees.editing import emptied
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.analysis.lighting import Lighting
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import WorkingSpace
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, present, Reason
from rasm.records.fields import Positive
from rasm.records.names import label
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

UPRIGHT: Final = Matrix.Rotation(math.pi / 2.0, 4, "X").freeze()

RIG_EMPTY: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig", persistence=Persistence.USED)
RIG_COLLECTION: Final[Ownership[bpy.types.Collection]] = Ownership(kind=bpy.types.Collection, key="rig", persistence=Persistence.USED)
RIG_WORLD: Final[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="rig", persistence=Persistence.USED)
RIG_LIGHTS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_light", persistence=Persistence.USED)
_RIG_TARGETS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_target", persistence=Persistence.USED)
LIGHT_DATA: Final[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="rig", persistence=Persistence.USED, single=False)
RIG_CARDS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_card", persistence=Persistence.USED)
CARD_MESH: Final[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="rig_card", persistence=Persistence.USED, single=False)
CARD_MATERIAL: Final[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="rig_card", persistence=Persistence.USED)
RIG_OWNERSHIPS: Final = (RIG_EMPTY, RIG_LIGHTS, _RIG_TARGETS, LIGHT_DATA, RIG_CARDS, CARD_MESH, CARD_MATERIAL, RIG_COLLECTION, RIG_WORLD, LINK_SETS[RECEIVERS])

# --- [TYPES] ----------------------------------------------------------------------------


class RigFocus(DescribedEnum):
    """Middle of a rig."""

    BOUNDS = auto(), "Midpoint of the evaluated bounds of what the rig lights"
    ORIGIN = auto(), "Origin of the target"
    BONE = auto(), "Head of a pose bone of an armature target"
    CURSOR = auto(), "3D cursor"


class RigAxes(DescribedEnum):
    """What the angles of a rig are counted from."""

    CAMERA = auto(), "Scene camera, or the world while there is none"
    VIEW = auto(), "3D view"
    TARGET = auto(), "Target, seen from its -Y"
    WORLD = auto(), "World, seen from -Y"


class StandingRig(msgspec.Struct, frozen=True, kw_only=True):
    """Objects of a rig in a scene. Moving or turning `center` takes its lamps and cards along."""

    placed: PlacedRig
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
    radius: float | None = None,
    pose: Matrix | None = None,
    receivers: Iterable[Linked] | None = None,
    gel: Rgb = (1.0, 1.0, 1.0),
    center: bpy.types.Object | None = None,
    scope: ExitStack | None = None,
) -> Outcome[StandingRig]:
    """Returns a rig standing in a scene, new or the one the namespace already stands there changed, `center` where its target has several.

    It lights and follows a target with its children, or everything that shades and shows in the scene, and `receivers` are the objects its lamps alone reach. All of it shines through the gel.
    `radius` is meters from its middle to the edge of what it lights, and `pose` that middle, its axes the camera's right, up and back, which its sky follows too. What is left out is measured, and a radius alone stands the rig in the world's middle seen from -Y.
    `scope` removes what this call added when it closes.
    """
    owner = scene if target is None else target
    name = f"{owner.name} Rig"

    def measure() -> Outcome[tuple[Matrix, float]]:
        layer = next((held for held in scene.view_layers if target is None or held.objects.get(target.name) == target), scene.view_layers[0])
        members = (target, *descendants(target, layer)) if target is not None else tuple(item for item in layer.objects if item.visible_camera and item.visible_shadow and not item.hide_render)

        def frame(depsgraph: bpy.types.Depsgraph) -> Outcome[tuple[Matrix, float]]:
            if pose is None:
                return rig_frame(depsgraph, members, target=target, upright=rig.outdoors)
            return object_bounds(depsgraph, members).bind(lambda bounds: rig_radius(bounds, pose.to_translation())).map(lambda held: (pose, held))

        return evaluated_depsgraph(layer).bind(frame)

    def place(at: Matrix, meters: float) -> Outcome[StandingRig]:
        homes = RIG_COLLECTION.acquire(namespace, lambda: create_collection(name, parent=scene.collection), source=owner, scope=rollback)
        placed = combined(rig.place(meters, PyOpenColorIO.GetCurrentConfig(), gel=gel), homes)
        return placed.bind(lambda parts, home: place_center(home, at, meters).bind(partial(place_parts, parts, home, at))).bind(lambda standing: purge_rigs(namespace).map(lambda _: standing))

    def place_center(home: bpy.types.Collection, at: Matrix, meters: float) -> Outcome[bpy.types.Object]:
        state = ObjectState(
            values={"empty_display_type": "SPHERE", "empty_display_size": meters},
            placement=at,
            constraints={} if target is None else {"Follow": StackEntry(kind="CHILD_OF", values={"target": target, "set_inverse_pending": True})},
        )
        held: Outcome[bpy.types.Object] = Ok(center) if center is not None else RIG_EMPTY.acquire(namespace, lambda: create_object(name, None, home), source=owner, scope=rollback)
        return held.bind(lambda item: state.apply(item).map(lambda _: item))

    def place_parts(placed: PlacedRig, home: bpy.types.Collection, at: Matrix, middle: bpy.types.Object) -> Outcome[StandingRig]:
        reached = None if receivers is None else tuple(receivers)

        def stood[D: bpy.types.ID](
            rows: tuple[Ownership[bpy.types.Object], Ownership[D]],
            slot: int,
            part: str,
            new: Callable[[str], D],
            location: tuple[float, float, float],
            fill: Callable[[bpy.types.Object, D], Outcome[None]],
            focus: bpy.types.Object,
        ) -> Outcome[bpy.types.Object]:
            """Stands an object that tracks its target wherever either moves."""
            aim: StackEntry[rna_enums.ConstraintTypeItems] = StackEntry(kind="TRACK_TO", values={"target": focus, "track_axis": "TRACK_NEGATIVE_Z", "up_axis": "UP_Y"})
            state, name = ObjectState(values={"parent": middle}, placement=Matrix.Translation(location), constraints={"Aim": aim}), f"{middle.name} {part}"
            pair = acquire_object(rows, name, partial(new, name), home, namespace, source=middle, slot=slot, scope=rollback)
            return pair.bind(lambda held: combined(fill(*held), state.apply(held[0])).map(lambda *_: held[0]))

        def place_light(slot: int, held: PlacedLight) -> Outcome[bpy.types.Object]:
            def fill(item: bpy.types.Object, light: bpy.types.Light) -> Outcome[None]:
                linked = (
                    unlink_light(item, RECEIVERS, middle, namespace, scope=rollback)
                    if reached is None
                    else link_light(item, RECEIVERS, reached, middle, namespace, replace=True, scope=rollback).map(lambda _: None)
                )
                return combined(write_light(light, held, namespace, scope=rollback), write(item, {"lightgroup": light_group(item.name)}), linked).map(lambda *_: None)

            def stand(focus: bpy.types.Object) -> Outcome[bpy.types.Object]:
                return stood((RIG_LIGHTS, LIGHT_DATA), slot, label(held.light.role), lambda name: bpy.data.lights.new(name, "POINT"), held.location, fill, focus)

            if held.light.target is None:
                return stand(middle)
            state = ObjectState(values={"parent": middle}, placement=Matrix.Translation(held.light.target))
            focus = _RIG_TARGETS.acquire(namespace, lambda: create_object(f"{middle.name} Target", None, home), source=middle, slot=slot, scope=rollback)
            return focus.bind(lambda item: state.apply(item).bind(lambda _: stand(item)))

        def place_card(slot: int, card: Card) -> Outcome[bpy.types.Object]:
            surface, distance = Expr(kind=bpy.types.ShaderNodeBsdfDiffuse, inputs=(("Color", (*card.color, 1.0)),), socket="BSDF"), card.distance * placed.radius

            def fill(item: bpy.types.Object, _: bpy.types.Mesh) -> Outcome[None]:
                panel = write_panel(item, card.width(distance), card.aspect, surface, CARD_MATERIAL, namespace, scope=rollback)
                return combined(panel, write(item, {"visible_camera": False})).map(lambda *_: None)

            return stood((RIG_CARDS, CARD_MESH), slot, "Card", bpy.data.meshes.new, card.location(distance), fill, middle)

        targets = frozenset(slot for slot, lamp in enumerate(placed.lights) if lamp.light.target is not None)
        kept = {RIG_LIGHTS: frozenset(range(len(placed.lights))), RIG_CARDS: frozenset(range(len(placed.cards))), _RIG_TARGETS: targets}
        stale = tuple(item for row, slots in kept.items() for item, tag in row.blocks(namespace, source=middle) if tag.slot not in slots)
        surface = None if placed.sky is None else sky_surface(placed.sky, placed.strength, at @ UPRIGHT.inverted())
        parts = combined(
            accumulated(starmap(place_light, enumerate(placed.lights))), accumulated(starmap(place_card, enumerate(placed.cards))), place_sky(scene, surface, middle, namespace, scope=rollback)
        )
        return parts.bind(lambda lamps, flags, _: remove_ids(stale).map(lambda _: StandingRig(placed=placed, center=middle, lights=lamps, cards=flags)))

    with ExitStack() as rollback:
        frame: Outcome[tuple[Matrix, float]] = measure() if radius is None else Ok((UPRIGHT if pose is None else pose, radius))
        return commit(frame.bind(lambda held: place(*held)), rollback, scope)


def remove_rig(scene: bpy.types.Scene, /, *, namespace: str, target: bpy.types.Object | None = None, center: bpy.types.Object | None = None) -> Outcome[int]:
    """Takes down the rigs of a target with their skies, those without one when left out, or one by its center. Their collection goes where nothing else is in it. Returns the count of data-blocks removed."""
    centers = tuple(held for held, _ in RIG_EMPTY.blocks(namespace, source=scene if target is None else target)) if center is None else (center,)
    parts = frozenset((*centers, *(item for held in centers for row in (RIG_LIGHTS, RIG_CARDS, _RIG_TARGETS) for item, _ in row.blocks(namespace, source=held))))
    homes = tuple(home for home, _ in RIG_COLLECTION.blocks(namespace) if home.objects and not home.children and parts.issuperset(home.objects))
    taken = accumulated(place_sky(scene, None, held, namespace) for held in centers).bind(lambda _: remove_ids((*parts, *homes)))
    return taken.bind(lambda count: purge_rigs(namespace).map(lambda purged: count + purged))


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
    upright: bool = False,
    view: Quaternion | None = None,
) -> Outcome[tuple[Matrix, float]]:
    """Returns the `pose` and `radius` that `place_rig` takes, measured around the objects a rig lights.

    `focus` is its middle, `bone` the pose bone of a bone focus, `axes` what its angles are counted from, and `view` the rotation of a 3D view for view axes, that of the largest open one when left out. The world stands in for a missing target.
    Camera axes are those of the world in a scene without a camera, as lamps can stand before one does.
    An `upright` rig keeps the world's up and only the heading of its axes, as a sun stands over level ground however a camera tilts or rolls.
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
                held = option.of_optional(evaluated).bind(lambda item: option.of_optional(item.pose)).bind(lambda armature: option.of_optional(armature.bones.get(bone)))
                return present(target or scene, bone or "pose bone", held).map(lambda found: world @ found.head)

    def facing(at: EditorArea) -> Outcome[Matrix]:
        match at.area.spaces.active:
            case bpy.types.SpaceView3D(region_3d=bpy.types.RegionView3D(view_rotation=rotation)):
                return Ok(rotation.to_matrix())
            case space:
                return Error(Fault.of(Reason.OUTSIDE, f"{at.area!r}.spaces.active.region_3d", type(space).__name__, member=bpy.types.SpaceView3D))

    def orientation() -> Outcome[Matrix]:
        match axes:
            case RigAxes.CAMERA if scene.camera is not None:
                return Ok(scene.camera.evaluated_get(depsgraph).matrix_world.to_quaternion().to_matrix())
            case RigAxes.VIEW:
                shown = AreaQuery(space=bpy.types.SpaceView3D)
                return Ok(view.to_matrix()) if view is not None else shown.largest(where=lambda at: at.window.view_layer == depsgraph.view_layer).bind(facing)
            case RigAxes.TARGET | RigAxes.WORLD | RigAxes.CAMERA:
                return Ok((world.to_quaternion().to_matrix() if axes is RigAxes.TARGET else Matrix.Identity(3)) @ axis_conversion(to_forward="-Z", to_up="Y").transposed())

    def leveled(turned: Matrix) -> Matrix:
        columns = turned.transposed()
        right, back = columns[0], columns[2]
        heading = math.atan2(back.x, -back.y) if math.hypot(back.x, back.y) > 0.01 else math.atan2(right.y, right.x)
        return Matrix.Rotation(heading, 3, "Z") @ UPRIGHT.to_3x3() if upright else turned

    def frame(bounds: NDArray[numpy.float64]) -> Outcome[tuple[Matrix, float]]:
        return combined(middle(bounds), orientation().map(leveled)).bind(
            lambda center, turned: rig_radius(bounds, center).map(lambda radius: (Matrix.LocRotScale(center[:], turned, None).freeze(), radius))
        )

    return object_bounds(depsgraph, members).bind(frame)


def object_bounds(depsgraph: bpy.types.Depsgraph, members: Iterable[bpy.types.Object], /) -> Outcome[NDArray[numpy.float64]]:
    """Returns the least and the most corner of some objects in the world, with a fault where none has an extent."""
    corners = bound_corners(members, depsgraph)
    return Ok(numpy.stack((corners.min(axis=0), corners.max(axis=0)))) if corners.size else Error(Fault.of(Reason.ABSENT, depsgraph.scene, member="object with an extent to light"))


def rig_radius(bounds: NDArray[numpy.float64], center: Vector, /) -> Outcome[float]:
    """Returns the meters from a point to the farthest corner of some bounds."""
    return converted_value(Positive, f"bounds {bounds.tolist()}", float(numpy.linalg.norm(numpy.abs(bounds - center[:]).max(axis=0))))


# --- [SKIES]


def place_sky(scene: bpy.types.Scene, surface: Expr | None, center: bpy.types.Object, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Shows the shader of a rig's sky over the scene's world and the skies of other rigs, or takes that sky away again when there is none to show."""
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

    def raised(shader: Expr, world: bpy.types.World) -> Outcome[None]:
        filled = reconcile_tree(world_output(shader), world, namespace, scope=scope).map(lambda _: None)
        return filled if shown == world else filled.bind(lambda _: uncover(world)).bind(lambda _: cover(world, shown)).bind(lambda _: show(world))

    match surface, held:
        case Expr(), _:
            return RIG_WORLD.acquire(namespace, lambda: bpy_call(name, bpy.data.worlds.new, name).bind(emptied), source=center, scope=scope).bind(partial(raised, surface))
        case None, bpy.types.World():
            return show(covered(held)) if shown == held else uncover(held)
        case _:
            return Ok(None)


# --- [PICTURES]


def match_rig(matched: Matched, reference: bpy.types.Image, /, *, working: WorkingSpace | str | None = None) -> Outcome[Rig]:
    """Returns the lamps and sky a matched rig takes from a picture, with a fault where the picture holds no light to read."""
    config = PyOpenColorIO.GetCurrentConfig()
    reading = read_image(reference, config, working=working).bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace))
    return reading.bind(lambda held: present(reference, "light to match", held)).bind(matched.arrange)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RigAxes", "RigFocus", "StandingRig", "match_rig", "place_rig", "remove_rig", "rig_frame"]
