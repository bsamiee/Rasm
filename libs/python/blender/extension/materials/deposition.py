"""Native receiver fields for directional exposure and surface runoff."""

from collections.abc import Mapping
from functools import reduce
from typing import Annotated, Literal, TYPE_CHECKING

import bpy

from ..nodes.groups import grouped
from ..nodes.matrices import inverted, transformed
from ..nodes.sampling import at_index, column, POSITION, stored, STORED_ATTRIBUTES
from ..nodes.terms import boolean_math, capture, compare, Expr, float_to_int, foreach_zone, integer_math, math, mixed, Scalar, switched, Term, vector, xyz
from ..nodes.zones import SocketItem

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [GEOMETRY] ------------------------------------------------------------------------------


def object_info(object_: Term, *, relative: bool = False, instance: bool = False) -> Expr:
    return Expr.of(
        bpy.types.GeometryNodeObjectInfo, object_, instance, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry, members={"transform_space": "RELATIVE" if relative else "ORIGINAL"}
    )


def receiver_transform() -> Expr:
    receiver = Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)
    return object_info(receiver).at("Transform", bpy.types.NodeSocketMatrix)


def placed(geometry: Term, transform: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", transform)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def realized(geometry: Expr) -> Expr:
    return Expr.of(bpy.types.GeometryNodeRealizeInstances, geometry, socket_type=bpy.types.NodeSocketGeometry)


def world_geometry(info: Expr) -> Expr:
    return placed(realized(info), info.at("Transform", bpy.types.NodeSocketMatrix))


def raycast(geometry: Term, direction: Expr, distance: Expr, *, origin: Expr = POSITION, value: Expr | None = None, interpolation: Literal["Interpolated", "Nearest"] = "Interpolated") -> Expr:
    attribute = () if value is None else (("Attribute", value),)
    return Expr(
        kind=bpy.types.GeometryNodeRaycast,
        inputs=(("Target Geometry", geometry), ("Source Position", origin), ("Ray Direction", direction), ("Ray Length", distance), ("Interpolation", interpolation), *attribute),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0]} if value is not None else {},
        socket="Is Hit",
        socket_type=bpy.types.NodeSocketBool,
    )


def nearest(geometry: Expr, position: Expr, *, element: Literal["POINTS", "FACES"], group: Term = 0, sample_group: Term = 0) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeProximity,
        inputs=(("Target", geometry), ("Source Position", position), ("Group ID", group), ("Sample Group ID", sample_group)),
        members={"target_element": element},
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )


def selected(geometry: Expr, selection: Expr, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSeparateGeometry, geometry, selection, members={"domain": domain}, socket_type=bpy.types.NodeSocketGeometry)


def indexed(geometry: Expr, field: Expr, index: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, index, members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": domain}, socket_type=field.socket_type)


def point_samples(geometry: Expr, position: Expr, *fields: Expr) -> tuple[Expr, ...]:
    index = Expr.of(bpy.types.GeometryNodeSampleNearest, geometry, position, members={"domain": "POINT"}, socket_type=bpy.types.NodeSocketInt)
    return tuple(indexed(geometry, field, index) for field in fields)


def segment_samples(mesh: Expr, position: Expr, *fields: Expr) -> tuple[Expr, ...]:
    edge = Expr.of(bpy.types.GeometryNodeSampleNearest, mesh, position, members={"domain": "EDGE"}, socket_type=bpy.types.NodeSocketInt)
    endpoints = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Vertex Index 1", socket_type=bpy.types.NodeSocketInt)
    a, b = (indexed(mesh, vertex, edge, domain="EDGE") for vertex in (endpoints, endpoints.at("Vertex Index 2", bpy.types.NodeSocketInt)))
    start, end = (indexed(mesh, POSITION, vertex) for vertex in (a, b))
    step = end - start
    fraction = unit(vector("DOT_PRODUCT", position - start, step) / vector("DOT_PRODUCT", step, step))

    def interpolated(field: Expr) -> Expr:
        return mixed(fraction, indexed(mesh, field, a), indexed(mesh, field, b))

    return mixed(fraction, start, end), *map(interpolated, fields)


def surface_sample(mesh: Expr, position: Expr, field: Expr, *, group: Term = 0, sample_group: Term = 0) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeSampleNearestSurface,
        inputs=(("Mesh", mesh), ("Value", field), ("Sample Position", position), ("Group ID", group), ("Sample Group ID", sample_group)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0]},
        socket_type=field.socket_type,
    )


def curve_start(curves: Expr, index: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeSampleCurve, inputs=(("Curves", curves), ("Factor", 0.0), ("Curve Index", index)), socket="Position", socket_type=bpy.types.NodeSocketVector)


def emission(mask: Term) -> Expr:
    paint = column(mask)
    return switched(paint.at("Exists", bpy.types.NodeSocketBool), 1.0, paint)


# --- [EXPOSURE] ------------------------------------------------------------------------------


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
def deposition(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Term, bpy.types.NodeSocketObject],
    reach: Annotated[Term, bpy.types.NodeSocketVectorTranslation],
    attribute: Annotated[Term, bpy.types.NodeSocketString],
    *,
    blocker: Annotated[Term, bpy.types.NodeSocketObject] = None,
    source_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    amount: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0,
    falloff: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Project a source mask along a bounded world-space vector.

    A blocker interrupts rays before their nearest source. Falloff blends uniform
    and linear attenuation. Coverage fills the unpainted fraction of the
    receiving point attribute. Use the modifier for previews and the node tool
    to retain an exposure on the receiver.

    Returns:
        Receiver geometry with the named float point attribute.
    """
    local = transformed(reach, inverted(receiver_transform()), kind=bpy.types.FunctionNodeTransformDirection)
    extent = vector("LENGTH", local)
    upstream = vector("SCALE", local, -1.0)
    hit = raycast(realized(object_info(source, relative=True)), upstream, extent, value=emission(source_mask))
    distance = hit.at("Hit Distance")
    shield = raycast(realized(object_info(blocker, relative=True)), upstream, distance)
    intensity = math("MULTIPLY", amount, hit.at("Attribute"), clamp=True) * (1.0 - falloff * (distance / extent))
    received = switched(hit, 0.0, switched(shield, intensity, 0.0))
    return stored(geometry, attribute, mixed(received, column(attribute), 1.0))


# --- [RUNOFF] --------------------------------------------------------------------------------


def accumulate(field: Expr, group: Term = 0) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeAccumulateField,
        inputs=(("Value", field), ("Group Index", group)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": "POINT"},
        socket="Total",
        socket_type=field.socket_type,
    )


def write_fields(geometry: Expr, fields: tuple[tuple[str, Expr], ...]) -> Expr:
    return reduce(lambda held, field: stored(held, *field), fields, geometry)


def together(*geometries: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeJoinGeometry, inputs=tuple(("Geometry", geometry) for geometry in geometries), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def samples_at_vertices(mesh: Expr, position: Expr = POSITION, *, selection: Term = True) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeMeshToPoints,
        inputs=(("Mesh", mesh), ("Selection", selection), ("Position", position), ("Radius", 0.0)),
        members={"mode": "VERTICES"},
        socket="Points",
        socket_type=bpy.types.NodeSocketGeometry,
    )


def placed_points(geometry: Expr, position: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", geometry), ("Position", position)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def closest_path(mesh: Expr, position: Expr, chart: Expr, sheet: Expr, normal: Expr) -> tuple[Expr, Expr, Expr]:
    point = nearest(mesh, position, element="FACES", group=chart, sample_group=sheet)
    return point, vector("NORMALIZE", surface_sample(mesh, position, normal, group=chart, sample_group=sheet)), point.at("Is Valid", bpy.types.NodeSocketBool)


def open_chord(surface: Expr, start: Expr, end: Expr, clearance: Expr) -> Expr:
    offset = end - start
    extent = math("MAXIMUM", vector("LENGTH", offset) - 2.0 * clearance, 0.0)
    origin = start + vector("SCALE", vector("NORMALIZE", offset), clearance)
    return boolean_math("NOT", raycast(surface, offset, extent, origin=origin))


def adjacent(surface: Expr, start: Expr, start_normal: Expr, end: Expr, end_normal: Expr, clearance: Expr) -> Expr:
    return open_chord(surface, start + vector("SCALE", start_normal, clearance), end + vector("SCALE", end_normal, clearance), clearance)


def unit(value: Expr) -> Expr:
    return math("MULTIPLY", value, 1.0, clamp=True)


def compact(ratio: Expr) -> Expr:
    return unit(1.0 - ratio**2.0) ** 2.0


def element_count(geometry: Expr, component: Literal["MESH", "CURVE", "INSTANCES"], output: str) -> Expr:
    return Expr.of(bpy.types.GeometryNodeAttributeDomainSize, geometry, members={"component": component}, socket=output, socket_type=bpy.types.NodeSocketInt)


def summed_at_points(representatives: Expr, contributions: Expr, key: Expr, value: Expr) -> tuple[Expr, Expr]:
    tagged = Expr.of(bpy.types.FunctionNodeInputBool, members={"boolean": True}, socket_type=bpy.types.NodeSocketBool)
    marked, rows = capture(representatives, "POINT", {"Representative": tagged})
    combined, sums = capture(together(marked, contributions), "POINT", {"Total": accumulate(value, key)})
    return selected(combined, rows["Representative"]), sums["Total"]


def runoff_feeder(feeder: Term, feeder_release: Term, coverage_name: Expr, intake: Scalar, clearance: Expr) -> Expr:
    upstream = world_geometry(object_info(feeder))
    coverage = column(coverage_name)
    sites = selected(upstream, column(feeder_release, bpy.types.NodeSocketBool))
    site, site_dose = point_samples(sites, POSITION, POSITION, coverage)
    site_eligible = boolean_math("AND", vector("DISTANCE", POSITION, site) < intake, open_chord(upstream, POSITION, site, clearance))
    foot = nearest(upstream, POSITION, element="FACES")
    surface_eligible = boolean_math("AND", foot.at("Is Valid", bpy.types.NodeSocketBool), foot.at("Distance") < intake)
    from_surface = switched(surface_eligible, 0.0, surface_sample(upstream, foot, coverage))
    availability = switched(compare("EQUAL", feeder_release, ""), switched(site_eligible, 0.0, site_dose), from_surface)
    presence = element_count(object_info(feeder, instance=True), "INSTANCES", "Instance Count")
    return switched(presence > 0, 1.0, unit(availability))


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.runoff"})
def runoff(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Term, bpy.types.NodeSocketObject],
    gravity: Annotated[Term, bpy.types.NodeSocketVector],
    attribute: Annotated[Term, bpy.types.NodeSocketString],
    *,
    guides: Annotated[Term, bpy.types.NodeSocketObject] = None,
    blocker: Annotated[Term, bpy.types.NodeSocketObject] = None,
    feeder: Annotated[Term, bpy.types.NodeSocketObject] = None,
    release: Annotated[Term, bpy.types.NodeSocketVectorTranslation] = (0.0, 0.0, -1.0),
    intake: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.10,
    width: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.06,
    source_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    amount: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0,
    uptake: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.45,
    breakup: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.25,
    feeder_release: Annotated[Term, bpy.types.NodeSocketString] = "",
    support: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0,
    migration: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.015,
    receiver_chart: Annotated[Term, bpy.types.NodeSocketString] = "",
    retained_attribute: Annotated[Term, bpy.types.NodeSocketString] = "",
) -> Expr:
    """Deposit live film and optional absorbed coverage on a mesh.

    Donor vertices divide the source dose before casting the bounded world-space
    release. Feeders modulate that dose by nearby surface coverage or by coverage
    sampled at Boolean release sites. Each visible impact divides the available
    flow among supported guide starts within intake distance.

    Width sets the nominal outer film radius. Support sets guide projection
    distance and defaults to half width. Migration sets the largest lateral
    offset in world units. A guide curve radius scales its film width and
    share of intake. Breakup varies width and lateral position. Uptake sets a
    nonnegative absorption rate per world unit of travel. Gravity sets travel
    direction and drainage strength. Receiver Chart can name an integer point
    attribute assigning distinct IDs to disconnected sheets. The default uses
    mesh islands.

    Use a fresh attribute for live film and an optional separate attribute for
    absorbed coverage. Executing the tool commits coverage on the original mesh.

    Returns:
        Receiver geometry with the named point attributes.
    """
    site_name, sheet_name, normal_name, flow_name = (f".runoff_{name}" for name in ("site", "sheet", "normal", "flow"))
    sheet, vertex = (column(name, bpy.types.NodeSocketInt) for name in (sheet_name, site_name))
    facing = column(normal_name, bpy.types.NodeSocketVector)
    flow = column(flow_name, bpy.types.NodeSocketVector)
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    radius = Expr.of(bpy.types.GeometryNodeInputRadius)
    surface = placed(geometry, receiver_transform())
    explicit = column(receiver_chart, bpy.types.NodeSocketInt)
    island = Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=bpy.types.NodeSocketInt)
    chart = switched(explicit.at("Exists", bpy.types.NodeSocketBool), island, explicit)
    receivers = samples_at_vertices(write_fields(surface, ((site_name, index), (sheet_name, chart), (normal_name, vector("NORMALIZE", normal)))))
    pitch = math("MULTIPLY", width, 0.125)
    clearance = math("MAXIMUM", pitch * 0.02, 1e-6)
    reach = switched(compare("GREATER_THAN", support, 0.0), pitch * 4.0, support)

    def corridor(start: Expr, end: Expr, sample_sheet: Expr) -> Expr:
        def attached(fraction: float) -> Expr:
            position = mixed(fraction, start, end)
            sample = nearest(surface, position, element="FACES", group=chart, sample_group=sample_sheet)
            return boolean_math("AND", sample.at("Is Valid", bpy.types.NodeSocketBool), sample.at("Distance") < math("MINIMUM", reach, pitch))

        return reduce(lambda left, right: boolean_math("AND", left, right), map(attached, (0.25, 0.5, 0.75)))

    strength = vector("LENGTH", gravity)
    down = vector("NORMALIZE", gravity)
    absorption = math("MAXIMUM", uptake, 0.0)
    contact_transmission = math("EXPONENT", -absorption * pitch)

    donor = world_geometry(object_info(source))
    feeder_mask = switched(compare("EQUAL", source_mask, ""), source_mask, attribute)
    discharge = unit(emission(source_mask)) * runoff_feeder(feeder, feeder_release, feeder_mask, intake, clearance) / element_count(donor, "MESH", "Point Count")
    direction = vector("NORMALIZE", release)
    hit = raycast(surface, direction, vector("LENGTH", release), value=chart, interpolation="Nearest")
    blocked = raycast(world_geometry(object_info(blocker)), direction, hit.at("Hit Distance"))
    impact_data = xyz(discharge * contact_transmission, discharge * (1.0 - contact_transmission), math("MULTIPLY", width, 1.0))
    outlets = write_fields(donor, ((flow_name, impact_data), (normal_name, hit.at("Hit Normal", bpy.types.NodeSocketVector)), (sheet_name, hit.at("Attribute", bpy.types.NodeSocketInt))))
    wet_hit = boolean_math("AND", hit, boolean_math("NOT", blocked))
    contacts = samples_at_vertices(outlets, hit.at("Hit Position", bpy.types.NodeSocketVector), selection=boolean_math("AND", wet_hit, flow["X"] > 0.0))

    routes = world_geometry(object_info(guides))
    opened = boolean_math("NOT", Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=bpy.types.NodeSocketBool))
    intervals = float_to_int(Expr.of(bpy.types.GeometryNodeSplineLength, socket="Length") / pitch, rounding_mode="CEILING")
    paths = Expr(
        kind=bpy.types.GeometryNodeResampleCurve,
        inputs=(("Curve", selected(routes, opened, domain="CURVE")), ("Mode", "Count"), ("Count", integer_math("ADD", intervals, 1))),
        socket="Curve",
        socket_type=bpy.types.NodeSocketGeometry,
    )
    start_sheet = surface_sample(surface, curve_start(paths, index), chart)
    paths = stored(paths, sheet_name, start_sheet, domain="CURVE")
    spline = Expr.of(bpy.types.GeometryNodeCurveOfPoint, socket_type=bpy.types.NodeSocketInt)
    head = curve_start(paths, spline)
    foot, foot_normal, attached = closest_path(surface, POSITION, chart, sheet, normal)
    tangent = Expr.of(bpy.types.GeometryNodeInputTangent, socket_type=bpy.types.NodeSocketVector)
    cross_slope = vector("NORMALIZE", vector("CROSS_PRODUCT", foot_normal, tangent))
    noise = Expr(kind=bpy.types.ShaderNodeTexNoise, inputs=(("Vector", foot), ("Scale", 1.0 / reach), ("Detail", 1.0)), socket="Fac")
    lateral = vector("DOT_PRODUCT", down, cross_slope)
    drift = math("MULTIPLY", migration, 1.0) * unit(vector("DISTANCE", POSITION, head) / reach) * (lateral + (2.0 * noise - 1.0) * breakup * (1.0 - abs(lateral)))
    displaced = foot + vector("SCALE", cross_slope, drift)
    shifted, shifted_normal, supported = closest_path(surface, displaced, chart, sheet, normal)
    can_shift = boolean_math("AND", boolean_math("AND", supported, shifted.at("Distance") < reach), adjacent(surface, foot, foot_normal, shifted, shifted_normal, clearance))
    center = switched(can_shift, foot, shifted)
    center_normal = switched(can_shift, foot_normal, shifted_normal)
    on_sheet = boolean_math("AND", attached, foot.at("Distance") < reach)
    prior = Expr.of(bpy.types.GeometryNodeOffsetPointInCurve, index, -1, socket="Point Index", socket_type=bpy.types.NodeSocketInt)
    has_predecessor = prior.at("Is Valid Offset", bpy.types.NodeSocketBool)
    predecessor = switched(has_predecessor, index, prior)

    def previous(value: Expr) -> Expr:
        return at_index(value, "POINT", predecessor)

    segment = foot - previous(foot)
    length = vector("LENGTH", segment)
    slope = vector("DOT_PRODUCT", down, vector("NORMALIZE", segment))
    midpoint = nearest(surface, foot - segment * 0.5, element="FACES", group=chart, sample_group=sheet)
    fall = vector("DOT_PRODUCT", down, foot - nearest(surface, head, element="FACES", group=chart, sample_group=sheet))
    bridged = midpoint.at("Distance") < math("MAXIMUM", clearance, 0.5 * length)
    same_side = vector("DOT_PRODUCT", previous(foot_normal), foot_normal) > 0.0
    connected = boolean_math("AND", fall > -clearance, boolean_math("AND", bridged, same_side))
    step_supported = boolean_math("OR", boolean_math("NOT", has_predecessor), connected)
    valid_step = boolean_math("AND", on_sheet, step_supported)
    failures = accumulate(switched(valid_step, 1, 0), spline).at("Leading", bpy.types.NodeSocketInt)
    driving = boolean_math("AND", failures < 1.0, strength > 0.0)
    residence = (2.0 - unit(slope)) / math("SQRT", strength)
    loss = switched(has_predecessor, 0.0, absorption * length * residence)
    travel = accumulate(loss, spline).at("Trailing")
    state_name = ".runoff_travel"
    state = column(state_name, bpy.types.NodeSocketVector)
    paths = placed_points(write_fields(paths, ((state_name, xyz(travel, loss, switched(driving, 0.0, 1.0))), (normal_name, center_normal))), center)

    first_point = Expr.of(bpy.types.GeometryNodePointsOfCurve, index, socket="Point Index", socket_type=bpy.types.NodeSocketInt)
    head_index = indexed(paths, first_point, index, domain="CURVE")
    point_count = indexed(paths, first_point.at("Total", bpy.types.NodeSocketInt), index, domain="CURVE")
    head_alive = indexed(paths, state, head_index)["Z"]
    second_alive = indexed(paths, state, integer_math("ADD", head_index, 1))["Z"]
    carries = boolean_math("AND", compare("GREATER_THAN", point_count, 1), head_alive * second_alive > 0.0)

    heads = Expr.of(bpy.types.GeometryNodePoints, element_count(paths, "CURVE", "Spline Count"), indexed(paths, POSITION, head_index), socket_type=bpy.types.NodeSocketGeometry)
    head_rows = write_fields(
        heads,
        (
            (site_name, index),
            (sheet_name, indexed(paths, sheet, head_index)),
            (normal_name, indexed(paths, facing, head_index)),
            (state_name, xyz(switched(carries, 0.0, 1.0), indexed(paths, radius, head_index), 0.0)),
        ),
    )

    def draw(samples: Expr, sample_sheet: Expr, anchor: Expr, land_normal: Expr, ink: Expr) -> Expr:
        expanded = Expr(kind=bpy.types.GeometryNodeSetPointRadius, inputs=(("Points", samples), ("Radius", flow["Z"] + 2.0 * pitch)), socket="Points", socket_type=bpy.types.NodeSocketGeometry)
        bounds = Expr(kind=bpy.types.GeometryNodeBoundBox, inputs=(("Geometry", expanded), ("Use Radius", True)), socket_type=bpy.types.NodeSocketGeometry)
        outside = vector("MAXIMUM", bounds.at("Min", bpy.types.NodeSocketVector) - POSITION, POSITION - bounds.at("Max", bpy.types.NodeSocketVector))
        eligible = boolean_math("AND", compare("EQUAL", sheet, sample_sheet), vector("LENGTH", vector("MAXIMUM", outside, 0.0)) < clearance)
        candidates = selected(receivers, eligible)
        offset = POSITION - anchor
        across = vector("LENGTH", offset - vector("PROJECT", offset, land_normal))
        alignment = unit(vector("DOT_PRODUCT", facing, land_normal))
        depth = abs(vector("DOT_PRODUCT", offset, land_normal))
        depth_limit = pitch + ink["Z"] * (1.0 - alignment)
        affinity = unit(1.0 - depth / depth_limit) * alignment
        visible = adjacent(surface, POSITION, facing, anchor, land_normal, clearance)
        opacity = switched(visible, 0.0, affinity)
        film = compact(across / ink["Z"]) * ink["X"] * opacity
        absorbed = compact(across / (ink["Z"] + pitch * 2.0)) * ink["Y"] * opacity
        return stored(selected(candidates, film + absorbed > 0.0), flow_name, xyz(film, absorbed, 0.0))

    geometry_type = bpy.types.NodeSocketGeometry
    contributions = SocketItem.of("Contributions", geometry_type)
    intake_rows = SocketItem.of("Intakes", geometry_type)
    fields = tuple((SocketItem.of(name, term.socket_type), term) for name, term in (("Location", POSITION), ("Normal", facing), ("Sheet", sheet), ("Flux", flow)))

    def land(_: Expr, impact: Expr | None, values: Mapping[str, Expr]) -> tuple[Mapping[str, Term], Mapping[str, Term]]:
        location, land_normal, sample_sheet, ink = (values[name] for name in ("Location", "Normal", "Sheet", "Flux"))
        distance = vector("DISTANCE", POSITION, location)
        alignment = unit(vector("DOT_PRODUCT", facing, land_normal))
        candidate = boolean_math(
            "AND", boolean_math("AND", compare("EQUAL", sheet, sample_sheet), state["X"] > 0.0), boolean_math("AND", distance < intake, corridor(location, POSITION, sample_sheet))
        )
        accepted = selected(head_rows, candidate)
        catchment = compact(distance / math("MULTIPLY", intake, 1.0)) * alignment * math("MAXIMUM", state["Y"], 0.0)
        caught = Expr(kind=bpy.types.GeometryNodeAttributeStatistic, inputs=(("Geometry", accepted), ("Attribute", catchment)), members={"data_type": "FLOAT", "domain": "POINT"}, socket="Sum")
        allotted = ink["X"] * catchment / caught
        received = stored(accepted, flow_name, xyz(allotted, 0.0, 0.0))
        residual = xyz(switched(caught > 0.0, ink["X"], 0.0), ink["Y"], ink["Z"])
        return {}, {contributions.name: draw(impact or contacts, sample_sheet, location, land_normal, residual), intake_rows.name: received}

    impacts = foreach_zone(contacts, fields, (), (contributions, intake_rows), land).generated
    supply_name = ".runoff_supply"
    guide_rows, delivered = summed_at_points(head_rows, impacts[intake_rows.name], vertex, flow)
    paths = stored(paths, supply_name, indexed(guide_rows, delivered, index)["X"], domain="CURVE")
    entry = column(supply_name)
    entering = entry * math("EXPONENT", -state["X"])
    transmission = math("EXPONENT", -state["Y"])
    moving = entering * transmission
    absorbed = entering * (1.0 - transmission)
    step_length = vector("DISTANCE", POSITION, previous(POSITION))
    mottling = Expr(kind=bpy.types.ShaderNodeTexNoise, inputs=(("Vector", POSITION), ("Scale", 0.5 / pitch), ("Detail", 2.0)), socket="Fac")
    spread = math("MULTIPLY", width, 1.0) * math("MAXIMUM", radius, 0.0) * (0.65 + 0.35 * math("SQRT", unit(entering))) * mixed(breakup, 1.0, 0.65 + 0.35 * mottling)
    film_samples = xyz(moving * state["Z"], absorbed * state["Z"] * pitch / math("MAXIMUM", step_length, clearance), spread)
    wet = stored(paths, flow_name, film_samples)

    def trail(_: Expr, curve: Expr | None, values: Mapping[str, Expr]) -> tuple[Mapping[str, Term], Mapping[str, Term]]:
        wire = Expr.of(bpy.types.GeometryNodeCurveToMesh, curve or wet, socket_type=geometry_type)
        live = selected(wire, boolean_math("AND", flow["X"] > 0.0, flow["Z"] > 0.0))
        anchor, orientation, ink = segment_samples(live, POSITION, facing, flow)
        return {}, {contributions.name: draw(samples_at_vertices(live), values["Sheet"], anchor, vector("NORMALIZE", orientation), ink)}

    trails = foreach_zone(wet, ((SocketItem.of("Sheet", bpy.types.NodeSocketInt), sheet),), (), (contributions,), trail, domain="CURVE", selection=entry > 0.0).generated[contributions.name]
    sums, coverage = summed_at_points(receivers, together(impacts[contributions.name], trails), vertex, flow)
    dose = indexed(sums, coverage, index)
    live = stored(geometry, attribute, mixed(unit(math("MULTIPLY", amount, dose["X"])), column(attribute), 1.0))
    retained = stored(live, retained_attribute, mixed(unit(math("MULTIPLY", amount, dose["Y"])), column(retained_attribute), 1.0))
    distinct_retained = boolean_math("AND", compare("NOT_EQUAL", retained_attribute, ""), compare("NOT_EQUAL", retained_attribute, attribute))
    return switched(compare("GREATER_THAN", width, 0.0), geometry, switched(distinct_retained, live, retained))


# --- [EXPORTS] -------------------------------------------------------------------------------

__all__ = ["deposition", "runoff"]
