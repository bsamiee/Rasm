"""Metric laid brick with stable units, tooled mortar, and fired clay."""

from typing import Annotated

import bpy
import msgspec

from ...nodes.groups import grouped
from ...nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from ...nodes.textures import WhiteNoise
from ..surfaces import SurfaceFields
from ..weathering import Color, Factor, marked_sites, metric_noise, profile

type _Length = Annotated[Scalar, bpy.types.NodeSocketFloatUnsigned]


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
    parity = row % 2.0
    heading = math("GREATER_THAN", header_interval, 0.0) * (row % math("MAXIMUM", header_interval, 1.0) < 0.5)
    alternating = math("MULTIPLY", alternate, 1.0 - heading)
    period = 2.0 + alternating
    lead = 2.0 - heading
    phase = mixed(heading, parity * mixed(alternating, math("MULTIPLY", offset, 2.0), period * 0.5), 0.5) * half_module

    heads = _Lattice(half_module, tolerance, math("ADD", seed, 1.0), row)
    slot = heads.cell(position_m["X"] - phase)
    within = slot % period
    second = within > (lead - 0.5)
    start = slot - within + second * lead
    left = heads.edge(start) + phase
    right = heads.edge(start + mixed(second, lead, period - lead)) + phase
    bottom, top = courses.edge(row), courses.edge(row + 1.0)
    return _Unit(xyz(start, row), xyz((left + right) * 0.5, (bottom + top) * 0.5), xyz(right - left - joint_m, top - bottom - joint_m), heading + second * alternating)


def _joint_height(distance_m: Expr, half_gap_m: Expr, recess_m: Scalar, tooling_m: Scalar, /) -> Expr:
    """Evaluates a circular tool section from the centerline to the shoulder."""
    rise = math("MINIMUM", math("MAXIMUM", tooling_m, -half_gap_m), half_gap_m)
    curvature = (rise / half_gap_m) ** 2.0
    chord = math("MINIMUM", distance_m / half_gap_m, 1.0) ** 2.0
    diameter = 1.0 + curvature
    root = math("SQRT", math("MAXIMUM", diameter**2.0 - 4.0 * curvature * chord, 0.0))
    return 2.0 * rise * chord / (diameter + root) - recess_m


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "bond": ("length_m", "height_m", "joint_m", "tolerance_m", "running_offset", "header_course_interval", "alternate_headers"),
        "pointing": ("recess_m", "joint_tool_m", "mortar_color", "mortar_roughness"),
        "clay": ("clay_color", "flashed_color", "mineral_color", "clay_roughness", "arris_m", "face_relief_m", "grain_pitch_m"),
        "relief": ("meters_per_unit", "coarse_bump"),
    },
)
def masonry(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector, msgspec.Meta(description="Rest position in metres, with X along the beds and Y up the wall.")],
    /,
    *,
    length_m: _Length = 0.215,
    height_m: _Length = 0.065,
    joint_m: Annotated[_Length, msgspec.Meta(description="Full clear width between clay faces.")] = 0.01,
    tolerance_m: _Length = 0.0012,
    running_offset: Factor = 0.5,
    header_course_interval: Annotated[int, bpy.types.NodeSocketIntUnsigned, msgspec.Meta(description="Courses between full header courses. Zero omits full header courses.")] = 0,
    alternate_headers: Annotated[bool, msgspec.Meta(description="Alternate stretchers and headers within each course. Zero header course interval gives Flemish bond.")] = False,
    recess_m: _Length = 0.005,
    joint_tool_m: Annotated[Scalar, msgspec.Meta(description="Shoulder height above the center of the joint. Positive cups the joint, negative crowns it.")] = 0.0017,
    mortar_color: Color = (0.32, 0.28, 0.23, 1.0),
    mortar_roughness: Factor = 0.87,
    clay_color: Color = (0.32, 0.096, 0.043, 1.0),
    flashed_color: Color = (0.155, 0.033, 0.022, 1.0),
    mineral_color: Color = (0.56, 0.42, 0.26, 1.0),
    clay_roughness: Factor = 0.72,
    arris_m: _Length = 0.003,
    face_relief_m: _Length = 0.0012,
    grain_pitch_m: _Length = 0.0022,
    meters_per_unit: _Length = 1.0,
    coarse_bump: Factor = 0.0,
    seed: Scalar = 0.0,
) -> dict[str, Term]:
    """Evaluates a laid wall in an authored metric frame with X along the beds.

    Length and height describe the nominal clay face. Joint width spans the
    full gap. Every second course becomes headers at interval 2 (English
    bond). Alternating headers with interval 0 gives Flemish bond. Zero
    running offset stacks the stretcher joints. The modular header pitch is
    half the stretcher pitch. Positive tooling raises the mortar shoulder
    relative to the joint center, zero rakes it flat, and negative tooling
    beads it. Layout outputs describe the containing unit's XY address,
    center, and face size with half of the original joint removed per side.

    Returns:
        Surface outputs with the unit address, joint section and exposed face.
    """
    unit = _laid_unit(position_m, length_m, height_m, joint_m, tolerance_m, running_offset, header_course_interval, seed, alternate=alternate_headers)
    local = position_m - unit.center_m
    marks = WhiteNoise(noise_dimensions="4D").node(vector("ADD", unit.identity, (0.5, 0.5, 0.0)), seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    half_gap = math("MULTIPLY", joint_m, 0.5)
    inward_x = unit.size_m["X"] * 0.5 - abs(local["X"])
    inward_y = unit.size_m["Y"] * 0.5 - abs(local["Y"])
    radius = math("MINIMUM", math("MULTIPLY", arris_m, mixed(marks["Blue"], 0.65, 1.35)), math("MINIMUM", unit.size_m["X"], unit.size_m["Y"]) * 0.45)
    corner_x, corner_y = radius - inward_x, radius - inward_y
    corner = vector("LENGTH", vector("MAXIMUM", xyz(corner_x, corner_y), (0.0, 0.0, 0.0)))
    inset = radius - corner - math("MINIMUM", math("MAXIMUM", corner_x, corner_y), 0.0)
    feather = math("MINIMUM", half_gap * 0.04 + 0.00005, 0.00035)
    clay = profile(inset, (0.0, feather))
    shoulder = 1.0 - profile(inset, (0.0, radius + feather))
    beds_first = 1.0 - profile(inward_y, (0.0, half_gap + feather))
    mortar_m = _joint_height(mixed(beds_first, inward_x, inward_y) + half_gap, half_gap, recess_m, joint_tool_m)

    chip_pitch = math("MAXIMUM", math("MULTIPLY", arris_m, 6.5), feather)
    chips = marked_sites(xyz(position_m["X"], position_m["Y"]), xyz(chip_pitch, chip_pitch, chip_pitch), seed=math("ADD", seed, 2.0), jitter=0.36)
    along_bed = profile(inward_x - inward_y, (-half_gap - feather, half_gap + feather))
    chip_offset = abs(chips.offset_m * xyz(mixed(along_bed, 1.8, 1.0), mixed(along_bed, 1.0, 1.8), 1.0))
    chip_distance = mixed(chips.marks["Blue"], vector("LENGTH", chip_offset), vector("DOT_PRODUCT", chip_offset, (1.0, 1.0, 1.0)))
    chip_radius = chips.support_m * mixed(chips.marks["Red"], 0.4, 1.0)
    chip_bowl = 1.0 - profile(chip_distance, (0.0, chip_radius))
    chip_margin = 1.0 - profile(inset, (radius * 0.35, radius * 1.6 + feather))
    chip = chip_bowl * chip_margin * (chips.marks["Green"] > 0.64) * (math("GREATER_THAN", arris_m, 0.0))
    erosion = radius * (shoulder * 0.75 + chip * mixed(chips.marks["Blue"], 0.45, 1.6))

    face_seed = math("ADD", seed, marks["Green"] * 53.0)
    fire = metric_noise(local, math("MULTIPLY", height_m, 0.73), seed=face_seed, detail=1.2)
    flashing = profile(mixed(0.38, marks["Red"], fire), (0.24, 0.81))
    drag_frame = local * xyz(mixed(unit.header, 0.19, 0.72), 1.0, 1.0)
    grain_pitch = math("MAXIMUM", grain_pitch_m, feather)
    drag = metric_noise(drag_frame, grain_pitch * 1.9, seed=face_seed + 1.0, detail=1.6)
    grains = marked_sites(position_m, xyz(grain_pitch, grain_pitch, grain_pitch), seed=math("ADD", seed, 3.0), jitter=0.46)
    grain_radius = grains.support * mixed(grains.marks["Red"], 0.38, 1.0)
    grain_edges = (grain_radius * 0.42, grain_radius)
    faceted = vector("DOT_PRODUCT", abs(grains.offset_m), (1.0, 1.0, 1.0)) / grain_pitch
    inclusion = grains.marks["Green"] > 0.53
    mineral = (1.0 - profile(mixed(0.37, grains.distance, faceted), grain_edges)) * inclusion
    pore = (1.0 - profile(grains.distance, grain_edges)) * (1.0 - inclusion) * profile(grains.marks["Blue"], (0.25, 0.85))
    sand = metric_noise(position_m, grain_pitch * 0.6, seed=math("ADD", seed, 4.0), detail=1.6)

    fired_tint = mixed(flashing, clay_color, flashed_color)
    broken_tint = mixed(chip, fired_tint, clay_color)
    face_tint = mixed(mineral * 0.72, mixed(pore * 0.13, broken_tint, (0.0, 0.0, 0.0, 1.0)), mineral_color)
    mortar_tint = mixed(sand * 0.24, mortar_color, (0.0, 0.0, 0.0, 1.0))
    face_m = (fire - 0.5) * face_relief_m + (marks["Blue"] - 0.5) * tolerance_m - erosion
    skin_m = (drag - 0.5) * math("MULTIPLY", face_relief_m, 0.33) + (0.12 * mineral - 0.16 * pore) * grain_pitch
    fields = SurfaceFields(
        base_color=mixed(clay, mortar_tint, face_tint),
        roughness=mixed(clay, math("ADD", mortar_roughness, (sand - 0.5) * 0.12, clamp=True), math("ADD", clay_roughness, 0.14 * pore + 0.1 * chip - 0.13 * flashing, clamp=True)),
        diffuse_roughness=mixed(clay, 0.32, 0.16 + 0.16 * pore + 0.12 * chip),
        height_m=mixed(clay, mortar_m, face_m),
        residual_m=mixed(clay, (sand - 0.5) * grain_pitch * 0.23, skin_m),
    )
    return fields.outputs(meters_per_unit, coarse_bump=coarse_bump) | {
        "unit_id": unit.identity,
        "unit_center_m": unit.center_m,
        "unit_size_m": unit.size_m,
        "header": clay * unit.header,
        "clay": clay,
        "mortar": 1.0 - clay,
        "arris_damage": clay * chip,
        "flashing": clay * flashing,
        "mineral": clay * mineral,
        "pore": clay * pore,
    }
