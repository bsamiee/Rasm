"""World environments, Multiple Scattering sky graphs, swaps, sun-following nodes, and studio worlds."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import cached_property, partial, reduce
from itertools import starmap
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bmesh
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Color, Matrix, Vector
import msgspec
import numpy

from rasm.records.faults import accumulated, Fault, Outcome
from rasm.records.fields import label, Retention
from rasm.rendering.lighting.solar import SunPosition

from ..commands.invocations import Popup
from ..commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ..data.ids.ownership import kept_block, Ownership, retained, Saved
from ..data.ids.references import Handle, IdName
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.definitions import redeclared
from ..data.rna.descriptors import Descriptor, Value, written
from ..data.rna.enums import choices
from ..data.rna.paths import RnaPath, rooted, Struct
from ..data.rna.properties import length_scale, reconciling
from ..data.rna.snapshots import assigned, Snapshot
from ..errors import HostReason
from ..nodes.addressing import owned
from ..nodes.expressions import lowered
from ..nodes.graph import Graph, OUTPUTS
from ..nodes.groups import grouped
from ..nodes.images import Loaded
from ..nodes.interface import item_key
from ..nodes.reconcile import reconciled
from ..nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from ..nodes.trees import emptied, tree_of
from ..settings.attachments import Attached, Attachment
from ..ui.layout.members import Member
from ..ui.layout.rows import OperatorButton, Property
from ..ui.layout.sections import Section
from ..ui.layout.stores import Store
from .objects import owned_object

# --- [TYPES] ----------------------------------------------------------------------------

type WorldUpdate = Callable[[bpy.types.Scene, Identity], Outcome[None]]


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
    TRANSMISSION = "Is Transmission Ray"
    CAMERA = "Is Camera Ray"

    @property
    def source(self) -> Key:
        """Key of the slot's source node."""
        return item_key(self.name.lower(), "source")

    @property
    def mask(self) -> Expr:
        """Selects the path handled by an override."""
        path = Expr(kind=bpy.types.ShaderNodeLightPath, socket=self.value)
        return path * path.at("Is Reflection Ray") if self is RaySlot.GLOSSY else path


# --- [CONSTANTS] ------------------------------------------------------------------------

SKY_TYPE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, ("sky_type",), bpy.types.EnumProperty).prop
SKY_DEFAULT: Final = SKY_TYPE.default
SOLAR_ANGLES: Final = ("sun_elevation", "sun_rotation")
SUN_SIZE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, ("sun_size",), bpy.types.FloatProperty).prop
SKY_FIELDS: Final = MappingProxyType(
    dict.fromkeys(("SINGLE_SCATTERING", "MULTIPLE_SCATTERING"), (*SOLAR_ANGLES, "sun_disc", "sun_size", "sun_intensity", "altitude", "air_density", "aerosol_density", "ozone_density"))
    | {"PREETHAM": ("sun_direction", "turbidity"), "HOSEK_WILKIE": ("sun_direction", "turbidity", "ground_albedo")}
)
SKY: Final = MappingProxyType({
    name: prop
    for name in dict.fromkeys(name for fields in SKY_FIELDS.values() for name in fields)
    if isinstance(prop := bpy.types.ShaderNodeTexSky.bl_rna.properties[name], bpy.types.FloatProperty | bpy.types.BoolProperty)
})
MODES: Final = choices((*SKY_TYPE.enum_items, *((source.name, *source.value) for source in BackdropSource)))

# --- [MODELS] ---------------------------------------------------------------------------


class Sky(bpy.types.PropertyGroup):
    """Atmosphere and sun settings declared from the native Sky Texture."""

    sun_disc: bool
    sun_elevation: float
    sun_rotation: float
    sun_size: float
    __annotations__ = {name: redeclared(prop) for name, prop in SKY.items()}


class Backdrop(bpy.types.PropertyGroup):
    """Ray slot source, strength, and tint, the source's sky, image, color, and gradient members."""

    source: Annotated[str, bpy.props.EnumProperty(name="Source", description="World source of the slot", items=MODES, default=BackdropSource.COLOR.name)]
    strength: Annotated[float, bpy.props.FloatProperty(name="Strength", description="Background strength", min=0.0, soft_max=10.0, default=1.0)]
    tint: Annotated[Color, bpy.props.FloatVectorProperty(name="Tint", description="Color the source multiplies", subtype="COLOR", size=3, default=(1.0, 1.0, 1.0))]
    color: Annotated[Color, bpy.props.FloatVectorProperty(name="Color", description="Scene-linear world color", subtype="COLOR", size=3, default=(0.0508761, 0.0508761, 0.0508761))]
    top: Annotated[Color, bpy.props.FloatVectorProperty(name="Top", description="Gradient color at frame top", subtype="COLOR", size=3, default=(0.2, 0.2, 0.2))]
    bottom: Annotated[Color, bpy.props.FloatVectorProperty(name="Bottom", description="Gradient color at frame bottom", subtype="COLOR", size=3, default=(0.02, 0.02, 0.02))]
    path: Annotated[str, bpy.props.StringProperty(name="Image", description="Image file", subtype="FILE_PATH")]
    image: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Image")]
    use_alpha: Annotated[bool, bpy.props.BoolProperty(name="Use Alpha", description="Show the underlying environment through transparent pixels", default=True)]
    projection: Annotated[str, redeclared(Descriptor.of(bpy.types.ShaderNodeTexEnvironment, ("projection",), bpy.types.EnumProperty).prop)]
    rotation: Annotated[float, bpy.props.FloatProperty(name="Rotation", description="Fixed image rotation", subtype="ANGLE")]
    heading: Annotated[float, bpy.props.FloatProperty(name="Sun Heading", description="Heading of the image sun turned onto scene sun", subtype="ANGLE")]
    use_sun: Annotated[bool, bpy.props.BoolProperty(name="Follow Sun", description="Sky sun and image rotation follow the scene's solar position")]
    sky: Annotated[Sky, bpy.props.PointerProperty(type=Sky, name="Sky")]

    @property
    def sky_model(self) -> Option[str]:
        """Native sky model when the source renders an atmosphere."""
        return Some(self.source).filter(SKY_FIELDS.__contains__)


class Environment(bpy.types.PropertyGroup):
    """World lighting with switched background and reflection overrides."""

    lighting: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Lighting")]
    use_camera: Annotated[bool, bpy.props.BoolProperty(name="Background", description="Show another source to the camera")]
    camera: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Background")]
    use_glossy: Annotated[bool, bpy.props.BoolProperty(name="Reflection", description="Show another source in glossy reflections")]
    glossy: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Reflection")]
    use_transmission: Annotated[bool, bpy.props.BoolProperty(name="Transmission", description="Show another source through transmissive materials")]
    transmission: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Transmission")]


class CloudLayer(bpy.types.PropertyGroup):
    """Bounded cloud layer with dimensions in meters and extinction per meter."""

    center: Annotated[Vector, bpy.props.FloatVectorProperty(name="Center (m)", size=3, default=(0.0, 0.0, 1500.0))]
    extent: Annotated[Vector, bpy.props.FloatVectorProperty(name="Extent (m)", size=3, min=0.01, default=(16000.0, 16000.0, 800.0))]
    coverage: Annotated[float, bpy.props.FloatProperty(name="Coverage", subtype="FACTOR", min=0.0, max=1.0, default=0.6)]
    mass_size: Annotated[float, bpy.props.FloatProperty(name="Mass Scale (m)", min=0.01, default=1200.0)]
    detail_size: Annotated[float, bpy.props.FloatProperty(name="Erosion Scale (m)", min=0.01, default=170.0)]
    erosion: Annotated[float, bpy.props.FloatProperty(name="Erosion", subtype="FACTOR", min=0.0, max=1.0, default=0.24)]
    rise: Annotated[float, bpy.props.FloatProperty(name="Base Transition", subtype="FACTOR", min=0.0, max=1.0, default=0.17)]
    fall: Annotated[float, bpy.props.FloatProperty(name="Top Transition", subtype="FACTOR", min=0.0, max=1.0, default=0.46)]
    extinction: Annotated[float, bpy.props.FloatProperty(name="Extinction (1/m)", min=0.0, soft_max=0.1, default=0.015, precision=4)]
    diameter: Annotated[float, bpy.props.FloatProperty(name="Droplet Diameter (μm)", min=0.0, max=50.0, default=20.0)]
    albedo: Annotated[Color, bpy.props.FloatVectorProperty(name="Scattering Albedo", subtype="COLOR", size=3, min=0.0, max=1.0, default=(0.999, 0.999, 0.999))]


class WorldEnvironment(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Environment attachment, owned worlds, operators, and section."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    synchronize: Option[WorldUpdate] = NOTHING

    @staticmethod
    def refreshed(world: Handle[bpy.types.World], identity: Identity, *, synchronize: Option[WorldUpdate] = NOTHING) -> Outcome[Option[str]]:
        """Reconciles world tree to its stored environment, naming no undo step."""

        def configured(held: bpy.types.World) -> Outcome[tuple[None, ...]]:
            return (
                tree_of(held)
                .bind(lambda tree: WorldEnvironment.attachment.read(identity, tree).bind(partial(_configured_world, held, tree, identity)))
                .bind(lambda _: accumulated(update(scene, identity) for update in synchronize.to_list() for scene in bpy.data.scenes if held in effective_worlds(scene)))
            )

        return world.resolve().bind(configured).map(lambda _: NOTHING)

    attachment: ClassVar[Attachment[Environment]] = Attachment(key="environment", form=Environment, owner=bpy.types.NodeTree, changed=Some(partial(reconciling, bpy.types.World, refreshed)))
    ownership: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="environment", saved=Saved.USED)
    cloud_object: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="cloud_layer", saved=Saved.USED, single=False)
    cloud_mesh: ClassVar[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key=cloud_object.key, saved=Saved.USED, single=False)
    cloud_material: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key=cloud_object.key, saved=Saved.USED, single=False)

    @cached_property
    def binding(self) -> Attachment[Environment]:
        """Environment attachment with its scene change callback."""
        return self.synchronize.map(
            lambda _: Attachment(
                key=self.attachment.key,
                form=self.attachment.form,
                owner=self.attachment.owner,
                changed=Some(partial(reconciling, bpy.types.World, partial(self.refreshed, synchronize=self.synchronize))),
            )
        ).default_value(self.attachment)

    @cached_property
    def commands(self) -> tuple[Operator[Empty], Operator[Empty]]:
        """World commands with the same scene change callback."""
        return _world_commands(self.synchronize)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns attachment, ownership, and operators."""
        return self.binding, self.ownership, self.cloud_object, self.cloud_mesh, self.cloud_material, cloud_density.group, cloud_place, *self.commands

    def section(self) -> Section:
        """Returns environment, world settings, and place and restore buttons."""
        return Section(
            key="environment",
            rows=tuple(Property(target=Member(root=bpy.types.Context, path=("scene", "world", member))) for member in ("sun_threshold", "use_sun_shadow", "lightgroup")),
            header=(*(OperatorButton(target=target) for target in self.commands), OperatorButton(target=cloud_place, keywords={"text": "Add Cloud Layer"})),
            store=Some(
                Store(
                    attachment=self.binding,
                    host=Some(Member(root=bpy.types.Context, path=("scene", "world", "node_tree"))),
                    retention=self.retention,
                    fields={slot.name.lower(): _backdrop_section for slot in RaySlot},
                )
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GRAPHS]


def active_slots(environment: Environment) -> tuple[tuple[RaySlot, Backdrop], ...]:
    """Returns lighting and enabled overrides in shading order."""
    slots = (
        (RaySlot.LIGHTING, True, environment.lighting),
        (RaySlot.GLOSSY, environment.use_glossy, environment.glossy),
        (RaySlot.TRANSMISSION, environment.use_transmission, environment.transmission),
        (RaySlot.CAMERA, environment.use_camera, environment.camera),
    )
    return tuple((slot, backdrop) for slot, shown, backdrop in slots if shown)


def angular_sky(model: str, /) -> bool:
    """Returns whether this native model uses solar angles and supports a disc."""
    return "sun_disc" in SKY_FIELDS.get(model, ())


def effective_worlds(scene: bpy.types.Scene, /) -> tuple[bpy.types.World, ...]:
    """Returns distinct Worlds used by the scene's view layers."""
    return tuple(dict.fromkeys(world for layer in scene.view_layers if (world := layer.world_override or scene.world) is not None))


def following_atmosphere(world: bpy.types.World, identity: Identity, /) -> Outcome[Option[Sky]]:
    """Returns a World's atmospheric lighting settings when its primary source follows the Sun."""

    def follows(light: Backdrop) -> bool:
        return light.use_sun and angular_sky(light.source)

    return _authored_environment(world.node_tree, identity).map(lambda environment: environment.map(lambda held: held.lighting).filter(follows).map(lambda light: light.sky))


def _authored_environment(tree: bpy.types.NodeTree | None, identity: Identity, /) -> Outcome[Option[Environment]]:
    attachment = WorldEnvironment.attachment
    return (
        attachment.bound(identity).map(lambda attached: option.of_optional(tree).filter(attached.stored).map(attached.struct))
        if identity.identifier(attachment.key) in attachment.owner.bl_rna.properties
        else Ok(NOTHING)
    )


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

    def image(kind: type[bpy.types.Node], key: Key, backdrop: Backdrop, inputs: tuple[tuple[str, Term], ...], members: Mapping[str | RnaPath, Value]) -> Expr:
        held = option.of_optional(backdrop.image).map(IdName.of)
        path = option.of_optional(backdrop.path or None).filter(lambda _: held.is_none())
        image_member: dict[str | RnaPath, Value] = {"image": held.to_optional()} if path.is_none() else {}
        return Expr(
            kind=kind,
            inputs=inputs,
            members={**members, **image_member},
            content=path.map(lambda chosen: Loaded(path=Path(bpy.path.abspath(chosen)))),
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
                return image(bpy.types.ShaderNodeTexEnvironment, key, backdrop, (), {"projection": backdrop.projection, **rotated})
            case BackdropSource.GRADIENT:
                return mixed(window["Y"], (*backdrop.bottom[:], 1.0), (*backdrop.top[:], 1.0)).keyed(key)
            case BackdropSource.IMAGE:
                return image(bpy.types.ShaderNodeTexImage, key, backdrop, (("Vector", window),), {})
            case None:
                model, sky = backdrop.sky_model.default_value(SKY_DEFAULT), backdrop.sky
                fields = SKY_FIELDS[model]
                scattering = {field: Descriptor(root=Sky, prop=SKY[field]).read(sky) for field in fields}
                legacy = (
                    {"sun_direction": tuple(map(float, SunPosition.toward(numpy.asarray(-sky.sun_rotation), numpy.asarray(sky.sun_elevation))))}
                    if "sun_direction" in fields and not sky.is_property_set("sun_direction")
                    else {}
                )
                members: dict[str | RnaPath, Value] = {"sky_type": model, ("texture_mapping", "rotation"): (0.0, 0.0, 0.0), **scattering, **legacy}
                return Expr(kind=bpy.types.ShaderNodeTexSky, members=members, socket="Color", socket_type=bpy.types.NodeSocketColor, key=Some(key))

    def background(source: Term, backdrop: Backdrop) -> Expr:
        tinted = mixed(1.0, source, (*backdrop.tint[:], 1.0), blend="MULTIPLY")
        return Expr.of(bpy.types.ShaderNodeBackground, tinted, backdrop.strength, socket_type=bpy.types.NodeSocketShader)

    def override(slot: RaySlot, backdrop: Backdrop) -> tuple[Term, Term]:
        source = sourced(slot.source, backdrop)
        mask = slot.mask * source.at("Alpha", bpy.types.NodeSocketFloat) if backdrop.use_alpha and isinstance(source, Expr) and source.kind is bpy.types.ShaderNodeTexImage else slot.mask
        return mask, background(source, backdrop)

    (first, lighting), *overrides = active_slots(environment)
    return shaders(background(sourced(first.source, lighting), lighting), starmap(override, overrides))


def _configured_world(world: bpy.types.World, tree: bpy.types.ShaderNodeTree, identity: Identity, environment: Environment, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
    primary = environment.lighting
    diameter = Some(primary.sky.sun_size).filter(lambda _: angular_sky(primary.source) and primary.sky.sun_disc)

    with ExitStack() as rollback:
        return retained(
            world_graph(environment)
            .bind(lambda graph: reconciled(graph, tree, identity, scope=Some(rollback)))
            .bind(
                lambda changed: (
                    diameter
                    .map(lambda angle: written(world, ("sun_angle",), angle))
                    .default_value(Ok(NOTHING))
                    .map(lambda before: before.map(lambda value: rollback.callback(written, world, ("sun_angle",), value)).is_some() | changed)
                )
            ),
            rollback,
            scope,
        )


def _backdrop_section(member: Member, /) -> Section:
    field = str(member.path[0])
    return Section(key=item_key("environment", field), title=Some("Reflection" if field == RaySlot.GLOSSY.name.lower() else label(field)), holder=Some(member), rows=(_draw_backdrop,))


def _draw_backdrop(layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context, /) -> None:
    if not isinstance(holder, Backdrop):
        return
    seq.iter(lambda member: layout.prop(holder, member))(("source", "strength", "tint"))
    match BackdropSource.__members__.get(holder.source):
        case BackdropSource.COLOR:
            layout.prop(holder, "color")
        case BackdropSource.GRADIENT:
            seq.iter(lambda member: layout.prop(holder, member))(("bottom", "top"))
        case BackdropSource.HDRI | BackdropSource.IMAGE as source:
            layout.template_ID(holder, "image", open="image.open")
            if holder.image is None:
                layout.template_filepath(holder, "path")
            fields = ("projection", "use_sun", "heading" if holder.use_sun else "rotation") if source is BackdropSource.HDRI else ("use_alpha",)
            seq.iter(lambda member: layout.prop(holder, member))(fields)
        case None:
            layout.prop(holder, "use_sun")
            pose = frozenset((*SOLAR_ANGLES, "sun_direction"))
            disc = frozenset(name for name, reachable in (("sun_size", holder.use_sun), ("sun_intensity", False)) if not holder.sky.sun_disc and not reachable)
            hidden = disc | (pose if holder.use_sun else frozenset())
            fields = SKY_FIELDS[holder.sky_model.default_value(SKY_DEFAULT)]
            seq.iter(lambda member: layout.prop(holder.sky, member))(member for member in fields if member not in hidden)


# --- [CLOUDS]


@grouped(kind=bpy.types.ShaderNodeTree)
def cloud_density(
    position: Annotated[Expr, bpy.types.NodeSocketVector],
    extent: Annotated[Expr, bpy.types.NodeSocketVector],
    coverage: Scalar,
    mass_size: Scalar,
    detail_size: Scalar,
    erosion: Scalar,
    rise: Scalar,
    fall: Scalar,
    weather: Scalar = 1.0,
    offset: Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    wind_shear: Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
) -> Expr:
    """Returns a cloud water fraction in layer coordinates, with independent weather, elevation, mass, and erosion fields."""
    height = math("MULTIPLY", position["Z"] / extent["Z"] + 0.5, 1.0, clamp=True)

    def ramp(edge: Scalar, value: Expr) -> Expr:
        return Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Value", value), ("From Max", math("MAXIMUM", edge, float(numpy.finfo(numpy.float32).eps)))),
            members={"interpolation_type": "SMOOTHSTEP"},
            socket="Result",
        )

    profile = ramp(rise, height) * ramp(fall, 1.0 - height)
    edge = math("MINIMUM", *(extent[axis] * 0.5 - abs(position[axis]) for axis in ("X", "Y")))
    moving = position + offset + height * wind_shear

    def texture(kind: type[bpy.types.Node], scale: Scalar, socket: str) -> Expr:
        return Expr(kind=kind, inputs=(("Vector", moving), ("Scale", math("DIVIDE", 1.0, scale))), socket=socket)

    mass = texture(bpy.types.ShaderNodeTexNoise, mass_size, "Fac")
    detail = texture(bpy.types.ShaderNodeTexVoronoi, detail_size, "Distance")
    threshold = 1.0 - math("MULTIPLY", weather, coverage, clamp=True)
    density = math("MAXIMUM", mass - threshold - detail * erosion * (1.0 - profile), 0.0)
    return density * profile * ramp(mass_size, edge)


def placed_cloud(scene: bpy.types.Scene, cloud: CloudLayer, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Object]:
    """Places an independent native cloud volume that scatters and shadows under scene lighting."""
    name = f"{scene.name} Cloud Layer"
    meters_per_unit = length_scale(scene.unit_settings)
    position = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector) * meters_per_unit
    density = cloud_density(position, xyz(*cloud.extent[:]), cloud.coverage, cloud.mass_size, cloud.detail_size, cloud.erosion, cloud.rise, cloud.fall)
    extinction = density * (cloud.extinction * meters_per_unit)
    albedo = cloud.albedo[:]
    volume = Expr(
        kind=bpy.types.ShaderNodeVolumeCoefficients,
        inputs=(
            ("Absorption Coefficients", vector("SCALE", tuple(1.0 - value for value in albedo), extinction)),
            ("Scatter Coefficients", vector("SCALE", albedo, extinction)),
            ("Diameter", cloud.diameter),
        ),
        members={"phase": "MIE"},
        socket="Volume",
        socket_type=bpy.types.NodeSocketShader,
    )
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Volume", volume),), members={"is_active_output": True}, key=Some(OUTPUTS))

    def prepared(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
        return lowered(bpy.types.ShaderNodeTree, output).bind(lambda graph: tree_of(material).bind(lambda tree: reconciled(graph, tree, identity, scope=Some(rollback)))).map(lambda _: material)

    def meshed(mesh: bpy.types.Mesh) -> Outcome[bpy.types.Mesh]:
        with ExitStack() as native:
            bounds = bmesh.new()
            native.callback(bounds.free)
            extent = tuple(component / meters_per_unit for component in cloud.extent)
            bmesh.ops.create_cube(bounds, size=1.0, matrix=Matrix.Diagonal((*extent, 1.0)))
            bounds.to_mesh(mesh)
        return (
            catch(bpy.data.materials.new, exception=RuntimeError)(name)
            .map_error(partial(Fault.of, HostReason.REFUSED, name))
            .bind(lambda material: WorldEnvironment.cloud_material.owned(identity, material, of=Some(scene), filled=prepared, scope=Some(rollback)))
            .map(mesh.materials.append)
            .map(lambda _: mesh)
        )

    with ExitStack() as rollback:
        return retained(
            owned_object(
                (WorldEnvironment.cloud_object, WorldEnvironment.cloud_mesh), name, partial(bpy.data.meshes.new, name), scene.collection, identity, of=Some(scene), scope=Some(rollback), seeded=meshed
            ).bind(lambda pair: written(pair[0], ("location",), tuple(component / meters_per_unit for component in cloud.center)).map(lambda _: pair[0])),
            rollback,
            scope,
        )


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
            def configured(tree: bpy.types.ShaderNodeTree) -> Outcome[bool]:
                environment = attached.struct(tree)
                requested = Snapshot.of(Environment, values)
                return (
                    Snapshot
                    .capture(environment, Some(requested.selection(environment)), inactive=True)
                    .map(lambda before: rollback.callback(before.apply, environment))
                    .bind(lambda _: assigned(environment, values))
                    .bind(lambda _: _configured_world(world, tree, identity, environment, scope=Some(rollback)))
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

    return _authored_environment(tree, identity).map(lambda environment: environment.map(found).default_value(()))


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(CloudLayer, invoke=Some(Popup[CloudLayer].dialog()))
def cloud_place(call: Call[CloudLayer]) -> Outcome[Done]:
    """Adds an editable atmospheric cloud volume to the scene."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: placed_cloud(scene, call.properties, call.identity)).map(lambda _: Done())


def _world_commands(synchronize: Option[WorldUpdate], /) -> tuple[Operator[Empty], Operator[Empty]]:
    def refreshed(scene: bpy.types.Scene, identity: Identity) -> Outcome[None]:
        return synchronize.map(lambda update: update(scene, identity)).default_value(Ok(None))

    @Operator.of(Empty)
    def environment_place(call: Call[Empty]) -> Outcome[Done]:
        """Shows the owned environment world on the scene."""

        def placed(scene: bpy.types.Scene) -> Outcome[Done]:
            with ExitStack() as rollback:
                return retained(swapped(WorldEnvironment.ownership, {}, scene, call.identity, Some(rollback)).bind(lambda _: refreshed(scene, call.identity)).map(lambda _: Done()), rollback)

        return rooted(bpy.types.Scene, call.context).bind(placed)

    @Operator.of(Empty)
    def environment_restore(call: Call[Empty]) -> Outcome[Answer]:
        """Shows the world the owned environment replaced."""
        return (
            rooted(bpy.types.Scene, call.context)
            .bind(
                lambda scene: reverted(WorldEnvironment.ownership, scene, call.identity).bind(
                    lambda changed: changed.map(lambda _: refreshed(scene, call.identity)).default_value(Ok(None)).map(lambda _: changed)
                )
            )
            .map(lambda change: change.map(lambda _: Done()).default_value(Unchanged(reason="Scene shows no owned environment")))
        )

    return environment_place, environment_restore


environment_place, environment_restore = _world_commands(NOTHING)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "SKY_DEFAULT",
    "Backdrop",
    "BackdropSource",
    "CloudLayer",
    "Environment",
    "Sky",
    "WorldEnvironment",
    "cloud_density",
    "cloud_place",
    "environment_place",
    "environment_restore",
    "placed_cloud",
    "reverted",
    "shaders",
    "swapped",
]
