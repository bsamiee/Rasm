"""Correlated material fields for porous, granular surfaces."""

from collections.abc import Mapping
from math import tau
from typing import Annotated

import bpy
import msgspec

from ..nodes.groups import grouped
from ..nodes.terms import Expr, math, mixed, Scalar, Term, typed_mix, xyz
from ..nodes.textures import MapRange, Noise, Voronoi
from .materials import bump, ColorExpr, displacement, VectorExpr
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
    wet_coverage: Expr

    @property
    def height_m(self) -> Expr:
        """Total relief for a bump-only material or a signed height map."""
        return self.erosion_m + self.grain_m

    def surface(self, matrix_color: Term, grain_color: Term, /, *, roughness: tuple[Scalar, Scalar], cement_bias: Scalar = 0.0, wet_darkening: Scalar = 0.0, uv_map: str = "") -> SurfaceFields:
        """Mixes caller-supplied linear reflectances and dense-to-porous roughness.

        Cement bias reduces the local grain fraction in weak beds. Moisture
        absorption darkens diffuse reflectance. Wet coverage can drive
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
    wet_transition: tuple[Scalar, Scalar] = (0.0, 1.0),
) -> WeatheredFields:
    """Composes normalized substrate fields and spatial exposure and moisture masks.

    Nonnegative depths remove material where the surface is exposed. Pore bed
    bias concentrates erosion in soft beds. Grain height gives peak-to-trough
    relief before pore erosion attenuates it. Matrix uptake and retention set
    the two moisture responses at zero porosity, with both reaching full local
    moisture at unit porosity. Wet coverage forms across the retention range.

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
        wet_coverage=profile(mixed(porosity, matrix_retention, 1.0) * moisture, wet_transition),
    )


type Distance = Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0)]
type Factor = Annotated[Scalar, bpy.types.NodeSocketFloatFactor]


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "texture_scale": ("pore_pitch", "pore_radius", "grain_pitch"),
        "substrate": ("matrix_color", "grain_color", "bedding_porosity", "pore_porosity", "dense_roughness", "porous_roughness"),
        "relief": ("bed_depth", "pore_depth", "grain_height", "coarse_bump", "meters_per_unit"),
        "wet_coating": ("wet_darkening", "wet_coat", "coat_roughness", "matrix_retention"),
    },
)
def porous(
    position: VectorExpr,
    bed_mask: Annotated[Expr, bpy.types.NodeSocketFloatFactor],
    matrix_color: ColorExpr,
    grain_color: ColorExpr,
    pore_pitch: Distance,
    pore_radius: Distance,
    grain_pitch: Distance,
    bed_depth: Distance,
    pore_depth: Distance,
    grain_height: Distance,
    bedding_porosity: Factor,
    pore_porosity: Factor,
    dense_roughness: Factor,
    porous_roughness: Factor,
    *,
    exposure: Factor = 1.0,
    moisture: Factor = 0.0,
    wet_darkening: Factor = 0.0,
    wet_coat: Factor = 1.0,
    coat_roughness: Factor = 0.0,
    matrix_retention: Factor = 1.0,
    coarse_bump: Factor = 0.0,
    meters_per_unit: Scalar = 1.0,
) -> dict[str, Expr]:
    """Authors a native porous shader with linkable bedding, exposure and moisture.

    Position and distance sliders use scene units. Bake outputs use meters.
    Link Displacement and select Displacement Only for split relief. Set Coarse
    Bump to one when using Surface without Displacement.

    Returns:
        Shaded surface, signed displacement and the unlit fields driving them.
    """
    pore_scale = math("DIVIDE", 1.0, pore_pitch)
    scales: Mapping[object, Term] = {Voronoi.scale: pore_scale, Noise.scale: math("DIVIDE", 1.0, grain_pitch)}
    distance = Voronoi().node(position, socket="Distance", linked=scales.get)
    pores = 1.0 - profile(distance, (0.0, math("MULTIPLY", pore_radius, pore_scale)))
    grain = Noise().node(position, linked=scales.get)
    fields = weathered(
        bed_mask,
        pores,
        grain,
        exposure=exposure,
        bed_depth_m=math("MULTIPLY", bed_depth, meters_per_unit),
        pore_depth_m=math("MULTIPLY", pore_depth, meters_per_unit),
        grain_height_m=math("MULTIPLY", grain_height, meters_per_unit),
        bedding_porosity=bedding_porosity,
        pore_porosity=pore_porosity,
        moisture=moisture,
        matrix_retention=matrix_retention,
    )
    substrate = fields.surface(matrix_color, grain_color, roughness=(dense_roughness, porous_roughness), wet_darkening=wet_darkening)
    units = math("DIVIDE", 1.0, meters_per_unit)
    normal = bump(fields.grain_m + fields.erosion_m * coarse_bump, distance=units)
    shader = substrate.shader(normal=normal, inputs={"Coat Weight": fields.wet_coverage * wet_coat, "Coat Roughness": coat_roughness})
    return {"surface": shader, "displacement": displacement(fields.erosion_m, scale=units, space="WORLD"), "height_m": fields.height_m, **msgspec.structs.asdict(fields)}


__all__ = ["WeatheredFields", "bedding", "periodic_coordinates", "porous", "profile", "weathered"]
