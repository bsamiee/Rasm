"""Deposited limestone and recrystallized marble in physical stock coordinates."""

from math import tau
from typing import Annotated

import bpy
import msgspec

from ...nodes.groups import grouped
from ...nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from ...nodes.textures import Voronoi, WhiteNoise
from ..surfaces import SurfaceFields
from ..weathering import Bed, bedding, Color, Factor, geology, marked_sites, metric_noise, Pore, profile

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
    hinge = mixed(sine > 0.0, (1.0, 0.0, 0.0), swing)
    return rotate(point, hinge, math("ARCTAN2", sine, normal["Z"]))


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "deposition": ("bedding_axis", "bed_spacing_m", "crossbed_dip", "bed_relief_m"),
        "bioclasts": ("fossil_pitch_m", "fossil_radius_m", "fossil_abundance", "ooid_fraction", "mold_fraction", "mold_depth_m"),
        "finish": ("finish", "grain_pitch_m", "grain_relief_m", "coarse_bump", "meters_per_unit"),
        "minerals": ("matrix_color", "clast_color", "seam_color"),
    },
)
def limestone(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    bedding_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    bed_spacing_m: Length = 0.038,
    crossbed_dip: Annotated[Scalar, bpy.types.NodeSocketFloatAngle] = tau * 13.0 / 360.0,
    bed_relief_m: Length = 0.0008,
    fossil_pitch_m: Length = 0.0048,
    fossil_radius_m: Length = 0.0018,
    fossil_abundance: Factor = 0.84,
    ooid_fraction: Factor = 0.07,
    mold_fraction: Factor = 0.19,
    mold_depth_m: Length = 0.00075,
    grain_pitch_m: Length = 0.00057,
    grain_relief_m: Length = 0.000075,
    finish: Factor = 0.35,
    matrix_color: Color = (0.58, 0.49, 0.37, 1.0),
    clast_color: Color = (0.72, 0.64, 0.51, 1.0),
    seam_color: Color = (0.37, 0.28, 0.19, 1.0),
) -> dict[str, Term]:
    """Builds cross-bedded limestone with cement, sorted bioclasts and dissolution.

    Position is the quarry stock coordinate in meters. The bedding normal sets
    the depositional plane. Crossbed dip is a signed angle in radians. Fossil
    radius is the long semiaxis of the largest shell before nearest-site support
    limits it. Mold fraction dissolves part of the shell population. Finish runs
    from a split face at zero to a honed face at one. Permeability is a relative
    transport coefficient. Pores and molds describe independent open areas.

    Returns:
        The native surface, independent relief bands and lithology masks.
    """
    at = orient(position_m, bedding_axis)
    set_spacing = math("MULTIPLY", bed_spacing_m, 4.0)
    undulation = metric_noise(at, set_spacing * 1.8, seed=seed, detail=0.0) - 0.5
    datum = at + xyz(z=undulation * bed_spacing_m * 0.65 + set_spacing * seed)
    stage = datum["Z"] / set_spacing
    age = math("FRACT", stage)

    def graded(age_at_point: Expr, /) -> Expr:
        return 1.0 - profile(age_at_point, (0.08, 0.87))

    grading = graded(age)
    package = WhiteNoise().node(xyz(math("FLOOR", stage), seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
    dip = mixed(package["Red"], 0.38, 1.0) * crossbed_dip
    inclined = datum["Z"] * math("COSINE", dip) - datum["X"] * math("SINE", dip)
    inner = profile(age, (0.04, 0.18)) * (1.0 - profile(age, (0.84, 0.98)))
    lamina_core = math("MULTIPLY", bed_spacing_m, 0.026)
    lamina = bedding(inclined + package["Green"] * bed_spacing_m, bed_spacing_m, (lamina_core, math("MULTIPLY", bed_spacing_m, 0.16))) * inner

    relief = mixed(finish, 1.0, 0.23)
    formation = geology(
        datum,
        beds=(Bed(spacing_m=set_spacing, half_width_m=(lamina_core, math("MULTIPLY", bed_spacing_m, 0.091)), depth_m=bed_relief_m, jitter=0.0, coverage=(0.58, 1.0)),),
        pores=(
            Pore(
                pitch_m=xyz(math("MULTIPLY", fossil_pitch_m, 0.55), math("MULTIPLY", fossil_pitch_m, 0.55), math("MULTIPLY", fossil_pitch_m, 0.44)),
                radius_m=(math("MULTIPLY", grain_pitch_m, 0.15), math("MULTIPLY", grain_pitch_m, 1.4)),
                depth_m=(math("MULTIPLY", grain_relief_m, 0.5), math("MULTIPLY", grain_relief_m, 3.6)),
                occupancy=(0.16, 0.62),
                irregularity=0.32,
                bed_increment=0.24,
                radius_growth=0.65,
            ),
        ),
        grain_pitch_m=grain_pitch_m,
        grain_height_m=relief * grain_relief_m,
        susceptibility_pitch_m=set_spacing * 0.67,
        exposure=relief,
        seed=math("ADD", seed, 1.0),
    )

    site = marked_sites(datum, xyz(fossil_pitch_m, fossil_pitch_m, fossil_pitch_m), seed=math("ADD", seed, 3.0), jitter=0.32)
    age_at_birth = math("FRACT", (datum["Z"] - site.offset_m["Z"]) / set_spacing)
    coarse_set = graded(age_at_birth)
    identity = xyz(site.marks["Red"], site.marks["Green"], site.marks["Blue"])
    particle = WhiteNoise(noise_dimensions="4D").node(identity, math("ADD", seed, 4.0), socket="Color", socket_type=bpy.types.NodeSocketColor)
    present = site.marks["Red"] < mixed(coarse_set, 0.28, 1.0) * fossil_abundance
    radius = math("MINIMUM", mixed(site.marks["Green"] ** 0.75, 0.25, 1.0) * mixed(coarse_set, 0.68, 1.0) * fossil_radius_m, site.support_m)
    is_ooid = particle["Red"] < ooid_fraction
    dissolved = particle["Green"] < mixed(coarse_set, 0.56, 1.46) * mold_fraction

    fragment = rotate(site.offset_m, (0.0, 0.0, 1.0), tau * particle["Blue"])
    shell_radius = vector("LENGTH", fragment * (1.0, 1.6, 2.7))
    split = profile(fragment["X"] + 0.56 * fragment["Y"], (-0.76 * radius, -0.39 * radius))
    shell = profile(radius - shell_radius, (0.0, 0.17 * radius)) * split
    fossil = shell * profile(shell_radius, (0.51 * radius, 0.76 * radius)) * present * (1.0 - is_ooid) * (1.0 - dissolved)
    mold = shell * present * (1.0 - is_ooid) * dissolved
    ooid_radius = math("MINIMUM", mixed(site.marks["Green"], 0.64, 0.93) * fossil_radius_m, site.support_m)
    ooids = profile(ooid_radius - site.distance_m, (0.0, ooid_radius * 0.13)) * present * is_ooid
    cortex = ooids * profile(site.distance_m, (0.49 * ooid_radius, 0.76 * ooid_radius))

    contact = math("MAXIMUM", formation.bedding, lamina * mixed(grading, 0.41, 0.82))
    matrix_coverage = 1.0 - fossil - ooids - mold
    pores = formation.pores * matrix_coverage
    cement = matrix_coverage - pores
    matrix = mixed(formation.grain * 0.19 + grading * 0.16, matrix_color, clast_color)
    mineral = mixed(fossil + cortex + (ooids - cortex) * 0.32, matrix, clast_color)
    staining = math("MULTIPLY_ADD", contact, 0.17 + matrix_coverage * 0.36, 0.75 * mold + 0.62 * pores, clamp=True)
    susceptibility = mixed(cement, contact * 0.48, formation.susceptibility)
    permeability = math("MULTIPLY_ADD", susceptibility, 0.26, contact * 0.29 + mold * 0.51 + 0.21 * pores, clamp=True)
    finish_texture = (permeability * 0.24 + contact * 0.09 - (fossil + cortex) * 0.13) * mixed(finish, 1.0, 0.57)
    mold_loss = mold * profile(radius - shell_radius, (0.0, radius)) * mold_depth_m
    fields = SurfaceFields(
        base_color=mixed(staining, mineral, seam_color),
        roughness=math("ADD", mixed(finish, 0.72, 0.35), finish_texture, clamp=True),
        substrate_ior=1.55,
        diffuse_roughness=mixed(finish, 0.35, 0.09),
        height_m=math("MINIMUM", formation.coarse_m, -relief * mold_loss) - relief * lamina * bed_relief_m * 0.18,
        residual_m=formation.residual_m * matrix_coverage + relief * (fossil * 0.71 + cortex * 0.43) * grain_relief_m,
    )
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump) | {
        "bedding": contact,
        "cement": cement,
        "fossils": fossil,
        "ooids": ooids,
        "molds": mold,
        "pores": pores,
        "susceptibility": susceptibility,
        "permeability": permeability,
    }


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "foliation": ("foliation_axis", "band_spacing_m", "fold_wavelength_m", "fold_amplitude_m"),
        "veins": ("fracture_axis", "vein_spacing_m", "vein_width_m", "vein_relief_m"),
        "finish": ("polish", "grain_pitch_m", "grain_relief_m", "coarse_bump", "meters_per_unit"),
        "minerals": ("matrix_color", "impurity_color", "vein_color"),
    },
)
def marble(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    foliation_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    band_spacing_m: Length = 0.082,
    fold_wavelength_m: Length = 0.48,
    fold_amplitude_m: Length = 0.062,
    fracture_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.67, 0.31, 0.67),
    vein_spacing_m: Length = 0.19,
    vein_width_m: Length = 0.0022,
    vein_relief_m: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = -0.00016,
    grain_pitch_m: Length = 0.00022,
    grain_relief_m: Length = 0.000018,
    polish: Factor = 0.63,
    matrix_color: Color = (0.79, 0.77, 0.72, 1.0),
    impurity_color: Color = (0.24, 0.25, 0.25, 1.0),
    vein_color: Color = (0.47, 0.40, 0.31, 1.0),
) -> dict[str, Term]:
    """Builds calcitic marble with folded impurities and later cross-cutting veins.

    Both axes are normals in the same physical stock coordinate as position.
    Vein width is a maximum half-aperture and vein relief is signed. Positive
    relief raises the fill. Polish runs from honed at zero to polished at one.
    Permeability is a relative transport coefficient. Fracture damage marks
    the altered country rock around each mineralized fracture.

    Returns:
        The native surface, independent relief bands and mineral fabric masks.
    """
    at = orient(position_m, foliation_axis)
    frequency = math("DIVIDE", tau, fold_wavelength_m)
    along_fold = at["Y"] * frequency / 2.7 + seed
    wave = at["X"] * frequency + 0.72 * math("SINE", along_fold) + seed
    slope = frequency * math("COSINE", wave) * fold_amplitude_m
    cross_slope = slope * (0.72 / 2.7) * math("COSINE", along_fold)
    stretch = vector("LENGTH", xyz(slope, cross_slope, 1.0))
    folded = at["Z"] - math("SINE", wave) * fold_amplitude_m
    strata = folded / band_spacing_m + seed + 0.5
    layer = WhiteNoise().node(xyz(math("FLOOR", strata), seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
    center = mixed(layer["Red"], 0.31, 0.69)
    band_distance = (math("FRACT", strata) - center) * band_spacing_m / stretch
    support = math("MINIMUM", center, 1.0 - center) * band_spacing_m / stretch
    band_width = math("MINIMUM", mixed(layer["Green"], 0.035, 0.17) * band_spacing_m, support)
    foliation = (1.0 - profile(abs(band_distance), (band_width * 0.06, band_width))) * mixed(layer["Blue"], 0.18, 0.88)

    across = orient(position_m, fracture_axis)
    fracture_pitch = xyz(math("MULTIPLY", vein_spacing_m, 8.0), math("MULTIPLY", vein_spacing_m, 3.0), vein_spacing_m)
    fracture = marked_sites(across, fracture_pitch, seed=math("ADD", seed, 1.0), jitter=0.44)
    along = fracture.offset_m / fracture_pitch / fracture.support
    tip = math("MAXIMUM", 1.0 - along["X"] ** 2.0 - along["Y"] ** 2.0, 0.0)
    reach = 1.0 - profile(fracture.distance, (fracture.support * 0.74, fracture.support))
    aperture = math("SQRT", tip) * mixed(fracture.marks["Green"], 0.21, 1.0) * vein_width_m
    jog = (metric_noise(xyz(across["X"], across["Y"]), math("MULTIPLY", vein_spacing_m, 0.74), seed=math("ADD", seed, 2.0), detail=1.0) - 0.5) * vein_spacing_m * 0.080
    plane = fracture.offset_m["Z"] - jog - along["X"] * along["Y"] * vein_spacing_m * 0.031
    branching = profile(along["X"], (-0.09, 0.2))
    splay = branching * along["X"] * vein_spacing_m * mixed(fracture.marks["Blue"], -0.061, 0.061)
    splinter = aperture * 0.47 * branching * fracture.marks["Red"]

    def fill_profile(separation: Expr, half_width: Expr, /) -> Expr:
        return profile(half_width - abs(separation), (0.0, half_width * 0.46))

    veins = math("MAXIMUM", fill_profile(plane, aperture), fill_profile(plane - splay, splinter)) * reach
    margins = math("MAXIMUM", fill_profile(plane, aperture * 2.8), fill_profile(plane - splay, splinter * 2.8)) * reach
    damage = margins * (1.0 - veins)

    translation = vector("SCALE", (0.73, 1.31, 1.91), seed)
    grain_cell = at / xyz(grain_pitch_m, grain_pitch_m, math("MULTIPLY", grain_pitch_m, 0.87)) + translation
    perturbation = metric_noise(at, math("MULTIPLY", grain_pitch_m, 2.7), seed=math("ADD", seed, 3.0), detail=0.0).at("Color", bpy.types.NodeSocketColor)
    grains = grain_cell + xyz(perturbation["Red"] - 0.5, perturbation["Green"] - 0.5, perturbation["Blue"] - 0.5) * 0.24
    randomness = 0.82
    crystal = marked_sites(grains, (1.0, 1.0, 1.0), jitter=randomness)
    edge = Voronoi(feature="DISTANCE_TO_EDGE", scale=1.0, randomness=randomness).node(grains, socket="Distance")
    boundaries = 1.0 - profile(edge, (0.0, 0.075))
    crystal_face = mixed(boundaries, crystal.marks["Green"], 0.5)

    alteration = 1.0 - (1.0 - foliation) * (1.0 - damage * 0.23)
    calcite = mixed(crystal_face, 0.93, 1.04) * matrix_color
    unfractured = mixed(alteration, calcite, impurity_color)
    fill = mixed(crystal_face, 0.86, 1.09) * vein_color
    permeability = (0.018 + 0.11 * damage + foliation * 0.052 + boundaries * 0.017) * (1.0 - veins * 0.72)
    susceptibility = 1.0 - (1.0 - alteration) * (1.0 - 0.27 * boundaries)
    hand = mixed(polish, 1.0, 0.18)
    fields = SurfaceFields(
        base_color=mixed(veins, unfractured, fill),
        roughness=mixed(polish, 0.43, 0.13) + hand * (0.12 * susceptibility + 0.055 * damage + 0.033 * (crystal_face - 0.5) - 0.067 * veins),
        substrate_ior=1.55,
        diffuse_roughness=mixed(polish, 0.16, 0.025),
        height_m=(veins - damage * 0.22) * vein_relief_m,
        residual_m=(0.46 * (crystal_face - 0.5) - boundaries * mixed(foliation, 0.38, 0.82)) * grain_relief_m * hand,
    )
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump) | {
        "foliation": foliation,
        "veins": veins,
        "grain_boundaries": boundaries,
        "fracture_damage": damage,
        "permeability": permeability,
        "susceptibility": susceptibility,
    }


__all__ = ["limestone", "marble"]
