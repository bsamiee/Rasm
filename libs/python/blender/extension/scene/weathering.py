"""Metric bedding, marked pore populations, and correlated OpenPBR weathering."""

from collections.abc import Iterable
from functools import reduce
from math import hypot, tau
from typing import Annotated

import bpy
import msgspec

from ..nodes.groups import grouped
from ..nodes.stock import StockInput
from ..nodes.terms import Expr, math, mixed, Scalar, Term, xyz
from ..nodes.textures import MapRange, Noise, Voronoi
from .surfaces import relief, SurfaceFields


class Bed(msgspec.Struct, frozen=True, kw_only=True):
    """Metric weak beds with phase in turns and jitter on the solid-domain sites."""

    spacing_m: Scalar
    half_width_m: tuple[Scalar, Scalar]
    depth_m: Scalar
    coverage: tuple[Scalar, Scalar] = (0.0, 1.0)
    warp_m: Scalar = 0.0
    phase: Scalar = 0.0
    jitter: Scalar = 0.55
    coarse: bool = True


class Pore(msgspec.Struct, frozen=True, kw_only=True):
    """Metric pitches and depths, radii in cell units, and a fractional inward distortion.

    Periodic charts use the X and Z pitches for the two torus circles.
    """

    pitch_m: tuple[float, float, float] | Expr
    radius: tuple[Scalar, Scalar]
    depth_m: tuple[Scalar, Scalar]
    occupancy: tuple[Scalar, Scalar]
    coarse: bool = False
    bed_bias: Scalar = 0.5
    irregularity: Scalar = 0.0
    jitter: Scalar = 0.54


class PeriodicChart(msgspec.Struct, frozen=True, kw_only=True):
    """A repeating metric rectangle with bedding along an integer UV winding."""

    uv: Expr
    width_m: float
    height_m: float
    winding: tuple[int, int] = (0, 1)


class Geology(msgspec.Struct, frozen=True, kw_only=True):
    """Shared substrate masks and independent metric relief bands."""

    bedding: Scalar
    pores: Scalar
    grain: Expr
    coarse_m: Expr
    residual_m: Expr
    susceptibility: Expr


def periodic_coordinates(uv: Expr, width_m: Scalar, height_m: Scalar, /) -> tuple[Expr, Expr]:
    """Embeds a metric chart in the four coordinates of a torus."""

    def circle(turns: Expr, circumference: Scalar, /) -> tuple[Expr, Expr]:
        angle = math("FRACT", turns) * tau
        radius = math("DIVIDE", circumference, tau)
        return radius * math("COSINE", angle), radius * math("SINE", angle)

    x, y = circle(uv["X"], width_m)
    z, w = circle(uv["Y"], height_m)
    return xyz(x, y, z), w


def profile(value: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Remaps a range to zero to one with zero slope at either end."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP").node(value, socket="Result", linked={MapRange.from_min: lower, MapRange.from_max: upper}.get)


def geometry_mask(name: str, /) -> Expr:
    """Reads a geometry attribute as coverage, with zero for a missing attribute."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket="Fac")


def bedding(distance: Scalar, period: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Profiles distance to the nearest repeated bed, in any consistent unit."""
    return 1.0 - profile(math("PINGPONG", distance, math("MULTIPLY", period, 0.5)), transition)


def strongest(fields: Iterable[Scalar], /) -> Scalar:
    """Unions overlapping responses by their peak value."""
    values = iter(fields)
    return reduce(lambda first, next_value: math("MAXIMUM", first, next_value), values, next(values, 0.0))


type Coordinates = tuple[Expr] | tuple[Expr, Expr]


def marked_sites(dimension: str, jitter: Scalar, /, *coordinates: Term) -> tuple[Expr, Expr, Expr]:
    """Reads the nearest site, its RGB marks, and the nonoverlapping support radius."""
    distance = Voronoi(voronoi_dimensions=dimension, scale=1.0).node(*coordinates, socket="Distance", linked={Voronoi.randomness: jitter}.get)
    return distance, distance.at("Color", bpy.types.NodeSocketColor), math("SUBTRACT", 1.0, jitter, clamp=True) * 0.5


def weak_bed(bed: Bed, phase: Expr, susceptibility: Expr, frequency: float | None, /) -> Expr:
    warp = (susceptibility - 0.5) * bed.warp_m
    coverage = mixed(susceptibility, *bed.coverage)
    match frequency:
        case None:
            turns = (phase + warp) / bed.spacing_m + bed.phase
            site, marks, support = marked_sites("1D", bed.jitter, (0.0, 0.0, 0.0), turns)
            width = math("MINIMUM", mixed(marks["Green"], *bed.half_width_m) / bed.spacing_m, support)
            presence = profile(coverage, (marks["Red"], marks["Red"] + 0.16))
            core = 1.0 - profile(site, (0.0, width))
        case _:
            repeats = math("MAXIMUM", math("ROUND", math("DIVIDE", 1.0, math("MULTIPLY", frequency, bed.spacing_m))), 1.0)
            width = mixed(susceptibility, *bed.half_width_m) * (frequency * repeats)
            core = bedding((phase + warp * frequency) * repeats + bed.phase, 1.0, (0.0, width))
            presence = coverage
    return core * presence * susceptibility


def geology(
    position_m: Expr | PeriodicChart,
    /,
    *,
    beds: tuple[Bed, ...] = (),
    pores: tuple[Pore, ...] = (),
    grain_pitch_m: Scalar = 0.00062,
    grain_height_m: Scalar = 0.000055,
    susceptibility_pitch_m: Scalar = 0.105,
    exposure: Scalar = 1.0,
    protection: Scalar = 0.0,
    grain_loss: Scalar = 0.65,
    micro_height_m: Scalar = 0.0,
) -> Geology:
    """Builds substrate fields in quarry coordinates, with +Z normal to the beds.

    A periodic chart evaluates every texture in 4D. In either domain marks
    classify the same F1 feature point used to shape each pore mouth and bowl.
    Pore radii are bounded by half the minimum cell-site separation.
    Grain pitch and population pitches are positive lengths in meters.

    Returns:
        The masks and the nonoverlapping coarse and residual relief bands.
    """
    point: Coordinates
    frequency: float | None
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height, winding=(i, j)):
            point = periodic_coordinates(uv, width, height)
            dimensions = "4D"
            frequency = hypot(i / width, j / height)
            winding = i, j
        case _:
            point = (position_m,)
            dimensions = "3D"
            frequency = None
            winding = 0, 0

    def sampled(at: Coordinates, pitch: Scalar, /) -> Expr:
        match pitch:
            case float() | int():
                return Noise(noise_dimensions=dimensions, scale=1.0 / pitch, detail=1.0).node(*at)
            case _:
                return Noise(noise_dimensions=dimensions, detail=1.0).node(*at, linked={Noise.scale: math("DIVIDE", 1.0, pitch)}.get)

    def susceptible(at: Coordinates, /) -> Expr:
        return profile(sampled(at, susceptibility_pitch_m), (0.38, 0.68))

    def bed_fields(at: Coordinates, susceptibility: Expr, /) -> tuple[Expr, ...]:
        i, j = winding
        xyz_at = at[0]
        phase = (i * math("ARCTAN2", xyz_at["Y"], xyz_at["X"]) + j * math("ARCTAN2", at[1], xyz_at["Z"])) / tau if len(at) == 2 else xyz_at["Z"]
        return tuple(weak_bed(bed, phase, susceptibility, frequency) for bed in beds)

    wear = math("MULTIPLY", exposure, math("SUBTRACT", 1.0, protection, clamp=True), clamp=True)
    susceptibility = susceptible(point)
    bed_masks = bed_fields(point, susceptibility)
    bed_mask = strongest(bed_masks)

    def pitted(pore: Pore, /) -> tuple[Expr, Expr]:
        pitch: Term
        cells: Coordinates
        match point:
            case xyz_at, w:
                authored_pitch = pore.pitch_m
                x, z = (authored_pitch["X"], authored_pitch["Z"]) if isinstance(authored_pitch, Expr) else (authored_pitch[0], authored_pitch[2])
                pitch = xyz(x, x, z)
                cells = xyz_at / pitch, w / z
            case _:
                pitch, z = pore.pitch_m, 0.0
                cells = (point[0] / pitch,)

        distance, marks, support = marked_sites(dimensions, pore.jitter, *cells)
        center = distance.at("Position", bpy.types.NodeSocketVector) * pitch
        site: Coordinates = (center, distance.at("W") * z) if len(cells) == 2 else (center,)
        local = susceptible(site)
        weak = strongest(bed_fields(site, local))
        probability = mixed(local, *pore.occupancy) * mixed(weak, math("SUBTRACT", 1.0, pore.bed_bias), 1.0)
        birth = marks["Red"] < probability
        marked_radius = math("MINIMUM", mixed(marks["Green"] ** 1.7, *pore.radius), support)
        radius = marked_radius * wear
        intrusion = radius - distance
        inset = math("MULTIPLY", pore.irregularity, sampled(cells, 0.32), clamp=True) * radius if pore.irregularity != 0.0 else 0.0
        bowl = profile(intrusion - inset, (0.0, marked_radius)) * birth
        mouth = profile(intrusion - inset, (0.0, marked_radius * 0.22)) * birth
        return mouth, bowl * mixed(marks["Blue"], *pore.depth_m) * wear

    pore_fields = tuple(pitted(pore) for pore in pores)
    pore_mask = strongest(mouth for mouth, _ in pore_fields)
    losses = (*((bed.coarse, mask * bed.depth_m * wear) for bed, mask in zip(beds, bed_masks, strict=True)), *((pore.coarse, depth) for pore, (_, depth) in zip(pores, pore_fields, strict=True)))
    coarse_loss = strongest(depth for coarse, depth in losses if coarse)
    fine_loss = strongest(depth for coarse, depth in losses if not coarse)
    residual_loss = math("MAXIMUM", math("SUBTRACT", fine_loss, coarse_loss), 0.0)
    damaged = math("MAXIMUM", math("MULTIPLY", bed_mask, wear), pore_mask)
    remaining_grain = 1.0 - damaged * grain_loss
    grain = mixed(remaining_grain, 0.5, sampled(point, grain_pitch_m))
    grain_m = math("MULTIPLY_ADD", grain - 0.5, grain_height_m, remaining_grain * micro_height_m)
    return Geology(bedding=bed_mask, pores=pore_mask, grain=grain, coarse_m=math("MULTIPLY", coarse_loss, -1.0), residual_m=grain_m - residual_loss, susceptibility=susceptibility)


type Factor = Annotated[Scalar, bpy.types.NodeSocketFloatFactor]
type Ior = Annotated[Scalar, msgspec.Meta(ge=1.0, le=3.0)]
type Color = Annotated[Term, bpy.types.NodeSocketColor]


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "fields": ("bed_mask", "pore_mask", "grain_pattern", "rock_susceptibility"),
        "substrate": (
            "matrix_color",
            "grain_color",
            "dense_roughness",
            "porous_roughness",
            "diffuse_roughness",
            "substrate_ior",
            "matrix_porosity",
            "bedding_porosity",
            "pore_porosity",
            "pore_darkening",
        ),
        "deposition": ("deposit", "deposit_color", "deposit_roughness"),
        "relief": ("erosion_m", "microrelief_m", "micro_height_m", "coarse_bump", "meters_per_unit"),
        "water": ("moisture", "protection", "matrix_uptake", "wet_darkening", "matrix_retention", "coat_start", "coat_full", "wet_coat", "coat_roughness", "coat_ior", "coat_relief"),
    },
)
def porous(
    bed_mask: Factor,
    pore_mask: Factor,
    grain_pattern: Factor,
    erosion_m: Scalar,
    microrelief_m: Scalar,
    rock_susceptibility: Factor,
    matrix_color: Color,
    grain_color: Color,
    *,
    dense_roughness: Factor = 0.57,
    porous_roughness: Factor = 0.87,
    diffuse_roughness: Annotated[Scalar, StockInput(node=bpy.types.ShaderNodeBsdfOpenPBR, input="Base Diffuse Roughness")] = 0.16,
    substrate_ior: Ior = 1.52,
    matrix_porosity: Factor = 0.25,
    bedding_porosity: Factor = 0.32,
    pore_porosity: Factor = 1.0,
    pore_darkening: Factor = 0.09,
    deposit: Factor = 0.0,
    deposit_color: Color = (1.0, 1.0, 1.0, 1.0),
    deposit_roughness: Factor = 0.78,
    micro_height_m: Scalar = 0.0,
    coarse_bump: Factor = 0.0,
    meters_per_unit: Scalar = 1.0,
    moisture: Factor = 0.0,
    protection: Factor = 0.0,
    matrix_uptake: Factor = 0.34,
    wet_darkening: Factor = 0.32,
    matrix_retention: Factor = 0.8,
    coat_start: Factor = 0.25,
    coat_full: Factor = 0.65,
    wet_coat: Factor = 1.0,
    coat_roughness: Factor = 0.13,
    coat_ior: Ior = 1.333,
    coat_relief: Factor = 0.1,
) -> dict[str, Term]:
    """Binds correlated unlit fields and relief to native OpenPBR.

    Coarse Bump partitions coarse relief between bump and displacement.
    Use Blender's Displacement Only material mode when connecting Displacement.
    Coat Relief controls how much residual relief the water follows. Output
    heights are signed meters. Wet Roughness is the coat roughness.

    Returns:
        The shader, displacement, and unlit fields from the same material.
    """
    porosity = math("MULTIPLY_ADD", bed_mask, bedding_porosity, math("MULTIPLY", rock_susceptibility, matrix_porosity), clamp=True)
    porosity = mixed(math("MULTIPLY", pore_mask, pore_porosity), porosity, 1.0)
    available = math("MULTIPLY", moisture, math("SUBTRACT", 1.0, protection, clamp=True))
    uptake = available * mixed(porosity, matrix_uptake, 1.0)
    retained = available * mixed(pore_mask, matrix_retention, 1.0)
    coverage = profile(retained, (coat_start, coat_full))
    coat_weight = math("MULTIPLY", coverage, wet_coat)
    dry_color = mixed(grain_pattern, matrix_color, grain_color) * (1.0 - math("MULTIPLY", pore_mask, pore_darkening))
    base_color = mixed(deposit, dry_color, deposit_color) * (1.0 - uptake * wet_darkening)
    roughness = mixed(deposit, mixed(porosity, dense_roughness, porous_roughness), deposit_roughness)
    residual = math("ADD", microrelief_m, micro_height_m)
    coarse_normal = math("MULTIPLY", erosion_m, coarse_bump)
    normal, displaced = relief(meters_per_unit, bump_m=residual + coarse_normal, displacement_m=math("SUBTRACT", erosion_m, coarse_normal))
    coat_normal, _ = relief(meters_per_unit, bump_m=coarse_normal + residual * coat_relief)
    shader = SurfaceFields(base_color=base_color, roughness=roughness, substrate_ior=substrate_ior).shader(
        normal=normal, inputs={"Base Diffuse Roughness": diffuse_roughness, "Coat Weight": coat_weight, "Coat Roughness": coat_roughness, "Coat IOR": coat_ior, "Geometry Coat Normal": coat_normal}
    )
    return {
        "surface": shader,
        "displacement": displaced,
        "base_color": base_color,
        "roughness": roughness,
        "height_m": residual + erosion_m,
        "coarse_m": erosion_m,
        "residual_m": residual,
        "bedding": bed_mask,
        "pores": pore_mask,
        "porosity": porosity,
        "dry_deposit": deposit,
        "uptake": uptake,
        "retention": retained,
        "wet_coverage": coverage,
        "coat_weight": coat_weight,
        "wet_roughness": coat_roughness,
        "normal": normal,
        "coat_normal": coat_normal,
    }


__all__ = ["Bed", "Geology", "PeriodicChart", "Pore", "bedding", "geology", "geometry_mask", "periodic_coordinates", "porous", "profile"]
