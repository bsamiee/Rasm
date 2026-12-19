"""Metric geological fields and porous OpenPBR weathering."""

from collections.abc import Callable, Iterable
from functools import reduce
from itertools import product, starmap
from math import hypot, sqrt, tau
from typing import Annotated

import bpy
from expression import option
import msgspec

from ..nodes.groups import grouped
from ..nodes.stock import StockInput
from ..nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from ..nodes.textures import MapRange, Noise, Voronoi, WhiteNoise
from .surfaces import relief, SurfaceFields


class PeriodicChart(msgspec.Struct, frozen=True, kw_only=True):
    """A repeating metric rectangle with bedding along an integer UV winding."""

    uv: Expr
    width_m: float
    height_m: float
    winding: tuple[int, int] = (0, 1)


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


class MarkedSite(msgspec.Struct, frozen=True, kw_only=True):
    """Nearest feature with independent marks and a conservative isolated support."""

    position: Expr | PeriodicChart
    distance: Expr
    distance_m: Expr
    offset_m: Expr
    support: Expr
    support_m: Expr
    marks: Expr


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


def periodic_coordinates(uv: Expr, width_m: Scalar, height_m: Scalar, /) -> tuple[Expr, Expr]:
    """Embeds a metric chart in the four coordinates of a torus."""

    def circle(turns: Expr, circumference: Scalar, /) -> tuple[Expr, Expr]:
        angle = math("FRACT", turns) * tau
        radius = math("DIVIDE", circumference, tau)
        return radius * math("COSINE", angle), radius * math("SINE", angle)

    x, y = circle(uv["X"], width_m)
    z, w = circle(uv["Y"], height_m)
    return xyz(x, y, z), w


def metric_noise(position_m: Expr | PeriodicChart, pitch_m: Scalar, /, *, seed: Scalar = 0.0, detail: float = 1.0) -> Expr:
    """Samples metric fractal noise with an independently translated position stream."""
    shift = vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height):
            point, w = periodic_coordinates(uv, width, height)
            return Noise(noise_dimensions="4D", detail=detail, scale=1.0).node(point / pitch_m + shift, w / pitch_m)
        case Expr():
            return Noise(detail=detail, scale=1.0).node(position_m / pitch_m + shift)


def marked_sites(position_m: Expr | PeriodicChart, pitch_m: tuple[float, float, float] | Expr, /, *, seed: Scalar = 0.0, jitter: Scalar = 0.54, distortion: Term | None = None) -> MarkedSite:
    """Samples stable solid or planar periodic sites at positive anisotropic pitches.

    Distance and support are in cell units. On a chart, the X and Z pitches
    determine the integer repeat counts and the achieved spacing in each axis.
    Distortion is a metric coordinate offset evaluated before the site lookup.

    Returns:
        The winning site in the input domain, its distance and stable marks.
    """
    shift = vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    randomness = math("MULTIPLY", jitter, 1.0, clamp=True)
    support = 0.5 * (1.0 - randomness)
    displacement = distortion or (0.0, 0.0, 0.0)
    match pitch_m:
        case Expr():
            pitch = pitch_m
        case _:
            pitch = xyz(*pitch_m)
    x, y, z = pitch["X"], pitch["Y"], pitch["Z"]
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height, winding=winding):
            columns, rows = (math("MAXIMUM", math("ROUND", circumference / cell_pitch), 1.0) for circumference, cell_pitch in ((width, x), (height, z)))
            counts = xyz(columns, rows, 1.0)
            sample = uv + vector("DIVIDE", displacement, (width, height, 1.0))
            at = xyz(math("FRACT", sample["X"]) * columns, math("FRACT", sample["Y"]) * rows)
            cell = vector("FLOOR", at)
            local = at - cell

            def address(index: Expr, /) -> Expr:
                return xyz(index["X"] % columns, index["Y"] % rows, seed)

            def candidate(i: int, j: int, /) -> tuple[Expr, Expr]:
                delta = (float(i), float(j), 0.0)
                jitter_marks = WhiteNoise().node(address(cell + delta), socket="Color", socket_type=bpy.types.NodeSocketColor)
                center = xyz(mixed(randomness, 0.5, jitter_marks["Red"]), mixed(randomness, 0.5, jitter_marks["Green"])) + delta
                offset = local - center
                return vector("DOT_PRODUCT", offset, offset), center

            def nearer(a: tuple[Expr, Expr], b: tuple[Expr, Expr], /) -> tuple[Expr, Expr]:
                return math("MINIMUM", a[0], b[0]), mixed(b[0] < a[0], a[1], b[1])

            squared, center = reduce(nearer, starmap(candidate, product(range(-2, 3), repeat=2)))
            scale = vector("DIVIDE", (width, height, 1.0), counts)
            offset = (local - center) * scale
            return MarkedSite(
                position=PeriodicChart(uv=(cell + center) / counts, width_m=width, height_m=height, winding=winding),
                distance=math("SQRT", squared),
                distance_m=vector("LENGTH", offset),
                offset_m=offset,
                support=support,
                support_m=support * math("MINIMUM", scale["X"], scale["Y"]),
                marks=WhiteNoise(noise_dimensions="4D").node(address(cell + vector("FLOOR", center)), 1.0, socket="Color", socket_type=bpy.types.NodeSocketColor),
            )
        case Expr():
            sample = position_m + displacement
            distance = Voronoi(scale=1.0).node(sample / pitch + shift, socket="Distance", linked={Voronoi.randomness: randomness}.get)
            center = distance.at("Position", bpy.types.NodeSocketVector)
            site_m = (center - shift) * pitch
            offset = sample - site_m
            minimum_pitch = math("MINIMUM", x, math("MINIMUM", y, z))
            marks = WhiteNoise(noise_dimensions="4D").node(vector("FLOOR", center), math("ADD", seed, 1.0), socket="Color", socket_type=bpy.types.NodeSocketColor)
            return MarkedSite(position=site_m, distance=distance, distance_m=vector("LENGTH", offset), offset_m=offset, support=support, support_m=support * minimum_pitch, marks=marks)


def profile(value: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Remaps a range to zero to one with zero slope at either end."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP").node(value, socket="Result", linked={MapRange.from_min: lower, MapRange.from_max: upper}.get)


def transition_above(value: Scalar, width: Scalar, /) -> Expr:
    return mixed(math("GREATER_THAN", width, 0.0), math("GREATER_THAN", value, 0.0), profile(value, (0.0, width)))


def geometry_mask(name: str, /) -> Expr:
    """Reads a geometry attribute as coverage, with zero for a missing attribute."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket="Fac")


def bedding(distance: Scalar, period: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Profiles distance to the nearest repeated bed, in any consistent unit."""
    lower, upper = transition
    separation = math("PINGPONG", distance, math("MULTIPLY", period, 0.5))
    return transition_above(math("SUBTRACT", upper, separation), math("SUBTRACT", upper, lower))


def strongest(fields: Iterable[Scalar], /) -> Scalar:
    values = iter(fields)
    return reduce(lambda a, b: math("MAXIMUM", a, b), values, next(values, 0.0))


def bed_field(bed: Bed, position_m: Expr | PeriodicChart, susceptibility: Expr, stream: Scalar, /) -> Expr:
    seed = option.of_optional(bed.seed).default_value(stream)
    warp = (metric_noise(position_m, bed.spacing_m, seed=seed) - 0.5) * bed.warp_m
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
    at = phase + warp * cells_per_meter + bed.phase
    cell = math("FLOOR", at + 0.5)
    jitter = math("MULTIPLY", bed.jitter, 1.0, clamp=True)
    extent = option.of_optional(bed.extent).map(lambda field: field(position_m)).default_value(1.0)
    reach = max(1, bed.neighboring)

    def seam(index: Expr, /) -> Expr:
        marks = WhiteNoise().node(xyz(address(index), seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
        offset = WhiteNoise().node(xyz(address(index), seed, 1.0))
        center = index + (offset - 0.5) * jitter
        width = math("MAXIMUM", math("MINIMUM", mixed(marks["Green"], *bed.half_width_m) * cells_per_meter, float(reach)), 0.0)
        presence = transition_above(coverage - marks["Red"], math("MINIMUM", bed.coverage_feather, 1.0 - marks["Red"]))
        return profile(width - abs(at - center), (0.0, width)) * presence

    return math("MULTIPLY", strongest(seam(cell + offset) for offset in range(-reach, reach + 1)), extent) * susceptibility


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
    through radius. Pore depth scales linearly with wear independent of aperture.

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
        clusters = option.of_optional(pore.cluster_pitch_m).map(lambda pitch: profile(metric_noise(site.position, pitch, seed=math("ADD", key, 1.0)), susceptibility_range))
        birth = site.marks["Red"] < math("MULTIPLY", probability, clusters.map(lambda value: mixed(pore.cluster_strength, 1.0, value)).default_value(1.0))
        shaped = option.of_optional(pore.shape).map(lambda shape: vector("LENGTH", shape(site.offset_m)))
        match pore.radius_m:
            case None:
                radii, distance, support = pore.radius, shaped.map(lambda length: length / site.support_m * site.support).default_value(site.distance), site.support
            case radii:
                distance, support = shaped.default_value(site.distance_m), site.support_m
        marked = math("MAXIMUM", math("MINIMUM", mixed(site.marks["Green"] ** pore.radius_distribution, *radii), support), 0.0)
        radius = marked * mixed(wear, math("SUBTRACT", 1.0, pore.radius_growth, clamp=True), 1.0)
        cell_pitch = math("DIVIDE", site.support_m, site.support)
        turbulence = metric_noise(position_m, cell_pitch * 0.32, seed=math("ADD", key, 2.0), detail=2.0)
        intrusion = radius - distance + (2.0 * turbulence - 1.0) * radius * pore.irregularity
        lip = radius * pore.lip_fraction
        bounded = transition_above(site.support - site.distance, site.support * pore.lip_fraction) * birth
        mouth = transition_above(intrusion, lip) * bounded * wear
        depth = profile(intrusion, (0.0, radius)) * bounded * mixed(site.marks["Blue"], *pore.depth_m) * wear
        return mouth, depth

    pore_fields = tuple(pit(pore, math("ADD", seed, len(beds) + index + 1.0)) for index, pore in enumerate(pores))
    pore_mask = strongest(mouth for mouth, _ in pore_fields)
    losses = (*((bed.coarse, mask * bed.depth_m * wear) for bed, mask in zip(beds, bed_masks, strict=True)), *((pore.coarse, depth) for pore, (_, depth) in zip(pores, pore_fields, strict=True)))
    coarse_loss = strongest(depth for coarse, depth in losses if coarse)
    fine_loss = strongest(depth for coarse, depth in losses if not coarse)
    residual_loss = math("MAXIMUM", math("SUBTRACT", fine_loss, coarse_loss), 0.0)
    remaining_grain = 1.0 - math("MAXIMUM", math("MULTIPLY", bed_mask, wear), pore_mask) * grain_loss
    grain = mixed(remaining_grain, 0.5, metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, -1.0)))
    texture = metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, -2.0)) - 0.5
    grain_m = remaining_grain * (texture * grain_height_m + micro_height_m)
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
            "dry_color",
            "dry_roughness",
            "dry_fields",
        ),
        "deposition": ("deposit", "deposit_color", "deposit_roughness", "deposit_wet_darkening"),
        "relief": ("erosion_m", "microrelief_m", "micro_height_m", "coarse_bump", "meters_per_unit", "filter_width"),
        "water": (
            "moisture",
            "protection",
            "absorbed",
            "film",
            "matrix_uptake",
            "wet_darkening",
            "damp_roughness_shift",
            "matrix_retention",
            "coat_start",
            "coat_full",
            "wet_coat",
            "coat_roughness",
            "coat_ior",
            "coat_relief",
        ),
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
    dry_color: Color = (0.5, 0.5, 0.5, 1.0),
    dry_roughness: Factor = 0.57,
    dry_fields: Factor = 0.0,
    deposit: Factor = 0.0,
    deposit_color: Color = (1.0, 1.0, 1.0, 1.0),
    deposit_roughness: Factor = 0.78,
    deposit_wet_darkening: Factor = 0.0,
    micro_height_m: Scalar = 0.0,
    coarse_bump: Factor = 0.0,
    meters_per_unit: Scalar = 1.0,
    filter_width: Annotated[float, StockInput(node=bpy.types.ShaderNodeBump, input="Filter Width")] = 0.1,
    moisture: Factor = 0.0,
    protection: Factor = 0.0,
    absorbed: Scalar = -1.0,
    film: Scalar = -1.0,
    matrix_uptake: Factor = 0.34,
    wet_darkening: Factor = 0.32,
    damp_roughness_shift: Scalar = 0.0,
    matrix_retention: Factor = 0.8,
    coat_start: Factor = 0.25,
    coat_full: Factor = 0.65,
    wet_coat: Factor = 1.0,
    coat_roughness: Factor = 0.13,
    coat_ior: Ior = 1.333,
    coat_relief: Factor = 0.1,
) -> dict[str, Term]:
    """Binds independent substrate, deposit and liquid responses to native OpenPBR.

    Dry Fields blends from matrix and grain controls to authored color and
    roughness. Absorbed saturation and surface film accept normalized values.
    A negative value derives that quantity from moisture.
    Coarse Bump partitions signed metric height between bump and displacement.
    Connect Displacement in Blender's Displacement Only mode.

    Returns:
        The closure, displacement, independent normals and unlit surface fields.
    """
    porosity = math("MULTIPLY_ADD", bed_mask, bedding_porosity, math("MULTIPLY", rock_susceptibility, matrix_porosity), clamp=True)
    porosity = mixed(math("MULTIPLY", pore_mask, pore_porosity), porosity, 1.0)
    available = math("MULTIPLY", moisture, math("SUBTRACT", 1.0, protection, clamp=True))
    uptake = mixed(math("GREATER_THAN", absorbed, -0.5), available * mixed(porosity, matrix_uptake, 1.0), math("MULTIPLY", absorbed, 1.0, clamp=True))
    retained = mixed(math("GREATER_THAN", film, -0.5), available * mixed(pore_mask, matrix_retention, 1.0), math("MULTIPLY", film, 1.0, clamp=True))
    coverage = transition_above(retained - coat_start, math("SUBTRACT", coat_full, coat_start))
    coat_weight = math("MULTIPLY", coverage, wet_coat)
    matrix = mixed(grain_pattern, matrix_color, grain_color) * (1.0 - math("MULTIPLY", pore_mask, pore_darkening))
    substrate_color = mixed(dry_fields, matrix, dry_color) * (1.0 - uptake * wet_darkening)
    deposit_base = math("MULTIPLY", retained, deposit_wet_darkening)
    base_color = mixed(deposit, substrate_color, deposit_color * (1.0 - deposit_base))
    substrate_roughness = mixed(dry_fields, mixed(porosity, dense_roughness, porous_roughness), dry_roughness)
    roughness = mixed(deposit, math("MULTIPLY_ADD", uptake, damp_roughness_shift, substrate_roughness, clamp=True), deposit_roughness)
    residual = math("ADD", microrelief_m, micro_height_m)
    coarse_normal = math("MULTIPLY", erosion_m, coarse_bump)
    normal, displaced = relief(meters_per_unit, bump_m=residual + coarse_normal, displacement_m=math("SUBTRACT", erosion_m, coarse_normal), filter_width=filter_width)
    coat_normal, _ = relief(meters_per_unit, bump_m=coarse_normal + residual * coat_relief, filter_width=filter_width)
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


__all__ = ["Bed", "Geology", "MarkedSite", "PeriodicChart", "Pore", "bedding", "geology", "geometry_mask", "marked_sites", "metric_noise", "periodic_coordinates", "porous", "profile"]
