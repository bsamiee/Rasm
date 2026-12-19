"""Directional deposition, surface runoff and liquid inlets."""

from collections.abc import Mapping
from functools import reduce
from typing import Annotated, Literal, TYPE_CHECKING

import bpy

from ..nodes.groups import grouped
from ..nodes.matrices import composed, inverted, transform, transformed
from ..nodes.sampling import at_index, column, POSITION, stored, STORED_ATTRIBUTES
from ..nodes.terms import boolean_math, capture, compare, Expr, float_to_int, foreach_zone, integer_math, math, mixed, repeat_zone, Scalar, switched, Term, vector, xyz
from ..nodes.zones import SocketItem
from .weathering import metric_noise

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


def index_field(geometry: Expr, field: Expr, index: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, index, members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": domain}, socket_type=field.socket_type)


def closest(surface: Expr, position: Expr, *, chart: Term = 0, sheet: Term = 0, element: Literal["FACES", "EDGES"] = "FACES") -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeProximity,
        inputs=(("Target", surface), ("Source Position", position), ("Group ID", chart), ("Sample Group ID", sheet)),
        members={"target_element": element},
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )


def sampled(surface: Expr, position: Expr, field: Expr, *, chart: Term = 0, sheet: Term = 0) -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeSampleNearestSurface,
        inputs=(("Mesh", surface), ("Value", field), ("Sample Position", position), ("Group ID", chart), ("Sample Group ID", sheet)),
        members={"data_type": STORED_ATTRIBUTES[field.socket_type][0]},
        socket_type=field.socket_type,
    )


def selected(geometry: Expr, selection: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSeparateGeometry, geometry, selection, members={"domain": domain}, socket_type=bpy.types.NodeSocketGeometry)


def points(mesh: Expr, *, selection: Term = True, mode: Literal["VERTICES", "EDGES", "FACES"] = "VERTICES") -> Expr:
    return Expr(
        kind=bpy.types.GeometryNodeMeshToPoints,
        inputs=(("Mesh", mesh), ("Selection", selection), ("Position", POSITION), ("Radius", 0.0)),
        members={"mode": mode},
        socket="Points",
        socket_type=bpy.types.NodeSocketGeometry,
    )


def together(*geometries: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeJoinGeometry, inputs=tuple(("Geometry", geometry) for geometry in geometries), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def total(geometry: Expr, field: Expr, output: str = "Sum", *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr(kind=bpy.types.GeometryNodeAttributeStatistic, inputs=(("Geometry", geometry), ("Attribute", field)), members={"data_type": "FLOAT", "domain": domain}, socket=output)


def size(geometry: Expr, component: Literal["MESH", "CURVE", "INSTANCES"], socket: str) -> Expr:
    return Expr.of(bpy.types.GeometryNodeAttributeDomainSize, geometry, members={"component": component}, socket=socket, socket_type=bpy.types.NodeSocketInt)


def unit(value: Term) -> Expr:
    return math("MULTIPLY", value, 1.0, clamp=True)


def profile(distance_squared: Expr) -> Expr:
    return unit(1.0 - distance_squared) ** 2.0


def tangent(direction: Expr, facing: Expr) -> Expr:
    return direction - vector("PROJECT", direction, facing)


def all_of(first: Expr, *rest: Expr) -> Expr:
    return reduce(lambda a, b: boolean_math("AND", a, b), rest, first)


def optional_field(name: Term, default: Term) -> Expr:
    field = column(name)
    return switched(field.at("Exists", bpy.types.NodeSocketBool), default, field)


def layered(geometry: Expr, attribute: Term, coverage: Expr) -> Expr:
    return stored(geometry, attribute, mixed(unit(coverage), column(attribute), 1.0))


def exposed(surface: Expr, blocker: Expr, origin: Expr, offset: Expr, value: Expr, clearance: Term) -> tuple[Expr, Expr, Expr]:
    hit = raycast(surface, origin, offset, value)
    shield = raycast(blocker, origin, offset, value)
    visible = boolean_math("OR", boolean_math("NOT", shield), shield.at("Hit Distance") > hit.at("Hit Distance") - clearance)
    return hit, boolean_math("AND", hit, visible), shield


@grouped(kind=bpy.types.GeometryNodeTree)
def uncut(boundary: Annotated[Expr, bpy.types.NodeSocketGeometry], start: Annotated[Expr, bpy.types.NodeSocketVector], end: Annotated[Expr, bpy.types.NodeSocketVector], clearance: Scalar) -> Expr:
    """Reject a contact chord that crosses the nearest mesh boundary."""
    chord = end - start
    rim = closest(boundary, mixed(0.5, start, end), element="EDGES")
    along = vector("DOT_PRODUCT", rim - start, chord) / vector("DOT_PRODUCT", chord, chord)
    distance = vector("LENGTH", rim - start - vector("SCALE", chord, along))
    margin = clearance / vector("LENGTH", chord)
    crosses = all_of(along > margin, along < 1.0 - margin, distance < clearance, rim.at("Is Valid", bpy.types.NodeSocketBool))
    return boolean_math("NOT", crosses)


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
    hit, visible, _ = exposed(located(source, frame), located(blocker, frame), transformed(POSITION, composed(frame, receiver)), offset, optional_field(source_mask, 1.0), 1e-6)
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
        "Film": ("guides", "intake", "width", "support", "migration", "breakup", "uptake", "uptake_mask", "amount", "receiver_chart", "retained_attribute"),
        "Transport": ("discharge", "concentration", "feeder_discharge", "feeder_solute", "feeder_velocity", "supply_attribute", "concentration_attribute", "meters_per_unit", "resolution"),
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
) -> Expr:
    """Publish live and retained point masks and optional face inputs for film transport.

    Apertures split discharge by active area, loose edge length or port
    weight. Feeder masks modulate nearby ports. A named feeder discharge uses
    edge rates in m³/s and solute in kg/s. Positive flight time uses a named
    feeder velocity in world m/s and bends the trajectory under world gravity
    in m/s².

    Release is bounded displacement in scene units, as are brush width,
    intake, support and migration. Uptake is attenuation per meter multiplied
    by the uptake mask. Resolution is the nominal step length in meters.
    Brush coverage stays separate from face supply in m/s and solute
    concentration in kg/m³ delivered to each first-contact face.

    Returns:
        Receiver geometry carrying deposition and transport attributes.
    """
    geometry_socket = bpy.types.NodeSocketGeometry
    int_socket, bool_socket, vector_socket = bpy.types.NodeSocketInt, bpy.types.NodeSocketBool, bpy.types.NodeSocketVector
    keys = name_id, name_sheet, name_normal, name_dose, name_ink, name_guide, name_rate, name_axis = tuple(
        f".runoff_{part}" for part in ("id", "sheet", "normal", "dose", "ink", "guide", "rate", "axis")
    )
    identity, sheet, normal, dose, ink, guide, rate, axis = map(column, keys, (int_socket, int_socket, vector_socket, vector_socket, vector_socket, int_socket, vector_socket, vector_socket))
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=int_socket)
    true_normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=vector_socket)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    receiver = receiver_transform()
    scale = math("MAXIMUM", meters_per_unit, 0.0)
    origin = transformed((0.0, 0.0, 0.0), receiver)
    frame = composed(transform(scale=scale), transform(translation=-origin))
    surface, surface_fields = capture(placed(geometry, composed(frame, receiver)), "FACE", {"Face": index})
    face_id = surface_fields["Face"]
    obstacles = located(blocker, frame)
    extent = vector("SCALE", release, scale)
    radius = math("MAXIMUM", math("MULTIPLY", width, scale), 0.0)
    pitch = math("MAXIMUM", resolution, 1e-5)
    clearance = pitch * 0.02
    reach = switched(compare("GREATER_THAN", support, 0.0), radius * 0.5, math("MULTIPLY", support, scale))
    inlet = math("MAXIMUM", math("MULTIPLY", intake, scale), clearance)
    absorption = math("MAXIMUM", uptake, 0.0) * unit(optional_field(uptake_mask, 1.0))
    down = vector("NORMALIZE", gravity)
    explicit = column(receiver_chart, int_socket)
    island = Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=int_socket)
    chart = switched(explicit.at("Exists", bool_socket), island, explicit)
    corners = Expr.of(bpy.types.GeometryNodeCornersOfEdge, socket="Total", socket_type=int_socket)

    def edge_chart(order: int) -> Expr:
        corner = Expr(kind=bpy.types.GeometryNodeCornersOfEdge, inputs=(("Sort Index", order),), socket="Corner Index", socket_type=int_socket)
        face = Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner, socket="Face Index", socket_type=int_socket)
        return at_index(chart, "FACE", face)

    boundary = selected(surface, boolean_math("OR", compare("NOT_EQUAL", corners, 2), compare("NOT_EQUAL", edge_chart(0), edge_chart(1))), domain="EDGE")

    def fields(rows: Expr, *values: tuple[str, Expr], domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
        return reduce(lambda held, item: stored(held, *item, domain=domain), values, rows)

    def moved(rows: Expr, position: Expr, *values: tuple[str, Expr]) -> Expr:
        captured, held = capture(rows, "POINT", dict(values) | {"Position": position})
        recorded = fields(captured, *((name, held[name]) for name, _ in values))
        return Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", recorded), ("Position", held["Position"])), socket="Geometry", socket_type=geometry_socket)

    def project(position: Expr, group: Expr) -> tuple[Expr, Expr, Expr]:
        foot = closest(surface, position, chart=chart, sheet=group)
        facing = sampled(surface, position, true_normal, chart=chart, sheet=group)
        return foot, vector("NORMALIZE", facing), boolean_math("AND", foot.at("Is Valid", bool_socket), foot.at("Distance") < reach)

    upstream = located(feeder, frame)
    feeder_present = size(object_info(feeder, instance=True), "INSTANCES", "Instance Count") > 0.0
    inherited_mask = switched(compare("EQUAL", source_mask, ""), source_mask, attribute)
    feeder_coverage = column(switched(compare("EQUAL", feeder_mask, ""), feeder_mask, inherited_mask))
    release_sites = points(upstream, selection=all_of(column(feeder_release, bool_socket), feeder_coverage > 0.0))
    site_index = Expr.of(bpy.types.GeometryNodeSampleNearest, release_sites, POSITION, members={"domain": "POINT"}, socket_type=int_socket)
    site = index_field(release_sites, POSITION, site_index)
    wet_faces = selected(upstream, feeder_coverage > 0.0, domain="FACE")
    foot = closest(wet_faces, POSITION)
    occluders = together(upstream, obstacles)

    def pickup(anchor: Expr, coverage: Expr) -> Expr:
        aim = anchor - POSITION
        distance = vector("LENGTH", aim)
        chord = vector("SCALE", vector("NORMALIZE", aim), math("MAXIMUM", distance - clearance, 0.0))
        intercepted = raycast(occluders, POSITION, chord, index)
        visible = boolean_math("AND", distance < inlet, boolean_math("NOT", intercepted))
        return switched(visible, 0.0, unit(coverage))

    collar = pickup(foot, sampled(wet_faces, foot, feeder_coverage))
    marked = pickup(site, index_field(release_sites, feeder_coverage, site_index))
    feed = switched(feeder_present, 1.0, switched(compare("NOT_EQUAL", feeder_release, ""), collar, marked))
    donor = located(source, frame)
    edges = Expr.of(bpy.types.GeometryNodeInputMeshEdgeNeighbors, socket="Face Count", socket_type=int_socket)
    neighbors = Expr.of(bpy.types.GeometryNodeInputMeshVertexNeighbors, socket="Vertex Count", socket_type=int_socket)
    edge = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=vector_socket)
    length = vector("DISTANCE", edge, edge.at("Position 2", vector_socket))
    mask = unit(optional_field(source_mask, 1.0))

    def aperture(measure: Expr) -> Expr:
        return xyz(mask * measure, switched(mask > 0.0, 0.0, measure))

    sample_area = pitch**2.0
    wide_aperture = area > 4.0 * sample_area
    scattered = Expr(
        kind=bpy.types.GeometryNodeDistributePointsOnFaces, inputs=(("Mesh", donor), ("Selection", wide_aperture), ("Density", 1.0 / sample_area)), socket="Points", socket_type=geometry_socket
    )
    apertures = (("FACES", "FACE", area, boolean_math("NOT", wide_aperture)), ("EDGES", "EDGE", length * pitch, edges < 1), ("VERTICES", "POINT", sample_area, neighbors < 1))
    samples = together(
        stored(scattered, name_rate, aperture(sample_area)), *(points(stored(donor, name_rate, aperture(measure), domain=domain), selection=use, mode=mode) for mode, domain, measure, use in apertures)
    )
    share = rate["X"] / total(samples, rate["Y"]) * feed
    water = rate["X"] / total(samples, rate["X"]) * feed * math("MAXIMUM", discharge, 0.0)
    manual = stored(samples, name_dose, xyz(share, water, water * math("MAXIMUM", concentration, 0.0)))
    relay = points(
        fields(
            upstream,
            (name_rate, xyz(0.0, math("MAXIMUM", column(feeder_discharge), 0.0), math("MAXIMUM", column(feeder_solute), 0.0))),
            (name_axis, column(feeder_velocity, vector_socket)),
            domain="EDGE",
        ),
        selection=column(feeder_discharge) > 0.0,
        mode="EDGES",
    )
    relay = stored(relay, name_dose, xyz(rate["Y"] / total(relay, rate["Y"]), rate["Y"], rate["Z"]))
    emitters = selected(switched(compare("NOT_EQUAL", feeder_discharge, ""), manual, relay), dose["X"] > 0.0)

    travel = math("MAXIMUM", flight_time, 0.0)
    bend = vector("SCALE", gravity, 0.5 * travel * travel)
    divisions = float_to_int(math("MAXIMUM", 1.0, math("SQRT", vector("LENGTH", bend) / (4.0 * clearance))), rounding_mode="CEILING")
    velocity = all_of(compare("NOT_EQUAL", feeder_discharge, ""), compare("NOT_EQUAL", feeder_velocity, ""), travel > 0.0)
    displacement = switched(velocity, extent - bend, vector("SCALE", axis, travel))
    empty = selected(emitters, compare("LESS_THAN", index, 0))

    def flight(step: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        a, b = step / divisions, (step + 1.0) / divisions
        start = POSITION + vector("SCALE", displacement + vector("SCALE", bend, a), a)
        offset = vector("SCALE", displacement + vector("SCALE", bend, a + b), b - a)
        hit, visible, obstruction = exposed(surface, obstacles, start, offset, face_id, clearance)
        struck = hit.at("Attribute", int_socket)
        landed = moved(
            selected(held["Air"], visible),
            hit.at("Hit Position", vector_socket),
            (name_id, struck),
            (name_normal, hit.at("Hit Normal", vector_socket)),
            (name_sheet, index_field(surface, chart, struck, domain="FACE")),
            (name_axis, vector("NORMALIZE", offset)),
        )
        return {"Air": selected(held["Air"], boolean_math("NOT", boolean_math("OR", hit, obstruction))), "Land": together(held["Land"], landed)}

    impacts = repeat_zone(divisions, (("Air", geometry_socket, emitters), ("Land", geometry_socket, empty)), flight)["Land"]
    routes = located(guides, frame)
    cyclic = Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=bool_socket)
    routes = selected(routes, boolean_math("NOT", cyclic), domain="CURVE")
    curve_length = Expr.of(bpy.types.GeometryNodeSplineLength, socket="Length")
    curve_width = Expr.of(bpy.types.GeometryNodeInputRadius)

    def curve(index_: Expr, at: Term) -> Expr:
        return Expr(
            kind=bpy.types.GeometryNodeSampleCurve,
            inputs=(("Curves", routes), ("Length", at), ("Curve Index", index_), ("Value", curve_width)),
            members={"mode": "LENGTH"},
            socket="Position",
            socket_type=vector_socket,
        )

    start = curve(index, 0.0)
    start_foot = closest(surface, start)
    heads = Expr.of(bpy.types.GeometryNodePoints, size(routes, "CURVE", "Spline Count"), start_foot, socket_type=geometry_socket)
    heads = fields(
        heads,
        (name_guide, index),
        (name_sheet, sampled(surface, start_foot, chart)),
        (name_normal, sampled(surface, start_foot, true_normal)),
        (name_rate, xyz(switched(start_foot.at("Distance") < reach, 0.0, math("MAXIMUM", start.at("Value"), 0.0)))),
    )
    rows = SocketItem.of("Rows", geometry_socket)
    marks = SocketItem.of("Marks", geometry_socket)

    def inputs(*items: tuple[str, Expr]) -> tuple[tuple[SocketItem, Expr], ...]:
        return tuple((SocketItem.of(name, field.socket_type), field) for name, field in items)

    def intake_at(_: Expr, element: Expr | None, values: Mapping[str, Expr]) -> tuple[Mapping[str, Term], Mapping[str, Term]]:
        spot, facing, group, flux, incoming = (values[name] for name in ("Position", "Normal", "Sheet", "Dose", "Direction"))
        dist = vector("DISTANCE", POSITION, spot)
        alignment = unit(vector("DOT_PRODUCT", normal, facing))
        receiving = all_of(compare("EQUAL", sheet, group), dist < inlet, uncut(boundary, spot, POSITION, clearance))
        catch = profile(unit((dist / inlet - 0.8) / 0.2) ** 2.0) * alignment * rate["X"]
        candidates = selected(heads, receiving)
        captured = unit(total(candidates, catch, "Max"))
        diverted = stored(candidates, name_dose, xyz(flux["X"] * captured * catch / total(candidates, catch)))
        incidence = unit(-vector("DOT_PRODUCT", incoming, facing))
        brush = radius * (1.0 + 0.5 * incidence)
        soak = 1.0 - math("EXPONENT", -brush * sampled(surface, spot, absorption, chart=chart, sheet=group))
        residual = flux["X"] * (1.0 - captured) * (1.0 - soak)
        origin_rows = stored(selected(element or impacts, residual > 0.0), name_guide, integer_math("SUBTRACT", 0, 1))
        count = switched(compare("GREATER_THAN", breakup, 0.0), 1, 3)
        fan = Expr(kind=bpy.types.GeometryNodeDuplicateElements, inputs=(("Geometry", origin_rows), ("Amount", count)), members={"domain": "POINT"}, socket="Geometry", socket_type=geometry_socket)
        lateral = fan.at("Duplicate Index", int_socket) - 0.5 * (count - 1.0)
        transverse = vector("NORMALIZE", vector("CROSS_PRODUCT", facing, tangent(down + incoming, facing)))
        displaced = spot + vector("SCALE", transverse, lateral * brush * unit(breakup))
        location, side, attached = project(displaced, group)
        spray = selected(fan, all_of(attached, uncut(boundary, spot, location, clearance)))
        bias = 1.0 - abs(lateral) * (1.0 - incidence * unit(breakup))
        local = moved(spray, location, (name_normal, side), (name_dose, xyz(residual * bias / total(spray, bias))))
        contact = stored(element or impacts, name_ink, xyz(flux["X"] * (1.0 - 0.5 * captured) * (1.0 - soak), flux["X"] * soak, brush))
        return {}, {rows.name: selected(together(diverted, local), dose["X"] > 0.0), marks.name: contact}

    starts = foreach_zone(impacts, inputs(("Position", POSITION), ("Normal", normal), ("Sheet", sheet), ("Dose", dose), ("Direction", axis)), (), (rows, marks), intake_at).generated

    def flow_step(step: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        along = (step + 1.0) * pitch
        route = curve(guide, along)
        guided = boolean_math("AND", guide > -1, along < index_field(routes, curve_length, guide, domain="CURVE") + pitch)
        downhill = tangent(down, normal)
        speed = unit(vector("LENGTH", downhill))
        entry = tangent(axis, normal)
        direction = vector("NORMALIZE", switched(guided, downhill + vector("SCALE", entry, 1.0 - speed), tangent(route - POSITION, normal)))
        cross = vector("NORMALIZE", vector("CROSS_PRODUCT", normal, direction))
        bank = vector("SCALE", cross, math("MINIMUM", radius, reach))

        def cross_slope(offset: Expr) -> Expr:
            _, side, attached = project(POSITION + offset, sheet)
            return vector("DOT_PRODUCT", vector("SCALE", side - normal, attached), cross)

        left, right = cross_slope(-bank), cross_slope(bank)
        channel = unit(left - right)
        noise = metric_noise(POSITION, radius * 2.0)
        variation = unit(breakup) * (2.0 * noise - 1.0)
        steering = (variation + vector("DOT_PRODUCT", down, cross) - left - right) / (1.0 + channel)
        drift = vector("SCALE", cross, math("MAXIMUM", math("MULTIPLY", migration, scale), 0.0) * steering)
        desired = switched(guided, POSITION + vector("SCALE", direction, pitch) + vector("SCALE", drift, pitch / reach), route + drift)
        landing, facing, supported = project(desired, sheet)
        advances = vector("DISTANCE", landing, POSITION) > clearance
        descending = vector("DOT_PRODUCT", down, landing - POSITION) > -clearance
        adheres = vector("DOT_PRODUCT", facing, down) < 0.5
        middle = closest(surface, mixed(0.5, POSITION, landing), chart=chart, sheet=sheet)
        attached = all_of(supported, adheres, middle.at("Distance") < reach, uncut(boundary, POSITION, landing, clearance))
        intervenes = raycast(obstacles, POSITION + vector("SCALE", normal, clearance), landing - POSITION, face_id)
        clear = boolean_math("NOT", intervenes)
        on_surface = all_of(attached, advances, descending, clear)
        leap_start = POSITION + vector("SCALE", direction, pitch) + vector("SCALE", normal, clearance)
        leap_offset = vector("SCALE", down, vector("LENGTH", extent)) + vector("SCALE", direction, pitch * speed)
        leap, recontact, _ = exposed(surface, obstacles, leap_start, leap_offset, face_id, clearance)
        leaves_lip = boolean_math("OR", boolean_math("NOT", attached), boolean_math("AND", boolean_math("NOT", advances), speed > 0.0))
        arrives = boolean_math("OR", on_surface, all_of(recontact, clear, leaves_lip, leap.at("Hit Distance") > clearance))
        next_normal = switched(on_surface, leap.at("Hit Normal", vector_socket), facing)
        next_location = switched(on_surface, leap.at("Hit Position", vector_socket), landing)
        next_sheet = switched(on_surface, index_field(surface, chart, leap.at("Attribute", int_socket), domain="FACE"), sheet)
        effective_uptake = sampled(surface, next_location, absorption, chart=chart, sheet=next_sheet)
        walked = switched(on_surface, 0.0, vector("DISTANCE", POSITION, landing))
        loss = 1.0 - math("EXPONENT", -effective_uptake * walked * (2.0 - speed))
        spreading = mixed(guided, 1.0, math("MAXIMUM", route.at("Value"), 0.0))
        brush = radius * spreading * (1.0 + 0.5 * ((1.0 - speed) + variation)) / (1.0 + channel)
        load = dose["X"] * unit(15.0 * switched(on_surface, pitch, walked) / (16.0 * brush))
        water = dose["X"] * (1.0 - loss)
        advancing = moved(
            selected(held["Flow"], arrives),
            next_location,
            (name_normal, next_normal),
            (name_sheet, next_sheet),
            (name_guide, switched(on_surface, integer_math("SUBTRACT", 0, 1), guide)),
            (name_ink, xyz(load * (1.0 - loss), load * loss, brush)),
            (name_axis, direction),
            (name_dose, xyz(water)),
        )
        pooling = selected(held["Flow"], boolean_math("AND", boolean_math("NOT", arrives), speed < 1.0))
        pinned = dose["X"] * (1.0 - speed)
        pooling_radius = radius * (2.0 - speed)
        wetting = math("EXPONENT", -pooling_radius * sampled(surface, POSITION, absorption, chart=chart, sheet=sheet))
        pooling = stored(pooling, name_ink, xyz(pinned * wetting, pinned * (1.0 - wetting), pooling_radius))
        return {"Flow": advancing, "Marks": together(held["Marks"], advancing, pooling)}

    distance = math("MAXIMUM", vector("LENGTH", extent), total(routes, curve_length, "Max", domain="CURVE"))
    iterations = switched(vector("LENGTH", gravity) > 0.0, 0, float_to_int(distance / pitch, rounding_mode="CEILING"))
    strokes = repeat_zone(iterations, (("Flow", geometry_socket, starts[rows.name]), ("Marks", geometry_socket, starts[marks.name])), flow_step)["Marks"]
    bearings = points(fields(surface, (name_id, index), (name_normal, true_normal), (name_sheet, chart), (name_ink, xyz())))

    def mark(_: Expr, _element: Expr | None, values: Mapping[str, Expr]) -> tuple[Mapping[str, Term], Mapping[str, Term]]:
        spot, group, facing, direction, brush = (values[name] for name in ("Position", "Sheet", "Normal", "Direction", "Ink"))
        delta = POSITION - spot
        lift = vector("DOT_PRODUCT", delta, facing)
        lateral = tangent(delta, facing)
        motion = vector("NORMALIZE", tangent(direction, facing))
        along = vector("DOT_PRODUCT", lateral, motion)
        alignment = unit(vector("DOT_PRODUCT", normal, facing))
        within = boolean_math("AND", compare("EQUAL", sheet, group), vector("LENGTH", delta) < 2.0 * brush["Z"])
        candidates = selected(bearings, within)
        affinity = alignment * unit(1.0 - abs(lift) / (pitch + brush["Z"] * (1.0 - alignment)))
        cross = math("MAXIMUM", vector("DOT_PRODUCT", lateral, lateral) - along * along, 0.0) / brush["Z"] ** 2.0
        footprint = cross + 0.6 * (along / brush["Z"]) ** 2.0
        film = profile(footprint + unit(vector("DOT_PRODUCT", down, motion)) * cross) * affinity * brush["X"]
        absorbed = profile(footprint / 1.3**2.0) * affinity * brush["Y"]
        return {}, {rows.name: stored(selected(candidates, all_of(film + absorbed > 0.0, uncut(boundary, spot, POSITION, clearance))), name_ink, xyz(film, absorbed))}

    deposits = foreach_zone(strokes, inputs(("Position", POSITION), ("Sheet", sheet), ("Normal", normal), ("Direction", axis), ("Ink", ink)), (), (rows,), mark, selection=ink["Z"] > 0.0).generated[
        rows.name
    ]
    flag = Expr.of(bpy.types.FunctionNodeInputBool, members={"boolean": True}, socket_type=bool_socket)

    def received(sites: Expr, records: Expr, field: Expr) -> Expr:
        representatives, ownership = capture(sites, "POINT", {"Owner": flag})
        total_field = Expr(
            kind=bpy.types.GeometryNodeAccumulateField,
            inputs=(("Value", field), ("Group Index", identity)),
            members={"data_type": "FLOAT_VECTOR", "domain": "POINT"},
            socket="Total",
            socket_type=vector_socket,
        )
        merged, sums = capture(together(representatives, records), "POINT", {"Total": total_field})
        return index_field(selected(merged, ownership["Owner"]), sums["Total"], index)

    coverage = received(bearings, deposits, ink)
    live = layered(geometry, attribute, math("MULTIPLY", amount, coverage["X"]))
    retained = layered(live, retained_attribute, math("MULTIPLY", amount, coverage["Y"]))
    distinct = boolean_math("AND", compare("NOT_EQUAL", retained_attribute, ""), compare("NOT_EQUAL", retained_attribute, attribute))
    output = switched(all_of(radius > 0.0, compare("NOT_EQUAL", attribute, "")), geometry, switched(distinct, live, retained))
    faces = points(fields(surface, (name_id, face_id), (name_dose, xyz()), domain="FACE"), mode="FACES")
    supply = received(faces, impacts, dose)
    supplied = stored(output, supply_attribute, supply["Y"] / index_field(surface, area, index, domain="FACE"), domain="FACE")
    solute = stored(supplied, concentration_attribute, supply["Z"] / supply["Y"], domain="FACE")
    metric = switched(compare("NOT_EQUAL", supply_attribute, ""), output, switched(compare("NOT_EQUAL", concentration_attribute, ""), supplied, solute))
    return switched(scale > 0.0, geometry, metric)


__all__ = ["deposition", "runoff"]
