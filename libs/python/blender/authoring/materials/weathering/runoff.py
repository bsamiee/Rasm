"""Project liquid onto a receiver and follow its runoff."""

from math import pi
from typing import Annotated, Literal

import bpy
import msgspec

from rasm.materials.weathering.deposition import layered
from rasm.materials.weathering.events import event_value, Fate, Load, Packet, published
from rasm.materials.weathering.fields import metric_noise
from rasm.nodes.expressions.choices import compare, switched
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import boolean_math, clamped, Expr, float_to_int, math, positive, Scalar, Term, vector
from rasm.nodes.geometry.fields import capture, column, column_or, POSITION, stored
from rasm.nodes.geometry.matrices import composed, inverted, transform, transformed
from rasm.nodes.geometry.meshes import EdgeFaces, element_points, face_delivery, face_of, face_sum, joined, moved, on_corner, selected
from rasm.nodes.geometry.queries import closest, located, nearest_value, object_info, placed, raycast, receiver_transform, sampled_index, statistic, surface_value
from rasm.nodes.geometry.zones import Empty, foreach_zone
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Release(msgspec.Struct, frozen=True, kw_only=True):
    """Source, path and blockers of falling water."""

    reach: Annotated[Term, bpy.types.NodeSocketVectorTranslation] = (0.0, 0.0, -1.0)
    flight_time: Annotated[Scalar, bpy.types.NodeSocketFloatTime] = 0.0
    source_mask: Annotated[Term, bpy.types.NodeSocketString] = ""
    feeder: Annotated[Term, bpy.types.NodeSocketObject] = None
    feeder_release: Annotated[Term, bpy.types.NodeSocketString] = ""
    feeder_mask: Annotated[Term, bpy.types.NodeSocketString] = ""
    blocker: Annotated[Term, bpy.types.NodeSocketObject] = None


class Film(msgspec.Struct, frozen=True, kw_only=True):
    """Path, spread, uptake and retention on the receiver."""

    travel: Annotated[Scalar, bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0, description="Farthest a stream runs over the surface, whatever height it fell from.")] = 2.0
    holdback: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, msgspec.Meta(ge=0.0, le=1.0, description="Coverage a face gathers before its water moves on.")] = 0.05
    channeling: Annotated[Scalar, msgspec.Meta(ge=1.0, le=16.0, description="Preference for the steepest way down. One shares water by slope as a sheet, more gathers it in streams.")] = 6.0
    spreading: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, msgspec.Meta(ge=0.0, le=1.0, description="Share of the moving film that runs sideways within a brush width.")] = 0.05
    rim: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, msgspec.Meta(ge=0.0, le=1.0, description="Extra uptake where a wet face borders a drier one, which outlines a dried stream.")] = 0.5
    guides: Annotated[Term, bpy.types.NodeSocketObject] = None
    intake: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.10
    width: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.06
    support: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.0
    migration: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.015
    breakup: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 0.25
    uptake: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.45
    uptake_mask: Annotated[Term, bpy.types.NodeSocketString] = ""
    amount: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0
    receiver_chart: Annotated[Term, bpy.types.NodeSocketString] = ""
    edge_conductivity: Annotated[Scalar, bpy.types.NodeSocketFloatFactor] = 1.0
    retained_attribute: Annotated[Term, bpy.types.NodeSocketString] = ""


class Transport(msgspec.Struct, frozen=True, kw_only=True):
    """Rates and attributes that pass loads on."""

    discharge: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.0
    concentration: Annotated[Scalar, bpy.types.NodeSocketFloat] = 0.0
    feeder_discharge: Annotated[Term, bpy.types.NodeSocketString] = ""
    feeder_solute: Annotated[Term, bpy.types.NodeSocketString] = ""
    feeder_velocity: Annotated[Term, bpy.types.NodeSocketString] = ""
    feeder_events: Annotated[Term, bpy.types.NodeSocketString, msgspec.Meta(description="Transport prefix of dated packets to relay from the feeder.")] = ""
    events_attribute: Annotated[Term, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix for delivered loads and dated first-contact packets.")] = ""
    supply_attribute: Annotated[Term, bpy.types.NodeSocketString] = ""
    concentration_attribute: Annotated[Term, bpy.types.NodeSocketString] = ""
    meters_per_unit: Annotated[Scalar, bpy.types.NodeSocketFloat] = 1.0
    resolution: Annotated[Scalar, bpy.types.NodeSocketFloatDistance] = 0.015


class Site(msgspec.Struct, frozen=True, kw_only=True):
    """Receiver in meters around its own origin, with the reach of the brush that wets it."""

    surface: Expr
    face: Expr
    chart: Expr
    frame: Expr
    scale: Expr
    pitch: Expr
    clearance: Expr
    radius: Expr
    intake: Expr
    blockers: Expr


class Delivery(msgspec.Struct, frozen=True, kw_only=True):
    """What one emitter sends, and its share of the whole release."""

    load: Load
    share: Expr
    start: Expr
    duration: Expr
    launch: Expr


class Flight(msgspec.Struct, frozen=True):
    """Points still falling, and points whose flight ended."""

    falling: Expr
    ended: Expr


class Inlet(msgspec.Struct, frozen=True, kw_only=True):
    """Place where a guide takes water in, on one chart and as wide as its opening."""

    position: Expr
    chart: Expr
    opening: Expr


class Bearing(msgspec.Struct, frozen=True, kw_only=True):
    """Part of the water beside an edge that crosses it in one step, from either side."""

    left: Expr
    right: Expr
    shared: Expr
    from_left: Expr
    from_right: Expr


class Wash(msgspec.Struct, frozen=True, kw_only=True):
    """Water moving over a face, the most it held and what stayed in it."""

    moving: Expr
    peak: Expr
    kept: Expr


class Course(msgspec.Struct, frozen=True):
    """Mesh with the wash of its faces."""

    mesh: Expr
    wash: Wash


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOURCES]


def named_or(name: Term, other: Term, /) -> Expr:
    """Attribute name, or another where it is empty."""
    return switched(compare("EQUAL", name, ""), name, other)


def fed(release: Release, mask: Term, site: Site, /) -> tuple[Expr, Expr]:
    """Places the feeder, and finds the share of its wet ports or faces that reaches a point of the source."""
    integer, boolean = bpy.types.NodeSocketInt, bpy.types.NodeSocketBool
    feeder = located(release.feeder, site.frame)
    coverage = column(named_or(release.feeder_mask, mask))
    marked = compare("NOT_EQUAL", release.feeder_release, "")
    ports = element_points(feeder, selection=boolean_math("AND", column(release.feeder_release, boolean), coverage > 0.0))
    faces = selected(feeder, coverage > 0.0, domain="FACE")
    port, wet = closest(ports, POSITION, element="POINTS"), closest(faces, POSITION)
    nearby = switched(marked, wet.at("Is Valid", boolean), port.at("Is Valid", boolean))
    wetness = switched(marked, surface_value(faces, wet, coverage), nearest_value(ports, coverage, POSITION))
    toward = switched(marked, wet, port) - POSITION
    distance = vector("LENGTH", toward)
    approach = vector("SCALE", vector("NORMALIZE", toward), positive(distance - site.clearance))
    intercepted = raycast(joined(feeder, site.blockers), POSITION, approach, Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=integer))
    present = Expr.of(bpy.types.GeometryNodeAttributeDomainSize, object_info(release.feeder, instance=True), members={"component": "INSTANCES"}, socket="Instance Count", socket_type=integer)
    connected = boolean_math("AND", nearby, boolean_math("NOT", intercepted))
    return feeder, switched(present > 0.0, 1.0, clamped(wetness) * (distance < site.intake) * connected)


def openings(source: Term, mask: Term, site: Site, /) -> tuple[Expr, Expr, Expr]:
    """Samples the faces, loose edges and loose vertices of a source, with the open area and the whole area each sample stands for."""
    integer, spot = bpy.types.NodeSocketInt, site.pitch**2.0
    donor = located(source, site.frame)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    start = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=bpy.types.NodeSocketVector)
    loose_edge = Expr.of(bpy.types.GeometryNodeInputMeshEdgeNeighbors, socket="Face Count", socket_type=integer) < 1
    loose_vertex = Expr.of(bpy.types.GeometryNodeInputMeshVertexNeighbors, socket="Vertex Count", socket_type=integer) < 1
    large = area > 4.0 * spot
    scattered = Expr(
        kind=bpy.types.GeometryNodeDistributePointsOnFaces, inputs=(("Mesh", donor), ("Selection", large), ("Density", 1.0 / spot)), socket="Points", socket_type=bpy.types.NodeSocketGeometry
    )
    opened, whole = ".runoff_open", ".runoff_whole"

    def measured(geometry: Expr, measure: Expr, domain: Literal["POINT", "EDGE", "FACE"]) -> Expr:
        return stored(stored(geometry, opened, clamped(column_or(mask, 1.0)) * measure, domain=domain), whole, measure, domain=domain)

    length = vector("DISTANCE", start, start.at("Position 2", bpy.types.NodeSocketVector))
    samples = joined(
        measured(scattered, spot, "POINT"),
        element_points(measured(donor, area, "FACE"), selection=boolean_math("NOT", large), mode="FACES"),
        element_points(measured(donor, length * site.pitch, "EDGE"), selection=loose_edge, mode="EDGES"),
        element_points(measured(donor, spot, "POINT"), selection=loose_vertex),
    )
    return samples, column(opened), column(whole)


def emitted(source: Term, release: Release, transport: Transport, mask: Term, site: Site, /) -> tuple[Expr, Delivery]:
    """Emits the stated discharge over the openings of a source, or relays the outlets or dated packets of a feeder."""
    feeder, reached = fed(release, mask, site)
    samples, opened, whole = openings(source, release.source_mask, site)
    dose = opened * reached
    discharge = positive(transport.discharge) * dose / statistic(samples, opened)
    stated, given = capture(samples, "POINT", {"Water": discharge, "Salt": discharge * positive(transport.concentration), "Share": dose / statistic(samples, whole)})
    flowing = {"Water": positive(column(transport.feeder_discharge)), "Salt": positive(column(transport.feeder_solute)), "Launch": column(transport.feeder_velocity, bpy.types.NodeSocketVector)}
    relay, sent = capture(feeder, "EDGE", flowing)
    packet = Packet.read(transport.feeder_events)
    timed, relayed = (compare("NOT_EQUAL", name, "") for name in (transport.feeder_events, transport.feeder_discharge))

    def supplied(manual: Term, outlet: Term, dated: Term, /) -> Expr:
        return switched(timed, switched(relayed, manual, outlet), dated)

    outlets = element_points(relay, selection=sent["Water"] > 0.0, mode="EDGES")
    waiting = packet.waiting(feeder, transport.feeder_events, Fate.RELEASED)
    load = Load(supplied(given["Water"], sent["Water"], packet.load.water), supplied(given["Salt"], sent["Salt"], packet.load.salt))
    emitters, held = capture(supplied(selected(stated, given["Share"] > 0.0), outlets, waiting), "POINT", {"Water": load.water})
    delivery = Delivery(
        load=load,
        share=switched(boolean_math("OR", timed, relayed), given["Share"], held["Water"] / statistic(emitters, held["Water"])),
        start=supplied(0.0, 0.0, packet.start),
        duration=supplied(0.0, 0.0, packet.duration),
        launch=supplied((0.0, 0.0, 0.0), sent["Launch"], packet.launch),
    )
    return capture(emitters, "POINT", delivery)


def flown(emitters: Expr, delivery: Delivery, release: Release, transport: Transport, gravity: Term, site: Site, /) -> Expr:
    """Casts every emitter along its fall and returns a packet where each one ends."""
    duration = positive(release.flight_time)
    bend = vector("SCALE", gravity, 0.5 * duration * duration)
    divisions = float_to_int(math("MAXIMUM", 1.0, math("SQRT", vector("LENGTH", bend) / (4.0 * site.clearance))), rounding_mode="CEILING")
    launched = boolean_math(
        "OR", compare("NOT_EQUAL", transport.feeder_events, ""), boolean_math("AND", *(compare("NOT_EQUAL", name, "") for name in (transport.feeder_discharge, transport.feeder_velocity)))
    )
    straight = vector("SCALE", release.reach, site.scale) - bend
    displacement = switched(boolean_math("AND", launched, duration > 0.0), straight, vector("SCALE", delivery.launch, duration))
    prefix, spot = transport.events_attribute, bpy.types.NodeSocketVector

    def cast(step: Expr, held: Flight) -> Flight:
        a, b = step / divisions, (step + 1.0) / divisions
        start = POSITION + vector("SCALE", displacement + vector("SCALE", bend, a), a)
        offset = vector("SCALE", displacement + vector("SCALE", bend, a + b), b - a)
        hit, shield = (raycast(target, start, offset, site.face) for target in (site.surface, site.blockers))
        nearer = compare("LESS_EQUAL", shield.at("Hit Distance"), hit.at("Hit Distance"))
        blocked = boolean_math("AND", shield, boolean_math("OR", boolean_math("NOT", hit), nearer))
        stops = boolean_math("OR", hit, shield)
        ends = boolean_math("OR", stops, compare("GREATER_EQUAL", step + 1.0, divisions))
        distance = switched(blocked, hit.at("Hit Distance"), shield.at("Hit Distance"))
        place = switched(stops, start + offset, switched(blocked, hit.at("Hit Position", spot), shield.at("Hit Position", spot)))
        packet = Packet(
            fate=switched(blocked, switched(hit, Fate.LOST.value, Fate.LANDED.value), Fate.BLOCKED.value),
            face=hit.at("Attribute", bpy.types.NodeSocketInt),
            load=delivery.load,
            start=delivery.start + duration * (a + (b - a) * switched(stops, 1.0, distance / vector("LENGTH", offset))),
            duration=delivery.duration,
            launch=delivery.launch,
        )
        landing = published(packet.published(selected(held.falling, ends), prefix), prefix, {"share": delivery.share}, domain="POINT")
        return Flight(falling=selected(held.falling, boolean_math("NOT", ends)), ended=joined(held.ended, moved(landing, place)))

    return repeat_zone(divisions, Flight(falling=emitters, ended=selected(emitters, selection=False)), cast).ended


# --- [SURFACE]


def guided(landed: Expr, packet: Packet, share: Expr, film: Film, site: Site, /) -> tuple[Expr, Expr, Expr]:
    """Divides each landing among the guide curves in reach, and returns what no guide took, the stroke the rest paints and how much of it is still wet."""
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)
    support = switched(compare("GREATER_THAN", film.support, 0.0), site.radius * 0.5, math("MULTIPLY", film.support, site.scale))
    cyclic = Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=bpy.types.NodeSocketBool)
    routes = selected(located(film.guides, site.frame), boolean_math("NOT", cyclic), domain="CURVE")
    head = Expr(
        kind=bpy.types.GeometryNodeSampleCurve,
        inputs=(("Curves", routes), ("Curve Index", index), ("Value", Expr.of(bpy.types.GeometryNodeInputRadius))),
        socket="Position",
        socket_type=bpy.types.NodeSocketVector,
    )
    foot = closest(site.surface, head)
    entrance = Inlet(position=foot, chart=surface_value(site.surface, foot, site.chart), opening=positive(head.at("Value")) * (foot.at("Distance") < support))
    impact = Inlet(position=POSITION, chart=sampled_index(site.surface, site.chart, packet.face, domain="FACE"), opening=math("ADD", 1.0, 0.0))

    def taken(from_: Inlet, into: Inlet) -> Expr:
        distance = vector("DISTANCE", from_.position, into.position)
        return compare("EQUAL", from_.chart, into.chart) * into.opening * clamped(1.0 - distance / site.intake) * (distance < site.intake)

    split = foreach_zone(landed, impact, lambda _, _element, held: (statistic(routes, taken(held, entrance), domain="CURVE"), Empty()))
    fed_curves = foreach_zone(routes, entrance, lambda _, _element, held: (statistic(split.geometry, share * taken(impact, held) / split.main), Empty()), domain="CURVE")
    unguided = face_delivery(site.surface, split.geometry, packet.face, share * compare("EQUAL", split.main, 0.0))

    arc = Expr.of(bpy.types.GeometryNodeSplineParameter, socket="Length")
    curves, track = capture(selected(fed_curves.geometry, fed_curves.main > 0.0, domain="CURVE"), "POINT", {"Arc": arc, "Load": fed_curves.main})
    points = Expr(kind=bpy.types.GeometryNodeCurveToPoints, members={"mode": "LENGTH"}, inputs=(("Curve", curves), ("Length", site.pitch)), socket="Points", socket_type=bpy.types.NodeSocketGeometry)
    feet = closest(site.surface, POSITION)
    points, path = capture(
        points, "POINT", {"Position": feet, "Chart": surface_value(site.surface, feet, site.chart), "Radius": Expr.of(bpy.types.GeometryNodeInputRadius)}, selection=feet.at("Distance") < support
    )
    trail = moved(selected(points, path["Radius"] > 0.0), path["Position"])
    near = closest(trail, POSITION, group=path["Chart"], sample_group=site.chart, element="POINTS")
    travelled, rate, width = (nearest_value(trail, field, near) for field in (track["Arc"], track["Load"], path["Radius"]))
    stroke = rate * near.at("Is Valid", bpy.types.NodeSocketBool) * clamped(1.0 - (near.at("Distance") / (site.radius * width)) ** 2.0) ** 2.0
    return unguided, stroke, math("EXPONENT", -absorbed(film) * travelled)


def absorbed(film: Film, /) -> Expr:
    """Uptake per meter of travel where the receiver's mask leaves it."""
    return positive(film.uptake) * clamped(column_or(film.uptake_mask, 1.0))


def bearing(film: Film, down: Expr, site: Site, /) -> tuple[EdgeFaces, Bearing]:
    """Shares the water of each face over its edges by slope, the steepest way winning as channeling grows."""
    edges = EdgeFaces.of(site.chart)
    start = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=bpy.types.NodeSocketVector)
    middle = (start + start.at("Position 2", bpy.types.NodeSocketVector)) * 0.5
    left_center, right_center = edges.sides(POSITION)
    distance = vector("DISTANCE", left_center, middle) + vector("DISTANCE", middle, right_center)
    variation = (2.0 * metric_noise(middle, 2.0 * site.radius) - 1.0) * clamped(film.breakup)
    grade = vector("DOT_PRODUCT", down, (right_center - left_center) / distance) + variation * positive(film.migration) * site.scale / (distance + site.radius)
    brush = site.radius * (1.0 + 0.5 * variation)
    sideways = clamped(film.spreading) * brush / (brush + distance)
    areas = edges.sides(Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area"))
    passing = edges.shared * positive(film.edge_conductivity) * clamped(site.pitch / distance) * math("MINIMUM", *areas)
    from_left, from_right = (passing * (positive(slope) ** math("MAXIMUM", film.channeling, 1.0) + sideways) / area for slope, area in zip((grade, -grade), areas, strict=True))
    return edges, Bearing(left=edges.left, right=edges.right, shared=edges.shared, from_left=from_left, from_right=from_right)


def washed(arrivals: Expr, film: Film, down: Expr, reach: Expr, site: Site, /) -> tuple[Expr, Wash]:
    """Runs water from face to face for a distance, each face holding back a film, passing on the rest and keeping what it absorbs."""
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)
    edges, crossing = bearing(film, down, site)
    mesh, crossing = capture(site.surface, "EDGE", crossing)
    edges = msgspec.structs.replace(edges, left=crossing.left, right=crossing.right)
    forward = compare("EQUAL", face_of(index), on_corner(crossing.left))
    outgoing = face_sum(switched(forward, on_corner(crossing.from_right), on_corner(crossing.from_left)))
    coverage = pi * site.radius**2.0 / Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    uptake = 1.0 - math("EXPONENT", -absorbed(film) * site.pitch)
    mesh, face = capture(mesh, "FACE", {"Budget": math("MAXIMUM", 1.0, outgoing), "Holdback": clamped(film.holdback) / coverage, "Uptake": uptake, "Coverage": coverage})
    mesh, start = capture(mesh, "FACE", Wash(moving=arrivals, peak=arrivals, kept=math("ADD", 0.0, 0.0)))

    def advanced(_: Expr, held: Course) -> Course:
        excess = positive(held.wash.moving - face["Holdback"]) / face["Budget"]
        left, right = edges.sides(excess)
        transfer = crossing.from_left * left - crossing.from_right * right
        lost = face_sum(switched(forward, -on_corner(transfer), on_corner(transfer)))
        mesh, film_now = capture(held.mesh, "FACE", {"Film": positive(held.wash.moving - lost)})
        wet, wet_beside = edges.sides(film_now["Film"])
        border = clamped(0.5 * face_sum(on_corner(crossing.shared * abs(wet - wet_beside) / (wet + wet_beside))))
        kept = film_now["Film"] * clamped(face["Uptake"] * (1.0 + clamped(film.rim) * border))
        moving = film_now["Film"] - kept
        return Course(*capture(mesh, "FACE", Wash(moving=moving, peak=math("MAXIMUM", held.wash.peak, moving), kept=held.wash.kept + kept)))

    end = repeat_zone(float_to_int(reach / site.pitch, rounding_mode="CEILING"), Course(mesh, start), advanced)
    return capture(end.mesh, "FACE", Wash(moving=end.wash.moving * face["Coverage"], peak=end.wash.peak * face["Coverage"], kept=end.wash.kept * face["Coverage"]))


# --- [GROUP]


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.runoff"})
def runoff(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Term, bpy.types.NodeSocketObject],
    gravity: Annotated[Term, bpy.types.NodeSocketVector],
    attribute: Annotated[Term, bpy.types.NodeSocketString],
    *,
    release: Release = Release(),
    film: Film = Film(),
    transport: Transport = Transport(),
) -> Expr:
    """Run water over a receiver in streams, and publish separately conserved first-contact loads.

    Manual aperture area, loose edge length and isolated ports split source
    discharge in cubic meters per second. A named feeder discharge instead
    reads edge rates. A feeder event prefix relays each outlet interval with its
    original water volume, solute mass and launch. Positive flight time uses
    that launch in world meters per second and world gravity in meters per
    second squared. The reach vector specifies the bounded cast when flight
    time is zero. Travel, width, intake, support and migration use world units.

    Each impact divides its visual load among reachable spline heads by
    distance and inlet radius. Unguided water gathers on shared faces and
    runs down the steepest way for the travel distance, leaving more of its
    load along its edge. Live and retained film are point samples. The supply
    attribute is a face rate in meters per second and concentration is in
    kilograms per cubic meter. With dated input, the event prefix publishes
    accumulated received_water in meters and received_solute in kilograms per
    square meter. Dated packets store their fate beside the face they landed on.

    Returns:
        The receiver with live and retained film, delivery rates and requested event records.
    """
    integer = bpy.types.NodeSocketInt
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=integer)
    receiver, scale = receiver_transform(), positive(transport.meters_per_unit)
    frame = composed(transform(scale=scale), transform(translation=-transformed((0.0, 0.0, 0.0), receiver)))
    metric_frame = composed(frame, receiver)
    explicit = column(film.receiver_chart, integer)
    chart = switched(explicit.at("Exists", bpy.types.NodeSocketBool), Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=integer), explicit)
    surface, held = capture(placed(geometry, metric_frame), "FACE", {"Face": index, "Chart": chart})
    pitch = math("MAXIMUM", transport.resolution, 1e-5)
    site = Site(
        surface=surface,
        face=held["Face"],
        chart=held["Chart"],
        frame=frame,
        scale=scale,
        pitch=pitch,
        clearance=pitch * 0.02,
        radius=positive(math("MULTIPLY", film.width, scale)),
        intake=positive(math("MULTIPLY", film.intake, scale)),
        blockers=located(release.blocker, frame),
    )
    impacts = flown(*emitted(source, release, transport, named_or(release.source_mask, attribute), site), release, transport, gravity, site)
    packet = Packet.read(transport.events_attribute)
    landed = selected(impacts, compare("EQUAL", packet.fate, Fate.LANDED.value))
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    delivered = face_delivery(surface, landed, packet.face, packet.load)

    unguided, stroke, wet = guided(landed, packet, event_value(transport.events_attribute, "share"), film, site)
    washed_mesh, wash = washed(unguided, film, vector("NORMALIZE", gravity), positive(math("MULTIPLY", film.travel, scale)), site)
    live = layered(geometry, attribute, film.amount * (sampled_index(washed_mesh, wash.peak, index) + sampled_index(surface, stroke * wet, index)))
    kept = sampled_index(washed_mesh, wash.kept, index) + sampled_index(surface, stroke * (1.0 - wet), index)
    soaked = layered(live, film.retained_attribute, film.amount * kept)
    distinct = boolean_math("AND", *(compare("NOT_EQUAL", film.retained_attribute, name) for name in ("", attribute)))
    painted = switched(boolean_math("AND", site.radius > 0.0, compare("NOT_EQUAL", attribute, "")), geometry, switched(distinct, live, soaked))

    timed = compare("NOT_EQUAL", transport.feeder_events, "")
    supplied = stored(painted, transport.supply_attribute, switched(timed, delivered.water, 0.0) / area, domain="FACE")
    dissolved = stored(supplied, transport.concentration_attribute, delivered.salt / delivered.water, domain="FACE")
    output = switched(compare("NOT_EQUAL", transport.supply_attribute, ""), painted, switched(compare("NOT_EQUAL", transport.concentration_attribute, ""), supplied, dissolved))
    imported = published(output, transport.events_attribute, {"received_water": delivered.water / area, "received_solute": delivered.salt / area}, domain="FACE")
    exported = boolean_math("AND", timed, compare("NOT_EQUAL", transport.events_attribute, ""))
    return switched(scale > 0.0, geometry, switched(exported, output, joined(imported, placed(impacts, inverted(metric_frame)))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["runoff"]
