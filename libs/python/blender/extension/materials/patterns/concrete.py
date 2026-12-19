"""Formwork, placement and exposed concrete in metric stock coordinates."""

from collections.abc import Callable
from math import pi
from typing import Annotated

import bpy

from ...nodes.groups import grouped
from ...nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from ...nodes.textures import Noise, Voronoi, WhiteNoise
from ..surfaces import SurfaceFields
from ..weathering import Color, Factor, marked_sites, metric_noise, profile


def _scatter_frame(position: Expr, /, *, invert: bool = False) -> Expr:
    return Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=(("Vector", position), ("Axis", (1.0, 1.0, 1.0)), ("Angle", pi / 3.0)),
        members={"rotation_type": "AXIS_ANGLE", "invert": invert},
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
    )


def _formwork(position: Expr, width: Scalar, length: Scalar, gap: Scalar, ring_spacing: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr]:
    rising = position["Z"] / width
    row = math("FLOOR", rising)
    running = position["X"] / length + WhiteNoise().node(xyz(row, seed))
    column = math("FLOOR", running)
    across = math("FRACT", rising)
    along = math("FRACT", running)
    marks = WhiteNoise().node(xyz(column, row, seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
    edge = math("MINIMUM", math("MINIMUM", along, 1.0 - along) * length, math("MINIMUM", across, 1.0 - across) * width)
    half_gap = math("MULTIPLY", gap, 0.5)
    seam = profile(half_gap - edge, (0.0, half_gap))

    radial = (across - marks["Green"]) * width
    depth = position["Y"] + width * mixed(marks["Blue"], 0.24, 0.88)
    taper = (along - 0.5) * width * (marks["Red"] - 0.5)
    knot_distance = vector("LENGTH", xyz((along - marks["Red"]) * length * 0.45, position["Y"], radial))
    knot_span = math("MULTIPLY", width, 0.28)
    knot = profile(knot_span - knot_distance, (0.0, knot_span)) * profile(marks["Blue"], (0.46, 0.78))
    ring = vector("LENGTH", xyz(depth + taper, radial)) + knot * knot_span
    waviness = Noise(scale=1.0, detail=1.0).node(xyz(along * 8.0, position["Y"] / width, across * 2.0) + column)
    period = ring / ring_spacing + waviness
    latewood = profile(math("PINGPONG", period, 0.5), (0.28, 0.49))
    return seam, marks["Red"] - 0.5, latewood * (0.5 + waviness) - 0.44


def _air_voids(position: Expr, pitch: Scalar, maximum_radius: Scalar, occupancy: Scalar, formation: Callable[[Expr], Expr], seed: Scalar, /) -> tuple[Expr, Expr]:
    site = marked_sites(_scatter_frame(position), xyz(pitch, pitch, pitch), seed=seed, jitter=0.5)
    local = _scatter_frame(site.offset_m, invert=True)
    trapped = formation(position - local)
    shape = site.marks["Blue"]
    aperture = math("MINIMUM", mixed(site.marks["Green"] ** 1.8, 0.13, 1.0) * maximum_radius * mixed(trapped, 0.55, 1.0), site.support_m)
    present = (site.marks["Red"] < trapped * occupancy) * (aperture > 0.0)
    body = xyz(local["X"] + (shape - 0.5) * local["Z"], local["Y"] * 1.42, local["Z"] * mixed(shape, 0.72, 1.18)) / aperture
    rim = (Noise(scale=2.0, detail=1.0).node(body) - 0.5) * 0.46
    intrusion = 1.0 - vector("LENGTH", body) + rim
    bound = profile(site.support - site.distance, (0.0, site.support * 0.19)) * present
    mouth = profile(intrusion, (0.0, 0.20)) * bound
    depth = mouth * (0.58 + 0.42 * profile(intrusion, (0.14, 1.0))) * aperture
    return mouth, depth


def _aggregate(position: Expr, pitch: Scalar, loading: Scalar, seed: Scalar, /) -> tuple[Expr, Expr]:
    at = _scatter_frame(position) / pitch + xyz(seed, seed * math("SQRT", 2.0), seed * math("SQRT", 3.0))
    edge = Voronoi(feature="DISTANCE_TO_EDGE", scale=1.0).node(at, socket="Distance")
    marks = Voronoi(scale=1.0).node(at, socket="Color", socket_type=bpy.types.NodeSocketColor)
    mortar = mixed(marks["Green"] ** 2.0, 0.045, 0.29)
    grain = profile(edge - mortar, (0.0, 0.045)) * (marks["Red"] < loading)
    return grain, marks["Blue"]


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "formwork": ("form_contact", "board_width_m", "board_length_m", "form_gap_m", "form_seam_m", "board_step_m", "ring_spacing_m", "wood_transfer_m"),
        "placement": ("lift_height_m", "lift_band_m", "lift_relief_m", "laitance_strength", "pore_pitch_m", "pore_radius_m", "pore_occupancy", "pore_depth_ratio"),
        "cement": ("paste_color", "laitance_color", "paste_roughness", "powder_roughness", "paste_roll_m", "sand_pitch_m", "sand_relief_m"),
        "exposure": ("fracture", "construction_m", "aggregate_pitch_m", "aggregate_loading", "aggregate_dark", "aggregate_light", "aggregate_roughness", "matrix_loss_m"),
    },
)
def concrete(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector],
    /,
    *,
    seed: Scalar = 0.0,
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    form_contact: Factor = 1.0,
    board_width_m: Scalar = 0.137,
    board_length_m: Scalar = 1.65,
    form_gap_m: Scalar = 0.0018,
    form_seam_m: Scalar = 0.00074,
    board_step_m: Scalar = 0.0004,
    ring_spacing_m: Scalar = 0.0024,
    wood_transfer_m: Scalar = 0.00028,
    lift_height_m: Scalar = 0.49,
    lift_band_m: Scalar = 0.027,
    lift_relief_m: Scalar = -0.00018,
    laitance_strength: Factor = 0.56,
    pore_pitch_m: Scalar = 0.010,
    pore_radius_m: Scalar = 0.0024,
    pore_occupancy: Factor = 0.36,
    pore_depth_ratio: Factor = 0.58,
    paste_color: Color = (0.34, 0.315, 0.277, 1.0),
    laitance_color: Color = (0.48, 0.449, 0.389, 1.0),
    paste_roughness: Factor = 0.64,
    powder_roughness: Factor = 0.88,
    paste_roll_m: Scalar = 0.094,
    sand_pitch_m: Scalar = 0.00074,
    sand_relief_m: Scalar = 0.00011,
    fracture: Factor = 0.0,
    construction_m: Scalar = 0.0,
    aggregate_pitch_m: Scalar = 0.009,
    aggregate_loading: Factor = 0.82,
    aggregate_dark: Color = (0.17, 0.146, 0.114, 1.0),
    aggregate_light: Color = (0.415, 0.371, 0.315, 1.0),
    aggregate_roughness: Factor = 0.77,
    matrix_loss_m: Scalar = 0.00053,
) -> dict[str, Term]:
    """Evaluate a concrete surface in rest meters, with board length along X and pour rise along Z.

    Form Contact controls timber transfer on intact cement. Use zero for flat liners
    or trowelled faces. Lift Band controls the width of placement evidence below a
    lift and disables lift marks at zero. Positive Form Seam raises a concrete fin.
    Pore Occupancy sets the upper probability of an air pocket at a candidate site.
    Pore Radius is an upper bound, limited by spacing to keep pockets separate.

    Fracture accepts a chip or erosion mask from geometry and exposes the underlying
    aggregate. Aggregate Loading is the probability that a candidate cell contains
    stone. Matrix Loss lowers exposed binder between stones. Construction accepts
    signed relief from layout, including tie seats, joints and chipped edges.

    Skin and Aggregate mark material phases. Pores and Form Joint identify openings
    and board contacts. Capillary Access identifies exposed binder for water fields.

    Returns:
        Signed relief, material response and registered masks for exposed constituents.
    """
    skin = math("SUBTRACT", 1.0, fracture)
    contact = skin * form_contact
    seam, step, imprint = _formwork(position_m, board_width_m, board_length_m, form_gap_m, ring_spacing_m, seed)
    contact_face = contact * (1.0 - seam)

    def roll(at: Expr, /) -> Expr:
        return metric_noise(at, paste_roll_m, seed=math("ADD", seed, 1.0), detail=1.0)

    def lift(at: Expr, /) -> Expr:
        unsettled = at["Z"] + (roll(at) - 0.5) * lift_band_m
        phase = (unsettled / lift_height_m + 0.5) % 1.0 - 0.5
        width = mixed(phase < 0.0, math("MULTIPLY", lift_band_m, 0.22), lift_band_m)
        return profile(width - abs(phase * lift_height_m), (0.0, width))

    def formation(at: Expr, /) -> Expr:
        release = profile(roll(at), (0.28, 0.73))
        return mixed(lift(at), mixed(release, 0.18, 0.72), 1.0)

    rolled = profile(roll(position_m), (0.24, 0.73))
    lift_band = lift(position_m)
    laitance = skin * lift_band * laitance_strength * mixed(rolled, 0.32, 1.0)
    pores, air_loss = _air_voids(position_m, pore_pitch_m, pore_radius_m, pore_occupancy, formation, math("ADD", seed, 2.0))
    grain, mineral = _aggregate(position_m, aggregate_pitch_m, aggregate_loading, math("ADD", seed, 3.0))
    stone = grain * fracture
    exposed_paste = fracture * (1.0 - grain)
    matrix = 1.0 - stone
    open_pores = matrix * pores
    veiling = (0.2 * rolled + contact_face * (0.11 + 0.14 * step)) * (1.0 - open_pores)
    paste = mixed(veiling + laitance * (1.0 - veiling), paste_color, laitance_color)
    exposed = mixed(mineral, aggregate_dark, aggregate_light)
    pigment = mixed(stone, paste, exposed)
    friable = fracture + 0.74 * laitance + 0.26 * skin * rolled
    rough_paste = mixed(friable, paste_roughness, powder_roughness)
    roughness = mixed(stone, rough_paste, aggregate_roughness)

    joint = contact * seam
    leakage = profile(metric_noise(position_m, math("MULTIPLY", form_gap_m, 7.0), seed=seed, detail=1.0), (0.31, 0.68))
    form_height = contact_face * step * board_step_m + joint * mixed(leakage, 0.24, 1.0) * form_seam_m
    coarse = form_height + skin * lift_band * lift_relief_m + construction_m - exposed_paste * matrix_loss_m
    sand = metric_noise(position_m, sand_pitch_m, seed=math("ADD", seed, 4.0), detail=0.0) - 0.5
    residual = sand * sand_relief_m * mixed(fracture, 0.43, 1.0) * matrix - contact_face * imprint * wood_transfer_m - matrix * air_loss * pore_depth_ratio
    fields = SurfaceFields(base_color=pigment, roughness=roughness, height_m=coarse, residual_m=residual)
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump) | {
        "skin": skin * (1.0 - open_pores),
        "form_joint": joint,
        "laitance": laitance,
        "pores": open_pores,
        "aggregate": stone,
        "capillary_access": exposed_paste + laitance,
    }


__all__ = ["concrete"]
