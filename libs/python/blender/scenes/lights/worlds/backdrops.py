"""What a world shows to light, camera, reflection and transmission rays, with the sky models it can show and the angles of their suns."""

from enum import Enum
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Option, Some
from mathutils import Color

from rasm.datablocks.rna.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.lights.photometry import TEMPERATURE
from rasm.nodes.expressions.values import Expr
from rasm.nodes.interfaces.controls import item_key
from rasm.records.fields import Identifier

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


# --- [VALUES] ---------------------------------------------------------------------------

SKY_DEFAULT: Final = SKY_TYPE.default

SUN_SIZE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, "sun_size", bpy.types.FloatProperty).prop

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
