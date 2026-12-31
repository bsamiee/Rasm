"""What a world shows to light, camera, reflection and transmission rays, the sky of a rig among it, and the nodes that show it."""

from collections.abc import Mapping
from contextlib import ExitStack
from enum import Enum
from functools import reduce
import math
from operator import add
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from mathutils import Color, Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.settings.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.lighting_design.rigs.emitters import Angle
from rasm.lighting_design.rigs.placement import LUMENS_PER_WATT
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, ClearSky, haze_light, OvercastSky, PhotographedSky, RoomSky
from rasm.lighting_design.solar import SunPosition
from rasm.lights.emitters import TEMPERATURE, tinted
from rasm.nodes.expressions import array_api, values
from rasm.nodes.expressions.values import combine_xyz, elementwise, Expr, Input, mix, vector_math, vector_rotate
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.images import image_texture
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.camera.panoramas import Equirectangular
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

SOLAR_ANGLES: Final = ("sun_elevation", "sun_rotation")
SUN_NUMBERS: Final = ("sun", "air", "haze")
SUN_SIZE: Final = Descriptor.of(bpy.types.ShaderNodeTexSky, "sun_size", bpy.types.FloatProperty).prop

SKY_FIELDS: Final = MappingProxyType(
    dict.fromkeys(("SINGLE_SCATTERING", "MULTIPLE_SCATTERING"), (*SOLAR_ANGLES, "sun_disc", "sun_size", "sun_intensity", "altitude", "air_density", "aerosol_density", "ozone_density"))
    | {"PREETHAM": ("sun_direction", "turbidity"), "HOSEK_WILKIE": ("sun_direction", "turbidity", "ground_albedo"), "CLEAR": (*SOLAR_ANGLES, "sun_disc", "haze", "altitude"), "OVERCAST": ("horizon",)}
)
"""What a sky is set by, by the source that shows it."""

SKY: Final = MappingProxyType({
    name: prop
    for name in dict.fromkeys(name for fields in SKY_FIELDS.values() for name in fields)
    if isinstance(prop := bpy.types.ShaderNodeTexSky.bl_rna.properties.get(name), bpy.types.FloatProperty | bpy.types.BoolProperty)
})

AIR_LIGHT: Final = numpy.array((
    *((-7.0, 0.002399, 0.01842, 0.08904), (-5.0, 0.01878, 0.04227, 0.1757), (-3.0, 0.1868, 0.1797, 0.448), (-1.5, 0.6177, 0.5646, 0.9806)),
    *((-0.5, 1.035, 1.037, 1.562), (0.5, 1.452, 1.65, 2.331), (1.5, 1.822, 2.33, 3.263), (3.0, 2.282, 3.344, 4.862)),
    *((5.0, 2.762, 4.542, 7.095), (8.0, 3.288, 5.945, 10.12), (12.0, 3.778, 7.24, 13.09), (18.0, 4.289, 8.497, 15.89)),
    *((27.0, 4.845, 9.772, 18.62), (42.0, 5.537, 11.29, 21.8), (62.0, 6.169, 12.66, 24.63), (90.0, 6.505, 13.39, 26.13)),
))
"""Light the Sky Texture with multiple scattering puts on a level card over the sea without aerosols, in red, green and blue by the degrees its sun stands above the horizon."""

# --- [TYPES] ----------------------------------------------------------------------------


class Sky(bpy.types.PropertyGroup):
    """Atmosphere and sun settings declared from the native Sky Texture, beside those of a measured sky."""

    sun_disc: bool
    sun_elevation: float
    sun_rotation: float
    sun_size: float
    altitude: float
    haze: float
    horizon: float
    __annotations__ = {name: redeclared(prop) for name, prop in SKY.items()} | {
        "haze": bpy.props.FloatProperty(name="Haze", description="Optical depth of dust and mist straight up, 0.02 on a high mountain and 0.45 over a city", min=0.0, max=1.5, default=CLEAR_HAZE),
        "horizon": bpy.props.FloatProperty(name="Horizon", description="Light at the horizon over that overhead", min=0.01, soft_max=1.0, max=100.0, default=OvercastSky().horizon),
    }


class BackdropSource(Enum):
    """World source of a ray slot beside the Sky Texture types, valued by its label, its description and the members of the slot it reads."""

    CLEAR = ("Clear Sky", "Clear sky as photometers read it, in watts by the height of its sun, haze and altitude", ("use_sun",))
    OVERCAST = ("Overcast Sky", "Clouds as photometers read them, in watts", ())
    HDRI = ("HDRI", "Environment image with projection and rotation", ("projection", "use_sun", "heading", "rotation"))
    COLOR = ("Color", "Scene-linear world color", ("color",))
    GRADIENT = ("Gradient", "Vertical camera frame gradient, the background slot alone", ("bottom", "top"))
    IMAGE = ("Image", "Image filling camera frame, the background slot alone", ("use_alpha",))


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


MODES: Final = enum_items((*Descriptor.of(bpy.types.ShaderNodeTexSky, "sky_type", bpy.types.EnumProperty).prop.enum_items, *((source.name, *source.value[:2]) for source in BackdropSource)))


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
    def clear_sky(self) -> ClearSky:
        """Measured sky its settings state."""
        x, y, z = SunPosition.toward(numpy.asarray(self.sky.sun_rotation), numpy.asarray(self.sky.sun_elevation)).tolist()
        return ClearSky(sun=Angle.toward(x, z, -y), haze=self.sky.haze, altitude=self.sky.altitude)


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

# --- [WORLDS]


def write_environment(world: bpy.types.World, environment: Environment, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Brings the nodes of a world to its environment settings, and the sun EEVEE takes from it to the disc of its sky."""
    primary = environment.lighting
    angle: dict[str, Value] = {"sun_angle": primary.sky.sun_size} if angular_sky(primary.source) and primary.sky.sun_disc else {}
    with ExitStack() as rollback:
        shown = reconcile_tree(world_output(_ray_slots(environment)), world, namespace, scope=rollback)
        return commit(shown.bind(lambda _: write(world, angle, scope=rollback)).map(lambda _: None), rollback, scope)


def active_slots(environment: Environment) -> tuple[tuple[RaySlot, Backdrop], ...]:
    """Returns lighting and enabled overrides in shading order."""
    glossy, transmission = (environment.use_glossy, environment.glossy), (environment.use_transmission, environment.transmission)
    slots = zip(RaySlot, ((True, environment.lighting), glossy, transmission, (environment.use_camera, environment.camera)), strict=True)
    return tuple((slot, backdrop) for slot, (shown, backdrop) in slots if shown)


def _ray_slots(environment: Environment, /) -> Expr:
    """Builds the shader of a world from its switched-on ray slots, each source node under its slot key."""
    generated, window = (Expr(kind=bpy.types.ShaderNodeTexCoord, socket=name, socket_type=bpy.types.NodeSocketVector) for name in ("Generated", "Window"))

    def sourced(slot: RaySlot, backdrop: Backdrop) -> Input:
        key, sky, shown = slot.source, backdrop.sky, backdrop.image or (Path(bpy.path.abspath(backdrop.path)) if backdrop.path else None)
        match BackdropSource.__members__.get(backdrop.source):
            case BackdropSource.CLEAR:
                return elementwise("MULTIPLY", sky_light(backdrop.clear_sky, generated, key=slot.name.lower()), 1.0 / LUMENS_PER_WATT)
            case BackdropSource.OVERCAST:
                return elementwise("MULTIPLY", sky_light(OvercastSky(horizon=sky.horizon), generated), 3760.0 / LUMENS_PER_WATT)
            case BackdropSource.COLOR:
                return (*backdrop.color[:], 1.0)
            case BackdropSource.HDRI:
                fixed: dict[str, Value] = {} if backdrop.use_sun else {"texture_mapping.rotation": (0.0, 0.0, backdrop.rotation)}
                return pictured(bpy.types.ShaderNodeTexEnvironment, shown, None, {"projection": backdrop.projection, **fixed}).keyed(key)
            case BackdropSource.GRADIENT:
                return mix(window["Y"], (*backdrop.bottom[:], 1.0), (*backdrop.top[:], 1.0)).keyed(key)
            case BackdropSource.IMAGE:
                return pictured(bpy.types.ShaderNodeTexImage, shown, window, {}).keyed(key)
            case None:
                toward = tuple(SunPosition.toward(numpy.asarray(sky.sun_rotation), numpy.asarray(sky.sun_elevation)).tolist())
                stated = {field: toward if field == "sun_direction" and not sky.is_property_set(field) else Descriptor(root=Sky, prop=SKY[field]).read(sky) for field in SKY_FIELDS[backdrop.source]}
                return sky_texture({"sky_type": backdrop.source, **stated}).keyed(key)

    def shaded(source: Input, backdrop: Backdrop) -> Expr:
        color = mix(1.0, source, (*backdrop.tint[:], 1.0), blend="MULTIPLY")
        return background(tinted(color, backdrop.temperature if backdrop.use_temperature else None), backdrop.strength)

    def joined_ray(shader: Expr, shown: tuple[RaySlot, Backdrop]) -> Expr:
        slot, backdrop = shown
        source, mask = sourced(slot, backdrop), slot.mask
        seen = mask * source.at("Alpha", bpy.types.NodeSocketFloat) if backdrop.use_alpha and isinstance(source, Expr) and source.kind is bpy.types.ShaderNodeTexImage else mask
        return Expr.of(bpy.types.ShaderNodeMixShader, seen, shader, shaded(source, backdrop), socket_type=bpy.types.NodeSocketShader)

    (first, lighting), *overrides = active_slots(environment)
    return reduce(joined_ray, overrides, shaded(sourced(first, lighting), lighting))


# --- [SKIES]


def angular_sky(model: str, /) -> bool:
    """Returns whether this native model uses solar angles and supports a disc."""
    return "sun_size" in SKY_FIELDS.get(model, ())


def sky_surface(sky: ClearSky | OvercastSky | PhotographedSky | RoomSky, strength: float, frame: Matrix, /) -> Expr:
    """Builds the shader that shows the sky of a placed rig in the turn of the rig, the axes of `frame` its right, away from the camera and up."""
    generated = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector)
    light = sky_light(sky, vector_rotate(generated, (*frame.to_euler(),), None, inverted=True))
    return background(elementwise("MULTIPLY", light, (*sky.color, 1.0)), strength)


def sky_light(sky: ClearSky | OvercastSky | PhotographedSky | RoomSky, ray: Expr, /, *, key: str = "sky") -> Expr:
    """Returns the light a sky shows along a ray to the right, away from the camera and up, in the units of its `level`. Under the horizon stands its ground, the light it has at the horizon where it states none, and that of a picture or a room its own.

    A clear sky is the Sky Texture without aerosols, whose one lobe is neither as wide nor as narrow as that of measured haze, with the light of the haze added. What changes with its sun stands in nodes of their own under `key`.
    """
    match sky:
        case OvercastSky(temperature=temperature):
            return elementwise("MULTIPLY", tinted((1.0, 1.0, 1.0, 1.0), temperature), _grounded(sky.gradation(values.math("MAXIMUM", ray["Z"], 0.002), array_api), sky, ray["Z"]))
        case ClearSky(sun=sun, altitude=altitude):
            along = vector_math("NORMALIZE", vector_math("MAXIMUM", ray, (-1.0, -1.0, 0.0)))
            toward, air, haze = (combine_xyz(*numbers.tolist()).keyed(item_key(key, name)) for name, numbers in zip(SUN_NUMBERS, sun_numbers(sky), strict=True))
            settings: dict[str, Value] = {"sun_disc": False, "sun_elevation": sun.elevation, "sun_rotation": math.pi - sun.azimuth, "altitude": max(altitude, 0.0), "aerosol_density": 0.0}
            drawn = sky_texture({"sky_type": "MULTIPLE_SCATTERING", **settings}, vector_math("MAXIMUM", along, (-1.0, -1.0, 0.002))).keyed(item_key(key, "source"))
            return _grounded(drawn * air + haze * haze_light(vector_math("DOT_PRODUCT", along, toward), along["Z"], array_api), sky, ray["Z"])
        case RoomSky(room=room, turn=turn):
            seen = vector_rotate(ray, -turn) if turn else ray
            return reduce(add, (elementwise("MULTIPLY", (*color, 1.0), share) for color, share in room.light(seen["X"], seen["Z"], array_api)))
        case PhotographedSky(projection=projection, brightest=brightest):
            seen, path = vector_rotate(ray, -sky.turn), Path(bpy.path.abspath(sky.file))
            if projection == Equirectangular():
                picture = pictured(bpy.types.ShaderNodeTexEnvironment, path, seen, {"texture_mapping.rotation": (0.0, 0.0, -math.pi / 2.0)})
            else:
                s, t, held = projection.to_image((seen["X"], seen["Z"], -seen["Y"], values.math("ADD", 1.0, 0.0)), array_api)
                picture = pictured(bpy.types.ShaderNodeTexImage, path, combine_xyz(s, t), {"extension": "EXTEND"}) * held
            return (picture if brightest is None else elementwise("MINIMUM", picture, brightest)) * (*sky.balance.tolist(), 1.0)


def sun_numbers(sky: ClearSky, /) -> NDArray[numpy.float64]:
    """Returns what a clear sky takes from its sun, as rows of three numbers in the order of `SUN_NUMBERS`: the way to it, and what the Sky Texture and the light of the haze are multiplied by for the lux of the sky."""
    right, up, back = sky.sun.direction
    air, haze = sky.scattered(numpy.exp([numpy.interp(math.degrees(sky.sun.elevation), AIR_LIGHT[:, 0], numpy.log(primary)) for primary in AIR_LIGHT[:, 1:].T]))
    return numpy.stack(((right, -back, up), numpy.full(3, air * math.exp(max(sky.altitude, 0.0) / 10_300.0)), haze))


def _grounded(above: Expr, sky: ClearSky | OvercastSky, rise: Expr, /) -> Expr:
    """Returns the light of a sky over what its ground gives back below the horizon."""
    if sky.ground is None:
        return above
    red, green, blue = (sky.level / math.pi * sky.ground * sky.fallen).tolist()
    return mix(array_api.greater(rise, 0.0), (red, green, blue, 1.0), above, socket_type=bpy.types.NodeSocketColor)


# --- [NODES]


def world_output(surface: Expr, /) -> Expr:
    """Builds the output a world shows a shader through."""
    return Expr(kind=bpy.types.ShaderNodeOutputWorld, inputs=(("Surface", surface),), members={"is_active_output": True})


def sky_texture(settings: Mapping[str, Value], vector: Input = None, /) -> Expr:
    """Builds the Sky Texture under some settings, turned by its sun alone."""
    return Expr.of(bpy.types.ShaderNodeTexSky, vector, socket="Color", socket_type=bpy.types.NodeSocketColor, members={"texture_mapping.rotation": (0.0, 0.0, 0.0), **settings})


def pictured(kind: type[bpy.types.Node], shown: bpy.types.Image | Path | None, vector: Input, members: Mapping[str, Value], /) -> Expr:
    """Builds a node of an image or a file, an empty one where nothing is chosen."""
    empty = Expr.of(kind, vector, socket="Color", socket_type=bpy.types.NodeSocketColor, members={"image": None, **members})
    return empty if shown is None else msgspec.structs.replace(image_texture(shown, vector, members=members), kind=kind)


def background(color: Input, strength: float, /) -> Expr:
    """Builds the shader that gives off a color."""
    return Expr.of(bpy.types.ShaderNodeBackground, color, strength, socket_type=bpy.types.NodeSocketShader)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
