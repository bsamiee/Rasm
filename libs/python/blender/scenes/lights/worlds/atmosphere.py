"""Declare native sky models and their solar attributes."""

from types import MappingProxyType
from typing import Final

import bpy

from rasm.datablocks.rna.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor

# --- [VALUES] ---------------------------------------------------------------------------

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

# --- [TYPES] ----------------------------------------------------------------------------


class Sky(bpy.types.PropertyGroup):
    """Atmosphere and sun settings declared from the native Sky Texture."""

    sun_disc: bool
    sun_elevation: float
    sun_rotation: float
    sun_size: float
    __annotations__ = {name: redeclared(prop) for name, prop in SKY.items()}


# --- [OPERATIONS] -----------------------------------------------------------------------


def angular_sky(model: str, /) -> bool:
    """Returns whether this native model uses solar angles and supports a disc."""
    return "sun_disc" in SKY_FIELDS.get(model, ())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SKY", "SKY_FIELDS", "SKY_TYPE", "SOLAR_ANGLES", "SUN_SIZE", "Sky", "angular_sky"]
