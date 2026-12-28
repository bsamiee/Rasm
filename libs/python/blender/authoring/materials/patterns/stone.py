"""Deposited limestone and recrystallized marble in metric stock coordinates."""

from math import tau
from typing import Annotated

import bpy
import msgspec

from rasm.materials.patterns.fields import marked_sites, metric_noise, profile, transition_above
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor
from rasm.nodes.expressions.terms import Expr, math, mixed, rotated, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import Voronoi, WhiteNoise
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type Length = Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0)]
type Direction = Annotated[Term, bpy.types.NodeSocketVectorDirection]
type Translation = Annotated[Term, bpy.types.NodeSocketVectorTranslation]


class Stock(msgspec.Struct, frozen=True, kw_only=True):
    """Place of the cut in the quarried block."""

    offset_m: Translation = (0.0, 0.0, 0.0)
    seed: Scalar = 0.0
    meters_per_unit: Scalar = 1.0


class Deposition(msgspec.Struct, frozen=True, kw_only=True):
    """Attitude, spacing and relief of the beds."""

    bedding_axis: Direction = (0.0, 0.0, 1.0)
    bedding_strike: Direction = (1.0, 0.0, 0.0)
    bed_spacing_m: Length = 0.038
    crossbed_dip: Annotated[Scalar, bpy.types.NodeSocketFloatAngle] = tau * 13.0 / 360.0
    bed_relief_m: Length = 0.00056


class Bioclasts(msgspec.Struct, frozen=True, kw_only=True):
    """Shells, ooids and the molds they leave."""

    fossil_pitch_m: Length = 0.00234
    fossil_radius_m: Length = 0.00118
    fossil_abundance: Factor = 0.84
    ooid_fraction: Factor = 0.07
    mold_fraction: Factor = 0.19
    mold_depth_m: Length = 0.00075


class LimestoneFinish(msgspec.Struct, frozen=True, kw_only=True):
    """Dressing of the cut face and the grain it leaves."""

    honing: Factor = 0.35
    grain_pitch_m: Length = 0.00057
    grain_relief_m: Length = 0.000075
    coarse_bump: Factor = 0.0


class LimestoneMinerals(msgspec.Struct, frozen=True, kw_only=True):
    """Colors of the mineral phases."""

    matrix_color: Color = (0.49, 0.40, 0.30, 1.0)
    clast_color: Color = (0.76, 0.68, 0.55, 1.0)
    seam_color: Color = (0.37, 0.28, 0.19, 1.0)


class Foliation(msgspec.Struct, frozen=True, kw_only=True):
    """Attitude and folding of the bands."""

    axis: Direction = (0.0, 0.0, 1.0)
    strike: Direction = (1.0, 0.0, 0.0)
    band_spacing_m: Length = 0.082
    fold_wavelength_m: Length = 0.48
    fold_amplitude_m: Length = 0.062


class Fractures(msgspec.Struct, frozen=True, kw_only=True):
    """Older veins, their aperture, reach and offset."""

    fracture_axis: Direction = (0.67, 0.31, 0.67)
    fracture_strike: Direction = (1.0, 0.0, 0.0)
    vein_spacing_m: Length = 0.19
    vein_width_m: Length = 0.0084
    fracture_reach_m: Length = 0.92
    fracture_throw_m: Translation = (0.010, 0.002, -0.012)
    vein_relief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0


class Crosscuts(msgspec.Struct, frozen=True, kw_only=True):
    """Younger veins that cut the older ones."""

    crosscut_axis: Direction = (-0.62, 0.34, 0.70)
    crosscut_strike: Direction = (1.0, 0.0, 0.0)
    crosscut_spacing_m: Length = 0.13
    crosscut_width_m: Length = 0.0028
    crosscut_reach_m: Length = 0.56


class MarbleFinish(msgspec.Struct, frozen=True, kw_only=True):
    """Dressing of the cut face and the grain it leaves."""

    polish: Factor = 0.63
    grain_pitch_m: Length = 0.00022
    grain_relief_m: Length = 0.000018
    coarse_bump: Factor = 0.0


class MarbleMinerals(msgspec.Struct, frozen=True, kw_only=True):
    """Colors of the mineral phases."""

    matrix_color: Color = (0.79, 0.77, 0.72, 1.0)
    impurity_color: Color = (0.13, 0.15, 0.16, 1.0)
    vein_color: Color = (0.31, 0.23, 0.15, 1.0)
    scatter_distance_m: Length = 0.00035


# --- [OPERATIONS] -----------------------------------------------------------------------


def bedding(distance: Scalar, period: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Profiles distance to the nearest repeated bed, in any consistent unit."""
    lower, upper = transition
    separation = math("PINGPONG", distance, math("MULTIPLY", period, 0.5))
    return transition_above(math("SUBTRACT", upper, separation), math("SUBTRACT", upper, lower))


@grouped(kind=bpy.types.ShaderNodeTree)
def limestone(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    stock: Stock = Stock(),
    deposition: Deposition = Deposition(),
    bioclasts: Bioclasts = Bioclasts(),
    finish: LimestoneFinish = LimestoneFinish(),
    minerals: LimestoneMinerals = LimestoneMinerals(),
) -> dict[str, Term]:
    """Sections variable-thickness crossbeds with shells, ooids, cement and molds.

    Supply metric rest coordinates relative to the block datum. Stock Offset
    advances the cut within that block, and Bedding Axis and Bedding Strike
    set a right-handed frame. Fossil Radius caps the long semiaxis of each
    clast. Ooid Fraction allocates abundance between independently placed
    shells and ooids. Honing varies from split to honed.

    Returns:
        The cut surface, displacement, grain and pore fields, and transport properties.
    """
    at = _frame(position_m + stock.offset_m, deposition.bedding_axis, deposition.bedding_strike)
    set_pitch = math("MULTIPLY", deposition.bed_spacing_m, 3.2)

    def deposited(point: Expr, /) -> Expr:
        strike = xyz(point["X"] * 0.92, point["Y"] * 1.24)
        scour = metric_noise(strike, set_pitch * 1.46, seed=stock.seed, detail=1.0)
        return point["Z"] / set_pitch + stock.seed - (scour - 0.5) * 0.95

    phase = deposited(at)
    age, thickness, bed = _strata(phase, stock.seed)
    base = phase - age * thickness
    dip = math("MULTIPLY", deposition.crossbed_dip, mixed(bed["Green"], 0.32, 1.45))
    azimuth = mixed(bed["Blue"], -0.36, 0.36) * tau
    lateral = vector("DOT_PRODUCT", at, xyz(math("COSINE", azimuth), math("SINE", azimuth)))
    lamina_pitch = math("MULTIPLY", deposition.bed_spacing_m, mixed(bed["Green"], 0.34, 0.88))
    lamina_depth = age * thickness * set_pitch * math("COSINE", dip) - lateral * math("SINE", dip) + bed["Blue"] * lamina_pitch
    interior = profile(math("MINIMUM", age, 1.0 - age), (0.009, 0.056))
    lamina = interior * bedding(lamina_depth, lamina_pitch, (lamina_pitch * 0.014, lamina_pitch * 0.12))
    contact = 1.0 - interior * (1.0 - lamina * 0.48)
    patch = metric_noise(at * (0.63, 0.82, 1.5), set_pitch * 0.34, seed=stock.seed, detail=2.0)
    facies = profile(bed["Red"], (0.23, 0.76))
    shoal = mixed(patch, facies * 0.68, 0.33 + facies * 0.67)
    fossil_pitch = xyz(bioclasts.fossil_pitch_m, bioclasts.fossil_pitch_m, math("MULTIPLY", bioclasts.fossil_pitch_m, 0.86))
    shell = marked_sites(at, fossil_pitch, seed=stock.seed, jitter=0.34)
    shell_age = (deposited(at - shell.offset_m) - base) / thickness
    sort = mixed(facies, 0.51, 1.0) * mixed(shell_age, 1.0, 0.67)
    habit = _marks(shell.address, math("ADD", stock.seed, 2.0))
    radius = math("MINIMUM", shell.support_m * 0.90, math("MULTIPLY", bioclasts.fossil_radius_m, sort) * mixed(shell.marks["Green"] ** 0.58, 0.35, 1.0))
    local = rotated(shell.offset_m / radius, xyz(habit["Red"] * tau, mixed(habit["Green"], -0.68, 0.68), habit["Blue"] * tau), None)
    x, y, z = local["X"], local["Y"], local["Z"]
    bend = z + mixed(habit["Green"], -0.26, 0.26) * (x * x + y * y)
    keel = vector("LENGTH", xyz(x, y * mixed(shell.marks["Blue"], 1.12, 1.73), bend * 2.55))
    fracture = x + y * 0.52 + z * 0.76 - mixed(shell.marks["Blue"], -0.93, -0.42)
    present = shell.marks["Red"] < math("MULTIPLY", bioclasts.fossil_abundance, 1.0 - math("MULTIPLY", bioclasts.ooid_fraction, 1.0)) * mixed(facies, 0.28, 1.0)
    body = profile(math("MINIMUM", 1.0 - keel, fracture), (0.0, 0.16)) * (radius > 0.0) * (shell_age > 0.0) * (shell_age < 1.0) * present
    lost = _marks(shell.address, math("ADD", stock.seed, 3.0))["Red"] < bioclasts.mold_fraction
    molds, fossils = body * lost, body * (1.0 - lost)
    growth = vector("LENGTH", xyz(x + 0.86, y * 1.45, bend * 0.74))
    chambers = bedding(growth, mixed(habit["Blue"], 0.27, 0.48), (0.015, 0.061))
    shell_wall = math("MAXIMUM", chambers * 0.67, profile(keel, (0.63, 0.86)))

    ooid = marked_sites(at, fossil_pitch * 0.61, seed=math("ADD", stock.seed, 5.0), jitter=0.25)
    ooid_radius = math("MINIMUM", ooid.support_m, math("MULTIPLY", bioclasts.fossil_radius_m, 0.52) * mixed(ooid.marks["Green"], 0.43, 1.0))
    cortex = ooid.distance_m / ooid_radius
    ooid_age = (deposited(at - ooid.offset_m) - base) / thickness
    occupied = ooid.marks["Red"] < math("MULTIPLY", bioclasts.fossil_abundance, bioclasts.ooid_fraction) * mixed(facies, 0.47, 1.0)
    ooids = profile(1.0 - cortex, (0.0, 0.20)) * (ooid_radius > 0.0) * (ooid_age > 0.0) * (ooid_age < 1.0) * occupied * (1.0 - body)
    cortex_rings = bedding(cortex, 0.24, (0.014, 0.057))
    skeletal = fossils * mixed(shell_wall, 0.32, 1.0) + ooids * mixed(cortex_rings, 0.53, 1.0)

    dissolution = metric_noise(at, math("MULTIPLY", bioclasts.fossil_pitch_m, 3.6), seed=math("ADD", stock.seed, 7.0), detail=1.0)
    fine = marked_sites(at, xyz(finish.grain_pitch_m, finish.grain_pitch_m, finish.grain_pitch_m), seed=math("ADD", stock.seed, 11.0), jitter=0.48)
    pocket = profile(1.0 - fine.distance_m / fine.support_m, (0.02, 0.71))
    pore_form = pocket * profile(dissolution, (0.48, 0.73)) * (fine.marks["Red"] < mixed(shoal, 0.23, 0.56))
    pores = pore_form * (1.0 - body - ooids)
    cement = 1.0 - body - ooids - pores
    fine_grain = (fine.marks["Green"] - 0.5) * (1.0 - profile(fine.distance, (0.26, 0.68)))
    cement_color = mixed(shoal * 0.45 + fine_grain * 0.18, minerals.matrix_color, minerals.clast_color)
    color = mixed(molds * 0.69 + pores * 0.62 + cement * contact * (0.08 + (1.0 - shoal) * 0.24), mixed(skeletal, cement_color, minerals.clast_color), minerals.seam_color)
    wear = mixed(finish.honing, 1.0, 0.11)
    fields = SurfaceFields(
        base_color=color,
        roughness=mixed(skeletal, mixed(finish.honing, 0.77, 0.38), mixed(finish.honing, 0.56, 0.26)) + 0.11 * (molds + pores),
        substrate_ior=1.55,
        diffuse_roughness=mixed(skeletal, mixed(finish.honing, 0.39, 0.18), 0.11),
        height_m=-wear * (contact * deposition.bed_relief_m + molds * (1.0 - keel) * bioclasts.mold_depth_m),
        residual_m=wear * (fine_grain * cement + skeletal * 0.34 - pores * 1.7) * finish.grain_relief_m,
        slope_variance=(wear * math("DIVIDE", finish.grain_relief_m, finish.grain_pitch_m)) ** 2.0 * mixed(cement, 0.05, 0.14),
    )
    return fields.outputs(stock.meters_per_unit, coarse_bump=finish.coarse_bump) | {
        "bedding": contact,
        "cement": cement,
        "fossils": fossils,
        "ooids": ooids,
        "molds": molds,
        "pores": pores,
        "susceptibility": mixed(cement, 0.15 + 0.65 * (molds + pores), 0.38 + 0.42 * dissolution),
        "permeability": pores + 0.54 * molds + cement * (0.06 + contact * 0.19),
    }


def _frame(point: Expr, axis: Term, strike: Term, /) -> Expr:
    normal = vector("NORMALIZE", axis)
    side = vector("CROSS_PRODUCT", normal, strike)
    fallback = mixed(abs(normal["Z"]) > 0.8, (0.0, 0.0, 1.0), (0.0, 1.0, 0.0))
    across = vector("NORMALIZE", mixed(vector("LENGTH", side) > 0.0, vector("CROSS_PRODUCT", normal, fallback), side))
    along = vector("CROSS_PRODUCT", across, normal)
    return xyz(*(vector("DOT_PRODUCT", point, direction) for direction in (along, across, normal)))


def _marks(address: Expr, stream: Scalar, /) -> Expr:
    return WhiteNoise(noise_dimensions="4D").node(address, stream, socket="Color", socket_type=bpy.types.NodeSocketColor)


def _strata(phase: Expr, seed: Scalar, /) -> tuple[Expr, Expr, Expr]:
    def boundary(index: Expr, /) -> Expr:
        return index + (WhiteNoise().node(xyz(index, seed)) - 0.5) * 0.60

    candidate = math("FLOOR", phase + 0.30)
    index = candidate - (phase < boundary(candidate))
    base, roof = boundary(index), boundary(index + 1.0)
    return (phase - base) / (roof - base), roof - base, _marks(xyz(index), seed)


@grouped(kind=bpy.types.ShaderNodeTree)
def marble(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    stock: Stock = Stock(),
    foliation: Foliation = Foliation(),
    fractures: Fractures = Fractures(),
    crosscuts: Crosscuts = Crosscuts(),
    finish: MarbleFinish = MarbleFinish(),
    minerals: MarbleMinerals = MarbleMinerals(),
) -> dict[str, Term]:
    """Sections folded marble with spar, wall mineralization and late crosscuts.

    Supply a metric rest position in the quarry block frame. Use a common
    stock datum and seed for multiple slabs. Widths are maximum half-apertures
    normal to the local veins, and reach sets the scale of their finite patches.
    Throw is a signed stock-space vector projected onto the older fault plane.

    Returns:
        The cut surface, relief, mineral phases and separate fracture generations.
    """
    block_m = position_m + stock.offset_m
    fold = metric_noise(block_m, foliation.fold_wavelength_m, seed=stock.seed, detail=4.0)
    drag = metric_noise(block_m, foliation.band_spacing_m, seed=math("ADD", stock.seed, 2.0), detail=4.0)
    strain = vector("SUBTRACT", fold.at("Color", bpy.types.NodeSocketColor), 0.5) * 2.0
    shear = vector("SUBTRACT", drag.at("Color", bpy.types.NodeSocketColor), 0.5) * foliation.band_spacing_m
    distorted = block_m + strain * foliation.fold_amplitude_m + shear
    late, late_wall, late_pigment, offset = _fractures(
        _frame(block_m, crosscuts.crosscut_axis, crosscuts.crosscut_strike), crosscuts.crosscut_spacing_m, crosscuts.crosscut_width_m, crosscuts.crosscut_reach_m, math("ADD", stock.seed, 8.0)
    )

    def movement(axis: Term, amount: Expr, /) -> Expr:
        normal = vector("NORMALIZE", axis)
        along = vector("SUBTRACT", fractures.fracture_throw_m, vector("SCALE", normal, vector("DOT_PRODUCT", normal, fractures.fracture_throw_m)))
        return vector("SCALE", along, amount)

    older = distorted + movement(crosscuts.crosscut_axis, offset * math("DIVIDE", crosscuts.crosscut_width_m, fractures.vein_width_m))
    early, wall, pigment, slip = _fractures(_frame(older, fractures.fracture_axis, fractures.fracture_strike), fractures.vein_spacing_m, fractures.vein_width_m, fractures.fracture_reach_m, stock.seed)
    parent = early * (1.0 - late)
    veins = parent + late
    damage = (wall + (1.0 - wall) * late_wall) * (1.0 - veins)
    country = _frame(older + movement(fractures.fracture_axis, slip), foliation.axis, foliation.strike)
    depth = country["Z"]
    age, _, band = _strata(depth / foliation.band_spacing_m + stock.seed, math("ADD", stock.seed, 3.0))
    ribbon = country * (0.37, 0.74, 2.35)
    material = metric_noise(ribbon, foliation.band_spacing_m, seed=math("ADD", stock.seed, 4.0), detail=5.0)
    inclusions = metric_noise(ribbon, fractures.vein_width_m, seed=math("ADD", stock.seed, 5.0), detail=3.0)
    contact = math("MINIMUM", age, 1.0 - age)
    enriched = profile(material + (inclusions - 0.5) * 0.42, (0.41, 0.69))
    wisps = profile(0.21 * enriched - contact, (0.0, 0.145))
    foliated = mixed(wisps, enriched * band["Blue"] * 0.56, mixed(band["Red"], 0.38, 0.91))
    clouds = metric_noise(country, foliation.fold_wavelength_m, seed=math("ADD", stock.seed, 6.0), detail=6.0)
    impurity = foliated + (1.0 - foliated) * profile(clouds + (drag - 0.5) * 0.45, (0.35, 0.72)) * 0.49

    grains = block_m + vector("SCALE", (1.73, 2.24, 1.41), math("MULTIPLY", stock.seed, finish.grain_pitch_m))
    crystal_pitch = xyz(finish.grain_pitch_m, finish.grain_pitch_m, finish.grain_pitch_m)
    crystals = marked_sites(grains, crystal_pitch, jitter=0.82)
    edge = Voronoi(scale=1.0, randomness=0.82, feature="DISTANCE_TO_EDGE").node(grains / crystal_pitch, socket="Distance")
    boundaries = 1.0 - profile(edge, (0.0, 0.074))
    calcite = minerals.matrix_color * mixed(crystals.marks["Green"], 0.93, 1.05)
    host = mixed(impurity, calcite, minerals.impurity_color)
    spar = mixed(pigment, calcite, minerals.vein_color)
    crosscut = mixed(late_pigment * 0.59, calcite, minerals.vein_color)
    color = mixed(late, mixed(early, mixed(damage * 0.46, host, minerals.vein_color), spar), crosscut)
    hand = mixed(finish.polish, 1.0, 0.10)
    differential = hand * finish.grain_relief_m
    susceptibility = impurity + (1.0 - impurity) * (boundaries * 0.19 + damage * 0.42)
    fields = SurfaceFields(
        base_color=color,
        roughness=mixed(finish.polish, 0.43, 0.105) + hand * (0.12 * impurity + 0.08 * damage - 0.054 * veins),
        substrate_ior=1.55,
        diffuse_roughness=mixed(finish.polish, 0.16, 0.025),
        height_m=veins * fractures.vein_relief_m,
        residual_m=differential * (0.38 * (crystals.marks["Green"] - 0.5) - boundaries * (0.24 + impurity * 0.53) - damage * 0.38),
        slope_variance=(differential / finish.grain_pitch_m) ** 2.0 * (0.07 + 0.28 * susceptibility),
        parameters={
            "Subsurface Weight": math("GREATER_THAN", minerals.scatter_distance_m, 0.0) * (1.0 - impurity) * 0.27,
            "Subsurface Color": color,
            "Subsurface Radius": math("DIVIDE", minerals.scatter_distance_m, stock.meters_per_unit),
            "Subsurface Radius Scale": (1.0, 0.84, 0.73, 1.0),
        },
    )
    return fields.outputs(stock.meters_per_unit, coarse_bump=finish.coarse_bump) | {
        "foliation": foliated,
        "veins": veins,
        "parent_vein": parent,
        "daughter_vein": late,
        "grain_boundaries": boundaries,
        "fracture_damage": damage,
        "permeability": (0.018 + 0.11 * damage + 0.052 * foliated + 0.017 * boundaries) * (1.0 - veins * 0.72),
        "susceptibility": susceptibility,
    }


def _fractures(at: Expr, spacing: Scalar, width: Scalar, reach: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr, Expr]:
    """Cut a sheared volume by mineralized sheets with branching crack seals."""
    host = metric_noise(at, spacing, seed=seed, detail=5.0)
    damage = metric_noise(at, width, seed=math("ADD", seed, 1.0), detail=3.0)
    trace = at["Z"] + (host - 0.5) * spacing + (damage - 0.5) * width
    phase = trace / spacing + seed
    nearest = Voronoi(voronoi_dimensions="1D", scale=1.0, randomness=0.72).node((0.0, 0.0, 0.0), phase, socket="W")
    event = _marks(xyz(math("FLOOR", nearest)), seed)
    gap = (phase - nearest) * spacing
    plane = xyz(at["X"], at["Y"], nearest * spacing)
    continuity = metric_noise(plane, reach, seed=seed, detail=3.0)
    shear = metric_noise(plane, spacing, seed=math("ADD", seed, 2.0), detail=4.0)
    active = profile(continuity + (shear - 0.5) * 0.5, (0.30, 0.54))
    support = math("MULTIPLY", spacing, 0.14)
    potential = math("MINIMUM", width, support) * mixed(event["Green"], 0.13, 1.0) * active
    aperture = potential * profile(shear + (damage - 0.5) * 0.5, (0.16, 0.79))
    branch = (shear - 0.5) * support * 2.0
    offset = abs(gap - branch)
    distance = abs(gap)
    fill = profile(aperture - distance, (0.0, aperture * 0.18))
    split = profile(potential * 0.17 - offset, (0.0, potential * 0.12))
    seam = fill + (1.0 - fill) * split * profile(distance, (0.0, aperture))
    border = math("MINIMUM", support, aperture * mixed(event["Red"], 1.0, 4.0))
    wall = profile(border - distance, (0.0, border)) * active
    growth = metric_noise(xyz(plane["X"], plane["Y"], gap * 3.0), width, seed=seed, detail=2.0)
    ribbons = profile(distance / aperture + growth - 0.5, (0.47, 1.0))
    pigment = mixed(ribbons, event["Blue"] * growth, mixed(damage, 0.42, 1.0))
    slip = (gap > 0.0) * active * (1.0 - profile(distance, (0.0, support)))
    return seam, wall, pigment, slip


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["limestone", "marble"]
