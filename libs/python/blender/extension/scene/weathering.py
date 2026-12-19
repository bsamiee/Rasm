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
    """Local substrate, signed relief in meters, and independent moisture responses."""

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

    def surface(
        self,
        matrix_color: Term,
        grain_color: Term,
        /,
        *,
        roughness: tuple[Scalar, Scalar],
        cement_bias: Scalar = 0.0,
        deposit: tuple[Scalar, Term] | None = None,
        wet_darkening: Scalar = 0.0,
        uv_map: str = "",
    ) -> SurfaceFields:
        """Mixes linear reflectance and roughness, applying preserved deposits before absorption."""
        grain_fraction = self.grain * (1.0 - self.bedding * cement_bias)
        dry = typed_mix(bpy.types.NodeSocketColor, grain_fraction, matrix_color, grain_color, blend="MIX")
        deposited = dry if deposit is None else typed_mix(bpy.types.NodeSocketColor, deposit[0], dry, deposit[1], blend="MIX")
        reflectance = deposited * (1.0 - self.uptake * wet_darkening)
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


def geometry_mask(name: str, /) -> Expr:
    """Reads a named geometry attribute as a float mask, with zero for an absent attribute."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket="Fac")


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
    micro_height_m: Scalar = 0.0,
    moisture: Scalar = 0.0,
    matrix_uptake: Scalar = 0.0,
    matrix_retention: Scalar = 1.0,
    wet_transition: tuple[Scalar, Scalar] = (0.0, 1.0),
) -> WeatheredFields:
    """Composes normalized substrate fields and spatial exposure and moisture masks.

    Pore bed bias concentrates pores in soft beds. Exposure erodes both beds and
    pores, with pore wear attenuating procedural grain and signed captured detail.
    Uptake and retention start at matrix values and reach local moisture at full porosity.

    Returns:
        Signed relief, porosity, absorption and coating fields.
    """
    pore_mask = pores * math("MULTIPLY_ADD", bedding - 1.0, pore_bed_bias, 1.0)
    porosity = math("MULTIPLY_ADD", pore_mask, pore_porosity, math("MULTIPLY_ADD", bedding, bedding_porosity, matrix_porosity), clamp=True)
    material_loss = math("MULTIPLY_ADD", bedding, bed_depth_m, pore_mask * pore_depth_m) * exposure
    microrelief = math("MULTIPLY_ADD", grain - 0.5, grain_height_m, micro_height_m) * (1.0 - pore_mask * exposure * grain_loss)
    return WeatheredFields(
        bedding=bedding,
        pores=pore_mask,
        grain=grain,
        porosity=porosity,
        erosion_m=-material_loss,
        grain_m=microrelief,
        uptake=mixed(porosity, matrix_uptake, 1.0) * moisture,
        wet_coverage=profile(mixed(porosity, matrix_retention, 1.0) * moisture, wet_transition),
    )


type Distance = Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0)]
type Factor = Annotated[Scalar, bpy.types.NodeSocketFloatFactor]


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "texture_scale": ("pore_pitch", "pore_radius", "grain_pitch"),
        "substrate": ("matrix_color", "grain_color", "dense_roughness", "porous_roughness", "substrate_ior", "matrix_porosity", "bedding_porosity", "pore_porosity"),
        "wear": ("exposure", "protection", "pore_bed_bias", "grain_loss", "deposit", "deposit_color"),
        "relief": ("bed_depth", "pore_depth", "grain_height", "micro_height_m", "coarse_bump", "meters_per_unit"),
        "wet_coating": ("moisture", "matrix_uptake", "wet_darkening", "matrix_retention", "coat_start", "coat_full", "wet_coat", "coat_roughness", "coat_ior"),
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
    protection: Annotated[Factor, msgspec.Meta(description="Amount of shielding from live exposure and moisture")] = 0.0,
    deposit: Annotated[Factor, msgspec.Meta(description="Coverage of a preserved dry deposit")] = 0.0,
    deposit_color: Annotated[Term, bpy.types.NodeSocketColor] = (1.0, 1.0, 1.0, 1.0),
    micro_height_m: Annotated[Scalar, msgspec.Meta(description="Captured signed microrelief in meters, added to the grain")] = 0.0,
    substrate_ior: Annotated[Scalar, msgspec.Meta(ge=1.0, le=3.0)] = 1.5,
    matrix_porosity: Factor = 0.0,
    pore_bed_bias: Annotated[Factor, msgspec.Meta(description="Concentrates pores in weak bedding")] = 0.0,
    grain_loss: Annotated[Factor, msgspec.Meta(description="Removes fine relief inside eroded pores")] = 0.0,
    matrix_uptake: Factor = 0.0,
    coat_start: Annotated[Factor, msgspec.Meta(description="Retained moisture at which the coat begins to form")] = 0.0,
    coat_full: Annotated[Factor, msgspec.Meta(description="Retained moisture at which the coat reaches full coverage")] = 1.0,
    coat_ior: Annotated[Scalar, msgspec.Meta(ge=1.0, le=3.0)] = 1.333,
) -> dict[str, Expr]:
    """Authors a porous OpenPBR shader with linkable position, albedo, relief and masks.

    Author procedural distances in scene units and set Meters Per Unit from the
    scene scale. Captured microrelief and bake outputs use signed meters. Link
    Displacement and select Displacement Only for split relief. Set Coarse Bump
    to one for bump-only materials.

    Returns:
        The surface, displacement and independently bakeable unlit channels.
    """
    pore_scale = math("DIVIDE", 1.0, pore_pitch)
    scales: Mapping[object, Term] = {Voronoi.scale: pore_scale, Noise.scale: math("DIVIDE", 1.0, grain_pitch)}
    distance = Voronoi().node(position, socket="Distance", linked=scales.get)
    pores = 1.0 - profile(distance, (0.0, math("MULTIPLY", pore_radius, pore_scale)))
    grain = Noise().node(position, linked=scales.get)
    unprotected = math("SUBTRACT", 1.0, protection, clamp=True)
    fields = weathered(
        bed_mask,
        pores,
        grain,
        exposure=unprotected * exposure,
        bed_depth_m=math("MULTIPLY", bed_depth, meters_per_unit),
        pore_depth_m=math("MULTIPLY", pore_depth, meters_per_unit),
        grain_height_m=math("MULTIPLY", grain_height, meters_per_unit),
        micro_height_m=micro_height_m,
        bedding_porosity=bedding_porosity,
        pore_porosity=pore_porosity,
        matrix_porosity=matrix_porosity,
        pore_bed_bias=pore_bed_bias,
        grain_loss=grain_loss,
        moisture=unprotected * moisture,
        matrix_uptake=matrix_uptake,
        matrix_retention=matrix_retention,
        wet_transition=(coat_start, coat_full),
    )
    substrate = fields.surface(matrix_color, grain_color, roughness=(dense_roughness, porous_roughness), deposit=(deposit, deposit_color), wet_darkening=wet_darkening)
    units = math("DIVIDE", 1.0, meters_per_unit)
    coarse_height = fields.erosion_m * coarse_bump
    coat_weight = fields.wet_coverage * wet_coat
    shader = substrate.shader(
        normal=bump(fields.grain_m + coarse_height, distance=units),
        inputs={"Specular IOR": substrate_ior, "Coat Weight": coat_weight, "Coat Roughness": coat_roughness, "Coat IOR": coat_ior, "Geometry Coat Normal": bump(coarse_height, distance=units)},
    )
    return {"surface": shader, "displacement": displacement(fields.erosion_m, scale=units, space="WORLD"), "height_m": fields.height_m, **msgspec.structs.asdict(fields), "coat_weight": coat_weight}


__all__ = ["WeatheredFields", "bedding", "geometry_mask", "periodic_coordinates", "porous", "profile", "weathered"]
