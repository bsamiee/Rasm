"""Shade porous material using moisture, deposits and optical depth."""

from math import sqrt
from typing import Annotated

import bpy
import msgspec

from rasm.materials.surfaces.anisotropy import Orientation
from rasm.materials.surfaces.fields import Coat, SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor, Ior, unit_factor
from rasm.materials.surfaces.normals import shading_vector
from rasm.materials.weathering.fields import metric_noise
from rasm.materials.weathering.meshes import positive
from rasm.nodes.expressions.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import Voronoi
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.interfaces.stock import StockInput

# --- [TYPES] ----------------------------------------------------------------------------


class Substrate(msgspec.Struct, frozen=True, kw_only=True):
    """Dry stock and its pores."""

    matrix_color: Color = (0.5, 0.5, 0.5, 1.0)
    grain_color: Color = (0.58, 0.58, 0.58, 1.0)
    grain_pattern: Factor = 0.5
    bed_mask: Factor = 0.0
    pore_mask: Factor = 0.0
    roughness: Factor = 0.57
    pore_roughness: Factor = 0.87
    pore_darkening: Factor = 0.09
    diffuse_roughness: Annotated[Scalar, StockInput(node=bpy.types.ShaderNodeBsdfOpenPBR, input="Base Diffuse Roughness")] = 0.16
    ior: Ior = 1.52


class Water(msgspec.Struct, frozen=True, kw_only=True):
    """Film on the surface and what it carries."""

    film_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0
    film_relief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0, description="Unresolved stock height span from valley to crest in meters.")] = 0.000025
    coat_roughness: Factor = 0.11
    coat_ior: Ior = 1.333
    coat_darkening: Factor = 1.0
    flow_direction: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0)
    flow_anisotropy: Factor = 0.24
    flow_speed_m_s: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    flow_reference_m_s: Annotated[Scalar, msgspec.Meta(gt=0.0)] = 0.10
    dissolved_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    dissolved_extinction_m2_kg: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0)
    suspended_kg_m3: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    suspended_extinction_m2_kg: Annotated[Term, bpy.types.NodeSocketVector] = (130.0, 260.0, 520.0)
    suspended_scattering_m2_kg: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    suspended_color: Color = (0.66, 0.57, 0.40, 1.0)


class Pores(msgspec.Struct, frozen=True, kw_only=True):
    """Water and solute held under the surface."""

    pore_saturation: Factor = 0.0
    wet_darkening: Factor = 0.32
    damp_roughness_shift: Scalar = 0.0
    pore_solute_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    pore_extinction_m2_kg: Annotated[Term, bpy.types.NodeSocketVector] = (100.0, 100.0, 100.0)


class Residue(msgspec.Struct, frozen=True, kw_only=True):
    """Crystals left on the surface."""

    loading_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0
    cover_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.004
    density_kg_m3: Annotated[Scalar, msgspec.Meta(gt=0.0)] = 1200.0
    color: Color = (0.93, 0.89, 0.79, 1.0)
    roughness: Factor = 0.82
    ior: Ior = 1.49
    deposit: Factor = 0.0
    crystal_pitch_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(gt=0.0)] = 0.00028
    crystal_cluster_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(gt=0.0)] = 0.005
    crystal_aspect: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.12
    crystal_chart_m: Annotated[Term, bpy.types.NodeSocketVector, msgspec.Meta(description="Optional metric XY chart for crystal layout on a curved receiver.")] = (0.0, 0.0, 0.0)
    crystal_chart_weight: Factor = 0.0
    seed: Scalar = 0.0


class Relief(msgspec.Struct, frozen=True, kw_only=True):
    """Scale of the scene, the mesh and the sample."""

    erosion_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0
    microrelief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0
    coarse_bump: Factor = 0.0
    meters_per_unit: Scalar = 1.0
    filter_width: Annotated[Scalar, StockInput(node=bpy.types.ShaderNodeBump, input="Filter Width")] = 0.1


class Exposure(msgspec.Struct, frozen=True, kw_only=True):
    """Loads received so far, handed to later stages."""

    wet_contact_s: Annotated[Scalar, bpy.types.NodeSocketFloatTime] = 0.0
    received_water_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0
    received_solute_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


def transmittance(loading_kg_m2: Scalar, extinction_m2_kg: Term, /) -> Expr:
    """Compute RGB transmittance from areal loading and extinction coefficients."""
    depth = vector("SCALE", vector("MAXIMUM", extinction_m2_kg, 0.0), math("MAXIMUM", loading_kg_m2, 0.0))
    red, green, blue = (math("EXPONENT", -depth[axis]) for axis in ("X", "Y", "Z"))
    return rgba(red, green, blue)


@grouped(kind=bpy.types.ShaderNodeTree)
def porous(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    *,
    substrate: Substrate = Substrate(),
    water: Water = Water(),
    pores: Pores = Pores(),
    residue: Residue = Residue(),
    relief: Relief = Relief(),
    exposure: Exposure = Exposure(),
) -> dict[str, Term]:
    """Shades a porous stock, a faceted residue phase and a water interface.

    Film and residue loadings are averaged over the receiving area. The fill
    law integrates the area under an unresolved stock height distribution and
    the faceted crystal profile. On a metric chart with uniform feed within a
    crystal cell, the crystal volume per area is its bulk equivalent depth.
    The default chart projects along the dominant object-space normal axis.
    Supply a metric XY chart for curved stock or authored crystal layout.

    Residue cover is the loading at half opacity within a crystal patch.
    Painted deposit supplies extra coverage. Dissolved and suspended species
    independently attenuate both normal traversals of the coat. Particulate
    scattering approximates diffuse backscatter through the absorbing coat.

    Returns:
        The porous surface and resolved liquid, solute, and sediment layers.
    """
    normal = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    axis = abs(shading_vector(normal, vector_type="NORMAL", to="OBJECT"))
    x, y, z = (position_m[component] for component in ("X", "Y", "Z"))
    yz = (axis["X"] > axis["Y"]) * (axis["X"] > axis["Z"])
    xz = (axis["Y"] > axis["Z"]) * (1.0 - yz)
    projected = xyz(mixed(yz, x, y), mixed(xz + yz, y, z))
    chart = mixed(residue.crystal_chart_weight, projected, residue.crystal_chart_m) / residue.crystal_pitch_m
    cells = chart + vector("SCALE", (sqrt(2.0), sqrt(3.0), 0.0), residue.seed)
    distance = Voronoi(voronoi_dimensions="2D", scale=1.0, distance="CHEBYCHEV", randomness=0.0).node(cells, socket="Distance")
    rank = 1.0 - (2.0 * distance) ** 2.0
    cluster = metric_noise(distance.at("Position", bpy.types.NodeSocketVector) * residue.crystal_pitch_m, residue.crystal_cluster_m, seed=residue.seed)
    facet = positive(residue.crystal_pitch_m) * positive(residue.crystal_aspect) * (0.5 + cluster)
    bulk = positive(residue.loading_kg_m2) / residue.density_kg_m3
    occupied = mixed(facet > 0.0, bulk > 0.0, unit_factor(math("SQRT", 2.0 * bulk / facet)))
    bare = 1.0 - occupied
    floor = positive(bulk - 0.5 * facet)
    crystal = floor + facet * positive(rank - bare)
    crystal_here = crystal > 0.0
    mass = crystal * residue.density_kg_m3
    residue_share = mixed(residue.deposit, mass / (mass + positive(residue.cover_kg_m2)), 1.0)

    film, span = positive(water.film_m), positive(water.film_relief_m)
    knee = 0.5 * span * bare**2.0
    capacity = positive(span * 0.5 + facet * occupied - (bulk - floor))
    lower = math("SQRT", 2.0 * film / span)
    upper = math("SQRT", bare**2.0 + 2.0 * positive(film - knee) / (span + facet))
    coverage = mixed(film < capacity, 1.0, mixed(film > knee, lower, upper)) * (film > 0.0)
    wet_stock = math("MINIMUM", coverage, bare)
    wet_solid = positive(coverage - bare)
    fill = span * coverage + facet * wet_solid + positive(film - capacity)
    level = floor - 0.5 * span + fill + relief.erosion_m
    following = 1.0 - coverage
    interface = level + following * relief.microrelief_m
    wet = mixed(crystal_here, wet_stock / bare, wet_solid / occupied)
    depth = mixed(crystal_here, (fill - 0.5 * span * wet_stock) * (wet_stock > 0.0), (fill - span * bare - 0.5 * (span + facet) * wet_solid) * (wet_solid > 0.0))

    concentration = positive(water.dissolved_kg_m2) / film
    dissolved = transmittance(2.0 * depth * concentration, water.dissolved_extinction_m2_kg)
    particulate_load = 2.0 * depth * positive(water.suspended_kg_m3)
    suspension = transmittance(particulate_load, water.suspended_extinction_m2_kg)
    scattered = 1.0 - math("EXPONENT", -particulate_load * positive(water.suspended_scattering_m2_kg))
    saturation = unit_factor(pores.pore_saturation)
    darkening = math("MULTIPLY", saturation, pores.wet_darkening)
    stain = transmittance(pores.pore_solute_kg_m2, pores.pore_extinction_m2_kg)
    stock = mixed(substrate.grain_pattern, substrate.matrix_color, substrate.grain_color) * stain * (1.0 - math("MULTIPLY", substrate.pore_mask, substrate.pore_darkening)) * (1.0 - darkening)
    dry_roughness = mixed(math("MAXIMUM", substrate.bed_mask, substrate.pore_mask), substrate.roughness, substrate.pore_roughness)
    damp = math("MULTIPLY_ADD", saturation, pores.damp_roughness_shift, dry_roughness, clamp=True)
    tangent = shading_vector(water.flow_direction, vector_type="VECTOR", to="WORLD")
    speed = positive(water.flow_speed_m_s)
    stretch = speed / (speed + water.flow_reference_m_s) * water.flow_anisotropy * (vector("LENGTH", tangent) > 0.0)
    orientation = Orientation.from_tangent(tangent, stretch)
    water_color = dissolved * suspension

    def phase(color: Term, width: Scalar, ior: Scalar, height: Scalar, /) -> SurfaceFields:
        coat = Coat(
            weight=wet,
            height_m=interface,
            roughness=water.coat_roughness,
            slope_variance=following**2.0 * math("POWER", width, 4.0),
            ior=water.coat_ior,
            darkening=water.coat_darkening,
            color=water_color,
            orientation=orientation,
        )
        return SurfaceFields(
            base_color=mixed(wet * scattered, color, water.suspended_color), roughness=width, diffuse_roughness=substrate.diffuse_roughness, substrate_ior=ior, height_m=relief.erosion_m, residual_m=height, coat=coat
        )

    return phase(stock, damp, substrate.ior, relief.microrelief_m).outputs(
        relief.meters_per_unit,
        coarse_bump=relief.coarse_bump,
        filter_width=relief.filter_width,
        layers=((residue_share, phase(residue.color, residue.roughness, residue.ior, crystal + relief.microrelief_m)),),
        phase_fields=("base_color", "normal", "roughness", "height_m", "coat_weight", "coat_roughness"),
    ) | {
        "bedding": substrate.bed_mask,
        "pores": substrate.pore_mask,
        "absorbed_darkening": darkening,
        "wet_coverage": coverage,
        "local_wet_coverage": wet,
        "water_depth_m": depth,
        "mean_water_depth_m": film,
        "water_level_m": level,
        "water_interface_m": interface,
        "pore_transmittance": stain,
        "residue_coverage": residue_share,
        "crystal_coverage": occupied,
        "residue_bulk_m": bulk,
        "residue_height_m": crystal,
        "dissolved_transmittance": dissolved,
        "suspension_transmittance": suspension,
        "suspension_scattering": scattered,
        "wet_contact_s": exposure.wet_contact_s,
        "received_water_m": exposure.received_water_m,
        "received_solute_kg_m2": exposure.received_solute_kg_m2,
    }


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["porous", "transmittance"]
