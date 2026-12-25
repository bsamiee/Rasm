"""Formed liners and finished sections of concrete stock in rest meters."""

from functools import partial, reduce
from math import pi, sqrt, tau
from typing import Annotated, Literal

import bpy
import msgspec

from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.inputs import Color, Factor, unit_factor
from rasm.materials.weathering.fields import metric_noise, profile, transition_above
from rasm.nodes.expressions.terms import Expr, math, mixed, rotated, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import Noise, Voronoi, WhiteNoise
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type _Length = Annotated[Scalar, bpy.types.NodeSocketFloatUnsigned]


class Formwork(msgspec.Struct, frozen=True, kw_only=True):
    """Boards the face was cast against."""

    form_contact: Factor = 1.0
    board_width_m: _Length = 0.61
    board_length_m: _Length = 1.22
    form_gap_m: _Length = 0.0018
    form_seam_m: Scalar = 0.00040
    board_step_m: _Length = 0.00030


class Liner(msgspec.Struct, frozen=True, kw_only=True):
    """Wood fiber and saw marks a liner leaves."""

    fiber_pitch_m: _Length = 0.0024
    wood_transfer_m: _Length = 0.0
    saw_pitch_m: _Length = 0.006
    saw_transfer_m: Scalar = 0.0
    contact: Factor = 0.0
    relief_m: Scalar = 0.0


class Construction(msgspec.Struct, frozen=True, kw_only=True):
    """Field that marks joints and other cast features."""

    m: Scalar = 0.0
    construction: Factor = 0.0
    color: Color = (0.23, 0.218, 0.20, 1.0)
    roughness: Factor = 0.86


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Lifts, laitance and trapped air of the pour."""

    lift_height_m: _Length = 0.49
    lift_band_m: _Length = 0.027
    lift_relief_m: Scalar = -0.00018
    laitance_strength: Factor = 0.56
    pore_pitch_m: _Length = 0.0068
    pore_radius_m: _Length = 0.0024
    pore_occupancy: Factor = 0.61
    pore_depth_ratio: Factor = 0.59


class Cement(msgspec.Struct, frozen=True, kw_only=True):
    """Paste between the stones."""

    paste_color: Color = (0.235, 0.220, 0.196, 1.0)
    laitance_color: Color = (0.41, 0.381, 0.326, 1.0)
    paste_roughness: Factor = 0.65
    powder_roughness: Factor = 0.86
    paste_roll_m: _Length = 0.094
    sand_pitch_m: _Length = 0.00105
    sand_relief_m: _Length = 0.000095


class Finishing(msgspec.Struct, frozen=True, kw_only=True):
    """Removal of the cast skin."""

    removal_m: _Length = 0.0
    wash_m: _Length = 0.0
    paste_cover_m: _Length = 0.0013
    polish: Factor = 0.0
    fracture: Factor = 0.0
    matrix_loss_m: _Length = 0.00053


class Aggregate(msgspec.Struct, frozen=True, kw_only=True):
    """Stones in the paste."""

    pitch_m: _Length = 0.009
    fine_pitch_ratio: Factor = 0.31
    loading: Annotated[Factor, msgspec.Meta(description="Nominal aggregate volume loading before clearances and size grading.")] = 0.66
    angularity: Factor = 0.66
    bond: Factor = 0.91


class Mineral(msgspec.Struct, frozen=True, kw_only=True):
    """Colors and texture of the stones."""

    aggregate_dark: Color = (0.060, 0.071, 0.069, 1.0)
    aggregate_light: Color = (0.62, 0.522, 0.385, 1.0)
    aggregate_roughness: Factor = 0.73
    aggregate_texture_m: _Length = 0.00006


class Capture(msgspec.Struct, frozen=True, kw_only=True):
    """Measured fields that replace the procedural ones."""

    paste_capture: Factor = 0.0
    paste_relief_m: Scalar = 0.0
    pore_aperture: Factor = 0.0
    pore_relief_m: Scalar = 0.0
    aggregate_capture: Factor = 0.0
    aggregate_area: Factor = 0.0
    aggregate_color: Color = (0.23, 0.218, 0.20, 1.0)
    aggregate_relief_m: Scalar = 0.0
    geometry_m: Scalar = 0.0


class Relief(msgspec.Struct, frozen=True, kw_only=True):
    """Scale of the scene, the mesh and the sample."""

    meters_per_unit: _Length = 1.0
    geometry_step_m: _Length = 0.0005
    footprint_m: _Length = 0.00023
    coarse_bump: Factor = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


@grouped(kind=bpy.types.ShaderNodeTree)
def concrete(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector, msgspec.Meta(description="Rest meters with X along the liner, Z in the pour direction and Y into the stock.")],
    /,
    *,
    seed: Scalar = 0.0,
    formwork: Formwork = Formwork(),
    liner: Liner = Liner(),
    construction: Construction = Construction(),
    placement: Placement = Placement(),
    cement: Cement = Cement(),
    finishing: Finishing = Finishing(),
    aggregate: Aggregate = Aggregate(),
    mineral: Mineral = Mineral(),
    capture: Capture = Capture(),
    relief: Relief = Relief(),
) -> dict[str, Term]:
    """Finish a common concrete stock by cutting, washing or fracturing it.

    Removal moves the finishing plane inwards. Wash clears binder below that
    plane and retains stones intersecting its floor. Supply the actual stock
    position of a fractured mesh and use Fracture to indicate fresh breakage.
    Construction covers authored inserts and sets their signed metric profile.
    Supply a registered, signed cast impression through Liner Relief M.

    Paste Capture reads registered color, roughness and relief, with cavity
    depth supplied separately by Pore Relief M and masked by Pore Aperture.
    Aggregate Capture reads registered area, color, roughness and relief. Use
    one metric chart, with relief relative to the binder plane at the selected
    finish. Capture Geometry M supplies the coarse band of the same relief.

    Returns:
        Native layered closures, signed geometry and residual, and visible phases.
    """
    face = xyz(position_m["X"], position_m["Z"])
    broken, form, insert = (unit_factor(value) for value in (finishing.fracture, formwork.form_contact, construction.construction))
    polished, cast_capture, stone_capture = (unit_factor(value) for value in (finishing.polish, capture.paste_capture, capture.aggregate_capture))
    seat = form * (1.0 - broken)
    mottle = metric_noise(face, cement.paste_roll_m, seed=seed, detail=1.6)
    release = profile(mottle, (0.32, 0.73))
    bleed = metric_noise(position_m, math("MULTIPLY", cement.paste_roll_m, 0.29), seed=math("ADD", seed, 2.0), detail=1.2)
    phase = position_m["Z"] / placement.lift_height_m
    index = math("FLOOR", phase + 0.5)
    lift_mark = WhiteNoise().node(xyz(index, seed))
    rise = (phase - index - 0.56 * (lift_mark - 0.5)) * placement.lift_height_m + (mottle - 0.5) * placement.lift_band_m
    lift = profile(rise, (math("MULTIPLY", placement.lift_band_m, -1.0), 0.0)) * (1.0 - profile(rise, (0.0, math("MULTIPLY", placement.lift_band_m, 0.32)))) * profile(bleed, (0.24, 0.78))
    seam, step, contact, fiber, saw = _facing(face, xyz(formwork.board_length_m, formwork.board_width_m), formwork.form_gap_m, liner.fiber_pitch_m, liner.saw_pitch_m, relief.footprint_m, seed)
    fin = seam * seat * mixed(bleed, 0.24, 1.0)
    form_height = fin * formwork.form_seam_m + (1.0 - seam) * seat * step * formwork.board_step_m + lift * seat * placement.lift_relief_m
    imprint = (fiber * liner.wood_transfer_m + saw * liner.saw_transfer_m + liner.relief_m) * seat * (1.0 - seam) * profile(contact, (0.18, 0.69))

    cut = math("MAXIMUM", finishing.removal_m, 0.0)
    erosion = metric_noise(position_m, math("MULTIPLY", cement.sand_pitch_m, 4.9), seed=math("ADD", seed, 8.0), detail=1.4)
    wash = math("MAXIMUM", finishing.wash_m, 0.0) * (mixed(bleed, 0.68, 0.98) + (erosion - 0.5) * 0.25) + math("MULTIPLY", broken, finishing.matrix_loss_m) * mixed(erosion, 0.37, 1.0)
    depth = cut + wash
    section = position_m + xyz(y=depth)
    open_stock = math("MAXIMUM", 1.0 - form, math("MAXIMUM", broken, transition_above(section["Y"], finishing.paste_cover_m)))
    skin = (1.0 - open_stock) * (1.0 - (cut > 0.0))
    laitance = lift * seat * skin * placement.laitance_strength

    formed, bulk, radius = _air(
        face,
        section,
        depth,
        mixed(math("MAXIMUM", release, lift), 0.10, 0.99),
        placement.pore_pitch_m,
        placement.pore_radius_m,
        placement.pore_occupancy,
        placement.pore_depth_ratio,
        math("ADD", seed, 3.0),
    )
    native_loss = math("MAXIMUM", formed * seat, bulk * open_stock)
    native_mouth = transition_above(native_loss, math("MULTIPLY", relief.footprint_m, 0.48))
    donor_loss = math("MAXIMUM", math("MULTIPLY", capture.pore_relief_m, -1.0), 0.0)
    resolved_pore = profile(radius, (math("MULTIPLY", relief.geometry_step_m, 1.25), math("MULTIPLY", relief.geometry_step_m, 2.7)))
    pore_mesh = native_loss * resolved_pore

    sections = tuple(
        _aggregate(
            section,
            math("MULTIPLY", aggregate.pitch_m, spacing),
            math("MULTIPLY", aggregate.loading, loading),
            wash,
            aggregate.angularity,
            aggregate.bond,
            relief.footprint_m,
            relief.geometry_step_m,
            math("ADD", seed, stream),
        )
        for spacing, loading, stream in ((1.0, 0.65, 5.0), (aggregate.fine_pitch_ratio, 0.42, 6.0))
    )
    coarse, fine = sections
    potential_gravel = coarse * open_stock
    potential_fines = fine * math("MAXIMUM", open_stock, transition_above(section["Y"], math("MULTIPLY", finishing.paste_cover_m, 0.56)))
    gravel, fines = (candidate * (1.0 - grade.at("dislodged")) for candidate, grade in zip((potential_gravel, potential_fines), sections, strict=True))
    fine_first = fine.at("crown") > coarse.at("crown")
    front = gravel * (1.0 - fines * fine_first)
    behind = fines * (1.0 - gravel * (1.0 - fine_first))
    native_stone = front + behind
    stone = mixed(stone_capture, native_stone, capture.aggregate_area)
    missing = tuple(candidate * grade.at("dislodged") * (1.0 - stone_capture) for candidate, grade in zip((potential_gravel, potential_fines), sections, strict=True))
    pullout = math("MAXIMUM", *missing)
    sockets = math("MAXIMUM", *(area * grade.at("socket") for area, grade in zip(missing, sections, strict=True)))
    shoulders = math("MAXIMUM", coarse.at("collar"), fine.at("collar")) * open_stock * (1.0 - cast_capture)
    cavity = math("MAXIMUM", pullout, mixed(cast_capture, native_mouth, capture.pore_aperture))
    loss = math("MAXIMUM", sockets, mixed(cast_capture, native_loss, donor_loss))
    floor = cavity * profile(loss, (math("MULTIPLY", relief.footprint_m, 0.38), math("MULTIPLY", placement.pore_radius_m, 0.39)))
    crown, stone_mesh, rind, pigment, crystal = (mixed(front / native_stone, fine.at(field), coarse.at(field)) for field in ("crown", "mesh", "rind", "pigment", "crystal"))
    rock_color = mixed(unit_factor(pigment**1.24 + crystal * mixed(pigment, 0.07, 0.42)), mineral.aggregate_dark, mineral.aggregate_light)
    rind = rind * profile(crown, (0.0, math("MULTIPLY", aggregate.pitch_m, 0.075)))
    rock_color = mixed(rind * 0.32, rock_color, mixed(0.3, rock_color, cement.paste_color))
    rock_height = mixed(stone_capture, crown + crystal * mineral.aggregate_texture_m * (1.0 - polished), capture.aggregate_relief_m)

    grit = Voronoi(scale=1.0).node(section / cement.sand_pitch_m + xyz(seed, z=math("ADD", seed, 9.0)), socket="Distance")
    grit_mark = WhiteNoise().node(vector("FLOOR", grit.at("Position", bpy.types.NodeSocketVector)), socket="Color", socket_type=bpy.types.NodeSocketColor)
    grain_width = math("DIVIDE", relief.footprint_m, cement.sand_pitch_m)
    sand_resolved = 1.0 - profile(grain_width, (0.32, 1.23))
    sand = mixed(sand_resolved, 0.19, profile(mixed(grit_mark["Red"], 0.20, 0.48) - grit, (-grain_width * 0.5, grain_width * 0.5)))
    sand = sand * mixed(open_stock, release * 0.23, 1.0) * aggregate.loading
    cloud = placement.laitance_strength * mixed(bleed, release * 0.14, release * 0.59)
    facing = (contact - 0.5 + step * 0.42) * seat * skin * liner.contact
    mortar = mixed(unit_factor(cloud + laitance + facing), cement.paste_color, cement.laitance_color)
    mortar = mixed(sand, mortar, mixed(mixed(sand_resolved, 0.4, grit_mark["Blue"] ** 1.5), mineral.aggregate_dark, mineral.aggregate_light))
    paste_width = mixed(
        polished, mixed(unit_factor(sand + laitance + open_stock * bleed * 0.35 + abs(facing)), cement.paste_roughness, cement.powder_roughness), math("MULTIPLY", cement.paste_roughness, 0.34)
    )
    paste_width = mixed(cast_capture, paste_width, cement.paste_roughness)

    formed_plane = mixed(depth > 0.0, form_height, math("MINIMUM", form_height, -depth))
    pasting = form_height + imprint * (1.0 - polished)
    pasting = mixed(depth > 0.0, pasting, math("MINIMUM", pasting, -depth))
    sand_height = sand * cement.sand_relief_m * (1.0 - polished)
    paste_detail = (1.0 - cast_capture) * sand_height * sand_resolved + capture.paste_relief_m + pasting - formed_plane
    slope_variance = (math("DIVIDE", cement.sand_relief_m, cement.sand_pitch_m) * (1.0 - polished) * (1.0 - cast_capture)) ** 2.0 * sand * (1.0 - sand_resolved**2.0)
    binder_color = mixed(cast_capture, mortar, cement.paste_color)
    pore_color = mixed(cast_capture, mixed(floor * 0.31, mortar, mixed(0.58, mineral.aggregate_dark, cement.paste_color)), cement.paste_color)
    rock_width = mixed(polished, mixed(rind * 0.28, mineral.aggregate_roughness, cement.powder_roughness), math("MULTIPLY", mineral.aggregate_roughness, 0.27))
    binder_plane = formed_plane + shoulders
    paste = SurfaceFields(base_color=binder_color, roughness=paste_width, diffuse_roughness=mixed(polished, 0.41, 0.11), height_m=binder_plane, residual_m=paste_detail, slope_variance=slope_variance)
    pore = SurfaceFields(base_color=pore_color, roughness=mixed(cast_capture, cement.powder_roughness, cement.paste_roughness), height_m=binder_plane, residual_m=paste_detail - loss)
    rock = SurfaceFields(
        base_color=mixed(stone_capture, rock_color, capture.aggregate_color),
        roughness=mixed(stone_capture, rock_width, mineral.aggregate_roughness),
        diffuse_roughness=mixed(polished, 0.24, 0.07),
        height_m=formed_plane,
        residual_m=rock_height,
    )
    repair = SurfaceFields(base_color=construction.color, roughness=construction.roughness, height_m=construction.m)
    socket_mesh = sockets * profile(sockets, (relief.geometry_step_m, math("MULTIPLY", relief.geometry_step_m, 2.5)))
    binder_mesh = shoulders + mixed(cast_capture, -math("MAXIMUM", pore_mesh, socket_mesh), capture.geometry_m)
    geometry = mixed(insert, formed_plane + mixed(stone, binder_mesh, mixed(stone_capture, stone_mesh, capture.geometry_m)), construction.m)
    fields = paste.outputs(relief.meters_per_unit, coarse_bump=relief.coarse_bump, geometry_m=geometry, layers=((cavity, pore), (stone, rock), (insert, repair)))
    matrix = (1.0 - stone) * (1.0 - insert)
    binder = matrix * (1.0 - cavity)
    return fields | {
        "skin": skin * binder,
        "binder": binder,
        "form_joint": seam * seat * skin * (1.0 - insert),
        "construction": insert,
        "laitance": laitance * binder,
        "pores": cavity * matrix,
        "pore_floor": floor * matrix,
        "pullout": pullout * matrix,
        "aggregate": stone * (1.0 - insert),
        "sand": sand * binder * (1.0 - cast_capture),
        "capillary_access": binder * mixed(open_stock, mixed(release, 0.12, 0.38), 1.0),
    }


def _facing(face: Expr, size: Expr, gap: Scalar, fiber_pitch: Scalar, saw_pitch: Scalar, footprint: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr, Expr, Expr]:
    across = face["Y"] / size["Y"]
    row = math("FLOOR", across)
    along = face["X"] / size["X"] + WhiteNoise().node(xyz(row, seed))
    u, v = math("FRACT", along), math("FRACT", across)
    board = xyz(math("FLOOR", along), row, seed)
    marks = WhiteNoise().node(board, socket="Color", socket_type=bpy.types.NodeSocketColor)
    edge = math("MINIMUM", math("MINIMUM", u, 1.0 - u) * size["X"], math("MINIMUM", v, 1.0 - v) * size["Y"])
    seam = transition_above(math("MULTIPLY_ADD", gap, 0.5, math("MULTIPLY", footprint, 0.5)) - edge, footprint) * math("GREATER_THAN", gap, 0.0)
    stock = xyz(u * 3.1, v * 2.7, marks["Blue"] * 17.0)
    contact = Noise(scale=1.0, detail=1.0).node(stock)
    knot = xyz((u - mixed(marks["Green"], 0.06, 0.94)) * 7.0, (v - marks["Blue"]) * 4.1)
    twist = math("EXPONENT", -vector("DOT_PRODUCT", knot, knot)) * knot["Y"] * (marks["Red"] < 0.34)
    across_grain = (v + 0.14 * twist + (contact - 0.5) * 0.037 + u * (marks["Green"] - 0.5) * 0.17) * size["Y"]
    fiber = Noise(scale=1.0, detail=1.3).node(xyz(stock["X"], across_grain / fiber_pitch, stock["Z"])) - 0.5
    scoring = Noise(scale=4.1, detail=1.2).node(stock * (0.87, 1.9, 1.0))
    saw = (u * size["X"] + (v * (marks["Green"] - 0.30) + 0.12 * v**2.0) * size["Y"]) / saw_pitch + contact * 1.6 + scoring * 0.64
    kerf = profile(abs(math("FRACT", saw) - 0.5), (0.20, 0.0)) * profile(contact, (0.52, 0.82)) * profile(scoring, (0.44, 0.71))
    visibility = 1.0 - profile(math("DIVIDE", footprint, saw_pitch), (0.17, 0.47))
    return seam, marks["Red"] - 0.5, contact, fiber, kerf * visibility


def _air(face: Expr, section: Expr, clearance: Expr, cluster: Expr, pitch: Scalar, size: Scalar, rate: Scalar, ratio: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr]:
    points = face / pitch + xyz(seed, math("MULTIPLY", seed, sqrt(2.0)))
    local, space, address, marks = _sites(points, seed, 0.94, "2D")
    radius = math("MINIMUM", math("MULTIPLY", size, mixed(marks["Green"] ** 2.05, 0.07, 1.0)), space * pitch * 0.91)
    orientation = marks["Blue"] * tau
    turn = math("SINE", orientation)
    across = math("COSINE", orientation)
    shape = WhiteNoise().node(vector("ADD", address, (11.0, 5.0, 7.0)), socket="Color", socket_type=bpy.types.NodeSocketColor)
    x = (local["X"] * across + local["Y"] * turn) * pitch
    z = (local["Y"] * across - local["X"] * turn) * pitch
    compressed = z * mixed(shape["Red"], 1.0, 2.3)
    lip = (Noise(scale=2.3, detail=1.0).node(xyz(x, z) / radius) - 0.5) * radius * 0.29
    main = radius - vector("LENGTH", xyz(x, compressed))
    lobe = radius * mixed(shape["Blue"] ** 2.0, 0.06, 0.49) - vector("LENGTH", xyz(x - radius * 0.45, z - radius * 0.32))
    margin = math("MINIMUM", math("MAXIMUM", main, lobe) + lip, space * pitch * 0.97 - vector("LENGTH", local) * pitch)
    formed = profile(margin / radius, (0.0, 1.0)) * radius * ratio * mixed(shape["Green"], 0.56, 1.53)
    formed = math("MAXIMUM", formed - clearance, 0.0) * (marks["Red"] < rate * cluster)
    bulk_pitch = math("MULTIPLY", pitch, 1.55)
    bulk_at = section / bulk_pitch + xyz(seed, math("ADD", seed, 17.0), seed)
    offset, capacity, _, bulk = _sites(bulk_at, math("ADD", seed, 1.0), 0.84)
    sphere = math("MINIMUM", math("DIVIDE", size, bulk_pitch) * mixed(bulk["Green"] ** 2.0, 0.12, 0.88), capacity * 0.93)
    chord = math("SQRT", math("MAXIMUM", sphere**2.0 - offset["X"] ** 2.0 - offset["Z"] ** 2.0, 0.0))
    opening = (abs(offset["Y"]) < chord) * (bulk["Red"] < rate)
    interior = (chord - offset["Y"]) * bulk_pitch * opening
    return formed, interior, mixed(interior > formed, radius, sphere * bulk_pitch)


def _sites(at: Expr, seed: Scalar, jitter: float, dimensions: Literal["2D", "3D"] = "3D", /) -> tuple[Expr, Expr, Expr, Expr]:
    cells = Voronoi(voronoi_dimensions=dimensions, scale=1.0, randomness=jitter)
    center = cells.node(at, socket="Position", socket_type=bpy.types.NodeSocketVector)
    address = vector("FLOOR", center)
    marks = WhiteNoise(noise_dimensions="4D").node(address, seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    limit = msgspec.structs.replace(cells, feature="N_SPHERE_RADIUS").node(at, socket="Radius")
    return at - center, limit, address, marks


@grouped(kind=bpy.types.ShaderNodeTree)
def _aggregate(
    section: Annotated[Expr, bpy.types.NodeSocketVector], pitch: Scalar, loading: Scalar, clearance: Scalar, angularity: Scalar, bond: Scalar, footprint: Scalar, step: Scalar, seed: Scalar, /
) -> dict[str, Term]:
    lattice = (0.417, 0.569, 0.743)
    at = rotated(section / pitch, lattice) + vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    offset, capacity, address, marks = _sites(at, seed, 0.38)
    mineral = WhiteNoise(noise_dimensions="4D").node(address, math("ADD", seed, 1.0), socket="Color", socket_type=bpy.types.NodeSocketColor)
    turning = WhiteNoise(noise_dimensions="4D").node(address, math("ADD", seed, 2.0), socket="Color", socket_type=bpy.types.NodeSocketColor)
    spin = xyz((turning["Red"] - 0.5) * pi, turning["Green"] * tau, (turning["Blue"] - 0.5) * pi)
    axis = xyz(1.0, mixed(marks["Blue"], 0.49, 1.0), mixed(marks["Green"], 0.70, 1.0))
    radius = math("MINIMUM", capacity * 0.95, (math("DIVIDE", loading, 4.0 * pi / 3.0 * 0.70)) ** (1.0 / 3.0) * mixed(marks["Red"], 0.57, 1.28))
    p, ray = (rotated(value, spin) / axis for value in (offset, rotated((0.0, 1.0, 0.0), lattice)))
    inverse = 1.0 / vector("DOT_PRODUCT", ray, ray)
    middle = -vector("DOT_PRODUCT", p, ray) * inverse
    closest = p + ray * middle
    crossing = radius**2.0 - vector("DOT_PRODUCT", closest, closest)
    half_chord = math("SQRT", math("MAXIMUM", crossing * inverse, 0.0))
    crushed = turning["Blue"] < angularity
    facets = ((vector("NORMALIZE", (1.0, 0.59, -0.27)), marks["Green"]), (vector("NORMALIZE", (-0.42, 1.0, 0.63)), marks["Blue"]), (vector("NORMALIZE", (-0.48, -0.39, -1.0)), turning["Red"]))
    planes = tuple((radius * mixed(crushed, 1.24, mixed(mark, 0.39, 0.81)) - vector("DOT_PRODUCT", p, normal), vector("DOT_PRODUCT", ray, normal)) for normal, mark in facets)
    margin = reduce(partial(math, "MINIMUM"), (plane for plane, _ in planes), radius - vector("LENGTH", p)) * pitch * axis["Y"]
    filter_width = math("MINIMUM", math("MAXIMUM", footprint, math("MULTIPLY", pitch, 0.003)), (capacity - radius) * pitch * axis["Y"] * 2.0)
    relative_footprint = math("DIVIDE", footprint, pitch)
    resolved = 1.0 - profile(relative_footprint, (0.44, 1.35))
    section_area = profile(margin, (-filter_width * 0.5, filter_width * 0.5)) * (radius > 0.0)
    area = mixed(resolved, math("MINIMUM", loading, 4.0 * pi / 3.0 * 0.70 * 0.39**3), section_area) * math("GREATER_THAN", pitch, 0.0)

    def clipped(end: Expr, side: float, extreme: Literal["MINIMUM", "MAXIMUM"], /) -> Expr:
        return reduce(lambda held, plane: math(extreme, held, mixed(plane[1] * side > 0.001, side, plane[0] / plane[1])), planes, end)

    enter, leave = clipped(middle - half_chord, -1.0, "MAXIMUM"), clipped(middle + half_chord, 1.0, "MINIMUM")
    crown = math("MINIMUM", clearance, math("MAXIMUM", -enter * pitch, 0.0))
    mesh = crown * profile(radius * pitch, (math("MULTIPLY", step, 1.35), math("MULTIPLY", step, 2.7))) * profile(margin, (0.0, step))
    exposed = p - ray * crown / pitch
    local = exposed / radius
    crystal = Noise(scale=2.5, detail=1.7, distortion=0.32).node(local * (1.7, 0.84, 1.0) + xyz(z=mineral["Red"] * 19.0))
    fleck = (profile(crystal, (0.53, 0.72)) - 0.12) * (1.0 - profile(relative_footprint, (0.13, 0.47)))
    rind = profile(vector("LENGTH", local), (0.73, 1.0))
    embedded = math("MAXIMUM", leave * pitch, 0.0)
    dislodged = profile(crown / (embedded + math("MULTIPLY", pitch, 0.08)), (0.48, 1.83)) * (mineral["Blue"] > bond)
    collar = crown * (1.0 - area) * profile(margin, (math("MULTIPLY", pitch, -0.11), 0.0)) * resolved * (crossing > 0.0) * 0.24
    return {
        "area": area,
        "crown": crown * resolved,
        "mesh": mesh * resolved,
        "rind": rind,
        "pigment": mixed(resolved, 0.5, mineral["Red"]),
        "crystal": fleck,
        "dislodged": dislodged * resolved,
        "socket": embedded * resolved,
        "collar": collar,
    }


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["concrete"]
