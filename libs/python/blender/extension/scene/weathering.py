"""Correlated material fields for porous, granular surfaces."""

from math import tau

import bpy
import msgspec

from ..nodes.terms import Expr, math, mixed, Scalar, Term, typed_mix, xyz
from ..nodes.textures import MapRange
from .surfaces import SurfaceFields


class WeatheredFields(msgspec.Struct, frozen=True, kw_only=True):
    """Local substrate, signed relief in meters, and separate moisture responses."""

    bedding: Expr
    pores: Expr
    grain: Expr
    porosity: Expr
    erosion_m: Expr
    grain_m: Expr
    uptake: Expr
    film: Expr

    @property
    def height_m(self) -> Expr:
        """Total relief for a bump-only material or a signed height map."""
        return self.erosion_m + self.grain_m

    def surface(self, matrix_color: Term, grain_color: Term, /, *, roughness: tuple[Scalar, Scalar], cement_bias: Scalar = 0.0, wet_darkening: Scalar = 0.0, uv_map: str = "") -> SurfaceFields:
        """Mixes caller-supplied linear reflectances and dense-to-porous roughness.

        Cement bias reduces the local grain fraction in weak beds. Moisture
        absorption darkens diffuse reflectance. Film remains available to drive
        an independent coat with its own roughness and relief.

        Returns:
            Editable unlit fields with signed height in meters.
        """
        grain_fraction = self.grain * (1.0 - self.bedding * cement_bias)
        dry = typed_mix(bpy.types.NodeSocketColor, grain_fraction, matrix_color, grain_color, blend="MIX")
        reflectance = typed_mix(bpy.types.NodeSocketColor, self.uptake, dry, math("SUBTRACT", 1.0, wet_darkening), blend="MULTIPLY")
        return SurfaceFields(uv_map=uv_map, base_color=reflectance, roughness=mixed(self.porosity, *roughness), height_m=self.height_m)


def periodic_coordinates(uv: Expr, width_m: Scalar, height_m: Scalar, /) -> tuple[Expr, Expr]:
    """Embeds a rectangular chart in a metric torus for native 4D Vector and W inputs."""

    def circle(turns: Expr, circumference: Scalar, /) -> tuple[Expr, Expr]:
        angle = math("FRACT", turns) * tau
        radius = math("DIVIDE", circumference, tau)
        return radius * math("COSINE", angle), radius * math("SINE", angle)

    x, y = circle(uv["X"], width_m)
    z, w = circle(uv["Y"], height_m)
    return xyz(x, y, z), w


def profile(value: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Remaps a range to zero to one with zero slope at both ends and linkable limits."""
    lower, upper = transition
    limits: dict[object, Scalar] = {MapRange.from_min: lower, MapRange.from_max: upper}
    return MapRange(interpolation_type="SMOOTHERSTEP").node(value, socket="Result", linked=limits.get)


def bedding(distance: Scalar, period: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Profiles the distance to the nearest bed, using one unit for every input.

    In a solid, distance is the projection onto the bedding axis plus any warp.
    On a repeating tile, use integer UV windings plus periodic warp in turns,
    a period of one turn, and transition half-widths in turns. Keep the upper
    half-width at or below half the period for flat regions between beds.

    Returns:
        A unit mask centered on the weak beds.
    """
    nearest = math("PINGPONG", distance, math("MULTIPLY", period, 0.5))
    return 1.0 - profile(nearest, transition)


def weathered(
    bedding: Expr,
    pores: Expr,
    grain: Expr,
    /,
    *,
    exposure: Scalar,
    bed_depth_m: Scalar,
    pore_depth_m: Scalar,
    grain_height_m: Scalar,
    bedding_porosity: Scalar,
    pore_porosity: Scalar,
    matrix_porosity: Scalar = 0.0,
    pore_bed_bias: Scalar = 0.0,
    grain_loss: Scalar = 0.0,
    moisture: Scalar = 0.0,
    matrix_uptake: Scalar = 0.0,
    matrix_retention: Scalar = 1.0,
    film_transition: tuple[Scalar, Scalar] = (0.0, 1.0),
) -> WeatheredFields:
    """Composes normalized substrate fields and spatial exposure and moisture masks.

    Nonnegative depths remove material where the surface is exposed. Pore bed
    bias concentrates erosion in soft beds. Grain height gives peak-to-trough
    relief before pore erosion attenuates it. Matrix uptake and retention set
    the two moisture responses at zero porosity, with both reaching full local
    moisture at unit porosity. Film forms across the selected retention range.

    Returns:
        Shared expressions for signed relief, porosity, absorption and coating.
    """
    eroded_pores = pores * exposure * (1.0 - (1.0 - bedding) * pore_bed_bias)
    porosity = math("MULTIPLY_ADD", pores, pore_porosity, matrix_porosity + bedding * bedding_porosity, clamp=True)
    return WeatheredFields(
        bedding=bedding,
        pores=pores,
        grain=grain,
        porosity=porosity,
        erosion_m=-(bedding * exposure * bed_depth_m + eroded_pores * pore_depth_m),
        grain_m=(grain - 0.5) * grain_height_m * (1.0 - eroded_pores * grain_loss),
        uptake=mixed(porosity, matrix_uptake, 1.0) * moisture,
        film=profile(mixed(porosity, matrix_retention, 1.0) * moisture, film_transition),
    )


__all__ = ["WeatheredFields", "bedding", "periodic_coordinates", "profile", "weathered"]
