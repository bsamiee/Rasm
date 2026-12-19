"""Forming, tooling, and weathering of metallic surfaces in stock meters."""

from enum import Enum
from math import tau
from typing import Annotated

import bpy
from msgspec.structs import replace

from rasm.blender.materials.closures import shading_vector, ThinFilm, unit_factor
from rasm.blender.materials.surfaces import Coat, Orientation, SurfaceFields
from rasm.blender.materials.weathering import Color, Factor, Ior, marked_sites, metric_noise, profile
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz


class Alloy(Enum):
    """Complex optical indices at 650, 550, and 450 nm for Blender's RGB conductor.

    Copper and gold use Johnson and Christy (1972). Tin bronze samples Callet's
    polished copper with 10% tin in Virtual Restoration of Bronze, Fig. 6,
    with extinction given by the product of their plotted values.
    Ferritic stainless steel uses Karlsson and Ribbing's Avesta 393 M (1982).
    """

    COPPER = ((0.238, 1.007, 1.24), (3.626, 2.582, 2.393))
    TIN_BRONZE = ((0.34, 0.70, 0.94), (3.25, 2.10, 1.70))
    FERRITIC_STAINLESS_STEEL = ((2.194, 1.904, 1.494), (3.481, 3.170, 2.771))
    GOLD = ((0.156, 0.424, 1.383), (3.602, 2.472, 1.915))

    def __init__(self, index: tuple[float, float, float], extinction: tuple[float, float, float], /) -> None:
        """Stores real index and extinction in red, green, and blue order."""
        self.refractive_index = index
        self.extinction = extinction


def _conductor_fit(index: Term, extinction: Term, /) -> tuple[Expr, Expr]:
    """Projects complex optical constants to the facing color and edge tint of a coated OpenPBR substrate."""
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
    position_m: Expr,
    axis: Term,
    direction: Term,
    turning: Scalar,
    axial_feed: Scalar,
    pitch_m: Scalar,
    depth_m: Expr,
    footprint: tuple[Scalar, Term, Term],
    brush_length_m: Scalar,
    brush_depth_m: Expr,
    seed: Scalar,
    /,
) -> tuple[Expr, Expr, Expr, Expr, Expr]:
    turning, axial_feed = map(unit_factor, (turning, axial_feed))
    spindle = vector("NORMALIZE", axis)
    across = vector("NORMALIZE", vector("CROSS_PRODUCT", spindle, direction))
    along = vector("CROSS_PRODUCT", across, spindle)
    axial = vector("DOT_PRODUCT", position_m, spindle)
    plane = position_m - spindle * axial
    radius = vector("LENGTH", plane)
    radial = vector("NORMALIZE", plane)
    center = math("DIVIDE", radius, pitch_m, clamp=True)
    taper = mixed(axial_feed, center * center * (3.0 - 2.0 * center), 1.0)
    taper_gradient = radial * (6.0 * center * (1.0 - center) * math("SUBTRACT", 1.0, axial_feed) / pitch_m)
    turned = mixed(axial_feed, radial, spindle)
    spacing, horizontal, vertical = footprint
    compression = math("DIVIDE", pitch_m, brush_length_m)
    linear_streaks = plane + along * (vector("DOT_PRODUCT", plane, along) * (compression - 1.0))
    turned_coordinate = mixed(axial_feed, radius, axial)
    turned_streaks = plane * compression + spindle * turned_coordinate
    score_ratio = abs(brush_depth_m) / (abs(brush_depth_m) + abs(depth_m))

    def sinc(angle: Expr, /) -> Expr:
        return mixed(abs(angle) > 0.0, 1.0, math("SINE", angle) / angle)

    def pass_response(distance: Expr, across: Expr, amplitude: Scalar, derivative: Expr, streaks: Expr, /) -> tuple[Expr, Expr, Expr]:
        wave = tau * math("FRACT", distance / pitch_m)
        phase_gradient = across * math("DIVIDE", tau, pitch_m)
        width = math("MAXIMUM", spacing, 0.0) * vector("LENGTH", phase_gradient)
        widths = (width, vector("DOT_PRODUCT", phase_gradient, horizontal), vector("DOT_PRODUCT", phase_gradient, vertical))

        def moment(harmonic: float, /) -> Expr:
            a, b, c = (sinc(angle * (0.5 * harmonic)) for angle in widths)
            return a * b * c

        first, second = map(moment, (1.0, 2.0))
        sine, cosine = (math(operation, wave) for operation in ("SINE", "COSINE"))
        slope = phase_gradient * amplitude
        cosine_energy = vector("DOT_PRODUCT", derivative, derivative)
        sine_energy = vector("DOT_PRODUCT", slope, slope)
        cross_energy = vector("DOT_PRODUCT", slope, derivative)
        resolved = (derivative * cosine - slope * sine) * first
        squared = 0.5 * (cosine_energy + sine_energy + second * ((cosine_energy - sine_energy) * math("COSINE", 2.0 * wave) - 2.0 * cross_energy * math("SINE", 2.0 * wave)))
        variance = math("MAXIMUM", squared - vector("DOT_PRODUCT", resolved, resolved), 0.0)
        cut_pressure = 2.0 * metric_noise(streaks, pitch_m, seed=seed, detail=1.0) - 1.0
        resolved_brush = 1.0 - profile(math("MAXIMUM", abs(widths[1]), math("MAXIMUM", width, abs(widths[2]))) / tau, (0.5, 1.5))
        local_depth = depth_m * (1.0 + cut_pressure * score_ratio * resolved_brush)
        filtered_cut = amplitude * first * cosine * local_depth
        filtered_brush = brush_depth_m * cut_pressure * amplitude * resolved_brush
        roughening = variance * local_depth**2 + (1.0 - resolved_brush**2) * (amplitude * brush_depth_m / pitch_m) ** 2
        return filtered_cut, filtered_brush, roughening

    linear, turned_pass = (
        pass_response(vector("DOT_PRODUCT", plane, across), across, 1.0, xyz(0.0, 0.0, 0.0), linear_streaks),
        pass_response(turned_coordinate, turned, taper, taper_gradient, turned_streaks),
    )
    linear_weight = math("SUBTRACT", 1.0, turning)
    turned_weight = turning * taper * vector("LENGTH", turned)
    turned_axis = vector("NORMALIZE", turned)
    cosine = vector("DOT_PRODUCT", across, turned_axis)
    perpendicular = turned_axis - across * cosine
    sine = vector("LENGTH", perpendicular)
    moment_x = linear_weight + turned_weight * (2.0 * cosine * cosine - 1.0)
    moment_y = turned_weight * 2.0 * sine * cosine
    angle = 0.5 * math("ARCTAN2", moment_y, moment_x)
    tangent = across * math("COSINE", angle) + vector("NORMALIZE", perpendicular) * math("SINE", angle)
    return (
        mixed(turning, linear[0], turned_pass[0]),
        mixed(turning, linear[1], turned_pass[1]),
        tangent,
        vector("LENGTH", xyz(moment_x, moment_y)),
        linear_weight**2 * linear[2] + math("POWER", turning, 2.0) * turned_pass[2],
    )


def _accretion(initial: Scalar, growth: Expr, removal: Scalar, dose: Expr, /) -> tuple[Expr, Expr]:
    """Returns the retained state and mean state over a constant-rate interval."""
    total = growth + removal
    interval = dose * total
    equilibrium = growth / total
    change = 1.0 - math("EXPONENT", -interval)
    mean_change = mixed(interval > 0.01, interval * (0.5 - interval / 6.0), 1.0 - change / interval)
    return mixed(change, initial, equilibrium), mixed(mean_change, initial, equilibrium)


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "alloy": ("alloy_color", "edge_tint", "alloy_roughness", "polished_roughness", "optical_fit", "refractive_index", "extinction"),
        "forming": ("form_pitch_m", "form_height_m", "grain_pitch_m", "grain_height_m", "reference_coarse_m", "reference_relief_m"),
        "machining": (
            "tool_origin_m",
            "tool_axis",
            "tool_direction",
            "turning",
            "axial_feed",
            "tool_pitch_m",
            "tool_depth_m",
            "brush_length_m",
            "brush_depth_m",
            "brush_anisotropy",
            "footprint_m",
            "footprint_u_m",
            "footprint_v_m",
        ),
        "service": ("dose", "exposure", "shelter", "residence", "solute_delivery", "wash", "wear", "scratch_distance_m", "scratch_half_width_m", "scratch_depth_m", "wet_film_m", "wet_roughness"),
        "oxide": (
            "initial_oxide",
            "oxide_growth",
            "oxide_pitch_m",
            "oxide_color",
            "oxide_roughness",
            "oxide_ior",
            "oxide_thickness_m",
            "oxide_absorption_m",
            "film_thickness_um",
            "film_ior",
            "film_coverage",
        ),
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
    alloy_roughness: Factor = 0.31,
    polished_roughness: Factor = 0.17,
    optical_fit: Factor = 1.0,
    refractive_index: Annotated[Term, bpy.types.NodeSocketVector] = Alloy.TIN_BRONZE.refractive_index,
    extinction: Annotated[Term, bpy.types.NodeSocketVector] = Alloy.TIN_BRONZE.extinction,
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
    axial_feed: Factor = 0.0,
    tool_pitch_m: Scalar = 0.00056,
    tool_depth_m: Scalar = 0.0000048,
    brush_length_m: Scalar = 0.0075,
    brush_depth_m: Scalar = 0.000007,
    brush_anisotropy: Factor = 0.58,
    footprint_m: Scalar = 0.0,
    footprint_u_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    footprint_v_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    dose: Scalar = 1.1,
    exposure: Factor = 0.85,
    shelter: Factor = 0.0,
    residence: Factor = 0.65,
    solute_delivery: Factor = 0.0,
    wash: Factor = 0.0,
    wear: Factor = 0.0,
    scratch_distance_m: Scalar = 1.0,
    scratch_half_width_m: Scalar = 0.00024,
    scratch_depth_m: Scalar = 0.000035,
    wet_film_m: Scalar = 0.0,
    wet_roughness: Factor = 0.095,
    initial_oxide: Factor = 0.0,
    oxide_growth: Scalar = 0.8,
    oxide_pitch_m: Scalar = 0.013,
    oxide_color: Color = (0.085, 0.035, 0.019, 1.0),
    oxide_roughness: Factor = 0.47,
    oxide_ior: Ior = 1.67,
    oxide_thickness_m: Scalar = 0.000010,
    oxide_absorption_m: Scalar = 0.000011,
    film_thickness_um: Scalar = 0.0,
    film_ior: Ior = 2.4,
    film_coverage: Factor = 1.0,
    initial_deposit: Factor = 0.0,
    deposit_growth: Scalar = 0.52,
    deposit_pitch_m: Scalar = 0.0043,
    deposit_color: Color = (0.035, 0.21, 0.14, 1.0),
    deposit_roughness: Factor = 0.76,
    deposit_ior: Ior = 1.52,
    deposit_thickness_m: Scalar = 0.00014,
    prior_pitting: Factor = 0.0,
    pit_pitch_m: Scalar = 0.0035,
    pit_radius_m: Scalar = 0.0009,
    pit_depth_m: Scalar = 0.00014,
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
) -> dict[str, Term]:
    """Shades a formed conductor with repeated tool passes and weathered surface layers.

    Supply metric rest positions and tool directions in the object's frame.
    Tool Origin identifies the stock datum. Turning blends linear and lathe
    passes. Axial Feed changes face turning into cylindrical turning. Positive
    pitches and brush length describe physical spacing. Footprint U and V are
    the full spans of a local pixel parallelogram in meters. Footprint adds a
    scalar box width across each pass when only a nominal estimate is available.

    Optical Fit selects RGB complex IOR on exposed stock and an OpenPBR fit
    under water. At zero, Alloy Color and Edge Tint author the Fresnel curve.
    Dose integrates normalized formation and removal rates. Exposure specifies
    incident attack, Residence moisture availability, and Wash soluble
    material loss. Solute Delivery adds external feedstock to local corrosion.
    Oxide Absorption gives the single-pass attenuation length used to estimate
    the visible alloy fraction at normal incidence.
    Wear is ongoing removal. Scratch Distance describes a recent cut through
    the retained layers. Wet Film gives a current water level relative to
    the formed substrate datum. Film Thickness independently enables coherent
    interference in micrometers. Coarse Bump moves formed relief from native
    displacement into bump.

    Returns:
        The native surface, metric relief, unlit maps, and weathering masks.
    """
    scratch = profile(math("SUBTRACT", scratch_half_width_m, math("ABSOLUTE", scratch_distance_m)), (0.0, scratch_half_width_m))
    maintained = unit_factor(wear)
    abrasion = mixed(scratch, maintained, 1.0)
    elapsed = math("MAXIMUM", dose, 0.0)
    formed = metric_noise(position_m, form_pitch_m, seed=seed)
    skin = metric_noise(position_m, oxide_pitch_m, seed=math("ADD", seed, 1.0), detail=2.0)
    nucleation = profile((formed + skin) * 0.5, (0.25, 0.75))
    moisture = mixed(residence, 0.12, 1.0)
    attack = unit_factor(exposure) * moisture * mixed(shelter, 1.0, 0.55) * mixed(nucleation, 0.6, 1.4)
    oxidized, oxide_history = _accretion(initial_oxide, attack * math("MAXIMUM", oxide_growth, 0.0), maintained, elapsed)

    crystal = metric_noise(position_m, deposit_pitch_m, seed=math("ADD", seed, 2.0), detail=2.0)
    grain = metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, 5.0), detail=1.0)
    offsets = grain.at("Color", bpy.types.NodeSocketColor)
    distortion = vector("SUBTRACT", offsets, 0.5) * pit_radius_m
    site = marked_sites(position_m, xyz(pit_pitch_m, pit_pitch_m, pit_pitch_m), seed=math("ADD", seed, 3.0), distortion=distortion)
    susceptibility = attack / (1.0 + 2.0 * oxide_history)
    pitting = 1.0 - math("SUBTRACT", 1.0, prior_pitting, clamp=True) * math("EXPONENT", -elapsed * susceptibility)
    age = profile(pitting - site.marks["Red"], (0.0, 0.28))
    pit_extent = math("MINIMUM", site.support_m, pit_radius_m * mixed(site.marks["Green"], 0.35, 1.0)) * math("SQRT", age)
    lip_extent = math("MINIMUM", site.support_m, 1.35 * pit_extent)
    distance = pit_extent - site.distance_m
    mouth = profile(distance, (0.0, 0.2 * pit_extent))
    erosion = profile(distance, (0.0, pit_extent)) * age * pit_depth_m * mixed(site.marks["Blue"], 0.15, 1.0)
    rim = profile(lip_extent - site.distance_m, (0.0, lip_extent - pit_extent)) * (1.0 - mouth)
    crust_retention = mixed(shelter, 1.0, 1.5) * mixed(rim, 1.0, 2.5)
    supply = math("ADD", solute_delivery, attack * oxide_history)
    deposited, _ = _accretion(initial_deposit, supply * crust_retention * mixed(crystal, 0.35, 1.8) * math("MAXIMUM", deposit_growth, 0.0), math("ADD", wash, maintained * 2.0), elapsed)
    oxide_state, deposit_state = (state * (1.0 - scratch) for state in (oxidized, deposited))
    oxide_height = oxide_state * oxide_thickness_m * mixed(skin, 0.78, 1.22) * (1.0 + 0.55 * rim)
    deposit_height = deposit_state * deposit_thickness_m * mixed(crystal, 0.5, 1.5)
    oxide = 1.0 - math("EXPONENT", -2.0 * oxide_height / oxide_absorption_m)
    deposit = profile(deposit_state * mixed(crystal, 0.6, 1.4), (0.12, 0.48))
    oxide_fraction = oxide * (1.0 - deposit)
    alloy = (1.0 - oxide) * (1.0 - deposit)
    coarse = reference_coarse_m + (2.0 * formed - 1.0) * form_height_m

    machined, brush, across, direction_weight, variance = _tool_marks(
        position_m - tool_origin_m,
        tool_axis,
        tool_direction,
        turning,
        axial_feed,
        tool_pitch_m,
        math("MULTIPLY", 1.0 - maintained, tool_depth_m),
        (footprint_m, footprint_u_m, footprint_v_m),
        brush_length_m,
        math("MULTIPLY", 1.0 - maintained, brush_depth_m),
        math("ADD", seed, 4.0),
    )
    grain_relief = (2.0 * grain - 1.0) * grain_height_m
    relief_retention = math("EXPONENT", -(oxide_height + deposit_height) / grain_pitch_m)
    stock_relief = grain_relief * (1.0 - abrasion) + machined + brush
    residual = reference_relief_m + stock_relief * relief_retention - scratch * scratch_depth_m - erosion + oxide_height + deposit_height

    face, edge = _conductor_fit(refractive_index, extinction)
    base = mixed(optical_fit, alloy_color, face)
    tint = mixed(optical_fit, edge_tint, edge)
    gloss = mixed(abrasion, alloy_roughness, polished_roughness)
    liquid = math("MAXIMUM", wet_film_m, 0.0)
    water_depth = (liquid > 0.0) * math("MAXIMUM", liquid - residual, 0.0)
    wet = profile(water_depth, (0.0, math("MAXIMUM", abs(math("ADD", grain_height_m, 0.0)), 0.000001)))
    coat = Coat(weight=wet, roughness=wet_roughness, ior=1.333, height_m=coarse + residual + water_depth)
    physical_dry = unit_factor(optical_fit) * (1.0 - wet)

    def corrosion(color: Term, roughness: Scalar, ior: Scalar, variation: Expr, /) -> SurfaceFields:
        return SurfaceFields(
            base_color=color * mixed(variation, 0.55, 1.0),
            roughness=mixed(variation, roughness, math("ADD", roughness, 0.16, clamp=True)),
            diffuse_roughness=variation,
            substrate_ior=ior,
            metalness=0.0,
            height_m=coarse,
            residual_m=residual,
            coat=coat,
        )

    tangent = shading_vector(across, vector_type="VECTOR", to="WORLD")
    film = math("GREATER_THAN", film_thickness_um, 0.0) * unit_factor(film_coverage) * (1.0 - scratch)
    fields = SurfaceFields(
        base_color=base,
        roughness=gloss,
        metalness=1.0,
        specular_color=tint,
        height_m=coarse,
        residual_m=residual,
        coat=replace(coat, weight=wet / (1.0 - physical_dry)),
        conductor=(refractive_index, extinction, physical_dry),
        orientation=Orientation.from_tangent(tangent, direction_weight * brush_anisotropy),
        slope_variance=variance * relief_retention**2,
        film=ThinFilm(film_thickness_um, film_ior, film),
    )
    layers = ((oxide, corrosion(oxide_color, oxide_roughness, oxide_ior, skin)), (deposit, corrosion(deposit_color, deposit_roughness, deposit_ior, crystal)))
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump, layers=layers, geometry_m=coarse, phase_fields=("base_color", "roughness", "substrate_ior")) | {
        "alloy_edge_tint": tint,
        "alloy": alloy,
        "oxide": oxide_fraction,
        "deposit": deposit,
        "oxide_state": oxide_state,
        "deposit_state": deposit_state,
        "oxide_height_m": oxide_height,
        "deposit_height_m": deposit_height,
        "film_weight": alloy * film,
        "pits": mouth,
        "pit_depth_m": erosion,
        "wear": abrasion,
        "scratch": scratch,
        "coat_weight": wet,
        "wet_depth_m": water_depth,
        "tool_relief_m": machined,
        "brush_relief_m": brush,
        "tool_tangent": tangent,
    }


__all__ = ["Alloy", "metal"]
