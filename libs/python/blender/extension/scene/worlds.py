"""World environments, Blender 5.4 Multiple Scattering sky graphs, swaps, sun-following nodes, and studio worlds."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial, reduce
from pathlib import Path
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Color
import msgspec
import numpy

from rasm.records.faults import Fault, Outcome
from rasm.records.fields import label, Retention
from rasm.rendering.lighting.solar import SunPosition

from ..commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ..data.ids.ownership import kept_block, Ownership, retained, Saved
from ..data.ids.references import Handle
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.definitions import redeclared
from ..data.rna.descriptors import Descriptor, Value, written
from ..data.rna.enums import choices
from ..data.rna.paths import RnaPath, rooted
from ..data.rna.properties import reconciling
from ..data.rna.snapshots import assigned, Snapshot
from ..errors import HostReason
from ..nodes.addressing import owned
from ..nodes.expressions import lowered
from ..nodes.graph import Graph
from ..nodes.images import Loaded
from ..nodes.interface import item_key
from ..nodes.reconcile import reconciled
from ..nodes.terms import Expr, mixed, Term
from ..nodes.trees import emptied, tree_of
from ..settings.attachments import Attached, Attachment
from ..ui.layout.members import Member
from ..ui.layout.rows import OperatorButton, Property
from ..ui.layout.sections import Section
from ..ui.layout.stores import Store

# --- [TYPES] ----------------------------------------------------------------------------


class BackdropSource(Enum):
    """World source of a ray slot beside the Sky Texture types, valued by its label and description."""

    HDRI = ("HDRI", "Environment image with projection and rotation")
    COLOR = ("Color", "Scene-linear world color")
    GRADIENT = ("Gradient", "Vertical camera frame gradient, the background slot alone")
    IMAGE = ("Image", "Image filling camera frame, the background slot alone")


class RaySlot(Enum):
    """Environment slot, valued by the Light Path output selecting its rays."""

    LIGHTING = ""
    GLOSSY = "Is Glossy Ray"
    CAMERA = "Is Camera Ray"

    @property
    def source(self) -> Key:
        """Key of the slot's source node."""
        return item_key(self.name.lower(), "source")


# --- [CONSTANTS] ------------------------------------------------------------------------

SKY_TYPE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, ("sky_type",), bpy.types.EnumProperty).prop
SKY_DEFAULT: Final = SKY_TYPE.default
SKY: Final = tuple(
    prop
    for prop in bpy.types.ShaderNodeTexSky.bl_rna.properties
    if prop.identifier not in bpy.types.ShaderNode.bl_rna.properties and isinstance(prop, bpy.types.FloatProperty | bpy.types.BoolProperty) and not prop.is_array
)
FOLLOWED: Final = frozenset(("sun_elevation", "sun_rotation"))
MODES: Final = choices((*SKY_TYPE.enum_items, *((source.name, *source.value) for source in BackdropSource)))

# --- [MODELS] ---------------------------------------------------------------------------


class Sky(bpy.types.PropertyGroup):
    """Scalar members of Blender 5.4 `ShaderNodeTexSky`, including `aerosol_density` and `ground_albedo`, each declared from the node's RNA property."""

    __annotations__ = {prop.identifier: redeclared(prop) for prop in SKY}


class Backdrop(bpy.types.PropertyGroup):
    """Ray slot source, strength, and tint, the source's sky, image, color, and gradient members."""

    source: Annotated[str, bpy.props.EnumProperty(name="Source", description="World source of the slot", items=MODES, default=BackdropSource.COLOR.name)]
    strength: Annotated[float, bpy.props.FloatProperty(name="Strength", description="Background strength", min=0.0, soft_max=10.0, default=1.0)]
    tint: Annotated[Color, bpy.props.FloatVectorProperty(name="Tint", description="Color the source multiplies", subtype="COLOR", size=3, default=(1.0, 1.0, 1.0))]
    color: Annotated[Color, bpy.props.FloatVectorProperty(name="Color", description="Scene-linear world color", subtype="COLOR", size=3, default=(0.0508761, 0.0508761, 0.0508761))]
    top: Annotated[Color, bpy.props.FloatVectorProperty(name="Top", description="Gradient color at frame top", subtype="COLOR", size=3, default=(0.2, 0.2, 0.2))]
    bottom: Annotated[Color, bpy.props.FloatVectorProperty(name="Bottom", description="Gradient color at frame bottom", subtype="COLOR", size=3, default=(0.02, 0.02, 0.02))]
    path: Annotated[str, bpy.props.StringProperty(name="Image", description="Image file", subtype="FILE_PATH")]
    projection: Annotated[str, redeclared(Descriptor.of(bpy.types.ShaderNodeTexEnvironment, ("projection",), bpy.types.EnumProperty).prop)]
    rotation: Annotated[float, bpy.props.FloatProperty(name="Rotation", description="Fixed image rotation", subtype="ANGLE")]
    heading: Annotated[float, bpy.props.FloatProperty(name="Sun Heading", description="Heading of the image sun turned onto scene sun", subtype="ANGLE")]
    use_sun: Annotated[bool, bpy.props.BoolProperty(name="Follow Sun", description="Sky sun and image rotation follow the scene sun light")]
    sky: Annotated[Sky, bpy.props.PointerProperty(type=Sky, name="Sky")]


class Environment(bpy.types.PropertyGroup):
    """World lighting with switched background and reflection overrides."""

    lighting: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Lighting")]
    use_camera: Annotated[bool, bpy.props.BoolProperty(name="Background", description="Show another source to the camera")]
    camera: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Background")]
    use_glossy: Annotated[bool, bpy.props.BoolProperty(name="Reflection", description="Show another source in glossy reflections")]
    glossy: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Reflection")]


class WorldEnvironment(msgspec.Struct, frozen=True, kw_only=True):
    """Environment attachment, owned worlds, operators, and section."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @staticmethod
    def refreshed(world: Handle[bpy.types.World], identity: Identity) -> Outcome[Option[str]]:
        """Reconciles world tree to its stored environment, naming no undo step."""
        return (
            world
            .resolve()
            .bind(tree_of)
            .bind(lambda tree: WorldEnvironment.attachment.read(identity, tree).bind(world_graph).bind(lambda graph: reconciled(graph, tree, identity)))
            .map(lambda _: NOTHING)
        )

    attachment: ClassVar[Attachment[Environment]] = Attachment(key="environment", form=Environment, owner=bpy.types.NodeTree, changed=Some(partial(reconciling, bpy.types.World, refreshed)))
    ownership: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="environment", saved=Saved.USED)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns attachment, ownership, and operators."""
        return self.attachment, self.ownership, environment_place, environment_restore

    def section(self) -> Section:
        """Returns environment, world settings, and place and restore buttons."""
        return Section(
            key="environment",
            rows=tuple(Property(target=Member(root=bpy.types.Context, path=("scene", "world", member))) for member in ("sun_threshold", "lightgroup")),
            header=(OperatorButton(target=environment_place), OperatorButton(target=environment_restore)),
            store=Some(Store(attachment=self.attachment, host=Some(Member(root=bpy.types.Context, path=("scene", "world", "node_tree"))), retention=self.retention)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GRAPHS]


def active_slots(environment: Environment) -> tuple[tuple[RaySlot, Backdrop], ...]:
    """Returns lighting, then switched-on glossy and camera slots."""
    slots = ((RaySlot.LIGHTING, True, environment.lighting), (RaySlot.GLOSSY, environment.use_glossy, environment.glossy), (RaySlot.CAMERA, environment.use_camera, environment.camera))
    return tuple((slot, backdrop) for slot, shown, backdrop in slots if shown)


def shaders(lighting: Term, overrides: Iterable[tuple[Term, Term]] = ()) -> Outcome[Graph]:
    """Builds an active world output from a lighting shader and ordered ray-specific shader overrides."""

    def joined_ray(shader: Term, override: tuple[Term, Term]) -> Expr:
        mask, alternate = override
        return Expr.of(bpy.types.ShaderNodeMixShader, mask, shader, alternate, socket_type=bpy.types.NodeSocketShader)

    surface = reduce(joined_ray, overrides, lighting)
    return lowered(bpy.types.ShaderNodeTree, Expr.of(bpy.types.ShaderNodeOutputWorld, surface, members={"is_active_output": True}))


def world_graph(environment: Environment) -> Outcome[Graph]:
    """Builds world graph from switched-on ray slots, each source node under its slot key."""
    window = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Window", socket_type=bpy.types.NodeSocketVector)

    def image(kind: type[bpy.types.Node], key: Key, path: str, inputs: tuple[tuple[str, Term], ...], members: Mapping[str | RnaPath, Value]) -> Expr:
        values: dict[str | RnaPath, Value] = {**members, **({} if path else {"image": None})}
        return Expr(
            kind=kind,
            inputs=inputs,
            members=values,
            content=option.of_optional(path or None).map(lambda chosen: Loaded(path=Path(chosen))),
            socket="Color",
            socket_type=bpy.types.NodeSocketColor,
            key=Some(key),
        )

    def sourced(key: Key, backdrop: Backdrop) -> Term:
        match BackdropSource.__members__.get(backdrop.source):
            case BackdropSource.COLOR:
                return (*backdrop.color[:], 1.0)
            case BackdropSource.HDRI:
                rotated: dict[str | RnaPath, Value] = dict[str | RnaPath, Value]() if backdrop.use_sun else {("texture_mapping", "rotation"): (0.0, 0.0, backdrop.rotation)}
                return image(bpy.types.ShaderNodeTexEnvironment, key, backdrop.path, (), {"projection": backdrop.projection, **rotated})
            case BackdropSource.GRADIENT:
                return mixed(window["Y"], (*backdrop.bottom[:], 1.0), (*backdrop.top[:], 1.0)).keyed(key)
            case BackdropSource.IMAGE:
                return image(bpy.types.ShaderNodeTexImage, key, backdrop.path, (("Vector", window),), {})
            case None:
                still = not backdrop.use_sun
                sky = backdrop.sky
                scattering = {prop.identifier: Descriptor(root=Sky, prop=prop).read(sky) for prop in SKY if still or prop.identifier not in FOLLOWED}
                sun: dict[str, Value] = (
                    {
                        "sun_direction": tuple(
                            map(float, SunPosition.toward(numpy.asarray(scattering["sun_rotation"], dtype=numpy.float64), numpy.asarray(scattering["sun_elevation"], dtype=numpy.float64)))
                        )
                    }
                    if still
                    else {"sun_disc": False}
                )
                members: dict[str | RnaPath, Value] = {"sky_type": backdrop.source or SKY_DEFAULT, ("texture_mapping", "rotation"): (0.0, 0.0, 0.0), **scattering, **sun}
                return Expr(kind=bpy.types.ShaderNodeTexSky, members=members, socket="Color", socket_type=bpy.types.NodeSocketColor, key=Some(key))

    def background(source: Key, backdrop: Backdrop) -> Expr:
        tinted = mixed(1.0, sourced(source, backdrop), (*backdrop.tint[:], 1.0), blend="MULTIPLY")
        return Expr.of(bpy.types.ShaderNodeBackground, tinted, backdrop.strength, socket_type=bpy.types.NodeSocketShader)

    (first, lighting), *overrides = active_slots(environment)
    return shaders(background(first.source, lighting), ((Expr(kind=bpy.types.ShaderNodeLightPath, socket=slot.value), background(slot.source, backdrop)) for slot, backdrop in overrides))


# --- [HOLDERS]


def swapped(row: Ownership[bpy.types.World], values: Mapping[RnaPath, Value], scene: bpy.types.Scene, identity: Identity, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.World]:
    """Writes environment members by path to an owned world and shows it on scene.

    Shown owned world serves first, then the earliest owned world, then a new one, each marking the world it replaces, which scope unwind shows again.

    Returns:
        Shown world, or the faults of binding, writing, and reconciling it.
    """
    predecessor = option.of_optional(scene.world)

    def built() -> Outcome[bpy.types.World]:
        name = f"{scene.name} {label(row.key)}"
        return kept_block(catch(bpy.data.worlds.new, exception=RuntimeError)(name).map_error(partial(Fault.of, HostReason.REFUSED, name)), emptied)

    with ExitStack() as rollback:

        def displayed(attached: Attached[Environment], world: bpy.types.World) -> Outcome[bpy.types.World]:
            def configured(tree: bpy.types.NodeTree) -> Outcome[bool]:
                environment = attached.struct(tree)
                requested = Snapshot.of(Environment, values)
                return (
                    Snapshot
                    .capture(environment, Some(requested.selection(environment)), inactive=True)
                    .map(lambda before: rollback.callback(before.apply, environment))
                    .bind(lambda _: assigned(environment, values))
                    .bind(lambda _: world_graph(environment))
                    .bind(lambda graph: reconciled(graph, tree, identity, scope=Some(rollback)))
                )

            return (
                tree_of(world)
                .bind(configured)
                .bind(lambda _: written(scene, ("world",), world))
                .map(lambda _: rollback.callback(written, scene, ("world",), predecessor.to_optional()))
                .map(lambda _: world)
            )

        def acquired(attached: Attached[Environment]) -> Outcome[bpy.types.World]:
            return (
                predecessor
                .filter(lambda world: row.marked(identity, world).is_some())
                .map(Ok)
                .default_with(lambda: row.made(identity, built, of=predecessor, scope=Some(rollback)))
                .bind(partial(displayed, attached))
            )

        return retained(WorldEnvironment.attachment.bound(identity).bind(acquired), rollback, scope)


def reverted(row: Ownership[bpy.types.World], scene: bpy.types.Scene, identity: Identity) -> Outcome[Option[int]]:
    """Restores replaced world, returning count of removed unused owned worlds, `Nothing` without shown owned world."""
    return (
        option
        .of_optional(scene.world)
        .bind(lambda world: row.marked(identity, world))
        .map(lambda mark: written(scene, ("world",), mark.of.to_optional()).bind(lambda _: row.removed(identity)).map(Some))
        .default_value(Ok(NOTHING))
    )


# --- [SUN]


def followers(tree: bpy.types.NodeTree, identity: Identity) -> Outcome[tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...]]:
    """Returns owned sun-following sky and environment nodes with the heading of the image sun, none without stored environment."""

    def followed(backdrop: Backdrop, source: bpy.types.Node) -> tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...]:
        match source:
            case bpy.types.ShaderNodeTexSky() as sky if (backdrop.source or SKY_DEFAULT) == sky.sky_type:
                return ((sky, 0.0),)
            case bpy.types.ShaderNodeTexEnvironment() as picture if backdrop.source == BackdropSource.HDRI.name:
                return ((picture, backdrop.heading),)
            case _:
                return ()

    def found(environment: Environment) -> tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...]:
        marked = owned(tree, identity)
        return tuple(
            follower for slot, backdrop in active_slots(environment) if backdrop.use_sun for source in option.of_optional(marked.get(slot.source)).to_list() for follower in followed(backdrop, source)
        )

    return WorldEnvironment.attachment.bound(identity).map(lambda attached: found(attached.struct(tree)) if attached.stored(tree) else ())


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Empty)
def environment_place(call: Call[Empty]) -> Outcome[Done]:
    """Shows the owned environment world on the scene."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: swapped(WorldEnvironment.ownership, {}, scene, call.identity)).map(lambda _: Done())


@Operator.of(Empty)
def environment_restore(call: Call[Empty]) -> Outcome[Answer]:
    """Shows the world the owned environment replaced."""
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: reverted(WorldEnvironment.ownership, scene, call.identity))
        .map(lambda change: change.map(lambda _: Done()).default_value(Unchanged(reason="Scene shows no owned environment")))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SKY_DEFAULT", "Backdrop", "BackdropSource", "Environment", "Sky", "WorldEnvironment", "environment_place", "environment_restore", "followers", "reverted", "shaders", "swapped"]
