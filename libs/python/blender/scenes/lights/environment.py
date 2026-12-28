"""What a world shows to light, camera, reflection and transmission rays, the sky of a rig among it, and the nodes that show it."""

from collections.abc import Mapping
from contextlib import ExitStack
from enum import Enum
from functools import reduce
from itertools import starmap
import math
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from mathutils import Color, Matrix
import msgspec
import numpy

from rasm.addons.settings.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.lighting_design.rigs.placement import PlacedSky
from rasm.lighting_design.rigs.skies import ClearSky, OvercastSky, PhotographedSky
from rasm.lighting_design.solar import SunPosition
from rasm.lights.emitters import TEMPERATURE, tinted
from rasm.nodes.expressions import array_api, values
from rasm.nodes.expressions.values import combine_xyz, elementwise, Expr, Input, mix, vector_math, vector_rotate
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.images import image_texture
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.camera.panoramas import Equirectangular
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

HAZELESS: Final = numpy.array((
    (-0.8, 0.907, 0.878, 1.367),
    (2.0, 1.989, 2.675, 3.775),
    (5.0, 2.764, 4.543, 7.095),
    (9.0, 3.431, 6.323, 10.974),
    (14.0, 3.972, 7.725, 14.18),
    (20.0, 4.431, 8.825, 16.596),
    (30.0, 5.006, 10.124, 19.351),
    (45.0, 5.656, 11.547, 22.315),
    (64.0, 6.219, 12.766, 24.832),
    (80.0, 6.467, 13.301, 25.936),
))
"""Light the Sky Texture with multiple scattering puts on a level card over the sea without aerosols, in red, green and blue by the degrees its sun stands above the horizon."""

# --- [TYPES] ----------------------------------------------------------------------------

SOLAR_ANGLES: Final = ("sun_elevation", "sun_rotation")

SKY_FIELDS: Final = MappingProxyType(
    dict.fromkeys(("SINGLE_SCATTERING", "MULTIPLE_SCATTERING"), (*SOLAR_ANGLES, "sun_disc", "sun_size", "sun_intensity", "altitude", "air_density", "aerosol_density", "ozone_density"))
    | {"PREETHAM": ("sun_direction", "turbidity"), "HOSEK_WILKIE": ("sun_direction", "turbidity", "ground_albedo")}
)

SKY: Final = MappingProxyType({
    name: prop
    for name in dict.fromkeys(name for fields in SKY_FIELDS.values() for name in fields)
    if isinstance(prop := bpy.types.ShaderNodeTexSky.bl_rna.properties[name], bpy.types.FloatProperty | bpy.types.BoolProperty)
})


class Sky(bpy.types.PropertyGroup):
    """Atmosphere and sun settings declared from the native Sky Texture."""

    sun_disc: bool
    sun_elevation: float
    sun_rotation: float
    sun_size: float
    __annotations__ = {name: redeclared(prop) for name, prop in SKY.items()}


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
    def source(self) -> Identifier:
        """Key of the slot's source node."""
        return item_key(self.name.lower(), "source")

    @property
    def mask(self) -> Expr:
        """Selects the path handled by an override."""
        path = Expr(kind=bpy.types.ShaderNodeLightPath, socket=self.value)
        return path * path.at("Is Reflection Ray") if self is RaySlot.GLOSSY else path


SKY_TYPE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, "sky_type", bpy.types.EnumProperty).prop
SUN_SIZE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, "sun_size", bpy.types.FloatProperty).prop

MODES: Final = enum_items((*SKY_TYPE.enum_items, *((source.name, *source.value) for source in BackdropSource)))


class Backdrop(bpy.types.PropertyGroup):
    """Ray slot source, strength, and tint, the source's sky, image, color, and gradient members."""

    source: Annotated[str, bpy.props.EnumProperty(name="Source", description="World source of the slot", items=MODES, default=BackdropSource.COLOR.name)]
    strength: Annotated[float, bpy.props.FloatProperty(name="Strength", description="Background strength", min=0.0, soft_max=10.0, default=1.0)]
    tint: Annotated[Color, bpy.props.FloatVectorProperty(name="Tint", description="Color the source multiplies", subtype="COLOR", size=3, default=(1.0, 1.0, 1.0))]
    use_temperature: Annotated[bool, bpy.props.BoolProperty(name="Use Temperature", description="Multiply the source by a blackbody color")]
    temperature: Annotated[float, TEMPERATURE]
    color: Annotated[Color, bpy.props.FloatVectorProperty(name="Color", description="Scene-linear world color", subtype="COLOR", size=3, default=(0.0508761, 0.0508761, 0.0508761))]
    top: Annotated[Color, bpy.props.FloatVectorProperty(name="Top", description="Gradient color at frame top", subtype="COLOR", size=3, default=(0.2, 0.2, 0.2))]
    bottom: Annotated[Color, bpy.props.FloatVectorProperty(name="Bottom", description="Gradient color at frame bottom", subtype="COLOR", size=3, default=(0.02, 0.02, 0.02))]
    path: Annotated[str, bpy.props.StringProperty(name="Image", description="Image file", subtype="FILE_PATH")]
    image: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Image")]
    use_alpha: Annotated[bool, bpy.props.BoolProperty(name="Use Alpha", description="Show the underlying environment through transparent pixels", default=True)]
    projection: Annotated[str, redeclared(Descriptor.of(bpy.types.ShaderNodeTexEnvironment, "projection", bpy.types.EnumProperty).prop)]
    rotation: Annotated[float, bpy.props.FloatProperty(name="Rotation", description="Fixed image rotation", subtype="ANGLE")]
    heading: Annotated[float, bpy.props.FloatProperty(name="Sun Heading", description="Heading of the image sun turned onto scene sun", subtype="ANGLE")]
    use_sun: Annotated[bool, bpy.props.BoolProperty(name="Follow Sun", description="Sky sun and image rotation follow the scene's solar position")]
    sky: Annotated[Sky, bpy.props.PointerProperty(type=Sky, name="Sky")]

    @property
    def sky_model(self) -> str:
        """Native sky model the source renders, Blender's own choice for a source without an atmosphere."""
        return self.source if self.source in SKY_FIELDS else SKY_TYPE.default


class Environment(bpy.types.PropertyGroup):
    """World lighting with switched background and reflection overrides."""

    lighting: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Lighting")]
    use_camera: Annotated[bool, bpy.props.BoolProperty(name="Background", description="Show another source to the camera")]
    camera: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Background")]
    use_glossy: Annotated[bool, bpy.props.BoolProperty(name="Reflection", description="Show another source in glossy reflections")]
    glossy: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Reflection")]
    use_transmission: Annotated[bool, bpy.props.BoolProperty(name="Transmission", description="Show another source through transmissive materials")]
    transmission: Annotated[Backdrop, bpy.props.PointerProperty(type=Backdrop, name="Transmission")]


# --- [OPERATIONS] -----------------------------------------------------------------------


def angular_sky(model: str, /) -> bool:
    """Returns whether this native model uses solar angles and supports a disc."""
    return "sun_disc" in SKY_FIELDS.get(model, ())


def active_slots(environment: Environment) -> tuple[tuple[RaySlot, Backdrop], ...]:
    """Returns lighting and enabled overrides in shading order."""
    slots = (
        (RaySlot.LIGHTING, True, environment.lighting),
        (RaySlot.GLOSSY, environment.use_glossy, environment.glossy),
        (RaySlot.TRANSMISSION, environment.use_transmission, environment.transmission),
        (RaySlot.CAMERA, environment.use_camera, environment.camera),
    )
    return tuple((slot, backdrop) for slot, shown, backdrop in slots if shown)


def write_environment(world: bpy.types.World, environment: Environment, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Brings the nodes of a world to its environment settings, and the sun EEVEE takes from it to the disc of its sky."""
    primary = environment.lighting
    angle: dict[str, Value] = {"sun_angle": primary.sky.sun_size} if angular_sky(primary.source) and primary.sky.sun_disc else {}
    with ExitStack() as rollback:
        shown = reconcile_tree(world_output(_ray_slots(environment)), world, namespace, scope=rollback)
        return commit(shown.bind(lambda _: write(world, angle, scope=rollback)).map(lambda _: None), rollback, scope)


def world_output(surface: Expr, /) -> Expr:
    """Builds the output a world shows a shader through."""
    return Expr(kind=bpy.types.ShaderNodeOutputWorld, inputs=(("Surface", surface),), members={"is_active_output": True})


# --- [SKIES]


def sky_surface(placed: PlacedSky, frame: Matrix, /) -> Expr:
    """Builds the shader that shows the sky of a placed rig, its light at the horizon carried on below.

    A clear sky is the Sky Texture without aerosols, whose one lobe is neither as wide nor as narrow as that of measured haze, with the light of the haze added to it.

    Args:
        placed: Sky with its strength.
        frame: Turn of the rig, its axes the right, away from the camera and up.

    Returns:
        Background that puts the light the rig states on a level card.
    """
    ray = vector_rotate(Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector), tuple(frame.to_euler()), None, inverted=True)
    rise = values.math("MAXIMUM", ray["Z"], 0.002)
    along = vector_math("NORMALIZE", combine_xyz(ray["X"], ray["Y"], rise))

    def shown(light: Input) -> Expr:
        return Expr.of(bpy.types.ShaderNodeBackground, elementwise("MULTIPLY", light, (*placed.sky.color, 1.0)), placed.strength, socket_type=bpy.types.NodeSocketShader)

    match placed.sky:
        case OvercastSky(temperature=temperature) as sky:
            return shown(elementwise("MULTIPLY", tinted((1.0, 1.0, 1.0, 1.0), temperature), sky.gradation(rise, array_api)))
        case ClearSky(sun=sun, altitude=altitude) as sky:
            rotation, share = math.pi - sun.azimuth, sky.haze_share
            toward = vector_math("DOT_PRODUCT", along, tuple(SunPosition.toward(numpy.asarray(rotation), numpy.asarray(sun.elevation)).tolist()))
            molecules = numpy.array([numpy.interp(math.degrees(sun.elevation), HAZELESS[:, 0], primary) for primary in HAZELESS[:, 1:].T])
            level, whole = (light / (light @ BT709_RGB_TO_XYZ[1]) for light in (molecules, sky.light[1]))
            haze = numpy.maximum(whole - (1.0 - share) * level, 0.0)
            settings: dict[str, Value] = {"sun_disc": False, "sun_elevation": sun.elevation, "sun_rotation": rotation, "altitude": max(altitude, 0.0), "aerosol_density": 0.0}
            drawn = (1.0 - share) * math.exp(altitude / 10_300.0) / float(molecules @ BT709_RGB_TO_XYZ[1])
            return shown(sky_texture({"sky_type": "MULTIPLE_SCATTERING", **settings}, along) * drawn + sky.haze_light(toward, along["Z"], array_api) * (*haze.tolist(), 1.0))
        case PhotographedSky(brightest=brightest) as sky:
            picture = _projected(sky, vector_rotate(ray, -sky.turn))
            return shown((picture if brightest is None else elementwise("MINIMUM", picture, brightest)) * (*sky.balance.tolist(), 1.0))


def _projected(sky: PhotographedSky, ray: Expr, /) -> Expr:
    """Reads the picture of a sky along a ray, its axes the right, the way to the middle of the picture and up."""
    path = Path(bpy.path.abspath(sky.file))
    match sky.projection:
        case Equirectangular() as whole if whole == Equirectangular():
            return panorama(path, -math.pi / 2.0, vector=ray)
        case projection:
            s, t, held = projection.to_image((ray["X"], ray["Z"], -ray["Y"], values.math("ADD", 1.0, 0.0)), array_api)
            return pictured(path, combine_xyz(s, t), {"extension": "EXTEND"}) * held


def sky_texture(settings: Mapping[str, Value], vector: Input = None, /) -> Expr:
    """Builds the Sky Texture under some settings, turned by its sun alone."""
    return Expr.of(bpy.types.ShaderNodeTexSky, vector, socket="Color", socket_type=bpy.types.NodeSocketColor, members={"texture_mapping.rotation": (0.0, 0.0, 0.0), **settings})


def pictured(shown: bpy.types.Image | Path | None, vector: Input = None, members: Mapping[str, Value] = MappingProxyType({}), /) -> Expr:
    """Builds the node of an image or a file, an empty one where nothing is chosen."""
    empty = Expr.of(bpy.types.ShaderNodeTexImage, vector, socket="Color", socket_type=bpy.types.NodeSocketColor, members={"image": None, **members})
    return empty if shown is None else image_texture(shown, vector, members=members)


def panorama(shown: bpy.types.Image | Path | None, rotation: float | None, /, *, vector: Input = None, projection: str = "EQUIRECTANGULAR") -> Expr:
    """Builds the node that wraps an image around the scene, turned counterclockwise by an angle, or left to what keys it at none."""
    turned: dict[str, Value] = {} if rotation is None else {"texture_mapping.rotation": (0.0, 0.0, rotation)}
    return msgspec.structs.replace(pictured(shown, vector, {"projection": projection, **turned}), kind=bpy.types.ShaderNodeTexEnvironment)


# --- [RAYS]


def _ray_slots(environment: Environment, /) -> Expr:
    """Builds the shader of a world from its switched-on ray slots, each source node under its slot key."""
    window = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Window", socket_type=bpy.types.NodeSocketVector)

    def sourced(key: Identifier, backdrop: Backdrop) -> Input:
        shown = backdrop.image or (Path(bpy.path.abspath(backdrop.path)) if backdrop.path else None)
        match BackdropSource.__members__.get(backdrop.source):
            case BackdropSource.COLOR:
                return (*backdrop.color[:], 1.0)
            case BackdropSource.HDRI:
                return panorama(shown, None if backdrop.use_sun else backdrop.rotation, projection=backdrop.projection).keyed(key)
            case BackdropSource.GRADIENT:
                return mix(window["Y"], (*backdrop.bottom[:], 1.0), (*backdrop.top[:], 1.0)).keyed(key)
            case BackdropSource.IMAGE:
                return pictured(shown, window).keyed(key)
            case None:
                model, sky = backdrop.sky_model, backdrop.sky
                scattering = {field: Descriptor(root=Sky, prop=SKY[field]).read(sky) for field in SKY_FIELDS[model]}
                legacy = (
                    {"sun_direction": tuple(map(float, SunPosition.toward(numpy.asarray(sky.sun_rotation), numpy.asarray(sky.sun_elevation))))}
                    if "sun_direction" in scattering and not sky.is_property_set("sun_direction")
                    else {}
                )
                return sky_texture({"sky_type": model, **scattering, **legacy}).keyed(key)

    def background(source: Input, backdrop: Backdrop) -> Expr:
        color = tinted(mix(1.0, source, (*backdrop.tint[:], 1.0), blend="MULTIPLY"), backdrop.temperature if backdrop.use_temperature else None)
        return Expr.of(bpy.types.ShaderNodeBackground, color, backdrop.strength, socket_type=bpy.types.NodeSocketShader)

    def override(slot: RaySlot, backdrop: Backdrop) -> tuple[Input, Input]:
        source = sourced(slot.source, backdrop)
        mask = slot.mask * source.at("Alpha", bpy.types.NodeSocketFloat) if backdrop.use_alpha and isinstance(source, Expr) and source.kind is bpy.types.ShaderNodeTexImage else slot.mask
        return mask, background(source, backdrop)

    def joined_ray(shader: Expr, shown: tuple[Input, Input]) -> Expr:
        mask, alternate = shown
        return Expr.of(bpy.types.ShaderNodeMixShader, mask, shader, alternate, socket_type=bpy.types.NodeSocketShader)

    (first, lighting), *overrides = active_slots(environment)
    return reduce(joined_ray, starmap(override, overrides), background(sourced(first.source, lighting), lighting))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
