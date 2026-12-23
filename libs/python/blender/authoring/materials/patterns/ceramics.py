"""Fired ceramic body, vitrified glaze and chronological fracture fields."""

from math import sqrt
from typing import Annotated

import bpy
from msgspec import Meta

from rasm.materials.surfaces.fields import Coat, relief, SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor, Ior, unit_factor
from rasm.materials.weathering.fields import marked_sites, metric_noise, profile, strongest
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.terms import Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import Noise, Voronoi, WhiteNoise
from rasm.nodes.geometry.fields import POSITION, stored
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type Distance = Annotated[Scalar, bpy.types.NodeSocketFloatDistance]
type Direction = Annotated[Term, bpy.types.NodeSocketVector]

# --- [OPERATIONS] -----------------------------------------------------------------------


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

    Supply curves and mesh in the same frame. Give nearby folds different sheet
    IDs or register their curves on a flattened metric chart. Read the vector
    attribute as Trace Distance M in Fired Glaze. Missing curves use Reach M.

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


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "shape": ("face", "edge", "concavity", "chip", "body_height_m", "chip_depth_m", "rest_normal", "meters_per_unit", "geometry_step_m", "coarse_bump"),
        "fired_body": ("body_color", "slip_color", "slip_thickness_m", "body_roughness", "body_scatter_m", "grain_pitch_m", "grain_relief_m", "firing", "firing_pitch_m", "batch", "seed"),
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
    geometry_step_m: Annotated[Distance, Meta(description="Rest-space mesh interval. Zero lets all modeled damage contribute to displacement.")] = 0.001,
    coarse_bump: Factor = 0.0,
    body_color: Color = (0.41, 0.175, 0.086, 1.0),
    slip_color: Color = (0.65, 0.46, 0.29, 1.0),
    slip_thickness_m: Annotated[Distance, Meta(description="Fired slip thickness in the applied area. Zero glazes the ceramic body directly.")] = 0.00012,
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
    Concavity describe convex and retaining geometry. Face applies slip and
    glaze. Chip removes both and opens recessed clay, with zero depth for an
    existing mesh recess.
    Link Fired Thickness M to a measured map or the final film attribute
    from mesh transport to use an already redistributed film.

    Glaze Transmittance is scene-linear round-trip RGB through one millimeter.
    Scattering fits reflected cloudiness in the glaze. Body Scatter M activates
    native substrate subsurface scattering on a modeled ceramic body.

    Returns:
        The surface, exterior contour and normal, independent substrate and
        coat relief, and film, exposed slip, and damage fields.
    """
    normal = vector("NORMALIZE", rest_normal)
    up = vector("NORMALIZE", flow_axis)
    facing = 0.5 + 0.5 * vector("DOT_PRODUCT", up, normal)
    stream = metric_noise(position_m - vector("PROJECT", position_m, up) * 0.84, flow_pitch_m, seed=seed, detail=1.5)
    pool = math("MULTIPLY", pool_depth_m, concavity) * facing * (0.72 + stream * 0.56)
    laid = math("MULTIPLY", glaze_thickness_m, 1.0 - math("MULTIPLY", edge, edge_thinning))
    local = laid * (1.0 + (stream - 0.5) * heatwork * (1.0 - facing * 0.64))
    unfitted = math("LESS_THAN", fired_thickness_m, 0.0)
    film = mixed(unfitted, fired_thickness_m, local + pool)
    pooled = math("MAXIMUM", film - local, 0.0)

    kiln = metric_noise(position_m, firing_pitch_m, seed=math("ADD", seed, 1.0), detail=1.2)
    reduction = math("MULTIPLY_ADD", batch, 0.5, (kiln - 1.0) * 0.5) * firing
    grain = metric_noise(position_m, grain_pitch_m, seed=math("ADD", seed, 2.0), detail=1.6)
    grit = profile(grain, (0.55, 0.78))
    drag = position_m - vector("PROJECT", position_m, abrasion_axis) * 0.97
    score = Voronoi(scale=1.0).node(drag / grain_pitch_m, socket="Distance")
    scratch = math("MULTIPLY", abrasion, 1.0 - profile(score, (0.0, 0.12)))
    worn = math("MAXIMUM", film - math("MULTIPLY", glaze_thickness_m, abrasion) * (0.57 + math("MULTIPLY", edge, 0.43) + grit * 0.16), 0.0)

    bubbles = marked_sites(position_m + vector("SCALE", normal, film), xyz(pinhole_pitch_m, pinhole_pitch_m, pinhole_pitch_m), seed=math("ADD", seed, 3.0), jitter=0.68)
    radius = bubbles.support_m * (0.31 + bubbles.marks["Green"] * 0.68)
    burial = vector("DOT_PRODUCT", bubbles.offset_m, normal)
    radial = vector("LENGTH", bubbles.offset_m - vector("SCALE", normal, burial))
    mouth = math("SQRT", math("MAXIMUM", radius**2.0 - burial**2.0, 0.0)) * (1.0 - math("MULTIPLY", heatwork, 0.76))
    fired = film > 0.0
    gas = fired * profile(math("MULTIPLY", pinholes, 0.65 + kiln * 0.52) - bubbles.marks["Red"], (0.0, 0.18))
    opening = profile(mouth - radial, (0.0, mouth))
    pits = gas * opening
    rim = gas * profile(mouth * 1.28 - radial, (0.0, mouth * 0.28)) * (1.0 - opening) * mouth * worn / film * 0.16
    pit_cut = pits * (radius + burial)

    strain = math("MAXIMUM", cooling_fit, 0.0)
    relative_depth = 2.0 * film / (film + glaze_thickness_m)
    drive = unit_factor(math("MULTIPLY", crazing, strain * math("SQRT", relative_depth) * (0.54 + kiln * 0.92)))
    craze, branches, fissure, halo = _cracks(position_m, normal, craze_pitch_m, craze_width_m, drive, age, math("ADD", seed, 4.0), trace_distance_m)
    crack_cut = fissure * craze_depth_m
    score_cut = scratch * grain_relief_m * 0.26
    loss = strongest((pit_cut, crack_cut, score_cut))

    application = math("MULTIPLY", face, math("SUBTRACT", 1.0, chip, clamp=True))
    body = math("SUBTRACT", body_height_m, math("MULTIPLY", chip, chip_depth_m))
    body_relief = (grain - 0.5 - grit * 0.31) * grain_relief_m
    leveling = 1.0 - math("MULTIPLY", heatwork, 0.94)
    glass = worn + (grain - 0.5) * math("MINIMUM", grain_relief_m, worn) * leveling + rim
    remaining = math("MAXIMUM", glass - loss, 0.0)
    below_glaze = math("MINIMUM", glass - loss, 0.0)
    slip = math("MAXIMUM", math("ADD", slip_thickness_m, below_glaze), 0.0)
    slip_present = slip > 0.0
    coat_weight = remaining > 0.0
    glaze = application * coat_weight
    substrate = body + math("ADD", slip_thickness_m, below_glaze)
    substrate_relief = body_relief * (1.0 - slip / (slip + grain_relief_m))
    top = substrate + substrate_relief + remaining
    exterior = mixed(application, body + body_relief, top)

    def resolved(width_m: Scalar, /) -> Expr:
        return 1.0 - profile(geometry_step_m, (0.0, math("MULTIPLY", width_m, 0.5)))

    coarse = body + application * (
        math("ADD", slip_thickness_m, worn)
        + rim * resolved(mouth * 2.0)
        - strongest((pit_cut * resolved(mouth * 2.0), crack_cut * resolved(craze_width_m), score_cut * resolved(math("MULTIPLY", grain_pitch_m, 0.24))))
    )

    clay_color = mixed(grit * 0.30, body_color, slip_color) * (1.0 + reduction * 0.66)
    clay_roughness = unit_factor(math("MULTIPLY_ADD", grit, 0.16, body_roughness))
    base = mixed(slip_present, clay_color, (1.0 - reduction * 0.52) * slip_color)
    cloud = 1.0 - math("EXPONENT", -2.0 * math("MULTIPLY", scattering_m_inv, remaining))
    stain = math("MULTIPLY", craze_stain, halo * age) * fired
    undercoat = mixed(cloud, mixed(stain, base, stain_color), cloud_color)
    depth_mm = remaining * 1000.0
    channels = Expr.of(bpy.types.ShaderNodeSeparateColor, glaze_transmittance, members={"mode": "RGB"})
    transmittance = rgba(*(unit_factor(channels.at(channel)) ** depth_mm for channel in ("Red", "Green", "Blue")))
    scuff = math("MULTIPLY", abrasion, 0.58 + grit * 0.42)
    coat_roughness = unit_factor(math("ADD", glaze_roughness, grit * leveling * 0.15 + scuff * 0.31 + scratch * 0.19 + pits * 0.15 + stain * 0.17))

    scatter = {"Subsurface Weight": math("GREATER_THAN", body_scatter_m, 0.0), "Subsurface Radius": math("DIVIDE", body_scatter_m, meters_per_unit)}
    clay = SurfaceFields(
        base_color=clay_color, roughness=clay_roughness, diffuse_roughness=0.62, substrate_ior=1.48, height_m=body, residual_m=body_relief, parameters=scatter | {"Subsurface Color": clay_color}
    )
    coated = SurfaceFields(
        base_color=undercoat,
        roughness=mixed(slip_present, clay_roughness, 0.38),
        diffuse_roughness=mixed(slip_present, 0.62, 0.26),
        substrate_ior=mixed(slip_present, 1.48, 1.46),
        height_m=substrate,
        residual_m=substrate_relief,
        coat=Coat(weight=coat_weight, roughness=coat_roughness, ior=glaze_ior, color=transmittance, height_m=top),
        parameters=scatter | {"Subsurface Color": undercoat},
    )
    surface = clay.outputs(meters_per_unit, coarse_bump=coarse_bump, geometry_m=coarse, layers=((application, coated),))
    residual = exterior - surface["coarse_m"]
    exterior_normal, _ = relief(meters_per_unit, bump_m=residual)
    retained_pool = math("MINIMUM", pooled, math("MAXIMUM", remaining - (film - pooled), 0.0))
    applied = application > 0.0
    return surface | {
        "height_m": exterior,
        "residual_m": residual,
        "exterior_normal": exterior_normal,
        "body_height_m": surface["height_m"],
        "body_coverage": 1.0 - glaze,
        "slip_coverage": application * (1.0 - coat_weight) * slip_present,
        "glaze_coverage": glaze,
        "glaze_thickness_m": mixed(applied, 0.0, remaining),
        "coat_height_m": top,
        "coat_weight": glaze,
        "coat_roughness": coat_roughness,
        "coat_color": transmittance,
        "coat_ior": glaze_ior,
        "firing": unit_factor(0.5 + reduction),
        "pooling": glaze * retained_pool / remaining,
        "pool_depth_m": application * retained_pool,
        "crazing": application * craze,
        "craze_branches": application * branches,
        "craze_stain": application * stain,
        "pinholes": application * pits,
        "abrasion": scuff,
        "scratches": glaze * scratch,
    }


def _cracks(position_m: Expr, normal: Expr, pitch_m: Scalar, width_m: Scalar, drive: Expr, age: Scalar, seed: Scalar, guide: Term, /) -> tuple[Expr, Expr, Expr, Expr]:
    point = position_m / pitch_m + vector("SCALE", (1.0, sqrt(2.0), sqrt(3.0)), seed)
    warp = Noise(scale=1.15, detail=1.0).node(point, socket="Color", socket_type=bpy.types.NodeSocketColor)
    domain = point + (xyz(warp["Red"], warp["Green"], warp["Blue"]) - 0.5) * 0.23
    site = Voronoi(scale=1.0).node(domain, socket="Position", socket_type=bpy.types.NodeSocketVector)
    marks = WhiteNoise().node(vector("FLOOR", site), socket="Color", socket_type=bpy.types.NodeSocketColor)
    red, green, blue = marks["Red"], marks["Green"], marks["Blue"]
    axis = vector("NORMALIZE", vector("CROSS_PRODUCT", normal, xyz(red, green, blue) - 0.5))
    local = domain - site
    division = vector("DOT_PRODUCT", local, axis) - (green - 0.5) * 0.36
    along = vector("DOT_PRODUCT", local, vector("CROSS_PRODUCT", normal, axis)) - (blue - 0.5) * 0.67
    side = math("SIGN", red - 0.5)
    ray = vector("NORMALIZE", xyz(side, (green - 0.5) * 0.8))
    at = xyz(division, along)
    daughter = vector("LENGTH", at - ray * math("MAXIMUM", vector("DOT_PRODUCT", at, ray), 0.0))
    parent = Voronoi(scale=1.0, feature="DISTANCE_TO_EDGE").node(domain, socket="Distance")
    stress = profile(drive, (0.13, 0.78))
    fitted = profile(drive, (0.0, 0.25))
    middle = profile(drive - 0.32 * red, (0.37, 0.65))
    late = middle * profile(drive - 0.18 * blue, (0.58, 0.82))
    radius = math("MULTIPLY", width_m, 0.5)
    halo = radius * (1.0 + math("MULTIPLY", 2.6, age))
    traces = Expr.of(bpy.types.ShaderNodeSeparateXYZ, guide)

    def fracture(channel: Expr, distance: Expr, growth: Scalar, taper: float, /) -> tuple[Expr, Expr]:
        procedural = channel < 0.0
        gap = mixed(procedural, channel, distance * pitch_m) / taper
        active = mixed(procedural, fitted, stress * growth)
        opening = radius * mixed(active, 0.42, 1.0)
        return active * math("MAXIMUM", opening - gap, 0.0) / opening, active * profile(halo - gap, (0.0, halo)) * taper

    early, child, tip = (
        fracture(traces.at(channel), distance, growth, taper)
        for channel, distance, growth, taper in zip(("X", "Y", "Z"), (parent, abs(division), daughter), (1.0, middle, late), (1.0, 0.64, 0.38), strict=True)
    )
    branches = math("MAXIMUM", child[0], tip[0])
    return math("MAXIMUM", early[0], branches), branches, strongest((early[0], child[0] * 0.64, tip[0] * 0.38)), strongest((early[1], child[1], tip[1]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["fired_glaze", "glaze_traces"]
