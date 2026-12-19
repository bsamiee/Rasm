"""Forming, tooling, and weathering of metallic surfaces in stock meters."""

from math import pi, tau
from typing import Annotated

import bpy

from ...nodes.groups import grouped
from ...nodes.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from ..closures import shading_vector, ThinFilm
from ..surfaces import Coat, Orientation, SurfaceFields
from ..weathering import Color, Factor, Ior, marked_sites, metric_noise, profile


def _conductor_fit(index: Term, extinction: Term, /) -> tuple[Expr, Expr]:
    """Fit OpenPBR's facing color and relative F82 tint to effective RGB optical constants."""
    n, k = (vector("MAXIMUM", value, 0.0) for value in (index, extinction))
    n2, k2 = n * n, k * k
    facing = 1.0 - 4.0 * n / (n2 + 2.0 * n + 1.0 + k2)
    cosine = 1.0 / 7.0
    c2, s2 = cosine * cosine, 1.0 - cosine * cosine
    difference = n2 - k2 - s2
    norm2 = difference * difference + 4.0 * n2 * k2
    norm = xyz(*(math("SQRT", norm2[channel]) for channel in ("X", "Y", "Z")))
    real2 = (norm + difference) * 0.5
    term = 2.0 * cosine * xyz(*(math("SQRT", real2[channel]) for channel in ("X", "Y", "Z")))
    perpendicular = (norm + c2 - term) / (norm + c2 + term)
    parallel = (norm * c2 + s2 * s2 - term * s2) / (norm * c2 + s2 * s2 + term * s2)
    edge = perpendicular * (1.0 + parallel) * 0.5 / (facing + (1.0 - facing) * (1.0 - cosine) ** 5)
    facing_rgb, edge_rgb = (rgba(*(math("ADD", value[channel], 0.0, clamp=True) for channel in ("X", "Y", "Z"))) for value in (facing, edge))
    return facing_rgb, edge_rgb


def _tool_marks(
    position_m: Expr, axis: Term, direction: Term, turning: Scalar, pitch_m: Scalar, depth_m: Expr, footprint_m: Scalar, brush_length_m: Scalar, seed: Scalar, /
) -> tuple[Expr, Expr, Expr, Expr, Expr]:
    normal = vector("NORMALIZE", axis)
    axial = vector("DOT_PRODUCT", position_m, normal)
    plane = position_m - vector("SCALE", normal, axial)
    cross = vector("NORMALIZE", vector("CROSS_PRODUCT", normal, direction))
    radius = vector("LENGTH", plane)
    radial = vector("NORMALIZE", plane)
    center_fade = mixed(turning, 1.0, profile(radius, (0.0, pitch_m)))
    height = depth_m * center_fade
    gradient = mixed(turning, cross, radial)
    gradient_length = vector("LENGTH", gradient)
    phase = tau * mixed(turning, vector("DOT_PRODUCT", plane, cross), radius) / pitch_m
    footprint = pi * math("MAXIMUM", footprint_m, 0.0) * gradient_length / pitch_m
    first, second = (mixed(width > 0.0, 1.0, math("SINE", width) / width) for width in (footprint, 2.0 * footprint))
    mean = height * first * math("COSINE", phase)
    slope_mean = first * math("SINE", phase)
    slope_second = 0.5 * (1.0 - second * math("COSINE", 2.0 * phase))
    slope_variance = math("MAXIMUM", slope_second - slope_mean * slope_mean, 0.0) * (tau * height * gradient_length / pitch_m) ** 2

    lay = vector("CROSS_PRODUCT", cross, normal)
    compression = math("DIVIDE", pitch_m, brush_length_m)
    linear_streaks = plane + vector("SCALE", lay, vector("DOT_PRODUCT", plane, lay) * (compression - 1.0))
    turned_streaks = vector("SCALE", plane, compression) + vector("SCALE", normal, radius)
    brush = (2.0 * metric_noise(mixed(turning, linear_streaks, turned_streaks), pitch_m, seed=seed) - 1.0) * center_fade
    return mean, brush, vector("NORMALIZE", gradient), center_fade * gradient_length, slope_variance


def _accretion(initial: Scalar, growth: Expr, removal: Expr, dose: Expr, /) -> Expr:
    total = growth + removal
    retained = math("EXPONENT", -dose * total)
    return initial * retained + growth / total * (1.0 - retained)


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "alloy": ("alloy_color", "edge_tint", "alloy_roughness", "polished_roughness", "optical_fit", "refractive_index", "extinction"),
        "forming": ("form_pitch_m", "form_height_m", "grain_pitch_m", "grain_height_m", "reference_coarse_m", "reference_relief_m"),
        "machining": ("tool_origin_m", "tool_axis", "tool_direction", "turning", "tool_pitch_m", "tool_depth_m", "brush_length_m", "brush_depth_m", "brush_anisotropy", "footprint_m"),
        "service": ("dose", "exposure", "shelter", "wear", "scratch_distance_m", "scratch_half_width_m", "scratch_depth_m", "wet_film_m", "wet_roughness"),
        "oxide": ("initial_oxide", "oxide_growth", "oxide_pitch_m", "oxide_color", "oxide_roughness", "oxide_ior", "oxide_thickness_m", "film_thickness_um", "film_ior"),
        "deposit": ("initial_deposit", "deposit_growth", "deposit_pitch_m", "deposit_color", "deposit_roughness", "deposit_ior", "deposit_thickness_m"),
        "pitting": ("prior_pitting", "pit_pitch_m", "pit_radius_m", "pit_depth_m"),
        "scale": ("seed", "meters_per_unit", "coarse_bump"),
    },
)
def metal(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    alloy_color: Color = (0.82, 0.55, 0.32, 1.0),
    edge_tint: Color = (0.95, 0.91, 0.87, 1.0),
    alloy_roughness: Factor = 0.35,
    polished_roughness: Factor = 0.17,
    optical_fit: Factor = 0.0,
    refractive_index: Annotated[Term, bpy.types.NodeSocketVector] = (0.235, 0.729, 1.369),
    extinction: Annotated[Term, bpy.types.NodeSocketVector] = (5.666, 2.562, 2.227),
    form_pitch_m: Scalar = 0.033,
    form_height_m: Scalar = 0.00017,
    grain_pitch_m: Scalar = 0.00061,
    grain_height_m: Scalar = 0.000019,
    reference_coarse_m: Scalar = 0.0,
    reference_relief_m: Scalar = 0.0,
    tool_origin_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    tool_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    tool_direction: Annotated[Term, bpy.types.NodeSocketVector] = (1.0, 0.0, 0.0),
    turning: Factor = 0.0,
    tool_pitch_m: Scalar = 0.00038,
    tool_depth_m: Scalar = 0.0,
    brush_length_m: Scalar = 0.0075,
    brush_depth_m: Scalar = 0.0,
    brush_anisotropy: Factor = 0.0,
    footprint_m: Scalar = 0.0,
    dose: Scalar = 1.1,
    exposure: Factor = 0.85,
    shelter: Factor = 0.0,
    wear: Factor = 0.0,
    scratch_distance_m: Scalar = 1.0,
    scratch_half_width_m: Scalar = 0.00024,
    scratch_depth_m: Scalar = 0.000035,
    wet_film_m: Scalar = 0.0,
    wet_roughness: Factor = 0.095,
    initial_oxide: Factor = 0.0,
    oxide_growth: Scalar = 0.8,
    oxide_pitch_m: Scalar = 0.013,
    oxide_color: Color = (0.12, 0.035, 0.016, 1.0),
    oxide_roughness: Factor = 0.61,
    oxide_ior: Ior = 1.67,
    oxide_thickness_m: Scalar = 0.000025,
    film_thickness_um: Scalar = 0.095,
    film_ior: Ior = 2.4,
    initial_deposit: Factor = 0.0,
    deposit_growth: Scalar = 0.52,
    deposit_pitch_m: Scalar = 0.0043,
    deposit_color: Color = (0.035, 0.21, 0.14, 1.0),
    deposit_roughness: Factor = 0.76,
    deposit_ior: Ior = 1.52,
    deposit_thickness_m: Scalar = 0.00014,
    prior_pitting: Factor = 0.0,
    pit_pitch_m: Scalar = 0.0038,
    pit_radius_m: Scalar = 0.00074,
    pit_depth_m: Scalar = 0.00014,
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
) -> dict[str, Term]:
    """Shade editable alloy, oxide, and deposits as exclusive surface areas.

    Positions and tool vectors share the object frame. Supply positive pitches,
    signed reference relief in meters, and stock or linked F0 and F82 inputs.
    Optical Fit blends to an F82 fit of effective RGB n and k, with Blender's
    copper example as default optical constants. Turned cuts use the axis and
    center, while linear cuts follow Tool Direction. Brush Length sets the span
    of directional scoring. Footprint is a local box width in meters for
    filtering periodic tool marks.

    Dose and growth rates are normalized. Initial state and growth inputs can
    read independent mapped fields for oxide and deposit. Exposure drives
    attack, shelter favors deposits, and wear or scratch distance removes
    buildup without filling pits. Wet Film is an independent liquid thickness.
    Set Coarse Bump to one for bump-only use, or route Displacement to a material
    set to Displacement Only.

    Returns:
        The native surface, metric relief, unlit maps, and weathering masks.
    """
    clearance = math("SUBTRACT", scratch_half_width_m, math("ABSOLUTE", scratch_distance_m))
    scratch_span = math("MAXIMUM", clearance, 0.0) / scratch_half_width_m
    scratch = (scratch_span * (2.0 - scratch_span)) ** 2
    maintained = math("ADD", wear, 0.0, clamp=True)
    abrasion = 1.0 - (1.0 - maintained) * (1.0 - scratch)
    intensity = math("ADD", exposure, 0.0, clamp=True)
    elapsed = math("MAXIMUM", dose, 0.0)
    attack = intensity * mixed(shelter, 1.0, 0.45)
    oxide_variation = metric_noise(position_m, oxide_pitch_m, seed=seed, detail=2.0)
    deposit_variation = metric_noise(position_m, deposit_pitch_m, seed=math("ADD", seed, 1.0), detail=2.0)
    oxide_state = _accretion(initial_oxide, attack * math("MAXIMUM", oxide_growth, 0.0), abrasion, elapsed)
    salt_state = _accretion(initial_deposit, intensity * mixed(shelter, 0.6, 1.4) * math("MAXIMUM", deposit_growth, 0.0), abrasion * 2.0, elapsed)
    oxide_texture = profile(oxide_variation, (0.28, 0.72))
    salt_texture = profile(deposit_variation, (0.28, 0.72))
    oxide_local = oxide_state - mixed(oxide_texture, 0.68, 0.18)
    salt_local = salt_state - mixed(salt_texture, 0.72, 0.13)
    relict = 1.0 - abrasion
    oxide = profile(oxide_local, (0.0, 0.15)) * relict
    salt = profile(salt_local, (0.0, 0.12)) * relict
    alloy = (1.0 - oxide) * (1.0 - salt)
    oxide_fraction = oxide * (1.0 - salt)

    site = marked_sites(position_m, xyz(pit_pitch_m, pit_pitch_m, pit_pitch_m), seed=math("ADD", seed, 2.0))
    pit_extent = math("MINIMUM", site.support_m, pit_radius_m * mixed(site.marks["Green"], 0.25, 1.0))
    pitting = 1.0 - math("SUBTRACT", 1.0, prior_pitting, clamp=True) * math("EXPONENT", -elapsed * attack)
    initiated = profile(pitting - site.marks["Red"], (0.0, 0.24))
    mouth = profile(pit_extent - site.distance_m, (0.0, 0.2 * pit_extent)) * initiated
    pit = profile(pit_extent - site.distance_m, (0.0, pit_extent)) * initiated
    erosion = pit * pit_depth_m * site.marks["Blue"]
    form = (2.0 * metric_noise(position_m, form_pitch_m, seed=math("ADD", seed, 3.0)) - 1.0) * form_height_m
    oxide_buildup = oxide_fraction * oxide_thickness_m * oxide_state
    salt_buildup = salt * deposit_thickness_m * salt_state
    coarse = reference_coarse_m + form - erosion + oxide_buildup + salt_buildup

    machined, brush, across, direction_weight, variance = _tool_marks(
        position_m - tool_origin_m, tool_axis, tool_direction, turning, tool_pitch_m, (1.0 - maintained) * tool_depth_m, footprint_m, brush_length_m, math("ADD", seed, 4.0)
    )
    grain = (2.0 * metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, 5.0)) - 1.0) * grain_height_m
    brushed = brush * brush_depth_m * (1.0 - maintained)
    stock = reference_relief_m - scratch * scratch_depth_m
    alloy_relief = grain * relict + machined + brushed
    oxide_relief = (oxide_variation - 0.5) * oxide_state * oxide_thickness_m
    salt_relief = (deposit_variation - 0.5) * salt_state * deposit_thickness_m
    residual = stock + alloy * alloy_relief + oxide_fraction * oxide_relief + salt * salt_relief

    face, edge = _conductor_fit(refractive_index, extinction)
    base = mixed(optical_fit, alloy_color, face)
    tint = mixed(optical_fit, edge_tint, edge)
    gloss = mixed(abrasion, alloy_roughness, polished_roughness)
    liquid = math("MAXIMUM", wet_film_m, 0.0)
    wet = profile(liquid, (0.0, math("MAXIMUM", grain_height_m, 0.000001)))
    coat = Coat(weight=wet, roughness=wet_roughness, ior=1.333, height_m=coarse + residual * (1.0 - wet))

    def corrosion(color: Term, roughness: Scalar, ior: Scalar, micro: Expr, /) -> SurfaceFields:
        return SurfaceFields(base_color=color, roughness=roughness, diffuse_roughness=roughness, substrate_ior=ior, metalness=0.0, height_m=coarse, residual_m=stock + micro, coat=coat)

    tangent = shading_vector(across, vector_type="VECTOR", to="WORLD")
    film = profile(oxide_state, (0.0, 0.18)) * relict
    fields = SurfaceFields(
        base_color=base,
        roughness=gloss,
        metalness=1.0,
        specular_color=tint,
        height_m=coarse,
        residual_m=stock + alloy_relief,
        coat=coat,
        orientation=Orientation.from_tangent(tangent, direction_weight * brush_anisotropy),
        slope_variance=variance,
        film=ThinFilm(film_thickness_um * oxide_state, film_ior, film),
    )
    layers = ((oxide, corrosion(oxide_color, oxide_roughness, oxide_ior, oxide_relief)), (salt, corrosion(deposit_color, deposit_roughness, deposit_ior, salt_relief)))
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump, layers=layers) | {
        "alloy": alloy,
        "oxide": oxide_fraction,
        "deposit": salt,
        "oxide_state": oxide_state,
        "deposit_state": salt_state,
        "film_weight": alloy * film,
        "pits": mouth,
        "pit_depth_m": erosion,
        "wear": abrasion,
        "scratch": scratch,
        "wet_depth_m": liquid,
        "tool_relief_m": machined,
        "brush_relief_m": brushed,
        "tool_tangent": tangent,
    }


__all__ = ["metal"]
