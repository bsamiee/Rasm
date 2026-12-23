"""Sediment beds, grains, pores and erosion fields."""

from collections.abc import Callable
from math import hypot

import bpy
from expression import option
import msgspec

from rasm.materials.surfaces.inputs import unit_factor
from rasm.materials.weathering.fields import marked_sites, metric_noise, PeriodicChart, profile, strongest, transition_above
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import WhiteNoise

# --- [TYPES] ----------------------------------------------------------------------------


class Bed(msgspec.Struct, frozen=True, kw_only=True):
    """A depositional contact with metric widths, jitter and thinning."""

    spacing_m: Scalar
    half_width_m: tuple[Scalar, Scalar]
    depth_m: Scalar
    coverage: tuple[Scalar, Scalar] = (0.0, 1.0)
    warp_m: Scalar = 0.0
    phase: Scalar = 0.0
    jitter: Scalar = 0.55
    coarse: bool = True
    axis: Term = (0.0, 0.0, 1.0)
    repeats: int | None = None
    neighboring: int = 1
    coverage_feather: Scalar = 0.16
    seed: Scalar | None = None
    extent: Callable[[Expr | PeriodicChart], Scalar] | None = None


class Pore(msgspec.Struct, frozen=True, kw_only=True):
    """A site population with independent occupancy, aperture and erosion depth."""

    pitch_m: tuple[float, float, float] | Expr
    depth_m: tuple[Scalar, Scalar]
    occupancy: tuple[Scalar, Scalar]
    radius: tuple[Scalar, Scalar] = (0.0, 0.0)
    coarse: bool = False
    bed_bias: Scalar = 0.5
    irregularity: Scalar = 0.0
    jitter: Scalar = 0.54
    radius_m: tuple[Scalar, Scalar] | None = None
    radius_distribution: Scalar = 1.7
    radius_growth: Scalar = 1.0
    bed_increment: Scalar = 0.0
    cluster_pitch_m: Scalar | None = None
    cluster_strength: Scalar = 1.0
    cluster_growth: Scalar = 0.5
    lip_fraction: Scalar = 0.22
    seed: Scalar | None = None
    shape: Callable[[Expr], Expr] | None = None


class Geology(msgspec.Struct, frozen=True, kw_only=True):
    """Substrate masks and complementary coarse and residual metric relief."""

    bedding: Scalar
    pores: Scalar
    grain: Expr
    coarse_m: Expr
    residual_m: Expr
    susceptibility: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


def bedding(distance: Scalar, period: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Profiles distance to the nearest repeated bed, in any consistent unit."""
    lower, upper = transition
    separation = math("PINGPONG", distance, math("MULTIPLY", period, 0.5))
    return transition_above(math("SUBTRACT", upper, separation), math("SUBTRACT", upper, lower))


def bed_field(bed: Bed, position_m: Expr | PeriodicChart, susceptibility: Expr, stream: Scalar, /) -> Expr:
    """Accumulate the influence of neighboring bed contacts at a surface location."""
    seed = option.of_optional(bed.seed).default_value(stream)
    coverage = mixed(susceptibility, *bed.coverage)
    address: Callable[[Expr], Expr]
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height, winding=(i, j)):
            frequency = hypot(i / width, j / height)
            repeats = math("MAXIMUM", option.of_optional(bed.repeats).map(abs).default_with(lambda: math("ROUND", math("DIVIDE", 1.0, math("MULTIPLY", frequency, bed.spacing_m)))), 1.0)
            cells_per_meter = repeats * frequency
            phase = (i * uv["X"] + j * uv["Y"]) * repeats
            address = lambda cell: cell % repeats
        case Expr():
            cells_per_meter = math("DIVIDE", 1.0, bed.spacing_m)
            phase = vector("DOT_PRODUCT", position_m, vector("NORMALIZE", bed.axis)) * cells_per_meter
            address = lambda cell: cell
    warp = 0.0 if bed.warp_m == 0.0 else (metric_noise(position_m, bed.spacing_m, seed=seed) - 0.5) * bed.warp_m * cells_per_meter
    at = phase + warp + bed.phase
    cell = math("FLOOR", at + 0.5)
    jitter = math("MULTIPLY", bed.jitter, 1.0, clamp=True)
    extent = option.of_optional(bed.extent).map(lambda field: field(position_m)).default_value(1.0)
    reach = max(1, bed.neighboring)
    widths = tuple(width for width in bed.half_width_m if isinstance(width, int | float))
    isolated = isinstance(position_m, Expr) and isinstance(bed.spacing_m, int | float) and bed.jitter == 0.0 and len(widths) == 2 and 2.0 * max(widths) <= bed.spacing_m
    neighbors = 0 if isolated else reach

    def seam(index: Expr, /) -> Expr:
        marks = WhiteNoise().node(xyz(address(index), seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
        center = index + (marks["Blue"] - 0.5) * jitter
        width = math("MAXIMUM", math("MINIMUM", mixed(marks["Green"], *bed.half_width_m) * cells_per_meter, float(reach)), 0.0)
        presence = transition_above(coverage - marks["Red"], math("MINIMUM", bed.coverage_feather, 1.0 - marks["Red"]))
        return profile(width - abs(at - center), (0.0, width)) * presence

    return math("MULTIPLY", strongest(seam(cell + offset) for offset in range(-neighbors, neighbors + 1)), extent) * susceptibility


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
    seed: Scalar = 0.0,
    susceptibility_range: tuple[Scalar, Scalar] = (0.38, 0.68),
) -> Geology:
    """Samples bedding, dissolution and grain in stock meters or a repeating chart.

    Solid contacts use each bed's axis. Chart contacts use the authored winding
    and integer repeats, rounding metric spacing when repeats are unspecified.
    Metric pore apertures use radius_m. Cell-relative values remain available
    through radius. Sites start dissolving at different exposures set by their
    local susceptibility, then develop aperture and depth independently.

    Returns:
        Substrate coverage and complementary coarse and residual relief.
    """

    def susceptibility_at(at: Expr | PeriodicChart, /) -> Expr:
        return profile(metric_noise(at, susceptibility_pitch_m, seed=seed), susceptibility_range)

    def bedding_at(at: Expr | PeriodicChart, susceptibility: Expr, /) -> tuple[Expr, ...]:
        return tuple(bed_field(bed, at, susceptibility, math("ADD", seed, index + 1.0)) for index, bed in enumerate(beds))

    wear = math("MULTIPLY", exposure, math("SUBTRACT", 1.0, protection, clamp=True), clamp=True)
    susceptibility = susceptibility_at(position_m)
    bed_masks = bedding_at(position_m, susceptibility)
    bed_mask = strongest(bed_masks)

    def pit(pore: Pore, stream: Scalar, /) -> tuple[Expr, Expr]:
        key = option.of_optional(pore.seed).default_value(stream)
        site = marked_sites(position_m, pore.pitch_m, seed=key, jitter=pore.jitter)
        local = susceptibility_at(site.position)
        weak = strongest(bedding_at(site.position, local))
        probability = mixed(local, *pore.occupancy) * mixed(weak, math("SUBTRACT", 1.0, pore.bed_bias), 1.0) + math("MULTIPLY", weak, pore.bed_increment)
        cluster = option.of_optional(pore.cluster_pitch_m).map(lambda pitch: profile(metric_noise(site.position, pitch, seed=math("ADD", key, 1.0)), susceptibility_range)).default_value(1.0)
        occupancy = unit_factor(probability * mixed(pore.cluster_strength, 1.0, cluster))
        birth = site.marks["Red"] < occupancy
        age = profile(wear, (site.marks["Red"] / occupancy, 1.0)) * birth
        shaped = option.of_optional(pore.shape).map(lambda shape: vector("LENGTH", shape(site.offset_m)))
        match pore.radius_m:
            case None:
                radii, distance, support = pore.radius, shaped.map(lambda length: length / site.support_m * site.support).default_value(site.distance), site.support
            case radii:
                distance, support = shaped.default_value(site.distance_m), site.support_m
        marked = mixed(site.marks["Green"] ** pore.radius_distribution, *radii) * mixed(pore.cluster_growth, 1.0, cluster)
        radius = math("MINIMUM", math("MAXIMUM", marked, 0.0), support) * mixed(age, math("SUBTRACT", 1.0, pore.radius_growth, clamp=True), 1.0)
        cell_pitch = math("DIVIDE", site.support_m, site.support)
        turbulence = metric_noise(position_m, cell_pitch * 0.32, seed=math("ADD", key, 2.0), detail=2.0)
        intrusion = radius - distance + (2.0 * turbulence - 1.0) * radius * pore.irregularity
        lip = radius * pore.lip_fraction
        active = transition_above(site.support - site.distance, site.support * pore.lip_fraction) * age
        mouth = transition_above(intrusion, lip) * active
        depth = profile(intrusion, (0.0, radius)) * active * mixed(site.marks["Blue"], *pore.depth_m)
        return mouth, depth

    pore_fields = tuple(pit(pore, math("SUBTRACT", seed, 3.0 * (index + 2))) for index, pore in enumerate(pores))
    pore_mask = strongest(mouth for mouth, _ in pore_fields)
    losses = tuple((bed.coarse, mask * bed.depth_m * wear) for bed, mask in zip(beds, bed_masks, strict=True)) + tuple(
        (pore.coarse, depth) for pore, (_, depth) in zip(pores, pore_fields, strict=True)
    )
    coarse_loss = strongest(depth for coarse, depth in losses if coarse)
    residual_loss = math("SUBTRACT", strongest(depth for _, depth in losses), coarse_loss)
    remaining_grain = 1.0 - math("MULTIPLY", math("MAXIMUM", math("MULTIPLY", bed_mask, wear), pore_mask), grain_loss, clamp=True)
    grain = mixed(remaining_grain, 0.5, metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, -1.0)))
    residual = (grain - 0.5) * grain_height_m + remaining_grain * micro_height_m - residual_loss
    return Geology(bedding=bed_mask, pores=pore_mask, grain=grain, coarse_m=math("MULTIPLY", coarse_loss, -1.0), residual_m=residual, susceptibility=susceptibility)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bed", "Geology", "Pore", "bed_field", "bedding", "geology"]
