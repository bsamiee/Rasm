"""Metric laid brick with stable units, tooled mortar, and fired clay."""

from typing import Annotated

import bpy
import msgspec

from rasm.blender.materials.surfaces import SurfaceFields
from rasm.blender.materials.weathering import Color, Factor, metric_noise, profile
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.blender.nodes.textures import Voronoi, WhiteNoise

type _Length = Annotated[Scalar, bpy.types.NodeSocketFloatUnsigned]
type _Frame = Annotated[Expr, bpy.types.NodeSocketVector, msgspec.Meta(description="Rest position in meters, with X along the beds and Y up the wall.")]
type _Vector = Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector]
type _HeaderInterval = Annotated[int, bpy.types.NodeSocketIntUnsigned, msgspec.Meta(description="Courses between full header courses. Zero omits full header courses.")]


class _Lattice(msgspec.Struct, frozen=True):
    pitch_m: Expr
    jitter_m: Scalar
    seed: Scalar
    course: Scalar = 0.0

    def edge(self, index: Expr, /) -> Expr:
        address = xyz(index + 0.5, math("ADD", self.course, 0.5), self.seed)
        mark = WhiteNoise().node(address, socket="Value")
        return math("MULTIPLY_ADD", index, self.pitch_m, (2.0 * mark - 1.0) * self.jitter_m)

    def cell(self, coordinate_m: Expr, /) -> Expr:
        nearest = math("FLOOR", coordinate_m / self.pitch_m + 0.5)
        return nearest - (coordinate_m < self.edge(nearest))


class _Unit(msgspec.Struct, frozen=True):
    identity: Expr
    center_m: Expr
    size_m: Expr
    header: Expr


def _laid_unit(position_m: Expr, length_m: Scalar, height_m: Scalar, joint_m: Scalar, tolerance_m: Scalar, offset: Scalar, header_interval: int, seed: Scalar, /, *, alternate: bool) -> _Unit:
    course_pitch = math("ADD", height_m, joint_m)
    half_module = math("ADD", length_m, joint_m) * 0.5
    tolerance = math("MINIMUM", tolerance_m, math("MAXIMUM", half_module - joint_m, 0.0) * 0.25)
    bed_tolerance = math("MINIMUM", tolerance * course_pitch / half_module, math("MULTIPLY", height_m, 0.25))
    courses = _Lattice(course_pitch, bed_tolerance, seed)
    row = courses.cell(position_m["Y"])
    heading = math("GREATER_THAN", header_interval, 0.0) * (row % math("MAXIMUM", header_interval, 1.0) < 0.5)
    alternating = math("MULTIPLY", alternate, 1.0 - heading)
    period = 2.0 + alternating
    lead = 2.0 - heading
    phase = mixed(heading, math("FRACT", row * offset) * period, 0.5) * half_module

    heads = _Lattice(half_module, tolerance, math("ADD", seed, 1.0), row)
    slot = heads.cell(position_m["X"] - phase)
    within = slot % period
    second = within > (lead - 0.5)
    start = slot - within + second * lead
    left = heads.edge(start) + phase
    right = heads.edge(start + mixed(second, lead, period - lead)) + phase
    bottom, top = courses.edge(row), courses.edge(row + 1.0)
    return _Unit(xyz(start, row), xyz((left + right) * 0.5, (bottom + top) * 0.5), xyz(right - left - joint_m, top - bottom - joint_m), heading + second * alternating)


def _herringbone(point: Expr, width: Expr, pitch: Expr, gap: Scalar, /) -> _Unit:
    ratio = math("MAXIMUM", math("ROUND", width / pitch), 2.0)
    site = vector("FLOOR", point / pitch)
    phase = (site["X"] + site["Y"]) % (2.0 * ratio)
    upright = 1.0 - (phase < ratio)
    start = site - mixed(upright, xyz(phase), xyz(0.0, phase - ratio))
    half = mixed(upright, xyz(ratio, 1.0), xyz(1.0, ratio)) * pitch * 0.5
    return _Unit(start, start * pitch + half, 2.0 * half - xyz(gap, gap), upright)


@grouped(kind=bpy.types.ShaderNodeTree)
def masonry_layout(
    position_m: _Frame,
    /,
    *,
    length_m: _Length = 0.215,
    height_m: _Length = 0.065,
    joint_m: _Length = 0.01,
    tolerance_m: _Length = 0.0012,
    running_offset: Factor = 0.5,
    header_course_interval: _HeaderInterval = 0,
    alternate_headers: bool = False,
    herringbone: bool = False,
    seed: Scalar = 0.0,
) -> dict[str, Term]:
    """Places metric faces on shared edges and supplies registered donor coordinates.

    Returns:
        Unit identity, center, clear size, header status and local face coordinates.
        Bed and head coordinates hold longitudinal position and signed distance
        from the respective tool centerline. Face UV spans the clear clay bounds.
    """
    point = xyz(position_m["X"], position_m["Y"])
    laid = _laid_unit(point, length_m, height_m, joint_m, tolerance_m, running_offset, header_course_interval, seed, alternate=alternate_headers)
    diagonal = _herringbone(point, math("ADD", length_m, joint_m), math("ADD", height_m, joint_m), joint_m)
    center = mixed(herringbone, laid.center_m, diagonal.center_m)
    size = mixed(herringbone, laid.size_m, diagonal.size_m)
    local = point - center
    module_half = (size + xyz(joint_m, joint_m)) * 0.5
    head = local["X"] - (1.0 - 2.0 * (local["X"] < 0.0)) * module_half["X"]
    bed = local["Y"] - (1.0 - 2.0 * (local["Y"] < 0.0)) * module_half["Y"]
    turned = math("MULTIPLY", herringbone, diagonal.header)
    face = mixed(turned, local, xyz(local["Y"], -local["X"]))
    face_size = mixed(turned, size, xyz(size["Y"], size["X"]))
    return {
        "unit_id": mixed(herringbone, laid.identity, diagonal.identity),
        "unit_center_m": center,
        "unit_size_m": size,
        "header": mixed(herringbone, laid.header, 0.0),
        "turned": turned,
        "face_position_m": face,
        "face_size_m": face_size,
        "face_uv": face / face_size + (0.5, 0.5, 0.0),
        "head_position_m": xyz(point["Y"], head),
        "bed_position_m": xyz(point["X"], bed),
    }


def _rounding(inward: Expr, radius: Expr, /) -> Expr:
    corner = xyz(radius, radius) - inward
    positive = vector("LENGTH", vector("MAXIMUM", corner, (0.0, 0.0, 0.0)))
    return radius - positive - math("MINIMUM", math("MAXIMUM", corner["X"], corner["Y"]), 0.0)


def _spall(local: Expr, inward: Expr, unit: Expr, reach: Expr, pitch: Scalar, frequency: Factor, /) -> tuple[Expr, Expr]:
    def edge(across: Expr, along: Expr, margin: Expr, axis: int, /) -> tuple[Expr, Expr]:
        lane = along / pitch
        side = (across > 0.0) + 2.0 * axis
        mark = WhiteNoise(noise_dimensions="4D").node(unit, math("FLOOR", lane) * 4.0 + side, socket="Color", socket_type=bpy.types.NodeSocketColor)
        along_chip = (math("FRACT", lane) - mixed(mark["Red"], 0.36, 0.64)) * math("DIVIDE", pitch, reach)
        section = abs(along_chip + (mark["Red"] - 0.5) * profile(margin, (-reach, reach)) * 0.5)
        fan = 1.0 - profile(section, (mark["Green"] * 0.22, 0.5 + mark["Green"] * 0.98))
        bite = fan * (mark["Blue"] < frequency) * mixed(mark["Green"], 0.12, 1.0) * reach
        return margin - bite, math("MAXIMUM", 2.1 * bite - math("MAXIMUM", margin, 0.0), 0.0)

    x, depth_x = edge(local["X"], local["Y"], inward["X"], 0)
    y, depth_y = edge(local["Y"], local["X"], inward["Y"], 1)
    return math("MINIMUM", x, y), math("MAXIMUM", depth_x, depth_y)


def _joint_height(distance_m: Expr, half_gap_m: Expr, tooling_m: Scalar, /) -> Expr:
    rise = math("MINIMUM", math("MAXIMUM", tooling_m, -half_gap_m), half_gap_m)
    curvature = (rise / half_gap_m) ** 2.0
    chord = math("MINIMUM", abs(distance_m) / half_gap_m, 1.0) ** 2.0
    diameter = 1.0 + curvature
    root = math("SQRT", math("MAXIMUM", diameter**2.0 - 4.0 * curvature * chord, 0.0))
    return 2.0 * rise * chord / (diameter + root)


def _resolved(footprint_m: Scalar, pitch_m: Scalar, /) -> Expr:
    return 1.0 - profile(footprint_m, (math("MULTIPLY", pitch_m, 0.35), pitch_m))


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "bond": ("length_m", "height_m", "joint_m", "tolerance_m", "running_offset", "header_course_interval", "alternate_headers", "herringbone"),
        "pointing": ("recess_m", "joint_tool_m", "bed_slope_m", "spall_fill", "mortar_color", "mortar_roughness"),
        "clay": ("clay_color", "flashed_color", "mineral_color", "clay_roughness", "arris_m", "spall_m", "spall_pitch_m", "spall_density", "face_relief_m", "grain_pitch_m", "drag"),
        "clay_donor": ("clay_capture", "clay_capture_color", "clay_capture_fields"),
        "mortar_donor": ("mortar_capture", "mortar_capture_color", "mortar_capture_fields"),
        "relief": ("meters_per_unit", "geometry_step_m", "footprint_m", "coarse_bump"),
    },
)
def masonry(
    position_m: _Frame,
    /,
    *,
    length_m: _Length = 0.215,
    height_m: _Length = 0.065,
    joint_m: _Length = 0.01,
    tolerance_m: _Length = 0.0012,
    running_offset: Factor = 0.5,
    header_course_interval: _HeaderInterval = 0,
    alternate_headers: Annotated[bool, msgspec.Meta(description="Alternate stretchers and headers within each non-heading course.")] = False,
    herringbone: Annotated[bool, msgspec.Meta(description="Lay perpendicular units on a square module equal to one course pitch.")] = False,
    recess_m: _Length = 0.0036,
    joint_tool_m: Annotated[Scalar, msgspec.Meta(description="Shoulder height above the joint center. Positive cups the section and negative crowns it.")] = 0.0011,
    bed_slope_m: Annotated[Scalar, msgspec.Meta(description="Signed height difference from the lower to the upper lip of a weather-struck bed.")] = 0.0,
    spall_fill: Annotated[Factor, msgspec.Meta(description="Fraction of edge loss filled during pointing. Zero retains the clay beneath later damage.")] = 0.0,
    mortar_color: Color = (0.19, 0.175, 0.147, 1.0),
    mortar_roughness: Factor = 0.9,
    clay_color: Color = (0.35, 0.099, 0.038, 1.0),
    flashed_color: Color = (0.145, 0.052, 0.031, 1.0),
    mineral_color: Color = (0.46, 0.34, 0.21, 1.0),
    clay_roughness: Factor = 0.77,
    arris_m: _Length = 0.0024,
    spall_m: _Length = 0.0046,
    spall_pitch_m: _Length = 0.023,
    spall_density: Factor = 0.18,
    face_relief_m: _Length = 0.0026,
    grain_pitch_m: _Length = 0.0021,
    drag: Factor = 0.16,
    clay_capture: Factor = 0.0,
    clay_capture_color: Color = (1.0, 1.0, 1.0, 1.0),
    clay_capture_fields: Annotated[_Vector, msgspec.Meta(description="Registered clay surface. X signed coarse relief (meters), Y signed residual (meters), Z perceptual roughness.")] = (
        0.0,
        0.0,
        0.77,
    ),
    mortar_capture: Factor = 0.0,
    mortar_capture_color: Color = (1.0, 1.0, 1.0, 1.0),
    mortar_capture_fields: Annotated[_Vector, msgspec.Meta(description="Registered mortar surface. X signed coarse relief (meters), Y signed residual (meters), Z perceptual roughness.")] = (
        0.0,
        0.0,
        0.9,
    ),
    meters_per_unit: _Length = 1.0,
    geometry_step_m: Annotated[_Length, msgspec.Meta(description="Rest-space mesh interval in meters. Zero retains the full contact profile for dense geometry.")] = 0.0,
    footprint_m: Annotated[_Length, msgspec.Meta(description="Projected sample width in meters for procedural variation and coverage.")] = 0.0,
    coarse_bump: Factor = 0.0,
    seed: Scalar = 0.0,
) -> dict[str, Term]:
    """Builds a wall with laid clay, tooled mortar and complementary relief bands.

    Pass the same layout parameters to masonry_layout to sample registered captures
    by unit key, face coordinates or joint coordinates. Capture heights are signed
    offsets from their own phase datum. The lay and tool sections add that datum.
    Head and bed shapes seat under the clay face. Connect displacement for a
    stock receiver or use the shader alone on a mesh carrying the coarse relief.

    Returns:
        Native closure, displacement, relief bands and material ownership fields.
    """
    point = xyz(position_m["X"], position_m["Y"])
    layout = masonry_layout(
        point,
        length_m=length_m,
        height_m=height_m,
        joint_m=joint_m,
        tolerance_m=tolerance_m,
        running_offset=running_offset,
        header_course_interval=header_course_interval,
        alternate_headers=alternate_headers,
        herringbone=herringbone,
        seed=seed,
    )
    identity = layout.at("unit_id")
    local = layout.at("face_position_m")
    size = layout.at("face_size_m")
    half_gap = math("MULTIPLY", joint_m, 0.5)
    feather = math("MAXIMUM", math("MULTIPLY", joint_m, 0.02), 2.0**-17)
    state = WhiteNoise(noise_dimensions="4D").node(identity, seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    pose = WhiteNoise(noise_dimensions="4D").node(identity, math("ADD", seed, 1.0), socket="Color", socket_type=bpy.types.NodeSocketColor)
    face_seed = state["Green"] * 23.0 + seed
    grain_pitch = math("MAXIMUM", grain_pitch_m, feather)
    meso_pitch = grain_pitch * 4.0
    wear = metric_noise(point, meso_pitch, seed=math("ADD", seed, 2.0), detail=1.3)
    axis = vector("MINIMUM", vector("MAXIMUM", local / (size * 0.5), (-1.0, -1.0, 0.0)), (1.0, 1.0, 0.0))
    x, y = axis["X"], axis["Y"]
    slant = xyz((pose["Red"] - 0.5) * y, (pose["Green"] - 0.5) * x)
    camber = xyz((state["Blue"] - 0.5) * (1.0 - y * y), (pose["Blue"] - 0.5) * (1.0 - x * x))
    clear = math("MINIMUM", half_gap * 0.66, math("MULTIPLY", tolerance_m, 2.5))
    width_error = (wear - 0.5) * 0.48 + (state["Blue"] - 0.5) * 0.30
    trim = (slant + camber + xyz(width_error, width_error)) * clear
    formed_xy = local - trim
    radius = math("MINIMUM", math("MULTIPLY", arris_m, mixed(wear * 0.65 + pose["Blue"] * 0.35, 0.45, 1.55)), math("MINIMUM", size["X"], size["Y"]) * 0.45)
    inward = size * 0.5 - abs(formed_xy)
    rim = _rounding(inward, radius)
    pitch = math("MAXIMUM", spall_pitch_m, feather)
    reach = math("MINIMUM", spall_m, math("MINIMUM", size["Y"] * 0.25, pitch * 0.2))
    cut, loss = _spall(formed_xy, inward, identity + xyz(0.0, 0.0, seed), reach, pitch, spall_density)
    outline = math("MINIMUM", rim, cut)
    support = mixed(spall_fill, rim, outline)
    roll = 1.0 - profile(outline, (0.0, radius + feather))
    broken = profile(loss, (0.0, feather + math("MULTIPLY", spall_m, 0.35)))

    head, bed = (layout.at(name)["Y"] for name in ("head_position_m", "bed_position_m"))
    bed_zone = 1.0 - profile(abs(bed), (half_gap, half_gap + math("MAXIMUM", half_gap, feather)))
    settle = metric_noise(xyz(point["X"], point["Y"] - bed), math("MULTIPLY", length_m, 0.49), seed=math("ADD", seed, 3.0), detail=1.3) - 0.5
    stroke = bed - settle * half_gap * 0.60
    struck = math("MULTIPLY", bed_slope_m, 0.5) * (math("MULTIPLY", math("DIVIDE", stroke, half_gap) * 0.5 + 0.5, 1.0, clamp=True) * 2.0 - 1.0)
    tool = mixed(bed_zone, _joint_height(head, half_gap, joint_tool_m), _joint_height(stroke, half_gap, joint_tool_m) + struck + settle * half_gap * 0.48)
    mortar_raw = tool - recess_m + (wear - 0.5) * joint_m * 0.22
    mortar_donor, clay_donor = (Expr.of(bpy.types.ShaderNodeSeparateXYZ, capture) for capture in (mortar_capture_fields, clay_capture_fields))
    mortar_m = mortar_raw + math("MULTIPLY", mortar_capture, mortar_donor.at("X"))

    tilt = vector("DOT_PRODUCT", axis, xyz(pose["Red"] - 0.5, pose["Green"] - 0.5))
    bow = (1.0 - vector("DOT_PRODUCT", axis, axis) * 0.5) * (pose["Blue"] - 0.5)
    drag_frame = local * xyz(mixed(drag, 1.0, 0.18 + layout.at("header") * 0.42), 1.0, 1.0)
    form = metric_noise(drag_frame, math("MAXIMUM", math("MULTIPLY", height_m, 0.33), meso_pitch), seed=face_seed + 6.0, detail=1.1)
    scuff = 1.0 - profile(form, (0.23, 0.40))
    body = math("MULTIPLY", face_relief_m, 1.4 * (form - 0.5) - 0.48 * scuff)
    clay_top = math("MULTIPLY", tolerance_m, tilt + pose["Blue"] - 0.5) + math("MULTIPLY", face_relief_m, bow) + mixed(clay_capture, body, clay_donor.at("X"))
    contact = clay_top - radius * roll - loss - mortar_m
    cover = profile(support, (-feather, feather))
    pixel_width = math("MAXIMUM", feather, math("MINIMUM", math("MULTIPLY", footprint_m, 0.5), half_gap))
    filtered_cover = profile(support, (-pixel_width, pixel_width))
    geo_width = math("MAXIMUM", feather, geometry_step_m)
    represented = _resolved(geo_width * 3.0, reach + feather)
    geo_outline = mixed(represented, rim, outline)
    geo_roll = 1.0 - profile(geo_outline, (0.0, radius + feather))
    geo_contact = clay_top - radius * geo_roll * _resolved(geo_width * 3.0, radius + feather) - loss * represented - mortar_m
    geo_lift = profile(mixed(represented, rim, support), (-geo_width * 0.5, geo_width * 0.5)) * geo_contact
    coarse = mortar_m + geo_lift
    edge_relief = (cover * contact - geo_lift) * _resolved(footprint_m, math("MAXIMUM", joint_m, feather))

    oxides = metric_noise(local, math("MULTIPLY", height_m, 0.33), seed=face_seed, detail=2.6)
    oxidation = profile(oxides, (0.23, 0.73))
    kiln = metric_noise(point, math("MULTIPLY", length_m, 3.0), seed=math("ADD", seed, 4.0))
    near = _resolved(footprint_m, height_m)
    firing = profile(mixed(near, 0.38, state["Red"] * 0.54 + oxidation * 0.22) + kiln * 0.24, (0.26, 0.75))
    fired = mixed(firing, clay_color, flashed_color)
    skin = metric_noise(drag_frame, meso_pitch, seed=face_seed + 1.0, detail=2.0)
    sites = Voronoi(voronoi_dimensions="2D", scale=1.0, randomness=0.74).node(local / grain_pitch + xyz(face_seed, face_seed), socket="Distance")
    marks = sites.at("Color", bpy.types.NodeSocketColor)
    aperture = mixed(marks["Red"], 0.11, 0.36)
    grains = 1.0 - profile(sites, (aperture * 0.38, aperture))
    inclusion = marks["Green"] > 0.68
    mineral = grains * inclusion
    pore = grains * (1.0 - inclusion) * profile(skin, (0.27, 0.63))
    sand = metric_noise(point, grain_pitch * 0.62, seed=math("ADD", seed, 5.0), detail=1.5)
    fine = _resolved(footprint_m, grain_pitch)
    meso = _resolved(footprint_m, meso_pitch)
    clay_skin = (skin - 0.5) * math("MULTIPLY", face_relief_m, 0.32)
    clay_grit = (mineral * 0.10 - pore * 0.24) * grain_pitch
    mortar_grit = (sand - 0.5) * grain_pitch * 0.43
    fracture = math("MAXIMUM", broken, scuff * meso * 0.64)
    exposed_body = mixed(fracture * 0.62, fired, mixed(state["Blue"] * 0.2 + skin * 0.28, flashed_color, mineral_color))
    tone = mixed(skin, 0.76, 1.22)
    fired_face = mixed(mineral * fine * 0.24, exposed_body * (mixed(meso, 1.0, tone) - pore * fine * 0.17), mineral_color)
    packed = profile(wear + settle * bed_zone, (0.28, 0.72))
    sanded = mortar_color * (1.0 + (sand - 0.5) * fine * 0.30 + (packed - 0.5) * meso * 0.32)

    def phase(weight: Scalar, capture_color: Color, capture_fields: Expr, color: Expr, roughness: Expr, diffuse: Expr, texture: Expr, spread: Expr, /) -> SurfaceFields:
        return SurfaceFields(
            base_color=mixed(weight, color, capture_color),
            roughness=mixed(weight, roughness, capture_fields.at("Z")),
            diffuse_roughness=diffuse,
            height_m=coarse,
            residual_m=edge_relief + mixed(weight, texture, capture_fields.at("Y")),
            slope_variance=mixed(weight, spread, 0.0),
        )

    clay = phase(
        clay_capture,
        clay_capture_color,
        clay_donor,
        fired_face,
        math("ADD", clay_roughness, 0.10 * pore * fine + 0.14 * fracture - 0.09 * firing, clamp=True),
        0.36 + 0.25 * fracture + pore * fine * 0.16,
        clay_skin * meso + clay_grit * fine,
        (1.0 - fine**2.0) * 0.035 + (1.0 - meso**2.0) * (math("DIVIDE", face_relief_m, meso_pitch) * 0.32) ** 2.0,
    )
    mortar = phase(
        mortar_capture,
        mortar_capture_color,
        mortar_donor,
        sanded,
        math("ADD", mortar_roughness, (sand - 0.5) * fine * 0.16 - 0.16 * packed * meso, clamp=True),
        math("ADD", 0.58, (sand - 0.5) * fine * 0.19),
        mortar_grit * fine,
        (1.0 - fine**2.0) * 0.046,
    )
    header_ratio = math("DIVIDE", 1.0, header_course_interval)
    head_frequency = mixed(header_ratio, math("DIVIDE", alternate_headers, 3.0), 1.0)
    course_pitch = math("ADD", height_m, joint_m)
    stretch_pitch = math("ADD", length_m, joint_m)
    module = mixed(herringbone, stretch_pitch / (1.0 + head_frequency), size["X"] + joint_m)
    area_fill = (1.0 - joint_m / module) * (height_m / course_pitch)
    clay_area = mixed(near, area_fill, filtered_cover)
    return mortar.outputs(meters_per_unit, coarse_bump=coarse_bump, layers=((clay_area, clay),)) | {
        "unit_id": identity,
        "unit_center_m": layout.at("unit_center_m"),
        "unit_size_m": layout.at("unit_size_m"),
        "turned": layout.at("turned"),
        "header": cover * layout.at("header"),
        "clay": clay_area,
        "mortar": 1.0 - clay_area,
        "arris_damage": cover * broken,
        "flashing": cover * firing,
        "mineral": cover * mineral * fine,
        "pore": cover * pore * fine,
        "outline_m": outline,
        "contact_m": contact,
    }
