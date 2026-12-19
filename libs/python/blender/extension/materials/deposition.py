"""Directional exposure, first-contact liquid delivery and attached paint."""

from collections.abc import Mapping
from math import pi
from typing import Annotated, Literal, TYPE_CHECKING

import bpy
from msgspec import Meta

from rasm.blender.materials.transport import edge_faces, face_delivery, face_of, face_sum, on_corner, packet, packet_cloud, points, positive, published, sampled_index, selected, together
from rasm.blender.materials.weathering import metric_noise
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.matrices import composed, inverted, transform, transformed
from rasm.blender.nodes.sampling import at_index, column, POSITION, stored, STORED_ATTRIBUTES
from rasm.blender.nodes.terms import boolean_math, capture, compare, Expr, float_to_int, foreach_zone, math, mixed, repeat_zone, Scalar, switched, Term, vector, xyz
from rasm.blender.nodes.zones import SocketItem

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


def object_info(object_: Term, *, instance: bool = False) -> Expr:
    return Expr.of(bpy.types.GeometryNodeObjectInfo, object_, instance, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def receiver_transform() -> Expr:
    receiver = Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)
    return object_info(receiver).at("Transform", bpy.types.NodeSocketMatrix)


def placed(geometry: Term, frame: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", frame)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def located(object_: Term, frame: Expr) -> Expr:
    info = object_info(object_)
    realized = Expr.of(bpy.types.GeometryNodeRealizeInstances, info, socket_type=bpy.types.NodeSocketGeometry)
    return placed(realized, composed(frame, info.at("Transform", bpy.types.NodeSocketMatrix)))


def raycast(geometry: Term, origin: Expr, offset: Expr, value: Expr) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeRaycast,
        inputs=(
            ("Target Geometry", geometry),
            ("Attribute", value),
            ("Source Position", origin),
            ("Ray Direction", offset),
            ("Ray Length", vector("LENGTH", offset)),
            ("Interpolation", "Nearest" if value.socket_type is bpy.types.NodeSocketInt else "Interpolated"),
        ),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0]},
        socket="Is Hit",
        socket_type=bpy.types.NodeSocketBool,
    )


def closest(surface: Expr, position: Expr, *, chart: Term = 0, region: Term = 0, element: Literal["FACES", "POINTS"] = "FACES") -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeProximity,
        inputs=(("Target", surface), ("Source Position", position), ("Group ID", chart), ("Sample Group ID", region)),
        members={"target_element": element},
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )


def sampled(surface: Expr, position: Expr, field: Expr) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeSampleNearestSurface,
        inputs=(("Mesh", surface), ("Value", field), ("Sample Position", position)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0]},
        socket_type=field.socket_type,
    )


def total(geometry: Expr, field: Expr, output: str = "Sum", *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr(kind=bpy.types.GeometryNodeAttributeStatistic, inputs=(("Geometry", geometry), ("Attribute", field)), members={"data_type": "FLOAT", "domain": domain}, socket=output)


def unit(value: Term) -> Expr:
    return math("MULTIPLY", value, 1.0, clamp=True)


def optional_field(name: Term, default: Term) -> Expr:
    field = column(name)
    return switched(field.at("Exists", bpy.types.NodeSocketBool), default, field)


def layered(geometry: Expr, attribute: Term, coverage: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return stored(geometry, attribute, mixed(unit(coverage), column(attribute), 1.0), domain=domain)


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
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
    incidence: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Accumulate directional exposure with source masking, occlusion and optional receiving incidence."""
    receiver = receiver_transform()
    frame = transform(translation=-transformed((0.0, 0.0, 0.0), receiver))
    offset = vector("SCALE", reach, -1.0)
    position = transformed(POSITION, composed(frame, receiver))
    hit = raycast(located(source, frame), position, offset, optional_field(source_mask, 1.0))
    shield = raycast(located(blocker, frame), position, offset, Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt))
    visible = boolean_math("AND", hit, boolean_math("OR", boolean_math("NOT", shield), shield.at("Hit Distance") > hit.at("Hit Distance") - 1e-6))
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    normal_frame = Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverted(receiver), socket_type=bpy.types.NodeSocketMatrix)
    facing = unit(vector("DOT_PRODUCT", vector("NORMALIZE", transformed(normal, normal_frame, kind=bpy.types.FunctionNodeTransformDirection)), vector("NORMALIZE", offset)))
    received = unit(amount) * unit(hit.at("Attribute")) * (1.0 - unit(falloff) * hit.at("Hit Distance") / vector("LENGTH", offset))
    return layered(geometry, attribute, switched(visible, 0.0, received * mixed(incidence, 1.0, facing)))


@grouped(
    kind=bpy.types.GeometryNodeTree,
    members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.runoff"},
    panels={
        "Release": ("release", "flight_time", "source_mask", "feeder", "feeder_release", "feeder_mask", "blocker"),
        "Film": ("guides", "intake", "width", "support", "migration", "breakup", "uptake", "uptake_mask", "amount", "receiver_chart", "edge_conductivity", "retained_attribute"),
        "Transport": (
            "discharge",
            "concentration",
            "feeder_discharge",
            "feeder_solute",
            "feeder_velocity",
            "feeder_events",
            "events_attribute",
            "supply_attribute",
            "concentration_attribute",
            "meters_per_unit",
            "resolution",
        ),
    },
)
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
    edge_conductivity: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0,
    retained_attribute: Annotated[Term, bpy.types.NodeSocketString] = "",
    feeder_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    uptake_mask: Annotated[Term, bpy.types.NodeSocketString] = "",
    flight_time: Annotated[Scalar, bpy.types.NodeSocketFloatTime] = 0.0,
    meters_per_unit: Annotated[Scalar, bpy.types.NodeSocketFloat] = 1.0,
    resolution: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.015,
    discharge: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.0,
    concentration: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.0,
    feeder_discharge: Annotated[Term, bpy.types.NodeSocketString] = "",
    feeder_solute: Annotated[Term, bpy.types.NodeSocketString] = "",
    supply_attribute: Annotated[Term, bpy.types.NodeSocketString] = "",
    concentration_attribute: Annotated[Term, bpy.types.NodeSocketString] = "",
    feeder_velocity: Annotated[Term, bpy.types.NodeSocketString] = "",
    feeder_events: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Transport prefix of dated packets to relay from the feeder.")] = "",
    events_attribute: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Prefix for delivered loads and dated first-contact packets.")] = "",
) -> Expr:
    """Paint runoff on adjacent faces and publish separately conserved first-contact loads.

    Manual aperture area, loose edge length and isolated ports split source
    discharge in cubic meters per second. A named feeder discharge instead
    reads edge rates. A feeder event prefix relays each outlet interval with its
    original water volume, solute mass and launch. Positive flight time uses
    that launch in world meters per second and world gravity in meters per
    second squared. The release vector specifies the bounded cast when flight
    time is zero. Width, intake, support and migration use world units.

    Each impact divides its visual load among reachable spline heads by
    distance and inlet radius. Unguided liquid spreads through shared faces.
    Live and retained film are point samples. The supply attribute is a
    face rate in meters per second and concentration is in kilograms per
    cubic meter. With dated input, the event prefix publishes accumulated
    received_water in meters and received_solute in kilograms per square
    meter. Dated packets store receiver face index, with -1 for a blocker
    and -2 for flight leaving the modeled reach.

    Returns:
        The receiver with live and retained film, delivery rates and requested event records.
    """
    geometry_socket, integer, boolean, direction = bpy.types.NodeSocketGeometry, bpy.types.NodeSocketInt, bpy.types.NodeSocketBool, bpy.types.NodeSocketVector
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=integer)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    receiver = receiver_transform()
    scale = positive(meters_per_unit)
    origin = transformed((0.0, 0.0, 0.0), receiver)
    frame = composed(transform(scale=scale), transform(translation=-origin))
    metric_frame = composed(frame, receiver)
    surface, sites = capture(placed(geometry, metric_frame), "FACE", {"Face": index})
    obstacles = located(blocker, frame)
    extent = vector("SCALE", release, scale)
    radius = positive(math("MULTIPLY", width, scale))
    pitch = math("MAXIMUM", resolution, 1e-5)
    support_distance = switched(compare("GREATER_THAN", support, 0.0), radius * 0.5, math("MULTIPLY", support, scale))
    intake_distance = positive(math("MULTIPLY", intake, scale))
    down = vector("NORMALIZE", gravity)

    upstream = located(feeder, frame)
    mask_name = switched(compare("EQUAL", source_mask, ""), source_mask, attribute)
    coverage = column(switched(compare("EQUAL", feeder_mask, ""), feeder_mask, mask_name))
    marked = compare("NOT_EQUAL", feeder_release, "")
    marked_ports = points(upstream, selection=boolean_math("AND", column(feeder_release, boolean), coverage > 0.0))
    wet_faces = selected(upstream, coverage > 0.0, domain="FACE")
    port = closest(marked_ports, POSITION, element="POINTS")
    wet = closest(wet_faces, POSITION)
    anchor = switched(marked, wet, port)
    nearby = switched(marked, wet.at("Is Valid", boolean), port.at("Is Valid", boolean))
    nearest = Expr.of(bpy.types.GeometryNodeSampleNearest, marked_ports, POSITION, members={"domain": "POINT"}, socket_type=integer)
    wetness = switched(marked, sampled(wet_faces, wet, coverage), sampled_index(marked_ports, coverage, nearest))
    toward = anchor - POSITION
    clearance = pitch * 0.02
    approach = vector("SCALE", vector("NORMALIZE", toward), positive(vector("LENGTH", toward) - clearance))
    intercepted = raycast(together(upstream, obstacles), POSITION, approach, index)
    connection = boolean_math("AND", nearby, boolean_math("NOT", intercepted))
    feeder_present = Expr.of(bpy.types.GeometryNodeAttributeDomainSize, object_info(feeder, instance=True), members={"component": "INSTANCES"}, socket="Instance Count", socket_type=integer)
    feed = switched(feeder_present > 0.0, 1.0, unit(wetness) * (vector("LENGTH", toward) < intake_distance) * connection)

    donor = located(source, frame)
    neighbors = Expr.of(bpy.types.GeometryNodeInputMeshVertexNeighbors, socket="Vertex Count", socket_type=integer)
    edge_users = Expr.of(bpy.types.GeometryNodeInputMeshEdgeNeighbors, socket="Face Count", socket_type=integer)
    endpoints = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=direction)
    length = vector("DISTANCE", endpoints, endpoints.at("Position 2", direction))
    mask = unit(optional_field(source_mask, 1.0))
    sample_area = pitch**2.0
    large = area > 4.0 * sample_area
    scattered = Expr(kind=bpy.types.GeometryNodeDistributePointsOnFaces, inputs=(("Mesh", donor), ("Selection", large), ("Density", 1.0 / sample_area)), socket="Points", socket_type=geometry_socket)
    apertures = (("FACES", "FACE", area, boolean_math("NOT", large)), ("EDGES", "EDGE", length * pitch, edge_users < 1), ("VERTICES", "POINT", sample_area, neighbors < 1))
    aperture = ".runoff_aperture"
    samples = together(
        stored(scattered, aperture, xyz(mask * sample_area, sample_area)),
        *(points(stored(donor, aperture, xyz(mask * measure, measure), domain=domain), selection=active, mode=mode) for mode, domain, measure, active in apertures),
    )
    weights = column(aperture, direction)
    dose = weights["X"] * feed
    flow = positive(discharge) * dose / total(samples, weights["X"])
    manual, manual_values = capture(samples, "POINT", {"Mass": xyz(flow, flow * positive(concentration), dose / total(samples, weights["Y"]))})
    relay, relay_values = capture(upstream, "EDGE", {"Mass": xyz(positive(column(feeder_discharge)), positive(column(feeder_solute))), "Launch": column(feeder_velocity, direction)})
    outlets = points(relay, selection=relay_values["Mass"]["X"] > 0.0, mode="EDGES")

    timed = compare("NOT_EQUAL", feeder_events, "")
    relayed = compare("NOT_EQUAL", feeder_discharge, "")
    parcels = packet_cloud(upstream, feeder_events, compare("EQUAL", packet(feeder_events, "face", integer), -3))
    emitters = switched(timed, switched(relayed, selected(manual, manual_values["Mass"]["Z"] > 0.0), outlets), parcels)
    carried = switched(timed, switched(relayed, manual_values["Mass"], relay_values["Mass"]), packet(feeder_events, "mass"))
    dated = switched(timed, xyz(), packet(feeder_events, "interval"))
    launch = switched(timed, relay_values["Launch"], packet(feeder_events, "launch"))
    emitters, payload = capture(emitters, "POINT", {"Mass": carried, "Interval": dated, "Launch": launch})
    empty = selected(emitters, selection=False)

    duration = positive(flight_time)
    bend = vector("SCALE", gravity, 0.5 * duration * duration)
    divisions = float_to_int(math("MAXIMUM", 1.0, math("SQRT", vector("LENGTH", bend) / (4.0 * clearance))), rounding_mode="CEILING")
    ballistic = boolean_math("OR", timed, boolean_math("AND", relayed, compare("NOT_EQUAL", feeder_velocity, "")))
    displacement = switched(boolean_math("AND", ballistic, duration > 0.0), extent - bend, vector("SCALE", payload["Launch"], duration))

    def moved(rows: Expr, position: Expr) -> Expr:
        return Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", rows), ("Position", position)), socket="Geometry", socket_type=geometry_socket)

    def cast(step: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        a, b = step / divisions, (step + 1.0) / divisions
        start = POSITION + vector("SCALE", displacement + vector("SCALE", bend, a), a)
        offset = vector("SCALE", displacement + vector("SCALE", bend, a + b), b - a)
        hit, shield = (raycast(target, start, offset, sites["Face"]) for target in (surface, obstacles))
        blocked = boolean_math("AND", shield, boolean_math("OR", boolean_math("NOT", hit), compare("LESS_EQUAL", shield.at("Hit Distance"), hit.at("Hit Distance"))))
        lands = boolean_math("AND", hit, boolean_math("NOT", blocked))
        stops = boolean_math("OR", hit, shield)
        flight_end = compare("GREATER_EQUAL", step + 1.0, divisions)
        terminal = boolean_math("OR", stops, flight_end)
        face = switched(lands, switched(blocked, -2, -1), hit.at("Attribute", integer))
        distance = switched(blocked, hit.at("Hit Distance"), shield.at("Hit Distance"))
        arrival = payload["Interval"]["X"] + duration * (a + (b - a) * switched(stops, 1.0, distance / vector("LENGTH", offset)))
        end = switched(stops, start + offset, switched(blocked, hit.at("Hit Position", direction), shield.at("Hit Position", direction)))
        records = published(selected(held["Air"], terminal), events_attribute, {"face": face, "mass": payload["Mass"], "interval": xyz(arrival, payload["Interval"]["Y"])}, domain="POINT")
        return {"Air": selected(held["Air"], boolean_math("NOT", terminal)), "Records": together(held["Records"], moved(records, end))}

    impacts = repeat_zone(divisions, (("Air", geometry_socket, emitters), ("Records", geometry_socket, empty)), cast)["Records"]
    destination = packet(events_attribute, "face", integer)
    delivered = face_delivery(surface, impacts, destination, packet(events_attribute, "mass"))

    explicit = column(receiver_chart, integer)
    island = Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=integer)
    chart = switched(explicit.at("Exists", boolean), island, explicit)
    _, _, left, right, shared, _ = edge_faces(chart)
    left_center, right_center = (at_index(POSITION, "FACE", face) for face in (left, right))
    middle = (endpoints + endpoints.at("Position 2", direction)) * 0.5
    distance = vector("DISTANCE", left_center, middle) + vector("DISTANCE", middle, right_center)
    axis = (right_center - left_center) / distance

    routes = selected(located(guides, frame), boolean_math("NOT", Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=boolean)), domain="CURVE")
    head = Expr(
        kind=bpy.types.GeometryNodeSampleCurve, inputs=(("Curves", routes), ("Curve Index", index), ("Value", Expr.of(bpy.types.GeometryNodeInputRadius))), socket="Position", socket_type=direction
    )
    foot = closest(surface, head)
    bodies = selected(impacts, compare("GREATER_EQUAL", destination, 0))
    mass = packet(events_attribute, "mass")
    load = switched(boolean_math("OR", timed, relayed), mass["Z"], mass["X"] / total(emitters, payload["Mass"]["X"]))
    sheet = sampled_index(surface, chart, destination, domain="FACE")
    entrance = sampled(surface, foot, chart)
    opening = positive(head.at("Value")) * (foot.at("Distance") < support_distance)

    def ports(**fields: Expr) -> tuple[tuple[SocketItem, Expr], ...]:
        return tuple((SocketItem.of(name, field.socket_type), field) for name, field in fields.items())

    def share(spot: Expr, owner: Expr, start: Expr, group: Expr, aperture: Expr) -> Expr:
        distance = vector("DISTANCE", start, spot)
        return compare("EQUAL", owner, group) * aperture * unit(1.0 - distance / intake_distance) * (distance < intake_distance)

    def divide(_: Expr, _element: Expr | None, entry: Mapping[str, Expr]) -> tuple[Mapping[str, Term], Mapping[str, Term]]:
        weight = share(entry["Impact"], entry["Owner"], foot, entrance, opening)
        return {"Capacity": total(routes, weight, domain="CURVE")}, {}

    split = foreach_zone(bodies, ports(Impact=POSITION, Owner=sheet), (SocketItem.of("Capacity", bpy.types.NodeSocketFloat),), (), divide)
    capacity = split.main["Capacity"]

    def supplied_guide(_: Expr, _element: Expr | None, entry: Mapping[str, Expr]) -> tuple[Mapping[str, Term], Mapping[str, Term]]:
        weight = share(POSITION, sheet, entry["Intake"], entry["Chart"], entry["Opening"])
        return {"Share": total(split.geometry, load * weight / capacity)}, {}

    flow_paths = foreach_zone(routes, ports(Intake=foot, Chart=entrance, Opening=opening), (SocketItem.of("Share", bpy.types.NodeSocketFloat),), (), supplied_guide, domain="CURVE")
    arrivals = face_delivery(surface, split.geometry, destination, load * compare("EQUAL", capacity, 0.0))
    guide_curves = selected(flow_paths.geometry, flow_paths.main["Share"] > 0.0, domain="CURVE")
    arc = Expr.of(bpy.types.GeometryNodeSplineParameter, socket="Length")
    guide_curves, tracks = capture(guide_curves, "POINT", {"Arc": arc, "Load": flow_paths.main["Share"]})
    guide_points = Expr(kind=bpy.types.GeometryNodeCurveToPoints, members={"mode": "LENGTH"}, inputs=(("Curve", guide_curves), ("Length", pitch)), socket="Points", socket_type=geometry_socket)
    feet = closest(surface, POSITION)
    guide_points, path = capture(
        guide_points, "POINT", {"Position": feet, "Chart": sampled(surface, feet, chart), "Radius": Expr.of(bpy.types.GeometryNodeInputRadius)}, selection=feet.at("Distance") < support_distance
    )
    projected = moved(selected(guide_points, path["Radius"] > 0.0), path["Position"])
    near = closest(projected, POSITION, chart=path["Chart"], region=chart, element="POINTS")
    nearest = Expr.of(bpy.types.GeometryNodeSampleNearest, projected, near, members={"domain": "POINT"}, socket_type=integer)
    travel, rate, width_factor = (sampled_index(projected, field, nearest) for field in (tracks["Arc"], tracks["Load"], path["Radius"]))
    loss = positive(uptake) * unit(optional_field(uptake_mask, 1.0))
    survival = math("EXPONENT", -loss * travel)
    stroke = rate * near.at("Is Valid", boolean) * unit(1.0 - (near.at("Distance") / (radius * width_factor)) ** 2.0) ** 2.0
    variation = (2.0 * metric_noise(middle, 2.0 * radius) - 1.0) * unit(breakup)
    slope = vector("DOT_PRODUCT", down, axis) + variation * positive(migration) * scale / (distance + radius)
    brush = radius * (1.0 + 0.5 * variation)
    lateral = brush / (brush + distance)
    spread = shared * positive(edge_conductivity) * unit(pitch / distance)
    areas = tuple(at_index(area, "FACE", face) for face in (left, right))
    contact_area = math("MINIMUM", *areas)
    bias = xyz(*(spread * contact_area * (positive(grade) + lateral) / donor_area for grade, donor_area in zip((slope, -slope), areas, strict=True)))
    paint_mesh, hydraulic = capture(surface, "EDGE", {"Bias": bias, "Left": left, "Right": right})
    left, right = hydraulic["Left"], hydraulic["Right"]
    forward = compare("EQUAL", face_of(index), on_corner(left))
    bias = hydraulic["Bias"]
    outgoing = face_sum(switched(forward, on_corner(bias)["Y"], on_corner(bias)["X"]))
    absorption = 1.0 - math("EXPONENT", -loss * pitch)
    paint_mesh, start = capture(paint_mesh, "FACE", {"Paint": xyz(arrivals, arrivals, 0.0), "Budget": math("MAXIMUM", 1.0, outgoing)})

    def paint(_: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        water = held["Paint"]["X"]
        a, b = (at_index(water / start["Budget"], "FACE", face) for face in (left, right))
        transfer = bias["X"] * a - bias["Y"] * b
        coating = positive(water - face_sum(switched(forward, -on_corner(transfer), on_corner(transfer))))
        retained = coating * absorption
        motion = coating - retained
        mesh, paint_values = capture(held["Mesh"], "FACE", {"Paint": xyz(motion, math("MAXIMUM", held["Paint"]["Y"], motion), held["Paint"]["Z"] + retained)})
        return {"Mesh": mesh, **paint_values}

    path_length = total(guide_curves, Expr.of(bpy.types.GeometryNodeSplineLength, socket="Length"), "Max", domain="CURVE")
    steps = float_to_int(math("MAXIMUM", vector("LENGTH", extent), path_length) / pitch, rounding_mode="CEILING")
    paint_state = repeat_zone(steps, (("Mesh", geometry_socket, paint_mesh), ("Paint", direction, start["Paint"])), paint)
    painted, film = capture(paint_state["Mesh"], "FACE", {"Film": paint_state["Paint"] * (pi * radius**2.0 / area)})
    guide = xyz(0.0, stroke * survival, stroke * (1.0 - survival))
    coverage = sampled_index(painted, film["Film"], index) + sampled_index(surface, guide, index)
    live = layered(geometry, attribute, amount * coverage["Y"])
    soaked = layered(live, retained_attribute, amount * coverage["Z"])
    distinct = boolean_math("AND", compare("NOT_EQUAL", retained_attribute, ""), compare("NOT_EQUAL", retained_attribute, attribute))
    output = switched(boolean_math("AND", radius > 0.0, compare("NOT_EQUAL", attribute, "")), geometry, switched(distinct, live, soaked))
    supply = switched(timed, delivered["X"], 0.0) / area
    supplied = stored(output, supply_attribute, supply, domain="FACE")
    solute = stored(supplied, concentration_attribute, delivered["Y"] / delivered["X"], domain="FACE")
    output = switched(compare("NOT_EQUAL", supply_attribute, ""), output, switched(compare("NOT_EQUAL", concentration_attribute, ""), supplied, solute))
    imported = published(output, events_attribute, {"received_water": delivered["X"] / area, "received_solute": delivered["Y"] / area}, domain="FACE")
    events = placed(impacts, inverted(metric_frame))
    export_events = boolean_math("AND", timed, compare("NOT_EQUAL", events_attribute, ""))
    return switched(scale > 0.0, geometry, switched(export_events, output, together(imported, events)))


__all__ = ["deposition", "runoff"]
