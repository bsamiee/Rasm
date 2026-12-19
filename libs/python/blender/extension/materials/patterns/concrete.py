"""Cast skin and exposed mineral stock in an authored metric frame."""

from math import sqrt, tau
from typing import Annotated

import bpy
import msgspec

from rasm.blender.materials.closures import mix_shader, unit_factor
from rasm.blender.materials.surfaces import SurfaceFields
from rasm.blender.materials.weathering import Color, Factor, metric_noise, profile, transition_above
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, Term, vector, xyz
from rasm.blender.nodes.textures import Noise, Voronoi, WhiteNoise

type _Length = Annotated[Scalar, bpy.types.NodeSocketFloatUnsigned]


def _facing(face: Expr, width: Scalar, length: Scalar, gap: Scalar, fiber_pitch: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr]:
    across = face["Y"] / width
    row = math("FLOOR", across)
    along = face["X"] / length + WhiteNoise().node(xyz(row, seed))
    board = xyz(math("FLOOR", along), row, seed)
    marks = WhiteNoise().node(board, socket="Color", socket_type=bpy.types.NodeSocketColor)
    u, v = math("FRACT", along), math("FRACT", across)
    edge = math("MINIMUM", math("MINIMUM", u, 1.0 - u) * length, math("MINIMUM", v, 1.0 - v) * width)
    seam = profile(-edge, (math("MULTIPLY", gap, -0.5), 0.0))

    stock = xyz(u * 3.0, (v * width + u * width * (marks["Green"] - 0.5) * 0.12) / fiber_pitch, marks["Blue"] * 13.0)
    fibers = Noise(scale=1.0, detail=1.0, distortion=0.31).node(stock)
    return seam, marks["Red"] - 0.5, fibers - 0.5


def _lift(rise: Expr, mottle: Expr, spacing: Scalar, reach: Scalar, seed: Scalar, /) -> Expr:
    phase = rise / spacing
    index = math("FLOOR", phase + 0.5)
    mark = WhiteNoise().node(xyz(index, seed))
    local = (phase - index - (mark - 0.5) * 0.58) * spacing + (mottle - 0.5) * reach
    width = math("MINIMUM", math("MULTIPLY", reach, 1.0), math("MULTIPLY", spacing, 0.13))
    return profile(local, (-width, 0.0)) * (1.0 - profile(local, (0.0, width * 0.23))) * profile(mottle, (0.25, 0.66))


def _air(face: Expr, release: Expr, pitch: Scalar, size: Scalar, occupancy: Scalar, depth_ratio: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr]:
    at = face / pitch
    warp = Noise(scale=0.44, detail=1.0).node(at, socket="Color", socket_type=bpy.types.NodeSocketColor)
    warped = at + xyz(warp["Red"] - 0.5, warp["Green"] - 0.5) * 0.74 + xyz(seed, math("MULTIPLY", seed, sqrt(2.0)))
    site = Voronoi(voronoi_dimensions="2D", scale=1.0, randomness=0.46).node(warped, socket="Position", socket_type=bpy.types.NodeSocketVector)
    marks = WhiteNoise().node(xyz(math("FLOOR", site["X"]), math("FLOOR", site["Y"]), seed), socket="Color", socket_type=bpy.types.NodeSocketColor)
    local = (warped - site) * pitch
    x, z = local["X"], local["Y"]
    shape = marks["Blue"]
    radius = math("MINIMUM", math("MULTIPLY", size, mixed(marks["Green"] ** 2.1, 0.12, 1.0)), math("MULTIPLY", pitch, 0.195))
    body = vector("LENGTH", xyz(x + z * (shape - 0.5), z * mixed(shape, 0.81, 1.53)))
    satellite = vector("LENGTH", xyz(x - (shape - 0.5) * radius, z - radius * 0.58))
    margin = math("MAXIMUM", radius - body, radius * mixed(shape, 0.0, 0.53) - satellite)
    wall = margin + (Noise(scale=1.7, detail=1.0).node(local / radius) - 0.5) * radius * 0.41
    bounded = profile(math("MULTIPLY", pitch, 0.27) - vector("LENGTH", xyz(x, z)), (0.0, math("MULTIPLY", pitch, 0.039)))
    opening = profile(wall, (0.0, radius * 0.18)) * bounded * (marks["Red"] < release * occupancy)
    bowl = profile(wall, (0.0, radius * mixed(shape, 0.55, 0.95)))
    depression = opening * bowl * radius * depth_ratio
    return opening, depression, radius


def _grain(position: Expr, wash: Expr, pitch: Scalar, volume: Scalar, cover: Expr, liner: Expr, footprint: Scalar, mesh_step: Scalar, seed: Scalar, /) -> tuple[Expr, Expr, Expr, Expr, Expr]:
    offset = xyz(seed, math("MULTIPLY", seed, sqrt(2.0)), math("MULTIPLY", seed, sqrt(3.0)))
    point = position / pitch + offset
    at = point + xyz(y=0.65 * wash / pitch)
    sites = Voronoi(scale=1.0, randomness=0.92)
    center = sites.node(at, socket="Position", socket_type=bpy.types.NodeSocketVector)
    cell_edge = Voronoi(scale=sites.scale, randomness=sites.randomness, feature="DISTANCE_TO_EDGE").node(at, socket="Distance") * pitch
    address = vector("FLOOR", center)
    marks = WhiteNoise(noise_dimensions="4D").node(address, seed, socket="Color", socket_type=bpy.types.NodeSocketColor)
    local = point - center
    low, high = 0.67, 1.33
    mean_cube = (high**4 - low**4) / (4.0 * (high - low))
    thickness = mixed(marks["Blue"], 0.53, 1.0)
    radius = math("DIVIDE", volume, (2.0 * tau / 3.0) * 0.765 * mean_cube) ** (1.0 / 3.0) * mixed(marks["Green"], low, high)
    angle = marks["Red"] * tau
    sine, cosine = math("SINE", angle), math("COSINE", angle)
    stretch = mixed(marks["Blue"] ** 2.0, 0.87, 1.63)
    x = (local["X"] * cosine + local["Z"] * sine) / stretch
    z = (local["Z"] * cosine - local["X"] * sine) * stretch
    radial = vector("LENGTH", xyz(x, z))
    chord = math("SQRT", math("MAXIMUM", radius**2.0 - radial**2.0, 0.0)) * thickness
    lean_x, lean_z = (marks["Blue"] - 0.5) * 0.87, (marks["Red"] - 0.5) * 0.61
    shear = x * lean_x + z * lean_z
    cleavage = (x * mixed(marks["Red"], -0.51, 0.48) + abs(z - radius * 0.24) * 0.36) - radius * mixed(marks["Blue"], 0.53, 1.1)
    front = shear + math("MAXIMUM", -chord, cleavage)
    back = shear + math("MINIMUM", chord, (radius + z * 0.48 - x * 0.33) * mixed(marks["Red"], 0.49, 0.96))
    center_depth = (center["Y"] - offset["Y"]) * pitch
    envelope = radius * pitch * vector("LENGTH", xyz(thickness, lean_x, lean_z))
    embed = math("MAXIMUM", cover + envelope - center_depth, 0.0) * liner
    available = mixed(liner, 1.0, center_depth > -0.34 * envelope)
    near = (local["Y"] - front) * pitch - embed
    far = (back - local["Y"]) * pitch + embed
    margin = math("MINIMUM", cell_edge, (radius - radial) * pitch)
    pixel = math("MAXIMUM", footprint, math("MULTIPLY", pitch, 0.007))
    section = math("MINIMUM", margin, math("MINIMUM", near + wash, far - wash))
    coverage = profile(section, (0.0, pixel)) * available
    crown = math("MINIMUM", wash, math("MAXIMUM", near + wash, 0.0))
    relief = math("MINIMUM", crown, math("MAXIMUM", section, 0.0) / stretch) * available
    geometry = relief * profile(radius * pitch / stretch, (math("MULTIPLY", mesh_step, 1.6), math("MULTIPLY", mesh_step, 3.3))) * transition_above(section, mesh_step)
    rind = 1.0 - profile(near, (0.0, radius * pitch * 0.18))
    mineral = WhiteNoise(noise_dimensions="4D").node(address, math("ADD", seed, 1.0))
    return coverage, relief, geometry, rind, mineral


@grouped(
    kind=bpy.types.ShaderNodeTree,
    panels={
        "formwork": (
            "form_contact",
            "board_width_m",
            "board_length_m",
            "form_gap_m",
            "form_seam_m",
            "board_step_m",
            "fiber_pitch_m",
            "wood_transfer_m",
            "construction_m",
            "construction",
            "construction_color",
        ),
        "placement": ("lift_height_m", "lift_band_m", "lift_relief_m", "laitance_strength", "pore_pitch_m", "pore_radius_m", "pore_occupancy", "pore_depth_ratio", "pore_aperture", "pore_relief_m"),
        "cement": ("paste_color", "laitance_color", "paste_roughness", "powder_roughness", "paste_roll_m", "sand_pitch_m", "sand_relief_m", "paste_relief_m"),
        "finishing": (
            "removal_m",
            "wash_m",
            "paste_cover_m",
            "polish",
            "fracture",
            "matrix_loss_m",
            "aggregate_pitch_m",
            "aggregate_loading",
            "aggregate_dark",
            "aggregate_light",
            "aggregate_roughness",
        ),
        "relief": ("meters_per_unit", "geometry_step_m", "footprint_m", "coarse_bump"),
    },
)
def concrete(
    position_m: Annotated[Expr, bpy.types.NodeSocketVector, msgspec.Meta(description="Metric rest frame with X along the liner, Z in the pour direction and Y into the stock.")],
    /,
    *,
    seed: Scalar = 0.0,
    meters_per_unit: _Length = 1.0,
    geometry_step_m: Annotated[_Length, msgspec.Meta(description="Rest-space mesh interval, used to keep unresolved aggregate shoulders in bump.")] = 0.0005,
    footprint_m: Annotated[_Length, msgspec.Meta(description="Effective projected sample width for grain edges and unresolved sand.")] = 0.00023,
    coarse_bump: Factor = 0.0,
    form_contact: Factor = 1.0,
    board_width_m: _Length = 0.61,
    board_length_m: _Length = 1.22,
    form_gap_m: _Length = 0.0018,
    form_seam_m: Scalar = 0.00040,
    board_step_m: _Length = 0.00030,
    fiber_pitch_m: _Length = 0.0024,
    wood_transfer_m: _Length = 0.0,
    construction_m: Scalar = 0.0,
    construction: Factor = 0.0,
    construction_color: Color = (0.23, 0.218, 0.20, 1.0),
    lift_height_m: _Length = 0.49,
    lift_band_m: _Length = 0.027,
    lift_relief_m: Scalar = -0.00018,
    laitance_strength: Factor = 0.56,
    pore_pitch_m: _Length = 0.0068,
    pore_radius_m: _Length = 0.0024,
    pore_occupancy: Factor = 0.61,
    pore_depth_ratio: Factor = 0.59,
    pore_aperture: Factor = 0.0,
    pore_relief_m: Scalar = 0.0,
    paste_color: Color = (0.235, 0.220, 0.196, 1.0),
    laitance_color: Color = (0.41, 0.381, 0.326, 1.0),
    paste_roughness: Factor = 0.65,
    powder_roughness: Factor = 0.86,
    paste_roll_m: _Length = 0.094,
    sand_pitch_m: _Length = 0.00105,
    sand_relief_m: _Length = 0.000095,
    paste_relief_m: Scalar = 0.0,
    removal_m: _Length = 0.0,
    wash_m: _Length = 0.0,
    paste_cover_m: _Length = 0.0013,
    polish: Factor = 0.0,
    fracture: Factor = 0.0,
    matrix_loss_m: _Length = 0.00053,
    aggregate_pitch_m: _Length = 0.009,
    aggregate_loading: Annotated[Factor, msgspec.Meta(description="Nominal total aggregate volume fraction, before cell packing and surface segregation.")] = 0.66,
    aggregate_dark: Color = (0.060, 0.071, 0.069, 1.0),
    aggregate_light: Color = (0.62, 0.522, 0.385, 1.0),
    aggregate_roughness: Factor = 0.73,
) -> dict[str, Term]:
    """Cast, ground, washed or fractured sections of common stock in rest meters.

    Supply mesh-owned ties, joints, fills or repairs through Construction coverage.
    Construction M contributes signed relief for details represented by displacement.
    Fracture follows a geometry mask and Position M samples its actual stock section.
    Removal moves the sample inward. Wash clears binder behind the cut and retains
    sections supported beyond that depth. Polish changes the finish of both phases.
    A smooth liner leaves Wood Transfer at zero. Positive Form Seam casts a fin.
    Use the mesh interval and projected sample width of the target representation
    to partition aggregate relief and fade unresolved sand response.

    To bind registered captures use Paste Color, Paste Roughness, Paste Relief M,
    Pore Aperture and signed Pore Relief M. Set procedural gains to zero for a direct
    capture. Keep fibers, pours and construction in the same stock frame.

    Returns:
        A native surface, signed metric relief, and visible material phase fields.
    """
    face = xyz(position_m["X"], position_m["Z"])
    chip = unit_factor(fracture)
    insert_cover = unit_factor(construction)
    cast = math("SUBTRACT", 1.0, insert_cover)
    unbroken = math("SUBTRACT", 1.0, chip)
    mottle = metric_noise(face, paste_roll_m, seed=seed, detail=1.0)
    release = profile(mottle, (0.29, 0.68))
    lift = _lift(position_m["Z"], mottle, lift_height_m, lift_band_m, seed)
    seam, step, fiber = _facing(face, board_width_m, board_length_m, form_gap_m, fiber_pitch_m, seed)
    contact = unbroken * form_contact * cast
    laitance = lift * contact * laitance_strength
    bleed = metric_noise(face, math("MULTIPLY", paste_roll_m, 0.28), seed=math("ADD", seed, 2.0), detail=1.0)
    fin = seam * contact * mixed(bleed, 0.28, 1.0)
    transfer = (1.0 - seam) * contact * mixed(release, 0.25, 1.0) * fiber * wood_transfer_m
    formed = fin * form_seam_m + step * board_step_m * contact * (1.0 - seam) + lift * lift_relief_m * contact + construction_m

    active = mixed(math("MAXIMUM", release, lift), 0.11, 1.0)
    mouth, air, aperture = _air(face, active, pore_pitch_m, pore_radius_m, pore_occupancy, pore_depth_ratio, math("ADD", seed, 3.0))
    cavity = unbroken * cast
    mold_loss = air * mixed(form_contact, 0.38, 1.0)
    donor_loss = math("MAXIMUM", math("MULTIPLY", pore_relief_m, -1.0), 0.0)
    depression = math("MAXIMUM", mold_loss, donor_loss) * cavity
    pits = math("MAXIMUM", mouth, pore_aperture)
    mesh_loss = math("MAXIMUM", mold_loss * profile(aperture, (0.00075, 0.00145)), donor_loss) * cavity
    cut = math("MAXIMUM", removal_m, 0.0)
    washed = math("MAXIMUM", wash_m, 0.0) * mixed(bleed, 0.54, 1.0) + math("MULTIPLY", chip, matrix_loss_m) * mixed(bleed, 0.42, 1.0)
    depth = cut + washed
    exposed = math("MAXIMUM", chip, transition_above(depth, paste_cover_m))
    cut_at = position_m + xyz(y=cut)
    liner = math("MULTIPLY", form_contact, 1.0)
    cover = math("MULTIPLY", paste_cover_m, mixed(release, 0.08, 0.43))
    gravel_volume = math("MULTIPLY", aggregate_loading, 0.55)
    medium_volume = math("MULTIPLY", aggregate_loading, 0.29)
    fine_volume = medium_volume / (1.0 - gravel_volume)
    sand_volume = math("MULTIPLY", aggregate_loading, 0.16) / (1.0 - gravel_volume - medium_volume)
    fine_pitch = math("MULTIPLY", aggregate_pitch_m, 0.28)
    gravel, crown, rock_mesh, rock_rind, mineral = _grain(cut_at, washed, aggregate_pitch_m, gravel_volume, cover, liner, footprint_m, geometry_step_m, math("ADD", seed, 5.0))
    fines, fine_crown, fine_mesh, fine_rind, fine_mineral = _grain(cut_at, washed, fine_pitch, fine_volume, cover * 0.68, liner, footprint_m, geometry_step_m, math("ADD", seed, 6.0))
    fine_open = math("MAXIMUM", chip, transition_above(depth, math("MULTIPLY", paste_cover_m, 0.48)))
    coarse_stone, fine_stone = gravel * exposed, fines * fine_open
    fine_first = fine_crown > crown
    coarse_visible = coarse_stone * (1.0 - fine_stone * fine_first)
    fine_visible = fine_stone * (1.0 - coarse_stone * (1.0 - fine_first))
    stone = coarse_visible + fine_visible
    matrix = 1.0 - stone
    stone_height = (coarse_visible * crown + fine_visible * fine_crown) * cast
    stone_mesh = (coarse_visible * rock_mesh + fine_visible * fine_mesh) * cast
    grit_at = (position_m + xyz(y=depth)) / sand_pitch_m + xyz(math("ADD", seed, 4.0), seed)
    grit_distance = Voronoi(scale=1.0).node(grit_at, socket="Distance")
    grit_mark = grit_distance.at("Color", bpy.types.NodeSocketColor)
    grit_width = math("DIVIDE", footprint_m, sand_pitch_m)
    resolved = 1.0 - profile(grit_width, (0.44, 1.45))
    grit = profile(mixed(grit_mark["Red"], 0.28, 0.59) - grit_distance, (0.0, math("MAXIMUM", grit_width, 0.085))) * resolved
    hydrate = mixed(exposed, mixed(release, 0.17, 0.30), 1.0) * unit_factor(sand_volume / 0.31)

    cut_active = depth > 0.0
    mesh_height = formed - mesh_loss
    unpolished = math("SUBTRACT", 1.0, unit_factor(polish))
    micro_height = (transfer * unpolished + paste_relief_m) * matrix * cast + mesh_loss - depression
    cut_excess = math("MAXIMUM", mesh_height + depth, 0.0)
    leveled = mesh_height - cut_active * cut_excess
    residual = micro_height - cut_active * (math("MAXIMUM", mesh_height + micro_height + depth, 0.0) - cut_excess)
    intact = (1.0 - exposed) * (1.0 - (cut > 0.0))
    below_cut = depression - depth
    retention = mixed(cut_active, 1.0, transition_above(below_cut, math("MULTIPLY", pore_radius_m, 0.12)))
    retained = retention * pits * matrix * cavity
    floor = retained * profile(below_cut, (0.0, math("MULTIPLY", pore_radius_m, 0.34)))

    paste_cloud = laitance_strength * mixed(bleed, release * 0.38, release * 0.82)
    cement = mixed(laitance * intact + paste_cloud * (1.0 - laitance * intact), paste_color, laitance_color)
    sand = grit * hydrate
    sand_color = mixed(grit_mark["Blue"] ** 1.48, aggregate_dark, aggregate_light)
    mortar = mixed(sand, cement, sand_color)
    cavity_pigment = mixed(mixed(bleed, 0.72, 0.93), (0.0, 0.0, 0.0, 1.0), paste_color)
    paste = mixed((floor * 0.55 + (retained - floor) * 0.12) * mouth, mortar, cavity_pigment)
    paste_finish = mixed(math("MAXIMUM", sand, math("MAXIMUM", retained, math("MAXIMUM", laitance * intact, exposed * bleed))), paste_roughness, powder_roughness)
    paste_width = mixed(polish, paste_finish, paste_finish * 0.46)
    gravel_share = coarse_visible / stone
    lithology = mixed(gravel_share, fine_mineral, mineral)
    rind = mixed(gravel_share, fine_rind, rock_rind)
    crystal = mixed(grit * 0.34, lithology, grit_mark["Green"])
    fresh = mixed(crystal**1.36, aggregate_dark, aggregate_light)
    mineral_color = mixed(rind * 0.22, fresh, mixed(bleed, aggregate_dark, paste_color))
    stone_width = mixed(polish, mixed(rind * 0.46, aggregate_roughness, powder_roughness), math("MULTIPLY", aggregate_roughness, 0.36))
    tooth = math("MULTIPLY", sand_relief_m, unpolished) * (sand * matrix + grit * stone * mixed(rind, 0.11, 0.37)) * cast
    fields = SurfaceFields(
        base_color=mixed(construction, mixed(stone, paste, mineral_color), construction_color),
        roughness=mixed(construction, mixed(stone, paste_width, stone_width), powder_roughness),
        height_m=leveled + stone_mesh,
        residual_m=residual + stone_height - stone_mesh + tooth,
    ).outputs(meters_per_unit, coarse_bump=coarse_bump)
    normal = fields["normal"]
    binder = SurfaceFields(base_color=paste, roughness=paste_width, diffuse_roughness=mixed(polish, 0.44, 0.12)).shader(normal=normal)
    mineral_surface = SurfaceFields(base_color=mineral_color, roughness=stone_width, diffuse_roughness=mixed(polish, 0.24, 0.07)).shader(normal=normal)
    insert = SurfaceFields(base_color=construction_color, roughness=powder_roughness).shader(normal=normal)
    return fields | {
        "surface": mix_shader(construction, mix_shader(stone, binder, mineral_surface), insert),
        "skin": intact * (matrix * cast - retained),
        "binder": matrix * cast - retained,
        "form_joint": fin * intact,
        "construction": insert_cover,
        "laitance": laitance * intact,
        "pores": retained,
        "pore_floor": floor,
        "aggregate": stone * cast,
        "sand": sand * matrix * cast,
        "capillary_access": matrix * cast * mixed(exposed, mixed(release, 0.12, 0.38), 1.0),
    }


__all__ = ["concrete"]
