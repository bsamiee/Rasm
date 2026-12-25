"""Metric laid brick with stable units, tooled mortar, and fired clay."""

from math import pi
from typing import Annotated

import bpy
import msgspec

from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor
from rasm.materials.weathering.fields import metric_noise, profile, resolved
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import Gabor, WhiteNoise
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type _Length = Annotated[Scalar, bpy.types.NodeSocketFloatUnsigned]
type _Frame = Annotated[Expr, bpy.types.NodeSocketVector, msgspec.Meta(description="Rest position in meters, with X along the beds and Y up the wall.")]
type _Capture = Annotated[
    Expr | tuple[float, float, float], bpy.types.NodeSocketVector, msgspec.Meta(description="X and Y are signed coarse and residual offsets in meters. Z is perceptual roughness.")
]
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


class Bond(msgspec.Struct, frozen=True, kw_only=True):
    """Units, joints and the order they are laid in."""

    length_m: _Length = 0.215
    height_m: _Length = 0.065
    joint_m: _Length = 0.01
    tolerance_m: _Length = 0.0012
    running_offset: Factor = 0.5
    header_course_interval: _HeaderInterval = 0
    alternate_headers: Annotated[bool, msgspec.Meta(description="Alternate stretchers and headers within each non-heading course.")] = False
    herringbone: Annotated[bool, msgspec.Meta(description="Lay perpendicular units on a square module equal to one course pitch.")] = False
    lay_relief_m: Annotated[_Length, msgspec.Meta(description="Variation in unit seating and tilt in meters, independent of bond tolerance.")] = 0.0012


class Pointing(msgspec.Struct, frozen=True, kw_only=True):
    """Mortar and the tool that struck it."""

    recess_m: _Length = 0.0036
    joint_tool_m: Annotated[Scalar, msgspec.Meta(description="Shoulder height above the joint center. Positive cups the section and negative crowns it.")] = 0.0011
    bed_slope_m: Annotated[Scalar, msgspec.Meta(description="Signed height difference from the lower to the upper lip of a weather-struck bed.")] = 0.0
    sand_pitch_m: _Length = 0.0011
    spall_fill: Annotated[Factor, msgspec.Meta(description="Fraction of edge loss filled during pointing. Zero retains the clay beneath later damage.")] = 0.0
    mortar_color: Color = (0.19, 0.175, 0.147, 1.0)
    mortar_roughness: Factor = 0.9


class Clay(msgspec.Struct, frozen=True, kw_only=True):
    """Fired units, their skin and their damage."""

    color: Color = (0.35, 0.099, 0.038, 1.0)
    flashed_color: Color = (0.145, 0.052, 0.031, 1.0)
    mineral_color: Color = (0.46, 0.34, 0.21, 1.0)
    roughness: Factor = 0.77
    arris_m: _Length = 0.0013
    spall_m: _Length = 0.0032
    spall_pitch_m: _Length = 0.033
    spall_density: Factor = 0.13
    face_relief_m: _Length = 0.0017
    grain_pitch_m: _Length = 0.0023
    drag: Annotated[Factor, msgspec.Meta(description="Blend from compressed mold skin to a directional scored face.")] = 0.24


class ClayDonor(msgspec.Struct, frozen=True, kw_only=True):
    """Measured fields that replace the clay skin."""

    clay_capture: Factor = 0.0
    clay_capture_color: Color = (1.0, 1.0, 1.0, 1.0)
    clay_capture_fields: _Capture = (0.0, 0.0, 0.77)


class MortarDonor(msgspec.Struct, frozen=True, kw_only=True):
    """Measured fields that replace the mortar face."""

    mortar_capture: Factor = 0.0
    mortar_capture_color: Color = (1.0, 1.0, 1.0, 1.0)
    mortar_capture_fields: _Capture = (0.0, 0.0, 0.9)


class Relief(msgspec.Struct, frozen=True, kw_only=True):
    """Scale of the scene, the mesh and the sample."""

    meters_per_unit: _Length = 1.0
    geometry_step_m: Annotated[_Length, msgspec.Meta(description="Rest-space mesh interval in meters. Zero retains the full contact profile for dense geometry.")] = 0.0
    footprint_m: Annotated[_Length, msgspec.Meta(description="Projected sample width in meters for procedural variation and coverage.")] = 0.0
    coarse_bump: Factor = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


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
        from the respective tool centerline. Bed weight selects the run at a T-joint.
        Face UV spans the clear clay bounds.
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
    tool_span = math("MAXIMUM", joint_m, 2.0**-16)
    bed_weight = 1.0 - profile(abs(bed), (0.5 * tool_span, tool_span))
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
        "bed_weight": bed_weight,
    }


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
def masonry(
    position_m: _Frame,
    /,
    *,
    seed: Scalar = 0.0,
    bond: Bond = Bond(),
    pointing: Pointing = Pointing(),
    clay: Clay = Clay(),
    clay_donor: ClayDonor = ClayDonor(),
    mortar_donor: MortarDonor = MortarDonor(),
    relief: Relief = Relief(),
) -> dict[str, Term]:
    """Builds a wall with laid clay, tooled mortar and complementary relief bands.

    Use masonry_layout with the same bond inputs to map registered clay by unit
    and face coordinates, and mortar by bed and head coordinates and bed weight.
    Captures replace the intact skin and mortar texture at their respective datums.
    Fracture exposes the body below the skin. Connect displacement on flat stock
    or use the closure alone when the receiver carries the coarse shape.

    Returns:
        Native closure, displacement, relief bands and material ownership fields.
    """
    point = xyz(position_m["X"], position_m["Y"])
    layout = masonry_layout(
        point,
        length_m=bond.length_m,
        height_m=bond.height_m,
        joint_m=bond.joint_m,
        tolerance_m=bond.tolerance_m,
        running_offset=bond.running_offset,
        header_course_interval=bond.header_course_interval,
        alternate_headers=bond.alternate_headers,
        herringbone=bond.herringbone,
        seed=seed,
    )
    identity = layout.at("unit_id")
    local, size = (layout.at(name) for name in ("face_position_m", "face_size_m"))
    head, bed = (layout.at(name) for name in ("head_position_m", "bed_position_m"))
    span = math("MAXIMUM", bond.joint_m, 2.0**-16)
    half_gap = span * 0.5
    feather = math("MAXIMUM", span * 0.014, 2.0**-17)
    state = WhiteNoise(noise_dimensions="4D").node(identity, seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    pose = WhiteNoise(noise_dimensions="4D").node(identity, math("ADD", seed, 1.0), socket="Color", socket_type=bpy.types.NodeSocketColor)
    face_seed = state["Green"] * 23.0 + seed
    grain_pitch = math("MAXIMUM", clay.grain_pitch_m, feather)
    meso_pitch = grain_pitch * 4.0
    axis = vector("MINIMUM", vector("MAXIMUM", local / (size * 0.5), (-1.0, -1.0, 0.0)), (1.0, 1.0, 0.0))
    x, y = axis["X"], axis["Y"]
    stock = metric_noise(local, meso_pitch, seed=face_seed, detail=3.0)
    fold = metric_noise(local * (0.62, 1.0, 1.0), size["Y"], seed=face_seed, detail=4.0)
    grains = metric_noise(local, grain_pitch, seed=face_seed + 1.0, detail=2.0)
    clay_deformation = xyz((pose["Red"] - 0.5) * y, (pose["Green"] - 0.5) * (1.0 - x * x)) + (stock - 0.5) * xyz(0.85, 0.85)
    radius = math("MINIMUM", math("MULTIPLY", clay.arris_m, mixed(pose["Blue"], 0.56, 1.35)), size["Y"] * 0.42)
    abrasion = vector("SUBTRACT", grains.at("Color", bpy.types.NodeSocketColor), 0.5)
    formed = local - (clay_deformation + abrasion * 0.65) * math("MINIMUM", radius, half_gap * 0.42) * mixed(clay.drag, 1.34, 0.42)
    inward = size * 0.5 - abs(formed)
    edge_radius = radius * (0.42 + 1.16 * stock)
    rim = _rounding(inward, edge_radius)
    pitch = math("MAXIMUM", clay.spall_pitch_m, feather)
    reach = math("MINIMUM", clay.spall_m, math("MINIMUM", size["Y"] * 0.26, pitch * 0.28))
    fracture = (stock - 0.5) * reach
    cut, loss = _spall(formed + xyz(fracture, fracture), inward, identity + xyz(0.0, 0.0, seed), reach, pitch, clay.spall_density)
    loss = loss * (0.5 + grains)
    outline = math("MINIMUM", rim, cut)
    support = mixed(pointing.spall_fill, rim, outline)
    wear = edge_radius * (1.0 - profile(rim, (0.0, edge_radius + feather)))
    broken = profile(loss - wear, (0.0, feather + reach * 0.18))

    bed_weight = layout.at("bed_weight")
    settle = metric_noise(xyz(bed["X"], point["Y"] - bed["Y"]), math("MULTIPLY", bond.length_m, 0.42), seed=math("ADD", seed, 3.0), detail=1.1) - 0.5
    stroke = bed["Y"] - settle * half_gap * 0.54
    struck = math("MULTIPLY", pointing.bed_slope_m, 0.5) * math("MINIMUM", math("MAXIMUM", stroke / half_gap, -1.0), 1.0)
    tool = mixed(bed_weight, _joint_height(head["Y"], half_gap, pointing.joint_tool_m), _joint_height(stroke, half_gap, pointing.joint_tool_m) + struck + settle * half_gap * 0.42)
    mortar_sample, clay_sample = (Expr.of(bpy.types.ShaderNodeSeparateXYZ, capture) for capture in (mortar_donor.mortar_capture_fields, clay_donor.clay_capture_fields))
    head_pack, bed_pack = (metric_noise(frame * (0.20, 1.0, 1.0), meso_pitch, seed=math("ADD", seed, 2.0), detail=1.3) for frame in (head, bed))
    packing = mixed(bed_weight, head_pack, bed_pack) - 0.5
    strike = metric_noise(point, span, seed=math("ADD", seed, 7.0), detail=3.5) - 0.5
    mortar_m = tool - pointing.recess_m + mixed(mortar_donor.mortar_capture, (packing + strike) * span * 0.24, mortar_sample.at("X"))

    tilt = vector("DOT_PRODUCT", axis, xyz(pose["Red"] - 0.5, pose["Green"] - 0.5))
    bow = (1.0 - vector("DOT_PRODUCT", axis, axis) * 0.5) * (state["Blue"] - 0.5)
    lip = 1.0 - profile(rim, (0.0, grain_pitch * 2.4))
    clay_skin = math("MULTIPLY", clay_donor.clay_capture, 1.0 - broken)
    face_height = math("MULTIPLY", bond.lay_relief_m, tilt + pose["Blue"] - 0.5) + math("MULTIPLY", clay.face_relief_m, bow + (fold - 0.5) * (1.0 - clay_skin))
    clay_top = face_height + mixed(clay_skin, math("MULTIPLY", clay.face_relief_m, lip * (math("SUBTRACT", 1.0, clay.drag)) * 0.19), clay_sample.at("X"))
    contact = clay_top - math("MAXIMUM", wear, loss) - mortar_m
    cover = profile(support, (-feather, feather))
    pixel_width = math("MAXIMUM", feather, math("MINIMUM", math("MULTIPLY", relief.footprint_m, 0.5), half_gap))
    geo_width = math("MAXIMUM", feather, relief.geometry_step_m)
    represented = resolved(geo_width * 3.0, reach + feather)
    geo_contact = clay_top - math("MAXIMUM", wear * resolved(geo_width * 3.0, radius + feather), loss * represented) - mortar_m
    geo_lift = profile(mixed(represented, rim, support), (-geo_width * 0.5, geo_width * 0.5)) * geo_contact
    coarse = mortar_m + geo_lift
    edge_relief = (cover * contact - geo_lift) * resolved(relief.footprint_m, span)

    kiln = metric_noise(layout.at("unit_center_m"), math("MULTIPLY", bond.length_m, 2.7), seed=math("ADD", seed, 4.0), detail=1.0)
    reduction = state["Red"] * 0.59 + kiln * 0.41
    draft = vector("DOT_PRODUCT", axis, xyz((state["Green"] - 0.5) * 0.78, math("SIGN", state["Blue"] - 0.5)))
    front = metric_noise(local, math("MULTIPLY", bond.height_m, 0.19), seed=face_seed + 3.0, detail=0.85) - 0.5
    firing_front = reduction + draft * 0.19 + front * 0.42 + (fold - 0.5) * 0.85
    flash = profile(firing_front, (0.31, 0.74))
    near = resolved(relief.footprint_m, bond.height_m)
    firing = mixed(near, 0.19 + kiln * 0.13, flash)
    fired = mixed(firing, clay.color, clay.flashed_color) * mixed(state["Blue"], 0.52, 1.32)

    fine = resolved(relief.footprint_m, grain_pitch)
    meso = resolved(relief.footprint_m, meso_pitch)
    score_frame = local * xyz(mixed(layout.at("header"), 0.13, 0.32), 1.0) / (grain_pitch * 2.2) + xyz(face_seed, face_seed)
    gabor = Gabor(scale=1.0, frequency=1.28, anisotropy=0.97, orientation_2d=pi * 0.5).node(score_frame, socket="Value")
    score = profile(gabor, (0.53, 0.74)) * (1.0 - broken)
    grain = metric_noise(local * (0.84, 1.17, 1.0), grain_pitch * 0.88, seed=face_seed + 2.0, detail=1.4)
    compaction = profile(fold + (stock - 0.5) * 0.84, (0.32, 0.69))
    pore = profile(0.5 - grain, (0.08, 0.25)) * (1.0 - compaction)
    mineral = profile(grains, (0.60, 0.75)) * profile(stock, (0.31, 0.52))
    sand = metric_noise(point, pointing.sand_pitch_m, seed=math("ADD", seed, 5.0), detail=2.4) - 0.5
    grit = sand * resolved(relief.footprint_m, pointing.sand_pitch_m)
    fines = fine * (mineral * 0.05 - pore * 0.17) * grain_pitch
    texture = math("MULTIPLY", clay.face_relief_m, (stock - 0.5) * (1.0 - 0.64 * compaction) - score * clay.drag * 0.31) * meso + fines
    exposed = mixed(0.22 + mineral * fine * 0.25, clay.color, clay.mineral_color)
    pigmented = mixed(broken, fired, exposed) * (1.0 + (stock - 0.5) * meso * 0.20 - score * clay.drag * meso * 0.12 - pore * fine * 0.32)
    dust = profile(grains + (stock - 0.5) * 0.53, (0.43, 0.81)) * (1.0 - compaction)
    clay_pigment = mixed((mineral * 0.64 + dust * 0.36) * fine, pigmented, clay.mineral_color)
    sanded = pointing.mortar_color * (1.0 + grit * 1.28 + packing * meso * 0.46 + strike * 0.52)

    header_ratio = math("DIVIDE", 1.0, bond.header_course_interval)
    head_frequency = mixed(header_ratio, math("DIVIDE", bond.alternate_headers, 3.0), 1.0)
    course_pitch = math("ADD", bond.height_m, bond.joint_m)
    stretch_pitch = math("ADD", bond.length_m, bond.joint_m)
    module = mixed(bond.herringbone, stretch_pitch / (1.0 + head_frequency), size["X"] + bond.joint_m)
    area_fill = (1.0 - bond.joint_m / module) * (bond.height_m / course_pitch)
    clay_area = mixed(near, area_fill, profile(support, (-pixel_width, pixel_width)))
    residual = edge_relief + mixed(clay_area, mixed(mortar_donor.mortar_capture, grit * pointing.sand_pitch_m * 0.36, mortar_sample.at("Y")), mixed(clay_skin, texture, clay_sample.at("Y")))
    clay_surface = SurfaceFields(
        base_color=mixed(clay_skin, clay_pigment, clay_donor.clay_capture_color),
        roughness=mixed(clay_skin, math("ADD", clay.roughness, 0.11 * pore * fine + 0.17 * broken - 0.10 * firing, clamp=True), clay_sample.at("Z")),
        diffuse_roughness=0.36 + 0.25 * broken + pore * fine * (1.0 - clay_skin) * 0.16,
        height_m=coarse,
        residual_m=residual,
        slope_variance=(1.0 - clay_skin) * ((1.0 - fine**2.0) * 0.035 + (1.0 - meso**2.0) * (math("DIVIDE", clay.face_relief_m, meso_pitch) * 0.38) ** 2.0),
    )
    mortar = SurfaceFields(
        base_color=mixed(mortar_donor.mortar_capture, sanded, mortar_donor.mortar_capture_color),
        roughness=mixed(mortar_donor.mortar_capture, math("ADD", pointing.mortar_roughness, sand * fine * 0.25 - packing * meso * 0.12, clamp=True), mortar_sample.at("Z")),
        diffuse_roughness=0.58 + sand * fine * (math("SUBTRACT", 1.0, mortar_donor.mortar_capture)) * 0.19,
        height_m=coarse,
        residual_m=residual,
        slope_variance=(math("SUBTRACT", 1.0, mortar_donor.mortar_capture)) * (1.0 - fine**2.0) * 0.046,
    )
    layout_fields: dict[str, Term] = {
        "unit_id": identity,
        "unit_center_m": layout.at("unit_center_m"),
        "unit_size_m": layout.at("unit_size_m"),
        "turned": layout.at("turned"),
        "header": cover * layout.at("header"),
        "clay": clay_area,
        "mortar": 1.0 - clay_area,
        "arris_damage": cover * broken,
        "flashing": cover * firing * (math("SUBTRACT", 1.0, clay_donor.clay_capture)) * (1.0 - broken),
        "mineral": cover * mineral * fine * (1.0 - clay_skin),
        "pore": cover * pore * fine * (1.0 - clay_skin),
        "outline_m": outline,
        "contact_m": contact,
    }
    return mortar.outputs(relief.meters_per_unit, coarse_bump=relief.coarse_bump, layers=((clay_area, clay_surface),)) | layout_fields


def _rounding(inward: Expr, radius: Expr, /) -> Expr:
    corner = xyz(radius, radius) - inward
    positive = vector("LENGTH", vector("MAXIMUM", corner, (0.0, 0.0, 0.0)))
    return radius - positive - math("MINIMUM", math("MAXIMUM", corner["X"], corner["Y"]), 0.0)


def _spall(local: Expr, inward: Expr, unit: Expr, reach: Expr, pitch: Expr, frequency: Factor, /) -> tuple[Expr, Expr]:
    def edge(across: Expr, along: Expr, margin: Expr, axis: int, /) -> tuple[Expr, Expr]:
        lane = along / pitch
        address = math("FLOOR", lane) * 4.0 + (across > 0.0) + 2.0 * axis
        mark = WhiteNoise(noise_dimensions="4D").node(unit, address, socket="Color", socket_type=bpy.types.NodeSocketColor)
        width = math("MINIMUM", pitch * 0.18, reach * mixed(mark["Green"], 0.75, 3.65))
        drift = (mark["Red"] - 0.5) * 0.44 * margin
        span = ((math("FRACT", lane) - mixed(mark["Red"], 0.28, 0.72)) * pitch + drift) / width
        facets = math("MINIMUM", 1.0 - math("MAXIMUM", 1.08 * span, -1.65 * span), 0.67 + 0.36 * span)
        setback = math("MAXIMUM", facets, 0.0) * (mark["Blue"] < frequency) * reach * mixed(mark["Green"], 0.38, 1.35)
        cut = setback - margin
        return cut, cut * mixed(mark["Red"], 0.33, 1.48)

    x, slope_x = edge(local["X"], local["Y"], inward["X"], 0)
    y, slope_y = edge(local["Y"], local["X"], inward["Y"], 1)
    corner_id = (local["X"] > 0.0) + 2.0 * (local["Y"] > 0.0)
    mark = WhiteNoise(noise_dimensions="4D").node(vector("ADD", unit, (0.0, 0.0, 1.0)), corner_id, socket="Color", socket_type=bpy.types.NodeSocketColor)
    corner = reach * (mark["Blue"] < math("MULTIPLY", frequency, 0.56)) * mixed(mark["Green"], 0.6, 1.65) - inward["X"] - inward["Y"] * mixed(mark["Red"], 0.48, 1.7)
    return -math("MAXIMUM", math("MAXIMUM", x, y), corner), math("MAXIMUM", math("MAXIMUM", slope_x, slope_y), math("MAXIMUM", corner * 0.82, 0.0))


def _joint_height(distance_m: Expr, half_gap_m: Expr, tooling_m: Scalar, /) -> Expr:
    rise = math("MINIMUM", math("MAXIMUM", tooling_m, -half_gap_m), half_gap_m)
    curvature = (rise / half_gap_m) ** 2.0
    chord = math("MINIMUM", abs(distance_m) / half_gap_m, 1.0) ** 2.0
    diameter = 1.0 + curvature
    root = math("SQRT", math("MAXIMUM", diameter**2.0 - 4.0 * curvature * chord, 0.0))
    return 2.0 * rise * chord / (diameter + root)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["masonry", "masonry_layout"]
