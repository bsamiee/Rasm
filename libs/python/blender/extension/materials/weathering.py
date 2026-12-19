"""Metric geological fields and porous OpenPBR weathering."""

from collections.abc import Callable, Iterable
from functools import reduce
from itertools import product, starmap
from math import hypot, sqrt, tau
from typing import Annotated, Literal

import bpy
from expression import option
import msgspec

from rasm.blender.materials.closures import shading_vector, unit_factor
from rasm.blender.materials.surfaces import Coat, Orientation, SurfaceFields
from rasm.blender.materials.transport import TransportField
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.stock import StockInput
from rasm.blender.nodes.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from rasm.blender.nodes.textures import MapRange, Noise, Voronoi, WhiteNoise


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
    displacement = distortion or (0.0, 0.0, 0.0)
    match pitch_m:
        case Expr():
            pitch = pitch_m
        case _:
            pitch = xyz(*pitch_m)

    def isolated(center: Expr, midpoint: Scalar, /, *axes: Literal["X", "Y", "Z"]) -> Expr:
        outermost = strongest(abs(math("FRACT", center[axis]) - midpoint) for axis in axes)
        return (1.0 - 0.5 * randomness - outermost) * 0.5

    site_m: Expr | PeriodicChart
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height):
            columns, rows = (math("MAXIMUM", math("ROUND", circumference / cell_pitch), 1.0) for circumference, cell_pitch in ((width, pitch["X"]), (height, pitch["Z"])))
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

            neighbors = ((i, j) for i, j in product(range(-2, 3), repeat=2) if abs(i) + abs(j) < 4)
            squared, center = reduce(nearer, starmap(candidate, neighbors))
            scale = vector("DIVIDE", (width, height, 1.0), counts)
            site_m = msgspec.structs.replace(position_m, uv=(cell + center) / counts)
            offset = (local - center) * scale
            distance = math("SQRT", squared)
            support = isolated(center, 0.5, "X", "Y")
            minimum_pitch = math("MINIMUM", scale["X"], scale["Y"])
            marking = address(cell + vector("FLOOR", center)), 1.0
        case Expr():
            sample = (position_m + displacement) / pitch + shift
            distance = Voronoi(scale=1.0).node(sample, socket="Distance", linked={Voronoi.randomness: randomness}.get)
            center = distance.at("Position", bpy.types.NodeSocketVector)
            site_m = (center - shift) * pitch
            offset = (sample - center) * pitch
            minimum_pitch = math("MINIMUM", pitch["X"], math("MINIMUM", pitch["Y"], pitch["Z"]))
            support = isolated(center, 0.5 * randomness, "X", "Y", "Z")
            marking = vector("FLOOR", center), math("ADD", seed, 1.0)
    return MarkedSite(
        position=site_m,
        distance=distance,
        distance_m=vector("LENGTH", offset),
        offset_m=offset,
        support=support,
        support_m=support * minimum_pitch,
        marks=WhiteNoise(noise_dimensions="4D").node(*marking, socket="Color", socket_type=bpy.types.NodeSocketColor),
    )


def profile(value: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Remaps a range to zero to one with zero slope at either end."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP").node(value, socket="Result", linked={MapRange.from_min: lower, MapRange.from_max: upper}.get)


def transition_above(value: Scalar, width: Scalar, /) -> Expr:
    return mixed(math("GREATER_THAN", width, 0.0), math("GREATER_THAN", value, 0.0), profile(value, (0.0, width)))


def geometry_mask(name: str, /) -> Expr:
    """Reads the scalar value of a geometry attribute, with zero for a missing attribute."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket="Fac")


def transport_inputs(prefix: str, /) -> dict[str, Expr]:
    """Binds the fields of a mesh transport exposure to the porous material inputs."""
    return {
        port: geometry_mask(f"{prefix}_{field}")
        for port, field in (
            ("film_m", TransportField.FILM),
            ("pore_saturation", TransportField.ABSORBED),
            ("pore_solute_kg_m2", TransportField.PORE_SOLUTE),
            ("residue_kg_m2", TransportField.RESIDUE),
            ("flow_speed_m_s", TransportField.VELOCITY),
        )
    } | {"flow_direction": geometry_mask(f"{prefix}_{TransportField.DIRECTION}").at("Vector", bpy.types.NodeSocketVector)}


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


type Factor = Annotated[Scalar, bpy.types.NodeSocketFloatFactor]
type Ior = Annotated[Scalar, msgspec.Meta(ge=1.0, le=3.0)]
type Color = Annotated[Term, bpy.types.NodeSocketColor]


def _transmittance(loading_kg_m2: Scalar, extinction_m2_kg: Term, /) -> Expr:
    """Computes absorption from the mass of material traversed per unit area."""
    depth = vector("SCALE", vector("MAXIMUM", extinction_m2_kg, 0.0), math("MAXIMUM", loading_kg_m2, 0.0))
    red, green, blue = (math("EXPONENT", -depth[axis]) for axis in ("X", "Y", "Z"))
    return rgba(red, green, blue)


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "substrate": ("matrix_color", "grain_color", "grain_pattern", "bed_mask", "pore_mask", "roughness", "pore_roughness", "pore_darkening", "diffuse_roughness", "substrate_ior"),
        "water": (
            "film_m",
            "pore_saturation",
            "film_relief_m",
            "wet_darkening",
            "damp_roughness_shift",
            "coat_roughness",
            "coat_ior",
            "flow_direction",
            "flow_anisotropy",
            "flow_speed_m_s",
            "flow_reference_m_s",
            "suspended_kg_m3",
            "suspended_extinction_m2_kg",
        ),
        "residue": (
            "pore_solute_kg_m2",
            "pore_extinction_m2_kg",
            "residue_kg_m2",
            "residue_cover_kg_m2",
            "residue_density_kg_m3",
            "residue_color",
            "residue_roughness",
            "deposit",
            "crystal_pitch_m",
            "crystal_cluster_m",
            "crystal_aspect",
            "seed",
        ),
        "relief": ("erosion_m", "microrelief_m", "coarse_bump", "meters_per_unit", "filter_width"),
    },
)
def porous(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    *,
    matrix_color: Color = (0.5, 0.5, 0.5, 1.0),
    grain_color: Color = (0.58, 0.58, 0.58, 1.0),
    grain_pattern: Factor = 0.5,
    bed_mask: Factor = 0.0,
    pore_mask: Factor = 0.0,
    roughness: Factor = 0.57,
    pore_roughness: Factor = 0.87,
    pore_darkening: Factor = 0.09,
    diffuse_roughness: Annotated[Scalar, StockInput(node=bpy.types.ShaderNodeBsdfOpenPBR, input="Base Diffuse Roughness")] = 0.16,
    substrate_ior: Ior = 1.52,
    film_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0,
    pore_saturation: Factor = 0.0,
    film_relief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0)] = 0.000025,
    wet_darkening: Factor = 0.32,
    damp_roughness_shift: Scalar = 0.0,
    coat_roughness: Factor = 0.11,
    coat_ior: Ior = 1.333,
    flow_direction: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    flow_anisotropy: Factor = 0.24,
    flow_speed_m_s: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0,
    flow_reference_m_s: Annotated[Scalar, msgspec.Meta(gt=0.0)] = 0.10,
    suspended_kg_m3: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0,
    suspended_extinction_m2_kg: Annotated[Term, bpy.types.NodeSocketVector] = (130.0, 260.0, 520.0),
    pore_solute_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0,
    pore_extinction_m2_kg: Annotated[Term, bpy.types.NodeSocketVector] = (100.0, 100.0, 100.0),
    residue_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.0,
    residue_cover_kg_m2: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.004,
    residue_density_kg_m3: Annotated[Scalar, msgspec.Meta(gt=0.0)] = 1200.0,
    residue_color: Color = (0.93, 0.89, 0.79, 1.0),
    residue_roughness: Factor = 0.82,
    deposit: Factor = 0.0,
    crystal_pitch_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(gt=0.0)] = 0.00028,
    crystal_cluster_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(gt=0.0)] = 0.005,
    crystal_aspect: Annotated[Scalar, msgspec.Meta(ge=0.0)] = 0.12,
    seed: Scalar = 0.0,
    erosion_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0,
    microrelief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0,
    coarse_bump: Factor = 0.0,
    meters_per_unit: Scalar = 1.0,
    filter_width: Annotated[Scalar, StockInput(node=bpy.types.ShaderNodeBump, input="Filter Width")] = 0.1,
) -> dict[str, Term]:
    """Shades porous stock from independently measurable water and residue.

    Film depth is relative to the local mean substrate. Its leveling scale
    controls whether water follows relief or floods the valleys around it.
    Pore saturation darkens the stock. Retained pore solute stains it according
    to RGB mass extinction. Exposed residue grows separately as faceted relief
    using the supplied bulk density, aspect and clustering scale. Residue cover
    gives the areal loading for half opacity in a uniform coating. Painted
    deposit adds coverage without relief. The suspended tint accounts for
    both traversals of the water coat at normal incidence. Flow speed sets
    directionality relative to its half-response speed in meters per second.

    Returns:
        The surface, unlit fields, signed substrate and residue relief, and
        independently bakeable wet and residue coverage.
    """
    recess = math("MAXIMUM", bed_mask, pore_mask)
    bulk_m = math("DIVIDE", math("MAXIMUM", residue_kg_m2, 0.0), residue_density_kg_m3)
    clusters = metric_noise(position_m, crystal_cluster_m, seed=seed)
    cells = (position_m + vector("SCALE", clusters.at("Color", bpy.types.NodeSocketColor), crystal_cluster_m)) / crystal_pitch_m
    distance = Voronoi(scale=1.0, distance="CHEBYCHEV", randomness=0.0).node(cells, socket="Distance")
    rank = 1.0 - (2.0 * distance) ** 3.0
    facet_m = math("MULTIPLY", crystal_pitch_m, crystal_aspect) * (1.0 + clusters * (1.0 - recess))
    occupied = unit_factor(math("SQRT", 2.0 * bulk_m / facet_m))
    crystal_m = math("MAXIMUM", bulk_m - 0.5 * facet_m, 0.0) + facet_m * math("MAXIMUM", rank + occupied - 1.0, 0.0)
    visible_mass = crystal_m * residue_density_kg_m3
    residue = mixed(deposit, visible_mass / (visible_mass + math("MAXIMUM", residue_cover_kg_m2, 0.0)), 1.0)

    residual = math("ADD", microrelief_m, crystal_m)
    film = math("MAXIMUM", film_m, 0.0)
    relief_m = math("MAXIMUM", film_relief_m, 0.0)
    leveling = film / (film + relief_m)
    water_m = math("MAXIMUM", film - leveling * residual, 0.0)
    wet_coverage = water_m / (water_m + relief_m)
    suspension = _transmittance(2.0 * water_m * math("MAXIMUM", suspended_kg_m3, 0.0), suspended_extinction_m2_kg)
    saturation = unit_factor(pore_saturation)
    absorbed_darkening = saturation * wet_darkening
    substrate = mixed(grain_pattern, matrix_color, grain_color) * (1.0 - math("MULTIPLY", pore_mask, pore_darkening)) * (1.0 - absorbed_darkening)
    stain = _transmittance(pore_solute_kg_m2, pore_extinction_m2_kg)
    dry_roughness = mixed(recess, roughness, pore_roughness)
    damp_roughness = math("MULTIPLY_ADD", saturation, damp_roughness_shift, dry_roughness, clamp=True)
    base_roughness = mixed(residue, damp_roughness**4.0, math("POWER", residue_roughness, 4.0)) ** 0.25
    tangent = shading_vector(flow_direction, vector_type="VECTOR", to="WORLD")
    speed = math("MAXIMUM", flow_speed_m_s, 0.0)
    directionality = speed / (speed + flow_reference_m_s) * flow_anisotropy * (vector("LENGTH", tangent) > 0.0)
    return SurfaceFields(
        base_color=mixed(residue, substrate * stain, residue_color),
        roughness=base_roughness,
        diffuse_roughness=diffuse_roughness,
        substrate_ior=substrate_ior,
        height_m=erosion_m,
        residual_m=residual,
        coat=Coat(
            weight=wet_coverage,
            roughness=mixed(leveling, base_roughness, coat_roughness),
            ior=coat_ior,
            height_m=math("ADD", erosion_m, residual + water_m),
            color=suspension,
            orientation=Orientation.from_tangent(tangent, directionality),
        ),
    ).outputs(meters_per_unit, coarse_bump=coarse_bump, filter_width=filter_width) | {
        "bedding": bed_mask,
        "pores": pore_mask,
        "absorbed_darkening": absorbed_darkening,
        "wet_coverage": wet_coverage,
        "water_depth_m": water_m,
        "pore_transmittance": stain,
        "residue_coverage": residue,
        "residue_bulk_m": bulk_m,
        "residue_height_m": crystal_m,
        "suspension_transmittance": suspension,
    }


__all__ = [
    "Bed",
    "Color",
    "Factor",
    "Geology",
    "Ior",
    "MarkedSite",
    "PeriodicChart",
    "Pore",
    "bedding",
    "geology",
    "geometry_mask",
    "marked_sites",
    "metric_noise",
    "periodic_coordinates",
    "porous",
    "profile",
    "transport_inputs",
]
