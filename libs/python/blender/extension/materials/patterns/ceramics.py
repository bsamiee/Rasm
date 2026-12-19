"""Fired ceramic body, vitrified glaze and chronological fracture fields."""

from typing import Annotated

import bpy
from msgspec import Meta

from ...nodes.groups import grouped
from ...nodes.sampling import POSITION, stored
from ...nodes.terms import Expr, math, mixed, rgba, Scalar, switched, Term, vector, xyz
from ...nodes.textures import Noise, Voronoi
from ..closures import unit_factor
from ..surfaces import Coat, SurfaceFields
from ..weathering import Color, Factor, Ior, marked_sites, metric_noise, profile, strongest

type Distance = Annotated[Scalar, bpy.types.NodeSocketFloatDistance]
type Direction = Annotated[Term, bpy.types.NodeSocketVector]


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_modifier": True})
def glaze_traces(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    primary: Annotated[Term, bpy.types.NodeSocketGeometry] = None,
    secondary: Annotated[Term, bpy.types.NodeSocketGeometry] = None,
    tertiary: Annotated[Term, bpy.types.NodeSocketGeometry] = None,
    meters_per_unit: Scalar = 1.0,
    sheet: Annotated[int | Expr, bpy.types.NodeSocketInt] = 0,
    trace_sheet: Annotated[int | Expr, bpy.types.NodeSocketInt] = 0,
    reach_m: Annotated[Distance, Meta(description="Maximum sampled distance, beyond the widest aged fracture halo.")] = 0.01,
    attribute: Annotated[str | Expr, bpy.types.NodeSocketString] = "glaze_trace_distance_m",
) -> Expr:
    """Store distances to three fitted curve generations as a vector attribute.

    Supply curves and mesh in the same frame. Assign matching sheet IDs to
    separate adjacent surfaces. Read the attribute's vector as Trace Distance M
    in Fired Glaze. Use a dense mesh or bake on a metric chart for narrow marks.

    Returns:
        The receiving mesh with ordered trace distances in meters.
    """
    reach = math("MAXIMUM", reach_m, 0.0)

    def distance(curves: Term, /) -> Expr:
        wire = Expr.of(bpy.types.GeometryNodeCurveToMesh, curves, socket="Mesh", socket_type=bpy.types.NodeSocketGeometry)
        nearest = Expr(
            kind=bpy.types.GeometryNodeProximity,
            inputs=(("Target", wire), ("Group ID", trace_sheet), ("Source Position", POSITION), ("Sample Group ID", sheet)),
            members={"target_element": "EDGES"},
            socket="Distance",
        )
        return switched(nearest.at("Is Valid", bpy.types.NodeSocketBool), reach, math("MINIMUM", reach, nearest * meters_per_unit))

    return stored(geometry, attribute, xyz(*map(distance, (primary, secondary, tertiary))))


def _cracks(position_m: Expr, normal: Expr, pitch_m: Scalar, width_m: Scalar, drive: Expr, age: Scalar, seed: Scalar, guide: Term, /) -> tuple[Expr, Expr, Expr, Expr]:
    point = position_m / pitch_m
    warp = Noise(noise_dimensions="4D", scale=1.8, detail=1.6).node(point, seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    domain = point + (xyz(warp["Red"], warp["Green"], warp["Blue"]) - 0.5) * 0.38
    cell = Voronoi(scale=1.0).node(domain, socket="Color", socket_type=bpy.types.NodeSocketColor)
    local = domain - cell.at("Position", bpy.types.NodeSocketVector)
    red, green, blue = cell["Red"], cell["Green"], cell["Blue"]
    direction = vector("NORMALIZE", vector("CROSS_PRODUCT", normal, xyz(red, green, blue) - 0.5))
    across = vector("CROSS_PRODUCT", normal, direction)
    division = vector("DOT_PRODUCT", local, direction) - (green - 0.5) * 0.36
    terminal = vector("DOT_PRODUCT", local, across) + (blue - 0.5) * 0.58
    daughter = math("MAXIMUM", abs(terminal + 0.24 * division), division * math("SIGN", red - 0.5))
    parent = Voronoi(scale=1.0, feature="DISTANCE_TO_EDGE").node(domain, socket="Distance")
    first = profile(drive, (0.0, 0.30))
    second = profile(drive - red, (0.0, 0.25))
    third = second * profile(drive - blue, (0.0, 0.21))
    radius = math("MULTIPLY", width_m, 0.5)
    halo = radius * (1.0 + math("MULTIPLY", 3.0, age))
    guides = Expr.of(bpy.types.ShaderNodeSeparateXYZ, guide)

    def fracture(channel: Expr, distance: Expr, presence: Scalar, taper: float, /) -> tuple[Expr, Expr]:
        procedural = channel < 0.0
        separation = mixed(procedural, channel, distance * pitch_m) / taper
        active = mixed(procedural, 1.0, presence) * first
        return active * (1.0 - profile(separation, (0.0, radius))), active * (1.0 - profile(separation, (0.0, halo))) * taper

    early, middle, late = (
        fracture(guides.at(axis), distance, presence, taper)
        for axis, distance, presence, taper in zip(("X", "Y", "Z"), (parent, abs(division), daughter), (1.0, second, third), (1.0, 0.66, 0.41), strict=True)
    )
    branches = math("MAXIMUM", middle[0], late[0])
    penetration = strongest((early[0], middle[0] * 0.66, late[0] * 0.41))
    return math("MAXIMUM", early[0], branches), branches, penetration, strongest((early[1], middle[1], late[1]))


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "shape": ("face", "edge", "concavity", "chip", "body_height_m", "chip_depth_m", "rest_normal", "meters_per_unit", "coarse_bump"),
        "fired_body": ("body_color", "slip_color", "body_roughness", "body_scatter_m", "grain_pitch_m", "grain_relief_m", "firing", "firing_pitch_m", "batch", "seed"),
        "application": ("glaze_thickness_m", "fired_thickness_m", "pool_depth_m", "edge_thinning", "flow_axis", "flow_pitch_m", "heatwork"),
        "glass": ("glaze_transmittance", "glaze_ior", "glaze_roughness", "cloud_color", "scattering_m_inv", "pinholes", "pinhole_pitch_m"),
        "fracture_and_wear": ("crazing", "cooling_fit", "craze_pitch_m", "craze_width_m", "craze_depth_m", "trace_distance_m", "age", "craze_stain", "stain_color", "abrasion", "abrasion_axis"),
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
    body_height_m: Distance = 0.0,
    chip_depth_m: Distance = 0.0011,
    rest_normal: Direction = (0.0, 0.0, 1.0),
    meters_per_unit: Scalar = 1.0,
    coarse_bump: Factor = 0.0,
    body_color: Color = (0.41, 0.175, 0.086, 1.0),
    slip_color: Color = (0.65, 0.46, 0.29, 1.0),
    body_roughness: Factor = 0.72,
    body_scatter_m: Distance = 0.0,
    grain_pitch_m: Distance = 0.00125,
    grain_relief_m: Distance = 0.00016,
    firing: Factor = 0.48,
    firing_pitch_m: Distance = 0.12,
    batch: Factor = 0.5,
    seed: Scalar = 0.0,
    glaze_thickness_m: Distance = 0.00042,
    fired_thickness_m: Annotated[Distance, Meta(description="Fired film thickness from geometry or a calibrated map. A negative value uses local pooling.")] = -1.0,
    pool_depth_m: Distance = 0.00069,
    edge_thinning: Factor = 0.69,
    flow_axis: Direction = (0.0, 0.0, 1.0),
    flow_pitch_m: Distance = 0.035,
    heatwork: Factor = 0.55,
    glaze_transmittance: Color = (0.92, 0.55, 0.27, 1.0),
    glaze_ior: Ior = 1.51,
    glaze_roughness: Factor = 0.18,
    cloud_color: Color = (0.86, 0.9, 0.88, 1.0),
    scattering_m_inv: Annotated[Scalar, Meta(ge=0.0)] = 0.0,
    pinholes: Factor = 0.24,
    pinhole_pitch_m: Distance = 0.0026,
    crazing: Factor = 0.74,
    cooling_fit: Annotated[Scalar, Meta(description="Normalized signed cooling mismatch. Positive values put glaze in tension.")] = 1.0,
    craze_pitch_m: Distance = 0.016,
    craze_width_m: Distance = 0.00034,
    craze_depth_m: Distance = 0.00009,
    trace_distance_m: Annotated[Direction, Meta(description="Metric distance to each authored curve generation. Negative channels use the corresponding procedural generation.")] = (-1.0, -1.0, -1.0),
    age: Factor = 0.43,
    craze_stain: Factor = 0.48,
    stain_color: Color = (0.073, 0.040, 0.022, 1.0),
    abrasion: Factor = 0.0,
    abrasion_axis: Direction = (1.0, 0.0, 0.0),
) -> dict[str, Term]:
    """Glaze a ceramic with metric fields in its firing frame.

    Rest Normal and the upward Flow Axis use Position M's axes. Edge and
    Concavity describe convex and retaining geometry. Face defines application
    coverage and Chip exposes recessed clay, with zero depth for meshed chips.
    Link Fired Thickness M to a measured map or the final film attribute
    from mesh transport to use an already redistributed film.

    Glaze Transmittance is scene-linear round-trip RGB through one millimeter.
    Scattering is an effective diffuse fit for cloudy glaze. Body Scatter M
    activates native substrate subsurface scattering on a modeled ceramic body.

    Returns:
        The surface, independent substrate and coat relief, and glaze diagnostics.
    """
    normal = vector("NORMALIZE", rest_normal)
    up = vector("NORMALIZE", flow_axis)
    facing = vector("DOT_PRODUCT", up, normal)
    slope = up - vector("SCALE", normal, facing)
    drift = position_m - vector("PROJECT", position_m, slope) * 0.83
    stream = metric_noise(drift, flow_pitch_m, seed=seed, detail=1.5)
    pool = math("MULTIPLY", pool_depth_m, concavity) * (0.5 + facing * 0.5)
    laid = math("MULTIPLY", glaze_thickness_m, 1.0 - math("MULTIPLY", edge, edge_thinning))
    local = math("MAXIMUM", laid + (stream - 0.5) * math("MULTIPLY", glaze_thickness_m, heatwork) * 0.55, 0.0)
    unfitted = math("LESS_THAN", fired_thickness_m, 0.0)
    film = mixed(unfitted, math("MAXIMUM", fired_thickness_m, 0.0), local + pool)
    pooled = mixed(unfitted, math("MAXIMUM", math("SUBTRACT", fired_thickness_m, laid), 0.0), pool)

    kiln = metric_noise(position_m, firing_pitch_m, seed=math("ADD", seed, 1.0), detail=1.2)
    reduction = math("MULTIPLY_ADD", batch, 0.5, (kiln - 1.0) * 0.5) * firing
    grain = metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, 2.0), detail=1.6)
    grit = profile(grain, (0.55, 0.78))
    drag = position_m - vector("PROJECT", position_m, abrasion_axis) * 0.97
    score = Voronoi(scale=1.0, randomness=0.84).node(drag / grain_pitch_m, socket="Distance")
    scratch = math("MULTIPLY", abrasion, 1.0 - profile(score, (0.0, 0.12)))
    worn = math("MAXIMUM", film - math("MULTIPLY", glaze_thickness_m, abrasion) * (0.57 + edge * 0.43 + grit * 0.16), 0.0)

    bubbles = marked_sites(position_m, xyz(pinhole_pitch_m, pinhole_pitch_m, pinhole_pitch_m), seed=math("ADD", seed, 3.0), jitter=0.68)
    radius = bubbles.support_m * (0.21 + bubbles.marks["Green"] * 0.58)
    burial = film * bubbles.marks["Blue"]
    mouth = math("SQRT", math("MAXIMUM", radius**2.0 - burial**2.0, 0.0)) * (1.0 - math("MULTIPLY", heatwork, 0.78))
    gas = profile(math("MULTIPLY", pinholes, 0.58 + kiln * 0.49) - bubbles.marks["Red"], (0.0, 0.14))
    penetration = profile(mouth - bubbles.distance_m, (0.0, mouth))
    pits = gas * penetration
    rim = gas * profile(mouth * 1.34 - bubbles.distance_m, (0.0, mouth * 0.34)) * (1.0 - penetration)

    strain = math("MAXIMUM", cooling_fit, 0.0)
    relative_depth = 2.0 * film / (film + glaze_thickness_m)
    drive = math("MULTIPLY", crazing, strain**2.0 * (0.76 + kiln * 0.46) * math("SQRT", relative_depth), clamp=True)
    craze, branches, crack_depth, halo = _cracks(position_m, normal, craze_pitch_m, craze_width_m, drive, age, math("ADD", seed, 4.0), trace_distance_m)
    loss = strongest((pits * (radius + burial), crack_depth * craze_depth_m, scratch * grain_relief_m * 0.26))
    remaining = math("MAXIMUM", worn - loss, 0.0)

    coverage = math("MULTIPLY", face, math("SUBTRACT", 1.0, chip, clamp=True)) * math("GREATER_THAN", worn, 0.0)
    coat_weight = remaining / (remaining + loss * 0.05)
    glaze = coverage * coat_weight
    body = math("SUBTRACT", body_height_m, math("MULTIPLY", chip, chip_depth_m))
    body_relief = (grain - 0.5 - grit * 0.31) * grain_relief_m
    slip_relief = body_relief / (1.0 + worn / grain_relief_m)
    glass_relief = (grain - 0.5) * grain_relief_m * (1.0 - math("MULTIPLY", heatwork, 0.85)) + rim * radius * 0.14
    coarse = body + coverage * worn
    top = body + slip_relief + remaining + glass_relief
    exterior = mixed(coverage, body + body_relief, top)

    clay_color = mixed(grit * 0.42, body_color, slip_color) * (1.0 + reduction * 0.55)
    clay_roughness = unit_factor(math("MULTIPLY_ADD", grit, 0.16, body_roughness))
    slip_roughness = mixed(worn / (worn + grain_relief_m), clay_roughness, 0.38)
    cloud = 1.0 - math("EXPONENT", -math("MULTIPLY", scattering_m_inv, remaining) * (1.0 + gas * (1.0 - penetration)))
    stain = math("MULTIPLY", craze_stain, halo * age)
    stained_slip = mixed(stain, (1.0 - reduction * 0.45) * slip_color, stain_color)
    slip = mixed(cloud, stained_slip, cloud_color)
    optical_depth = remaining * 1000.0 * (1.0 + reduction)
    channels = Expr.of(bpy.types.ShaderNodeSeparateColor, glaze_transmittance, members={"mode": "RGB"})
    transmittance = rgba(*(channels.at(channel) ** optical_depth for channel in ("Red", "Green", "Blue")))
    scuff = math("MULTIPLY", abrasion, 0.58 + grit * 0.42)
    coat_roughness = unit_factor(math("ADD", glaze_roughness, scuff * 0.31 + scratch * 0.19 + pits * 0.15 + halo * age * 0.18))

    scatter = {"Subsurface Weight": math("GREATER_THAN", body_scatter_m, 0.0), "Subsurface Radius": math("DIVIDE", body_scatter_m, meters_per_unit)}
    clay = SurfaceFields(
        base_color=clay_color, roughness=clay_roughness, diffuse_roughness=0.62, substrate_ior=1.48, height_m=body, residual_m=body_relief, parameters=scatter | {"Subsurface Color": clay_color}
    )
    coated = SurfaceFields(
        base_color=slip,
        roughness=slip_roughness,
        diffuse_roughness=0.26,
        substrate_ior=1.46,
        height_m=body,
        residual_m=slip_relief,
        coat=Coat(weight=coat_weight, roughness=coat_roughness, ior=glaze_ior, color=transmittance, height_m=top),
        parameters=scatter | {"Subsurface Color": slip},
    )
    surface = clay.outputs(meters_per_unit, coarse_bump=coarse_bump, geometry_m=coarse, layers=((coverage, coated),))
    return surface | {
        "height_m": exterior,
        "residual_m": exterior - surface["coarse_m"],
        "body_height_m": surface["height_m"],
        "body_coverage": 1.0 - glaze,
        "glaze_coverage": glaze,
        "glaze_thickness_m": coverage * remaining,
        "coat_height_m": top,
        "coat_weight": glaze,
        "coat_roughness": coat_roughness,
        "coat_color": transmittance,
        "coat_ior": glaze_ior,
        "firing": unit_factor(0.5 + reduction),
        "pooling": glaze * pooled / film,
        "pool_depth_m": coverage * pooled * remaining / film,
        "crazing": coverage * craze,
        "craze_branches": coverage * branches,
        "craze_stain": coverage * stain,
        "pinholes": coverage * pits,
        "abrasion": scuff,
        "scratches": glaze * scratch,
    }
