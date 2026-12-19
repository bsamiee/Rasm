"""Deposited limestone and recrystallized marble in physical stock coordinates."""

from math import sqrt, tau
from typing import Annotated

import bpy
import msgspec

from rasm.blender.materials.surfaces import SurfaceFields
from rasm.blender.materials.weathering import bedding, Color, Factor, metric_noise, profile
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.blender.nodes.textures import Voronoi, WhiteNoise

type Length = Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0)]


def rotate(point: Expr, axis: Term, angle: Scalar, /) -> Expr:
    return Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        members={"rotation_type": "AXIS_ANGLE"},
        inputs=(("Vector", point), ("Axis", axis), ("Angle", angle)),
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
    )


def orient(point: Expr, axis: Term, /) -> Expr:
    normal = vector("NORMALIZE", axis)
    swing = vector("CROSS_PRODUCT", normal, (0.0, 0.0, 1.0))
    sine = vector("LENGTH", swing)
    return rotate(point, mixed(sine > 0.0, (1.0, 0.0, 0.0), swing), math("ARCTAN2", sine, normal["Z"]))


def cells(point: Expr, pitch_m: Scalar, seed: Scalar, /, *, jitter: float) -> tuple[Expr, Expr, Expr]:
    shift = vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    point_in_cells = point / pitch_m + shift
    bend = metric_noise(point_in_cells, 1.8, detail=0.0).at("Color", bpy.types.NodeSocketColor)
    sample = point_in_cells + vector("SCALE", vector("SUBTRACT", bend, (0.5, 0.5, 0.5)), 0.40)
    nearest = Voronoi(scale=1.0, randomness=jitter).node(sample, socket="Color", socket_type=bpy.types.NodeSocketColor)
    edge = Voronoi(feature="DISTANCE_TO_EDGE", scale=1.0, randomness=jitter).node(sample, socket="Distance")
    return nearest, sample - nearest.at("Position", bpy.types.NodeSocketVector), edge


def sheets(depth_m: Expr, spacing_m: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr]:
    phase = depth_m / spacing_m + seed
    sampler = Voronoi(voronoi_dimensions="1D", scale=1.0, randomness=0.64)
    site = sampler.node((0.0, 0.0, 0.0), phase, socket="Color", socket_type=bpy.types.NodeSocketColor)
    support = math("MULTIPLY", spacing_m, (1.0 - sampler.randomness) * 0.5)
    return (phase - site.at("W", bpy.types.NodeSocketFloat)) * spacing_m, site, support


def ribbon(distance_m: Expr, aperture_m: Expr, /) -> Expr:
    return profile(aperture_m - abs(distance_m), (0.0, aperture_m * 0.58))


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "stock": ("stock_offset_m", "seed", "meters_per_unit"),
        "deposition": ("bedding_axis", "bed_spacing_m", "crossbed_dip", "bed_relief_m"),
        "bioclasts": ("fossil_pitch_m", "fossil_radius_m", "fossil_abundance", "ooid_fraction", "mold_fraction", "mold_depth_m"),
        "finish": ("finish", "grain_pitch_m", "grain_relief_m", "coarse_bump"),
        "minerals": ("matrix_color", "clast_color", "seam_color"),
    },
)
def limestone(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    stock_offset_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    bedding_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    bed_spacing_m: Length = 0.038,
    crossbed_dip: Annotated[Scalar, bpy.types.NodeSocketFloatAngle] = tau * 13.0 / 360.0,
    bed_relief_m: Length = 0.0008,
    fossil_pitch_m: Length = 0.00234,
    fossil_radius_m: Length = 0.00218,
    fossil_abundance: Factor = 0.84,
    ooid_fraction: Factor = 0.07,
    mold_fraction: Factor = 0.19,
    mold_depth_m: Length = 0.00075,
    grain_pitch_m: Length = 0.00057,
    grain_relief_m: Length = 0.000075,
    finish: Factor = 0.35,
    matrix_color: Color = (0.49, 0.40, 0.30, 1.0),
    clast_color: Color = (0.76, 0.68, 0.55, 1.0),
    seam_color: Color = (0.37, 0.28, 0.19, 1.0),
) -> dict[str, Term]:
    """Builds graded crossbeds, packed bioclasts, cement and dissolution in meters.

    Reuse the same stock frame and seed on each section. Stock offset advances
    a cut within that block. Meters per unit converts relief to scene units.
    Fossil radius is the maximum long semiaxis before grain contacts truncate
    it. Finish interpolates from split at zero to honed at one.

    Returns:
        Shading and displacement with bedding, fossil, pore and weathering masks.
    """
    at = orient(position_m + stock_offset_m, bedding_axis)
    strike = xyz(at["X"], at["Y"])
    set_depth = math("MULTIPLY", bed_spacing_m, 4.0)
    scour = metric_noise(strike, set_depth * 1.32, seed=seed, detail=1.0)
    datum = at["Z"] + (scour - 0.5) * set_depth * 0.88
    phase = datum / set_depth + seed
    age = math("FRACT", phase)
    set_marks = WhiteNoise().node(xyz(math("FLOOR", phase), seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
    dip = math("MULTIPLY", crossbed_dip, mixed(set_marks["Red"], 0.24, 1.36))
    azimuth = set_marks["Green"] * tau
    down_dip = vector("DOT_PRODUCT", strike, xyz(math("COSINE", azimuth), math("SINE", azimuth)))
    lamina_depth = age * set_depth * math("COSINE", dip) - down_dip * math("SINE", dip)
    lamina_pitch = math("MULTIPLY", bed_spacing_m, mixed(scour, 0.48, 1.57))
    extent = profile(age, (0.02, 0.14)) * (1.0 - profile(age, (0.85, 0.98)))
    lamina = bedding(lamina_depth + set_marks["Blue"] * lamina_pitch, lamina_pitch, (lamina_pitch * 0.02, lamina_pitch * 0.12)) * extent
    truncation = (1.0 - profile(math("MINIMUM", age, 1.0 - age), (0.003, 0.026))) * profile(scour, (0.28, 0.71))
    contact = math("MAXIMUM", lamina * 0.48, truncation)
    sorting = mixed(extent, 0.5, 1.0 - age)

    fines = Voronoi(scale=1.0, distance="MANHATTAN").node(at * (0.82, 0.91, 1.42) / grain_pitch_m + xyz(seed, seed, seed), socket="Distance")
    fine_coverage = 1.0 - profile(fines, (0.20, 0.94))
    facies = metric_noise(at * (0.61, 0.92, 1.45), set_depth * 0.24, seed=seed, detail=2.0)
    packing = (0.57, 0.82, 1.20)
    marks, offset, edge = cells(at * packing, fossil_pitch_m, seed, jitter=0.87)
    local = offset / packing
    radius = math("DIVIDE", fossil_radius_m, fossil_pitch_m) * mixed(math("SQRT", marks["Green"]), 0.30, 1.0) * mixed(sorting, 0.72, 1.0)
    occupied = marks["Red"] < math("MULTIPLY", fossil_abundance, mixed(facies, 0.58, 1.23))
    ooid = marks["Blue"] < ooid_fraction
    shell_offset = rotate(local, (0.28, 0.56, 1.0), tau * marks["Green"])
    shell_distance = vector("LENGTH", shell_offset * (1.0, 1.45, 1.85))
    chip_plane = shell_offset["X"] + 0.58 * shell_offset["Y"] - 0.72 * shell_offset["Z"]
    fracture = profile(chip_plane, (-0.64 * radius, -0.42 * radius))
    cleave = 1.0 - profile(abs(shell_offset["Y"] + shell_offset["Z"]) * 1.35, (0.76 * radius, 0.97 * radius))
    packed = profile(edge, (0.0, 0.058)) * occupied
    fossil_body = profile(radius - shell_distance, (0.0, radius * 0.21)) * fracture * cleave * packed * (1.0 - ooid)
    ooid_distance = vector("LENGTH", local)
    ooids = profile(radius - ooid_distance, (0.0, radius * 0.12)) * packed * ooid
    dissolved = WhiteNoise().node(xyz(marks["Red"], marks["Green"], marks["Blue"])) < mold_fraction
    molds = fossil_body * dissolved
    fossils = fossil_body - molds
    chamber = math("COSINE", 3.0 * math("ARCTAN2", shell_offset["Y"], shell_offset["X"]) + 5.0 * shell_distance / radius)
    shell = math("MAXIMUM", profile(shell_distance, (radius * 0.64, radius * 0.83)), profile(chamber, (0.48, 0.84)) * 0.67)
    cortex = profile(ooid_distance, (radius * 0.55, radius * 0.74))
    skeletal = fossils * mixed(shell, 0.22, 1.0) + ooids * mixed(cortex, 0.30, 1.0)

    dissolution = profile(facies + contact * 0.16, (0.44, 0.78))
    interstice = 1.0 - fossils - ooids - molds
    pocket = metric_noise(at, math("MULTIPLY", fossil_pitch_m, 0.55), seed=math("ADD", seed, 1.0), detail=0.0)
    aperture = 0.23 * dissolution * profile(pocket, (0.52, 0.72))
    pores = profile(aperture - edge, (0.0, aperture * 0.65)) * interstice
    cement = interstice - pores
    susceptibility = mixed(fossils + ooids, dissolution, 0.12 + 0.38 * shell)
    permeability = pores + (1.0 - pores) * (0.51 * molds + 0.29 * contact)
    cement_color = mixed(fine_coverage * 0.38 + sorting * 0.10 + facies * 0.25, matrix_color, clast_color)
    mineral = mixed(skeletal, cement_color, clast_color)
    oxide = profile(facies, (0.55, 0.76)) * (0.10 + 0.35 * contact)
    color = mixed(oxide + (1.0 - oxide) * (0.73 * molds + 0.53 * pores), mineral, seam_color)
    wear = mixed(finish, 1.0, 0.16)
    mold_depth = molds * profile(radius - shell_distance, (0.0, radius)) * mold_depth_m
    pore_relief = pores * math("DIVIDE", aperture - edge, aperture) * grain_relief_m * 2.0
    fields = SurfaceFields(
        base_color=color,
        roughness=mixed(skeletal, mixed(finish, 0.76, 0.40), mixed(finish, 0.54, 0.26)) + pores * 0.12,
        substrate_ior=1.55,
        diffuse_roughness=mixed(skeletal, mixed(finish, 0.39, 0.18), 0.11),
        height_m=-wear * (contact * bed_relief_m + mold_depth),
        residual_m=wear * ((fine_coverage * cement + skeletal * 0.37 - 0.35) * grain_relief_m - pore_relief),
        slope_variance=(wear * math("DIVIDE", grain_relief_m, grain_pitch_m)) ** 2.0 * mixed(skeletal, 0.12, 0.038),
    )
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump) | {
        "bedding": contact,
        "cement": cement,
        "fossils": fossils,
        "ooids": ooids,
        "molds": molds,
        "pores": pores,
        "susceptibility": susceptibility,
        "permeability": permeability,
    }


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "stock": ("stock_offset_m", "seed", "meters_per_unit"),
        "foliation": ("foliation_axis", "band_spacing_m", "fold_wavelength_m", "fold_amplitude_m"),
        "veins": ("fracture_axis", "vein_spacing_m", "vein_width_m", "vein_relief_m"),
        "finish": ("polish", "grain_pitch_m", "grain_relief_m", "coarse_bump"),
        "minerals": ("matrix_color", "impurity_color", "vein_color", "scatter_distance_m"),
    },
)
def marble(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    stock_offset_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    foliation_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    band_spacing_m: Length = 0.082,
    fold_wavelength_m: Length = 0.48,
    fold_amplitude_m: Length = 0.062,
    fracture_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.67, 0.31, 0.67),
    vein_spacing_m: Length = 0.19,
    vein_width_m: Length = 0.0084,
    vein_relief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0,
    grain_pitch_m: Length = 0.00022,
    grain_relief_m: Length = 0.000018,
    polish: Factor = 0.63,
    matrix_color: Color = (0.79, 0.77, 0.72, 1.0),
    impurity_color: Color = (0.13, 0.15, 0.16, 1.0),
    vein_color: Color = (0.31, 0.23, 0.15, 1.0),
    scatter_distance_m: Length = 0.00035,
) -> dict[str, Term]:
    """Builds folded marble cut by mineralized fractures with subsidiary splays.

    The axes are stock-frame normals. Reuse the stock frame and seed for
    successive slab sections. Width is a maximum half-aperture along the
    fracture axis. Signed relief offsets the fill from the cut face.

    Returns:
        Shading and displacement with separate vein, foliation and damage masks.
    """
    stock = position_m + stock_offset_m
    across = orient(stock, fracture_axis)
    bend = metric_noise(across * (0.78, 1.45, 0.42), math("MULTIPLY", vein_spacing_m, 1.45), seed=seed, detail=2.0)
    joint = metric_noise(across * (1.0, 0.82, 0.46), math("MULTIPLY", vein_spacing_m, 0.38), seed=math("ADD", seed, 1.0), detail=1.0)
    strain = profile(bend, (0.23, 0.77)) - 0.5
    slip = profile(joint, (0.30, 0.71)) - 0.5
    gap, fracture, support = sheets(across["Z"] - (strain * 0.93 + slip * 0.20) * vein_spacing_m, vein_spacing_m, seed)
    taper = profile(joint + strain * 0.16, (0.27, 0.68))
    aperture = math("MINIMUM", vein_width_m, support) * mixed(fracture["Green"], 0.29, 1.0) * taper
    branch = profile(bend + slip * 0.31 + (fracture["Red"] - 0.5) * 0.19, (0.38, 0.65))
    splay = support * branch * math("SIGN", fracture["Blue"] - 0.5) * mixed(fracture["Red"], 0.24, 0.87)
    daughter_gap = gap - splay
    daughter_support = support - abs(splay)
    daughter_width = math("MINIMUM", aperture * branch * 0.56, daughter_support)
    major = ribbon(gap, aperture)
    daughter = ribbon(daughter_gap, daughter_width)
    minor = daughter * (1.0 - major)
    veins = major + minor
    halo = math("MAXIMUM", ribbon(gap, math("MINIMUM", aperture * 4.2, support)), ribbon(daughter_gap, math("MINIMUM", daughter_width * 3.3, daughter_support)))
    damage = halo * (1.0 - veins)

    strike_axis = vector("CROSS_PRODUCT", fracture_axis, foliation_axis)
    slip_axis = vector("NORMALIZE", vector("CROSS_PRODUCT", strike_axis, fracture_axis))
    throw = (gap > 0.0) * math("MINIMUM", aperture * 4.0, support * 0.46) * (1.0 - profile(abs(gap), (math("MULTIPLY", vein_spacing_m, 0.018), math("MULTIPLY", vein_spacing_m, 0.14))))
    country = orient(stock + vector("SCALE", slip_axis, throw), foliation_axis)
    folding = metric_noise(country * (1.74, 0.37, 1.41), fold_wavelength_m, seed=seed, detail=1.0)
    lenses = metric_noise(country * (0.82, 0.68, 1.95), math("MULTIPLY", fold_wavelength_m, 0.29), seed=math("ADD", seed, 3.0), detail=2.0)
    folded = country["Z"] - (profile(folding, (0.29, 0.71)) * 2.0 - 1.0) * fold_amplitude_m
    band_gap, band, band_support = sheets(folded, band_spacing_m, seed)
    lens = profile(lenses, (0.28 + 0.13 * band["Blue"], 0.67))
    band_width = band_support * mixed(band["Green"], 0.25, 0.98) * lens
    breccia = metric_noise(stock, math("MULTIPLY", vein_spacing_m, 0.043), seed=math("ADD", seed, 5.0), detail=2.0)
    fragments = profile(breccia, (0.41, 0.67))
    mist_m = math("MINIMUM", band_support, band_width * 1.6)
    trace = band_gap - (breccia - 0.5) * (band_support - mist_m)
    foliation = mixed(fragments, ribbon(trace, mist_m) * 0.35, ribbon(trace, band_width)) * mixed(band["Red"], 0.34, 0.96)
    clouds = profile(lenses + folding * 0.27, (0.54, 0.82)) * mixed(breccia, 0.09, 0.34)
    alteration = mixed(damage, clouds, mixed(fragments, 0.30, 0.73))
    impurity = foliation + (1.0 - foliation) * alteration

    crystal, _, edge = cells(stock, grain_pitch_m, math("ADD", seed, 2.0), jitter=0.82)
    boundaries = 1.0 - profile(edge, (0.0, 0.074))
    calcite = matrix_color * mixed(crystal["Green"], 0.92, 1.05)
    host = mixed(impurity, calcite, impurity_color)
    rim = profile(abs(gap), (aperture * 0.24, aperture * 0.71))
    fill = mixed(mixed(rim, 0.23, 0.71) + fragments * 0.24, calcite, vein_color)
    color = mixed(major, mixed(daughter, host, mixed(fragments, vein_color, calcite)), fill)
    hand = mixed(polish, 1.0, 0.13)
    differential = hand * grain_relief_m
    susceptibility = impurity + (1.0 - impurity) * boundaries * 0.27
    permeability = (0.018 + 0.11 * damage + 0.052 * foliation + 0.017 * boundaries) * (1.0 - veins * 0.72)
    fields = SurfaceFields(
        base_color=color,
        roughness=mixed(polish, 0.42, 0.105) + hand * (0.12 * impurity + 0.06 * damage - 0.058 * veins),
        substrate_ior=1.55,
        diffuse_roughness=mixed(polish, 0.16, 0.025),
        height_m=veins * vein_relief_m,
        residual_m=differential * (0.38 * (crystal["Green"] - 0.5) - boundaries * (0.32 + impurity * 0.53) - damage * 0.48),
        slope_variance=(differential / grain_pitch_m) ** 2.0 * (0.07 + 0.28 * susceptibility),
        parameters={
            "Subsurface Weight": math("GREATER_THAN", scatter_distance_m, 0.0) * (1.0 - impurity) * 0.27,
            "Subsurface Color": color,
            "Subsurface Radius": math("DIVIDE", scatter_distance_m, meters_per_unit),
            "Subsurface Radius Scale": (1.0, 0.84, 0.73, 1.0),
        },
    )
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump) | {
        "foliation": foliation,
        "veins": veins,
        "parent_vein": major,
        "daughter_vein": minor,
        "grain_boundaries": boundaries,
        "fracture_damage": damage,
        "permeability": permeability,
        "susceptibility": susceptibility,
    }


__all__ = ["limestone", "marble"]
