"""Fired ceramic body and metric glaze on an authored surface."""

from typing import Annotated

import bpy

from ...nodes.groups import grouped
from ...nodes.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from ...nodes.textures import Noise, Voronoi
from ..closures import bump, mix_shader
from ..surfaces import Coat, SurfaceFields
from ..weathering import Color, Factor, Ior, marked_sites, metric_noise, profile


def _stretched(position_m: Expr, axis: Term, compression: float, /) -> Expr:
    direction = vector("NORMALIZE", axis)
    axial = vector("DOT_PRODUCT", position_m, direction)
    return position_m - vector("SCALE", direction, axial * compression)


def _crazing(position_m: Expr, pitch_m: Scalar, width_m: Scalar, tension: Expr, seed: Scalar, /) -> tuple[Expr, Expr]:
    point = position_m / pitch_m
    color = Noise(noise_dimensions="4D", scale=2.1, detail=1.4).node(point, seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    warp = xyz(color["Red"], color["Green"], color["Blue"]) - (0.5, 0.5, 0.5)
    domain = point + warp * 0.21
    boundary = Voronoi(scale=1.0, feature="DISTANCE_TO_EDGE").node(domain, socket="Distance") * pitch_m
    cell = Voronoi(scale=1.0).node(domain, socket="Color", socket_type=bpy.types.NodeSocketColor)
    local = domain - cell.at("Position", bpy.types.NodeSocketVector)
    red, green, blue = cell["Red"], cell["Green"], cell["Blue"]
    direction = vector("NORMALIZE", xyz(red, green, blue) - (0.5, 0.5, 0.5))
    cut = abs(vector("DOT_PRODUCT", local, direction) - (blue - 0.5) * 0.36) * pitch_m
    radius = tension * math("MULTIPLY", width_m, 0.5)
    primary = profile(radius - boundary, (0.0, radius))
    branch_radius = radius * 0.56
    branch = profile(branch_radius - cut, (0.0, branch_radius)) * profile(tension - red, (0.0, 0.26))
    return primary, branch * profile(boundary, (0.0, branch_radius))


def _transmittance(color: Term, optical_depth_mm: Expr, /) -> Expr:
    channels = Expr.of(bpy.types.ShaderNodeSeparateColor, color, members={"mode": "RGB"})
    return rgba(*(math("POWER", channels.at(name), optical_depth_mm) for name in ("Red", "Green", "Blue")))


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "shape": ("face", "edge", "concavity", "chip", "body_height_m", "chip_depth_m", "meters_per_unit", "coarse_bump"),
        "fired_body": ("body_color", "slip_color", "body_roughness", "grain_pitch_m", "grain_relief_m", "firing", "firing_pitch_m", "batch", "seed"),
        "glaze": ("glaze_thickness_m", "pool_depth_m", "edge_thinning", "flow_axis", "flow_pitch_m", "glaze_transmittance", "glaze_ior", "glaze_roughness"),
        "wear_and_defects": ("abrasion", "abrasion_axis", "pinholes", "pinhole_pitch_m", "crazing", "craze_pitch_m", "craze_width_m", "craze_depth_m", "craze_stain"),
    },
)
def fired_glaze(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    face: Factor = 1.0,
    edge: Factor = 0.0,
    concavity: Factor = 0.0,
    chip: Factor = 0.0,
    body_height_m: Scalar = 0.0,
    chip_depth_m: Scalar = 0.0011,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    body_color: Color = (0.41, 0.175, 0.086, 1.0),
    slip_color: Color = (0.65, 0.46, 0.29, 1.0),
    body_roughness: Factor = 0.72,
    grain_pitch_m: Scalar = 0.00125,
    grain_relief_m: Scalar = 0.00016,
    firing: Factor = 0.48,
    firing_pitch_m: Scalar = 0.12,
    batch: Factor = 0.5,
    seed: Scalar = 0.0,
    glaze_thickness_m: Scalar = 0.00042,
    pool_depth_m: Scalar = 0.00069,
    edge_thinning: Factor = 0.69,
    flow_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    flow_pitch_m: Scalar = 0.035,
    glaze_transmittance: Color = (0.92, 0.55, 0.27, 1.0),
    glaze_ior: Ior = 1.51,
    glaze_roughness: Factor = 0.24,
    abrasion: Factor = 0.0,
    abrasion_axis: Annotated[Term, bpy.types.NodeSocketVector] = (1.0, 0.0, 0.0),
    pinholes: Factor = 0.24,
    pinhole_pitch_m: Scalar = 0.0026,
    crazing: Factor = 0.74,
    craze_pitch_m: Scalar = 0.016,
    craze_width_m: Scalar = 0.00034,
    craze_depth_m: Scalar = 0.00009,
    craze_stain: Factor = 0.48,
) -> dict[str, Term]:
    """Glazes metric rest coordinates over independent fired slip and clay.

    Face sets glazable coverage. Edge and concavity mark convex breaks and
    receiving troughs. Chip is exposed-body coverage, with depth in meters.
    Use zero chip depth for an already recessed mesh. Link a stable per-piece
    batch value to vary firing between pieces. Axes are in the rest frame.
    Glaze transmittance is scene-linear RGB for a round trip through 1 mm.
    Pitches are positive meters. Thickness and pooling outputs are weighted
    by glaze coverage. The height outputs keep coarse and residual bands.

    Returns:
        The shared material outputs, glaze depth, exposed body and fracture masks.
    """
    kiln = metric_noise(position_m, firing_pitch_m, seed=seed, detail=1.2)
    reduction = math("MULTIPLY_ADD", batch, 0.65, kiln - 0.825) * firing
    stream = metric_noise(_stretched(position_m, flow_axis, 0.79), flow_pitch_m, seed=math("ADD", seed, 1.0), detail=1.8)
    receiving = 1.0 - (1.0 - math("MULTIPLY", concavity, 1.0, clamp=True)) * (1.0 - 0.46 * profile(stream, (0.39, 0.74)))
    pooled_m = receiving * pool_depth_m
    deposited = math("MULTIPLY", glaze_thickness_m, 0.89 + stream * 0.22 - math("MULTIPLY", edge, edge_thinning)) + pooled_m

    grain = metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, 2.0), detail=2.0)
    grit = profile(grain, (0.53, 0.76))
    drag = Voronoi(scale=1.0, randomness=0.84).node(_stretched(position_m, abrasion_axis, 0.97) / grain_pitch_m, socket="Distance")
    scratches = math("MULTIPLY", abrasion, profile(0.105 - drag, (0.0, 0.105)))
    scuff = math("MULTIPLY", abrasion, 0.55 + grit * 0.18 + scratches * 0.27)
    remaining = math("MAXIMUM", deposited - math("MULTIPLY", abrasion, glaze_thickness_m) * (0.79 + edge * 0.29 + grit * 0.18), 0.0)
    retained_pool_m = math("MINIMUM", remaining, pooled_m)
    pooling = retained_pool_m / remaining
    glaze = math("MULTIPLY", face, math("SUBTRACT", 1.0, chip, clamp=True)) * profile(remaining, (0.0, 0.000033))

    pin_site = marked_sites(position_m, xyz(pinhole_pitch_m, pinhole_pitch_m, pinhole_pitch_m), seed=math("ADD", seed, 3.0), jitter=0.68)
    mouth = pin_site.distance / (pin_site.support * (0.24 + pin_site.marks["Green"] * 0.51))
    captured = profile(math("MULTIPLY", pinholes, 0.31 + pooling * 0.53 + kiln * 0.42) - pin_site.marks["Red"], (0.0, 0.12))
    pits = captured * (1.0 - profile(mouth, (0.0, 1.0)))
    rims = captured * profile(mouth, (0.36, 0.81)) * (1.0 - profile(mouth, (0.85, 1.23)))

    tension = math("MULTIPLY", crazing, 0.40 + profile(kiln, (0.31, 0.72)) * 0.55 + pooling * 0.23 + edge * 0.18, clamp=True)
    primary, branches = _crazing(position_m, craze_pitch_m, craze_width_m, tension, math("ADD", seed, 4.0))
    craze = math("MAXIMUM", primary, branches)
    optical_depth = math("MAXIMUM", remaining * 1000.0 * (1.0 + reduction * 0.69), 0.0)
    coat_color = _transmittance(glaze_transmittance, optical_depth)
    coat_roughness = math("ADD", glaze_roughness, scuff * 0.38 + scratches * 0.16 + craze * 0.32 + pits * 0.24 + (grain - 0.5) * 0.08 - pooling * 0.064, clamp=True)
    glaze_relief = remaining * ((grain - 0.5) * (0.12 + scuff * 0.32) + rims * 0.075 - pits * 0.24 - scratches * 0.11) - math("MINIMUM", remaining, craze_depth_m) * (
        primary + (1.0 - primary) * branches * 0.57
    )

    coarse = math("SUBTRACT", body_height_m, math("MULTIPLY", chip, chip_depth_m)) + glaze * remaining
    clay_relief = (grain - 0.5 - grit * 0.33) * grain_relief_m
    clay_color = mixed(grit * 0.47, body_color, slip_color) * (0.91 + reduction * 0.38 - grit * 0.21)
    clay_roughness = math("ADD", body_roughness, grit * 0.17 - grain * 0.049, clamp=True)
    slip = mixed(grit * 0.075, slip_color, body_color) * (1.0 - reduction * 0.34 - math("MULTIPLY", craze_stain, craze) - pits * 0.095)
    fused_relief = clay_relief * (1.0 - profile(remaining, (0.0, 0.00035)))
    fused_roughness = clay_roughness * (1.0 - profile(remaining, (0.0, 0.00082)) * 0.28)
    bump_coarse = coarse * math("ADD", coarse_bump, 0.0, clamp=True)
    scene_units = math("DIVIDE", 1.0, meters_per_unit)
    coat_normal = bump(glaze_relief + bump_coarse, distance=scene_units)
    clay_normal = bump(clay_relief + bump_coarse, distance=scene_units)
    coat_weight = 1.0 - craze * 0.61 - pits * 0.22
    clay_ior, slip_ior = 1.48, 1.21
    clay_diffuse, slip_diffuse = 0.62, 0.26

    clay = SurfaceFields(base_color=clay_color, roughness=clay_roughness, diffuse_roughness=clay_diffuse, substrate_ior=clay_ior)
    coated = SurfaceFields(
        base_color=slip,
        roughness=fused_roughness,
        diffuse_roughness=slip_diffuse,
        substrate_ior=slip_ior,
        height_m=coarse,
        residual_m=fused_relief,
        coat=Coat(weight=coat_weight, roughness=coat_roughness, ior=glaze_ior, color=coat_color, normal=coat_normal),
    )
    glazed_fields = coated.outputs(meters_per_unit, coarse_bump=coarse_bump)
    residual = mixed(glaze, clay_relief, glaze_relief)
    return glazed_fields | {
        "surface": mix_shader(glaze, clay.shader(normal=clay_normal), coated.shader(normal=glazed_fields["normal"])),
        "normal": vector("NORMALIZE", mixed(glaze, clay_normal, glazed_fields["normal"])),
        "base_color": mixed(glaze, clay_color, slip),
        "roughness": mixed(glaze, clay_roughness, fused_roughness),
        "diffuse_roughness": mixed(glaze, clay_diffuse, slip_diffuse),
        "substrate_ior": mixed(glaze, clay_ior, slip_ior),
        "height_m": coarse + residual,
        "residual_m": residual,
        "body_coverage": 1.0 - glaze,
        "glaze_coverage": glaze,
        "glaze_thickness_m": glaze * remaining,
        "coat_color": coat_color,
        "coat_weight": glaze * coat_weight,
        "coat_roughness": coat_roughness,
        "firing": math("ADD", 0.5, reduction, clamp=True),
        "pooling": glaze * pooling,
        "pool_depth_m": glaze * retained_pool_m,
        "crazing": glaze * craze,
        "craze_branches": glaze * branches,
        "pinholes": glaze * pits,
        "abrasion": scuff,
        "scratches": glaze * scratches,
    }
