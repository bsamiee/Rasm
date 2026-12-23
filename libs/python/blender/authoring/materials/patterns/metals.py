"""Forming, tooling, and weathering of metallic surfaces in stock meters."""

from functools import reduce
from math import tau
from operator import add
from typing import Annotated, ClassVar

import bpy
import msgspec

from rasm.materials.surfaces.anisotropy import Orientation
from rasm.materials.surfaces.closures import ThinFilm
from rasm.materials.surfaces.fields import Coat, SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor, Ior, unit_factor
from rasm.materials.surfaces.normals import shading_vector
from rasm.materials.weathering.fields import marked_sites, MarkedSite, metric_noise, profile, resolved
from rasm.materials.weathering.meshes import positive
from rasm.nodes.expressions.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import MapRange
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Alloy(msgspec.Struct, frozen=True):
    """Complex optical indices at 650, 550, and 450 nm for Blender's RGB conductor.

    Copper and gold use Johnson and Christy (1972), iron uses their 1974
    transition-metal measurements, and tin bronze samples Callet's
    polished copper with 10% tin in Virtual Restoration of Bronze, Fig. 6,
    with extinction given by the product of their plotted values.
    Ferritic stainless steel uses Karlsson and Ribbing's Avesta 393 M (1982).
    """

    refractive_index: tuple[float, float, float]
    extinction: tuple[float, float, float]

    COPPER: ClassVar["Alloy"]
    TIN_BRONZE: ClassVar["Alloy"]
    FERRITIC_STAINLESS_STEEL: ClassVar["Alloy"]
    IRON: ClassVar["Alloy"]
    GOLD: ClassVar["Alloy"]


Alloy.COPPER = Alloy((0.238, 1.007, 1.24), (3.626, 2.582, 2.393))
Alloy.TIN_BRONZE = Alloy((0.34, 0.70, 0.94), (3.25, 2.10, 1.70))
Alloy.FERRITIC_STAINLESS_STEEL = Alloy((2.194, 1.904, 1.494), (3.481, 3.170, 2.771))
Alloy.IRON = Alloy((2.911, 2.950, 2.585), (3.089, 2.932, 2.767))
Alloy.GOLD = Alloy((0.156, 0.424, 1.383), (3.602, 2.472, 1.915))

# --- [OPERATIONS] -----------------------------------------------------------------------


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "alloy": ("alloy_color", "edge_tint", "alloy_roughness", "polished_roughness", "optical_fit", "refractive_index", "extinction"),
        "forming": ("form_pitch_m", "form_height_m", "hammered", "grain_pitch_m", "grain_height_m", "reference_coarse_m", "reference_relief_m"),
        "machining": (
            "tool_origin_m",
            "tool_axis",
            "tool_direction",
            "turning",
            "axial_feed",
            "tool_pitch_m",
            "tool_depth_m",
            "tool_cusp",
            "tool_crosshatch",
            "tool_crosshatch_angle",
            "brush_length_m",
            "brush_depth_m",
            "brush_anisotropy",
            "footprint_m",
            "footprint_u_m",
            "footprint_v_m",
        ),
        "service": (
            "dose",
            "exposure",
            "oxygen",
            "shelter",
            "residence",
            "solute_delivery",
            "wash",
            "wear",
            "prior_polish",
            "prior_cut_m",
            "scratch_distance_m",
            "scratch_half_width_m",
            "scratch_depth_m",
            "wet_film_m",
            "wet_roughness",
        ),
        "oxide": (
            "initial_oxide",
            "oxide_growth",
            "oxide_pitch_m",
            "oxide_color",
            "oxide_roughness",
            "oxide_ior",
            "oxide_coverage",
            "oxide_thickness_m",
            "oxide_absorption_m",
            "film_thickness_um",
            "film_ior",
            "film_coverage",
        ),
        "deposit": (
            "initial_deposit",
            "deposit_growth",
            "deposit_capture",
            "deposit_spread",
            "deposit_pitch_m",
            "crystal_pitch_m",
            "deposit_color",
            "deposit_roughness",
            "deposit_ior",
            "deposit_thickness_m",
        ),
        "pitting": ("prior_pitting", "pit_rate", "passivation", "pit_pitch_m", "pit_radius_m", "pit_depth_m"),
        "scale": ("seed", "meters_per_unit", "geometry_step_m", "corrosion_displacement", "coarse_bump"),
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
    hammered: Factor = 0.0,
    grain_pitch_m: Scalar = 0.00061,
    grain_height_m: Scalar = 0.000003,
    reference_coarse_m: Scalar = 0.0,
    reference_relief_m: Scalar = 0.0,
    tool_origin_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    tool_axis: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 1.0),
    tool_direction: Annotated[Term, bpy.types.NodeSocketVector] = (1.0, 0.0, 0.0),
    turning: Factor = 0.0,
    axial_feed: Factor = 0.0,
    tool_pitch_m: Scalar = 0.00056,
    tool_depth_m: Scalar = 0.0000048,
    tool_cusp: Scalar = 0.14,
    tool_crosshatch: Factor = 0.0,
    tool_crosshatch_angle: Scalar = tau / 4.0,
    brush_length_m: Scalar = 0.0075,
    brush_depth_m: Scalar = 0.000007,
    brush_anisotropy: Factor = 0.58,
    footprint_m: Scalar = 0.0,
    footprint_u_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    footprint_v_m: Annotated[Term, bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    dose: Scalar = 0.0,
    exposure: Factor = 0.85,
    oxygen: Factor = 1.0,
    shelter: Factor = 0.0,
    residence: Factor = 0.65,
    solute_delivery: Factor = 0.0,
    wash: Factor = 0.0,
    wear: Factor = 0.0,
    prior_polish: Factor = 0.0,
    prior_cut_m: Scalar = 0.0,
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
    oxide_coverage: Factor = 1.0,
    oxide_thickness_m: Scalar = 0.000010,
    oxide_absorption_m: Scalar = 0.000011,
    film_thickness_um: Scalar = 0.0,
    film_ior: Ior = 2.4,
    film_coverage: Factor = 1.0,
    initial_deposit: Scalar = 0.0,
    deposit_growth: Scalar = 0.52,
    deposit_capture: Factor = 0.75,
    deposit_spread: Scalar = 0.26,
    deposit_pitch_m: Scalar = 0.017,
    crystal_pitch_m: Scalar = 0.0018,
    deposit_color: Color = (0.035, 0.21, 0.14, 1.0),
    deposit_roughness: Factor = 0.76,
    deposit_ior: Ior = 1.52,
    deposit_thickness_m: Scalar = 0.000016,
    prior_pitting: Factor = 0.0,
    pit_rate: Scalar = 0.85,
    passivation: Factor = 0.8,
    pit_pitch_m: Scalar = 0.0035,
    pit_radius_m: Scalar = 0.0009,
    pit_depth_m: Scalar = 0.00014,
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    geometry_step_m: Scalar = 0.0,
    corrosion_displacement: Factor = 0.0,
    coarse_bump: Factor = 0.0,
) -> dict[str, Term]:
    """Shades a formed conductor with repeated tool passes and weathered surface layers.

    Position, tooling and footprint spans use the metric stock frame. Turning
    blends straight and lathe cuts, Axial Feed changes the lathe from face to
    cylinder, and Crosshatch Angle is in radians. Tool Cusp sets the signed
    second harmonic relative to the cut amplitude.

    Dose integrates constant local rates. Feed the retained states into a
    new interval to change oxygen, exposure, residence, supply, wash or wear.
    Oxide State is a fraction of compact thickness. Deposit State is a loading
    in units of Deposit Thickness and can exceed one. Pitting State is an
    irreversible accumulated initiation fraction. Scratch removes layers at the
    end of an interval, using its depth against their local thicknesses.
    Feed Polish State and Cut Depth into Prior Polish and Prior Cut to retain
    abrasion and stock removal.

    Oxide Absorption is a single-pass attenuation length. Deposit Spread sets
    the loading for one optical depth of loose surface coverage.
    Deposit Growth converts supplied and locally released solute into loading.
    Wet Film sets the current interface level above the local formed datum.
    Film Thickness independently sets coherent interference in micrometers.
    Geometry Step limits displacement to resolved corrosion features. Supply
    a stock-frame vertex spacing in meters and a separate pixel footprint.

    Returns:
        The layered conductor, displacement, tooling, and retained corrosion state.
    """

    def noise(pitch: Scalar, stream: int, /, *, at: Expr = position_m, detail: float = 1.0) -> Expr:
        return metric_noise(at, pitch, seed=math("ADD", seed, stream), detail=detail)

    def site(pitch: Scalar, stream: int, warp: Expr, /) -> MarkedSite:
        return marked_sites(position_m, xyz(pitch, pitch, pitch), seed=math("ADD", seed, stream), jitter=1.0, distortion=warp)

    scratch = profile(math("SUBTRACT", scratch_half_width_m, math("ABSOLUTE", scratch_distance_m)), (0.0, scratch_half_width_m))
    cut = scratch * scratch_depth_m
    maintained, elapsed = unit_factor(wear), positive(dose)
    polish = 1.0 - (1.0 - unit_factor(prior_polish)) * math("EXPONENT", -elapsed * maintained)
    abrasion = mixed(scratch, polish, 1.0)
    cast, grain = noise(form_pitch_m, 0), noise(grain_pitch_m, 3)
    drift = vector("SUBTRACT", cast.at("Color", bpy.types.NodeSocketColor), 0.5)
    hammer = site(form_pitch_m, 5, drift * form_pitch_m)
    dents = profile(hammer.distance, (0.05, 0.63)) * mixed(hammer.marks["Red"], 0.45, 1.0)
    formed = mixed(hammered, cast, dents)
    contact = position_m + drift * deposit_pitch_m
    skin = noise(oxide_pitch_m, 1, at=contact, detail=4.0)
    nucleation = profile(skin + (0.5 - formed) * 0.5, (0.28, 0.72))
    attack = unit_factor(exposure) * unit_factor(residence)
    growth = attack * unit_factor(oxygen) * positive(oxide_growth) * (2.0 * nucleation) ** 2.0
    clusters = noise(deposit_pitch_m, 2, at=contact, detail=5.0)
    aggregates = noise(math("SQRT", math("MULTIPLY", crystal_pitch_m, deposit_pitch_m)), 7, detail=3.0)
    grains = noise(crystal_pitch_m, 4, detail=2.0)
    supply = positive(solute_delivery)
    deposition = clusters + (aggregates - 0.5) * 0.5 + (skin - formed) * 0.25
    reception = profile(deposition + unit_factor(shelter) * (1.0 - deposition), (0.30, 0.74))
    capture = unit_factor(deposit_capture) * positive(deposit_growth) * reception
    oxidized, deposited, oxide_time = _uptake(elapsed, growth, maintained, initial_oxide, initial_deposit, supply, capture, positive(wash))
    pitting = 1.0 - (1.0 - unit_factor(prior_pitting)) * math("EXPONENT", -positive(pit_rate) * attack * positive(elapsed - unit_factor(passivation) * oxide_time))
    roughening = vector("SUBTRACT", aggregates.at("Color", bpy.types.NodeSocketColor), 0.5)
    pit = site(pit_pitch_m, 6, roughening * pit_radius_m)
    radius = math("MINIMUM", pit.support_m, pit_radius_m * pit.marks["Green"] ** 2.0)
    initiation = profile(pitting * reception, (pit.marks["Red"], 1.0))
    aperture = radius * math("SQRT", initiation)
    distance = aperture - pit.distance_m
    mouth = profile(distance, (0.0, 0.18 * aperture))
    erosion = initiation * pit_depth_m * pit.marks["Blue"] * profile(distance, (0.0, 0.74 * aperture))
    rim = profile(1.31 * aperture - pit.distance_m, (0.0, 0.31 * aperture)) * (1.0 - mouth)
    compact = oxide_thickness_m * mixed(skin, 0.5, 1.5)
    remaining_cut = positive(cut - deposited * deposit_thickness_m)
    deposit_state = positive(deposited - cut / deposit_thickness_m)
    oxide_state = positive(oxidized - remaining_cut / compact)
    oxide_height = oxide_state * positive(compact)
    deposit_height = deposit_state * positive(deposit_thickness_m)
    oxide = unit_factor(oxide_coverage) * profile(oxide_state, (0.0, 1.0)) * (oxide_height > 0.0)
    transmission = math("EXPONENT", -2.0 * oxide_height / math("MAXIMUM", oxide_absorption_m, 1e-12))
    deposit = mixed(math("GREATER_THAN", deposit_spread, 0.0), deposit_state > 0.0, 1.0 - math("EXPONENT", -deposit_state / deposit_spread))
    alloy = (1.0 - oxide) * (1.0 - deposit)
    coarse = reference_coarse_m + (2.0 * formed - 1.0) * form_height_m

    machined, brush, across, direction_weight, variance = _tool_marks(
        position_m - tool_origin_m,
        tool_axis,
        tool_direction,
        turning,
        axial_feed,
        tool_pitch_m,
        math("MULTIPLY", 1.0 - polish, tool_depth_m),
        (footprint_m, footprint_u_m, footprint_v_m),
        brush_length_m,
        math("MULTIPLY", 1.0 - polish, brush_depth_m),
        tool_crosshatch,
        tool_crosshatch_angle,
        tool_cusp,
        math("ADD", seed, 8.0),
    )
    grain_relief = (2.0 * grain - 1.0) * grain_height_m * resolved(footprint_m, grain_pitch_m)
    crystals = mixed(resolved(footprint_m, crystal_pitch_m), 0.5, grains)
    texture = (crystals - 0.5) * math("MINIMUM", deposit_height, crystal_pitch_m) * (1.0 - polish)
    retention = math("EXPONENT", -(oxide_height + deposit_height) / grain_pitch_m)
    cut_depth = positive(remaining_cut - oxidized * compact) + prior_cut_m
    loss = erosion + cut_depth
    stock = reference_relief_m + grain_relief * (1.0 - abrasion) + machined + brush - loss
    oxidized_height = stock + oxide_height
    crust_height = oxidized_height + deposit_height + texture

    face, edge = _conductor_fit(refractive_index, extinction)
    base = mixed(optical_fit, alloy_color, face)
    tint = mixed(optical_fit, edge_tint, edge)
    gloss = mixed(abrasion, alloy_roughness, polished_roughness)
    liquid = positive(wet_film_m)
    water_depth = (liquid > 0.0) * positive(liquid - crust_height)
    wet = profile(water_depth, (0.0, math("MAXIMUM", abs(math("ADD", grain_height_m, 0.0)), 0.000001)))
    coat = Coat(weight=wet, roughness=wet_roughness, ior=1.333, height_m=coarse + crust_height + water_depth)
    physical_dry = unit_factor(optical_fit) * (1.0 - wet)

    tangent = shading_vector(across, vector_type="VECTOR", to="WORLD")
    film = math("GREATER_THAN", film_thickness_um, 0.0) * unit_factor(film_coverage) * (1.0 - scratch)
    direction = direction_weight * brush_anisotropy * (1.0 - polish)
    fields = SurfaceFields(
        base_color=base,
        roughness=gloss,
        metalness=1.0,
        specular_color=tint,
        height_m=coarse,
        residual_m=stock,
        coat=msgspec.structs.replace(coat, weight=wet / (1.0 - physical_dry)),
        conductor=(refractive_index, extinction, physical_dry),
        orientation=Orientation.from_tangent(tangent, direction),
        slope_variance=variance,
        film=ThinFilm(film_thickness_um, film_ior, film),
    )
    oxidized_fields = SurfaceFields(
        base_color=mixed(transmission, oxide_color * mixed(nucleation, 0.36, 1.08), base),
        specular_color=mixed(transmission, (1.0, 1.0, 1.0, 1.0), tint),
        roughness=mixed(transmission, oxide_roughness, gloss),
        metalness=transmission,
        substrate_ior=oxide_ior,
        height_m=coarse,
        residual_m=oxidized_height,
        coat=coat,
        orientation=Orientation.from_tangent(tangent, direction * transmission),
        slope_variance=variance * retention**2,
    )
    crust_fields = SurfaceFields(
        base_color=deposit_color * (aggregates + 0.5) * (0.5 + crystals),
        roughness=mixed(crystals, deposit_roughness, math("ADD", deposit_roughness, 0.13, clamp=True)),
        diffuse_roughness=crystals,
        substrate_ior=deposit_ior,
        metalness=0.0,
        height_m=coarse,
        residual_m=crust_height,
        coat=coat,
    )
    layers = ((oxide, oxidized_fields), (deposit, crust_fields))
    growth_m = (1.0 - alloy) * oxide_height * resolved(geometry_step_m, oxide_pitch_m) + deposit * deposit_height * resolved(geometry_step_m, deposit_pitch_m)
    removed_m = erosion * resolved(geometry_step_m, aperture) + cut_depth * resolved(geometry_step_m, scratch_half_width_m)
    geometry = coarse + unit_factor(corrosion_displacement) * (growth_m - removed_m)
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump, layers=layers, geometry_m=geometry, phase_fields=("base_color", "roughness", "substrate_ior")) | {
        "alloy_edge_tint": tint,
        "alloy": alloy,
        "oxide": oxide * (1.0 - deposit),
        "deposit": deposit,
        "oxide_state": oxide_state,
        "deposit_state": deposit_state,
        "pitting_state": pitting,
        "oxide_transmission": transmission,
        "oxide_height_m": oxide_height,
        "deposit_height_m": deposit_height,
        "film_weight": alloy * film,
        "pits": mouth,
        "pit_depth_m": erosion,
        "pit_rim": rim,
        "cut_depth_m": cut_depth,
        "polish_state": polish,
        "wear": abrasion,
        "scratch": scratch,
        "coat_weight": wet,
        "wet_depth_m": water_depth,
        "tool_relief_m": machined,
        "brush_relief_m": brush,
        "tool_tangent": tangent,
    }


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
    crosshatch: Scalar,
    crosshatch_angle: Scalar,
    cusp: Scalar,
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
    taper = mixed(axial_feed, MapRange(interpolation_type="SMOOTHSTEP").node(center), 1.0)
    taper_gradient = radial * (6.0 * center * (1.0 - center) * math("SUBTRACT", 1.0, axial_feed) / pitch_m)
    turned = mixed(axial_feed, radial, spindle)
    spacing, horizontal, vertical = footprint
    compression = math("DIVIDE", pitch_m, brush_length_m)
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
        cut_pressure = 2.0 * metric_noise(streaks, pitch_m, seed=seed, detail=2.0) - 1.0
        resolved_brush = 1.0 - profile(math("MAXIMUM", abs(widths[1]), math("MAXIMUM", width, abs(widths[2]))) / tau, (0.5, 1.5))
        local_depth = depth_m * (1.0 + cut_pressure * score_ratio * resolved_brush)
        filtered_cut = amplitude * (first * cosine + cusp * second * math("COSINE", 2.0 * wave)) * local_depth
        score = cut_pressure * (1.0 + abs(cut_pressure))
        filtered_brush = brush_depth_m * score * amplitude * resolved_brush
        cusp_slope = vector("LENGTH", slope) * cusp * 2.0
        roughening = (variance + 0.5 * (1.0 - second**2) * cusp_slope**2) * local_depth**2 + (1.0 - resolved_brush**2) * (amplitude * brush_depth_m / pitch_m) ** 2
        return filtered_cut, filtered_brush, roughening

    def straight(direction: Expr, /) -> tuple[Expr, Expr, Expr]:
        coordinate = vector("DOT_PRODUCT", plane, direction)
        streaks = plane * compression + direction * (coordinate * (1.0 - compression))
        return pass_response(coordinate, direction, 1.0, xyz(), streaks)

    crossed = across * math("COSINE", crosshatch_angle) + along * math("SINE", crosshatch_angle)
    crossed_weight = unit_factor(crosshatch)
    weights = ((1.0 - turning) * (1.0 - crossed_weight), (1.0 - turning) * crossed_weight, turning)
    passes = (straight(across), straight(crossed), pass_response(turned_coordinate, turned, taper, taper_gradient, turned_streaks))
    directions = (across, crossed, vector("NORMALIZE", turned))
    strengths = (*weights[:2], turning * taper * vector("LENGTH", turned))

    def moment(axis: Expr, /) -> Expr:
        return reduce(add, (direction * (weight * vector("DOT_PRODUCT", axis, direction)) for direction, weight in zip(directions, strengths, strict=True)))

    favored = mixed(strengths[0] > strengths[1], crossed, across)
    initial = mixed(strengths[2] > math("MAXIMUM", *strengths[:2]), favored, directions[2])
    tangent = vector("NORMALIZE", moment(moment(initial)))
    coherence = math("MAXIMUM", 2.0 * vector("DOT_PRODUCT", tangent, moment(tangent)) - reduce(add, strengths), 0.0)
    cut, brush, variance = (
        reduce(add, (response * weight**power for response, weight in zip(values, weights, strict=True))) for power, values in zip((1, 1, 2), zip(*passes, strict=True), strict=True)
    )
    return cut, brush, tangent, coherence, variance


def _uptake(elapsed: Expr, growth: Expr, abrasion: Expr | float, initial_oxide: Scalar, initial_deposit: Scalar, supply: Expr, capture: Expr, wash: Expr, /) -> tuple[Expr, Expr, Expr]:
    """Advances compact oxide and loose solids and integrates exposed oxide over time."""

    def kernel(rate: Expr, /) -> Expr:
        interval = elapsed * rate
        return elapsed * mixed(interval > 0.012, 1.0 - interval * (0.5 - interval / 6.0), (1.0 - math("EXPONENT", -interval)) / interval)

    oxide_rate, deposit_loss = growth + abrasion, wash + 2.0 * abrasion
    oxide_survival, deposit_survival = (math("EXPONENT", -elapsed * rate) for rate in (oxide_rate, deposit_loss))
    equilibrium = growth / oxide_rate
    initial_offset = math("SUBTRACT", unit_factor(initial_oxide), equilibrium)
    oxide_time = elapsed * equilibrium + kernel(oxide_rate) * initial_offset
    overlap = math("EXPONENT", -elapsed * math("MINIMUM", oxide_rate, deposit_loss)) * kernel(abs(oxide_rate - deposit_loss))
    deposit = math("MAXIMUM", initial_deposit, 0.0) * deposit_survival + capture * ((supply + growth * (1.0 - equilibrium)) * kernel(deposit_loss) - growth * initial_offset * overlap)
    return equilibrium + initial_offset * oxide_survival, math("MAXIMUM", deposit, 0.0), oxide_time


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Alloy", "metal"]
