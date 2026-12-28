"""Project liquid onto a receiver and follow its runoff."""

from math import pi
from typing import Annotated

import bpy
import msgspec.structs

from rasm.materials.surfaces.inputs import Factor
from rasm.materials.weathering.deposition import accumulated
from rasm.materials.weathering.events import Crossing, Fate, Load, Packet, Received, ZERO
from rasm.nodes.expressions.choices import compare, switched
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import boolean_math, clamped, Expr, float_to_int, math, positive, Scalar, Term, vector
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.geometry.fields import at_index, capture, column, column_or, INDEX, POSITION, stored
from rasm.nodes.geometry.matrices import composed, inverted, transform, transformed
from rasm.nodes.geometry.meshes import element_count, element_points, face_delivery, face_of, face_sum, grouped_sum, joined, moved, on_corner, selected
from rasm.nodes.geometry.queries import closest, located, nearest_value, object_info, placed, raycast, receiver_transform, sampled_index, statistic, surface_value
from rasm.nodes.geometry.zones import Empty, foreach_zone
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type Attribute = Annotated[Term, bpy.types.NodeSocketString]
type Distance = Annotated[Scalar, bpy.types.NodeSocketFloatDistance]
type Donor = Annotated[Term, bpy.types.NodeSocketObject]


class Release(msgspec.Struct, frozen=True, kw_only=True):
    """Source, path and blockers of falling water."""

    reach: Annotated[Term, bpy.types.NodeSocketVectorTranslation] = (0.0, 0.0, -1.0)
    flight_time: Annotated[Scalar, bpy.types.NodeSocketFloatTime] = 0.0
    source_mask: Attribute = ""
    feeder: Donor = None
    feeder_release: Attribute = ""
    feeder_mask: Attribute = ""
    blocker: Donor = None


class Film(msgspec.Struct, frozen=True, kw_only=True):
    """Path, spread, uptake and retention on the receiver."""

    travel: Annotated[Distance, msgspec.Meta(ge=0.0, description="Farthest a stream runs over the surface, whatever height it fell from.")] = 2.0
    holdback: Annotated[Factor, msgspec.Meta(ge=0.0, le=1.0, description="Coverage a face gathers before its water moves on.")] = 0.05
    channeling: Annotated[Scalar, msgspec.Meta(ge=1.0, le=16.0, description="Preference for the steepest way down. One shares water by slope as a sheet, more gathers it in streams.")] = 6.0
    spreading: Annotated[Factor, msgspec.Meta(ge=0.0, le=1.0, description="Share of the moving film that runs across the slope within a brush width.")] = 0.05
    rim: Annotated[Factor, msgspec.Meta(ge=0.0, le=1.0, description="Extra uptake where a wet face borders a drier one, which outlines a dried stream.")] = 0.5
    guides: Donor = None
    intake: Distance = 0.10
    width: Distance = 0.06
    support: Distance = 0.0
    migration: Distance = 0.015
    breakup: Factor = 0.25
    uptake: Annotated[Scalar, msgspec.Meta(ge=0.0, description="Share of the film the surface takes, per meter it runs.")] = 0.45
    uptake_mask: Attribute = ""
    amount: Factor = 1.0
    receiver_chart: Attribute = ""
    edge_conductivity: Factor = 1.0
    retained_attribute: Attribute = ""


class Discharge(msgspec.Struct, frozen=True, kw_only=True):
    """Rate water leaves a source at, and the attributes that pass loads on."""

    rate: Annotated[Scalar, msgspec.Meta(description="Water the whole source releases, in cubic meters per second.")] = 0.0
    concentration: Scalar = 0.0
    feeder_discharge: Attribute = ""
    feeder_solute: Attribute = ""
    feeder_velocity: Attribute = ""
    feeder_events: Annotated[Attribute, msgspec.Meta(description="Transport prefix of dated packets to relay from the feeder.")] = ""
    events_attribute: Annotated[Attribute, msgspec.Meta(description="Prefix for delivered loads and dated first-contact packets.")] = ""
    supply_attribute: Attribute = ""
    concentration_attribute: Attribute = ""
    meters_per_unit: Scalar = 1.0
    resolution: Annotated[Distance, msgspec.Meta(description="Spacing of the points water leaves from and longest step it runs, in meters. Finer faces shorten the step.")] = 0.015


class Site(msgspec.Struct, frozen=True, kw_only=True):
    """Receiver in meters around its own origin, what blocks the way to it, and the brush and uptake of its film."""

    surface: Expr
    face: Expr
    chart: Expr
    area: Expr
    frame: Expr
    scale: Expr
    pitch: Expr
    radius: Expr
    intake: Expr
    absorption: Expr
    blockers: Expr

    @property
    def clearance(self) -> Expr:
        """Distance under which two places count as one."""
        return self.pitch * 0.02


class Flight(msgspec.Struct, frozen=True):
    """Points still falling, and points whose flight ended."""

    falling: Expr
    ended: Expr


class Inlet(msgspec.Struct, frozen=True, kw_only=True):
    """Place where a guide takes water in, on one chart and as wide as its opening."""

    position: Expr
    chart: Expr
    opening: Expr


class Wash(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh with the coverage of the water moving over its faces, the most each held and what stayed in it."""

    mesh: Expr
    moving: Expr
    peak: Expr
    kept: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOURCES]


def fed(release: Release, mask: Term, site: Site, /) -> tuple[Expr, Expr]:
    """Places the feeder, and finds the share of its wet ports or faces that reaches a point of the source."""
    boolean = bpy.types.NodeSocketBool
    feeder = located(release.feeder, site.frame)
    coverage = column(switched(compare("EQUAL", release.feeder_mask, ""), release.feeder_mask, mask))
    marked = compare("NOT_EQUAL", release.feeder_release, "")
    ports = element_points(feeder, selection=boolean_math("AND", column(release.feeder_release, boolean), coverage > 0.0))
    faces = selected(feeder, coverage > 0.0, domain="FACE")
    port, wet = closest(ports, POSITION, element="POINTS"), closest(faces, POSITION)
    nearby = switched(marked, wet.at("Is Valid", boolean), port.at("Is Valid", boolean))
    wetness = switched(marked, surface_value(faces, wet, coverage), nearest_value(ports, coverage, POSITION))
    toward = switched(marked, wet, port) - POSITION
    distance = vector("LENGTH", toward)
    intercepted = raycast(joined(feeder, site.blockers), POSITION, vector("SCALE", vector("NORMALIZE", toward), positive(distance - site.clearance)))
    present = element_count(object_info(release.feeder, instance=True), "INSTANCE")
    connected = boolean_math("AND", nearby, boolean_math("NOT", intercepted))
    return feeder, switched(present > 0.0, 1.0, clamped(wetness) * (distance < site.intake) * connected)


def openings(source: Term, mask: Term, site: Site, /) -> tuple[Expr, Expr, Expr]:
    """Samples the faces, loose edges and loose vertices of a source, with the open area and the whole area each sample stands for."""
    integer, spot = bpy.types.NodeSocketInt, site.pitch**2.0
    donor = located(source, site.frame)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    start = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=bpy.types.NodeSocketVector)
    length = vector("DISTANCE", start, start.at("Position 2", bpy.types.NodeSocketVector))
    loose_edge = Expr.of(bpy.types.GeometryNodeInputMeshEdgeNeighbors, socket="Face Count", socket_type=integer) < 1
    loose_vertex = Expr.of(bpy.types.GeometryNodeInputMeshVertexNeighbors, socket="Vertex Count", socket_type=integer) < 1
    large, whole = area > 4.0 * spot, ".runoff_aperture"
    scattered = Expr(
        kind=bpy.types.GeometryNodeDistributePointsOnFaces, inputs=(("Mesh", donor), ("Selection", large), ("Density", 1.0 / spot)), socket="Points", socket_type=bpy.types.NodeSocketGeometry
    )
    samples = joined(
        stored(scattered, whole, spot),
        element_points(stored(donor, whole, area, domain="FACE"), selection=boolean_math("NOT", large), mode="FACES"),
        element_points(stored(donor, whole, length * site.pitch, domain="EDGE"), selection=loose_edge, mode="EDGES"),
        element_points(stored(donor, whole, spot), selection=loose_vertex),
    )
    return samples, clamped(column_or(mask, 1.0)) * column(whole), column(whole)


def emitted(source: Term, release: Release, discharge: Discharge, mask: Term, site: Site, /) -> tuple[Expr, Packet]:
    """Emits the stated discharge over the openings of a source, or relays the outlets or dated packets of a feeder."""
    feeder, reached = fed(release, mask, site)
    samples, opened, whole = openings(source, release.source_mask, site)
    dose = opened * reached
    water = positive(discharge.rate) * dose / statistic(samples, opened)
    stated, given = capture(samples, "POINT", Packet(water=water, salt=water * positive(discharge.concentration), share=dose / statistic(samples, whole)))
    drained, carried = (positive(column(name)) for name in (discharge.feeder_discharge, discharge.feeder_solute))
    relay, sent = capture(feeder, "EDGE", Packet(water=drained, salt=carried, launch=column(discharge.feeder_velocity, bpy.types.NodeSocketVector)))
    waiting, dated = Packet.arriving(feeder, discharge.feeder_events, Fate.RELEASED)
    timed, relayed = (compare("NOT_EQUAL", name, "") for name in (discharge.feeder_events, discharge.feeder_discharge))

    def supplied(manual: Term, outlet: Term, due: Term, /) -> Expr:
        return switched(timed, switched(relayed, manual, outlet), due)

    emitters = supplied(selected(stated, given.share > 0.0), element_points(relay, selection=sent.water > 0.0, mode="EDGES"), waiting)
    records = map(msgspec.structs.asdict, (given, sent, dated))
    load = Packet(**{name: supplied(*terms) for name, *terms in zip(Packet.__struct_fields__, *(record.values() for record in records), strict=True)})
    share = switched(boolean_math("OR", timed, relayed), load.share, load.water / statistic(emitters, load.water))
    return capture(emitters, "POINT", msgspec.structs.replace(load, share=share))


def flown(emitters: Expr, packet: Packet, release: Release, discharge: Discharge, gravity: Term, site: Site, /) -> Expr:
    """Casts every emitter along its fall and returns its packet where the fall ends."""
    duration, position = positive(release.flight_time), bpy.types.NodeSocketVector
    bend = vector("SCALE", gravity, 0.5 * duration * duration)
    divisions = float_to_int(math("MAXIMUM", 1.0, math("SQRT", vector("LENGTH", bend) / (4.0 * site.clearance))), rounding_mode="CEILING")
    timed, relayed, moving = (compare("NOT_EQUAL", name, "") for name in (discharge.feeder_events, discharge.feeder_discharge, discharge.feeder_velocity))
    launched = boolean_math("AND", duration > 0.0, boolean_math("OR", timed, boolean_math("AND", relayed, moving)))
    displacement = switched(launched, vector("SCALE", release.reach, site.scale) - bend, vector("SCALE", packet.launch, duration))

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
        place = switched(stops, start + offset, switched(blocked, hit.at("Hit Position", position), shield.at("Hit Position", position)))
        arrived = msgspec.structs.replace(
            packet,
            fate=switched(blocked, switched(hit, Fate.LOST.value, Fate.LANDED.value), Fate.BLOCKED.value),
            face=hit.at("Attribute", bpy.types.NodeSocketInt),
            start=packet.start + duration * (a + (b - a) * switched(stops, 1.0, distance / vector("LENGTH", offset))),
        )
        landing = moved(arrived.published(selected(held.falling, ends), discharge.events_attribute, "POINT"), place)
        return Flight(falling=selected(held.falling, boolean_math("NOT", ends)), ended=joined(held.ended, landing))

    return repeat_zone(divisions, Flight(falling=emitters, ended=selected(emitters, selection=False)), cast).ended


# --- [SURFACE]


def guided(landed: Expr, packet: Packet, film: Film, site: Site, /) -> tuple[Expr, Expr, Expr, Expr]:
    """Divides each landing among the guide curves in reach, and returns what no guide took and the receiver with the wet and the dried part of the strokes the rest paints."""
    support = switched(compare("GREATER_THAN", film.support, 0.0), site.radius * 0.5, math("MULTIPLY", film.support, site.scale))
    cyclic = Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=bpy.types.NodeSocketBool)
    bore = Expr.of(bpy.types.GeometryNodeInputRadius)
    routes = selected(located(film.guides, site.frame), boolean_math("NOT", cyclic), domain="CURVE")
    head = Expr(kind=bpy.types.GeometryNodeSampleCurve, inputs=(("Curves", routes), ("Curve Index", INDEX), ("Value", bore)), socket="Position", socket_type=bpy.types.NodeSocketVector)
    foot = closest(site.surface, head)
    entrance = Inlet(position=foot, chart=surface_value(site.surface, foot, site.chart), opening=positive(head.at("Value")) * (foot.at("Distance") < support))
    impact = Inlet(position=POSITION, chart=sampled_index(site.surface, site.chart, packet.face, domain="FACE"), opening=ZERO + 1.0)

    def taken(landing: Inlet, guide: Inlet) -> Expr:
        distance = vector("DISTANCE", landing.position, guide.position)
        return compare("EQUAL", landing.chart, guide.chart) * guide.opening * clamped(1.0 - distance / site.intake) * (distance < site.intake)

    split = foreach_zone(landed, impact, lambda _, _element, landing: (statistic(routes, taken(landing, entrance), domain="CURVE"), Empty()))
    fed_curves = foreach_zone(routes, entrance, lambda _, _element, guide: (statistic(split.geometry, packet.share * taken(impact, guide) / split.main), Empty()), domain="CURVE")
    unguided = face_delivery(site.surface, split.geometry, packet.face, packet.share * compare("LESS_EQUAL", split.main, 0.0))

    arc = Expr.of(bpy.types.GeometryNodeSplineParameter, socket="Length")
    curves, track = capture(selected(fed_curves.geometry, fed_curves.main > 0.0, domain="CURVE"), "POINT", {"Arc": arc, "Load": fed_curves.main})
    points = Expr(kind=bpy.types.GeometryNodeCurveToPoints, members={"mode": "LENGTH"}, inputs=(("Curve", curves), ("Length", site.pitch)), socket="Points", socket_type=bpy.types.NodeSocketGeometry)
    feet = closest(site.surface, POSITION)
    points, path = capture(points, "POINT", {"Position": feet, "Chart": surface_value(site.surface, feet, site.chart), "Radius": bore}, selection=feet.at("Distance") < support)
    trail = moved(selected(points, path["Radius"] > 0.0), path["Position"])
    near = closest(trail, POSITION, group=path["Chart"], sample_group=site.chart, element="POINTS")
    travelled, rate, width = (nearest_value(trail, field, near) for field in (track["Arc"], track["Load"], path["Radius"]))
    stroke = rate * near.at("Is Valid", bpy.types.NodeSocketBool) * clamped(1.0 - (near.at("Distance") / (site.radius * width)) ** 2.0) ** 2.0
    wet = math("EXPONENT", -site.absorption * travelled)
    surface, painted = capture(site.surface, "CORNER", {"Wet": stroke * wet, "Dried": stroke * (1.0 - wet)})
    return unguided, surface, painted["Wet"], painted["Dried"]


def washed(mesh: Expr, arrivals: Expr, film: Film, gravity: Term, site: Site, /) -> Wash:
    """Runs water from face to face in streams.

    Each face holds back a film, passes the rest on as fast as its slopes allow and mostly down the
    steepest, and keeps what it absorbs, more along the edge of a stream. Coverage times area is
    the same before and after every step, so a stream keeps its water over faces of any size.

    Returns:
        The mesh with the coverage that ran over each face and the coverage it kept.
    """
    own, down = face_of(INDEX), vector("NORMALIZE", gravity)
    mesh, crossing = Crossing.captured(mesh, site.chart)
    center, beside, middle = at_index(POSITION, "FACE", own), crossing.facing(POSITION), on_corner(POSITION)
    distance = vector("DISTANCE", center, middle) + vector("DISTANCE", middle, beside)
    spacing = statistic(mesh, distance, "Mean", selection=crossing.shared, domain="CORNER")
    stride = switched(spacing > 0.0, site.pitch, math("MINIMUM", site.pitch, spacing))

    variation = (2.0 * Noise(detail=1.0, scale=1.0).node(middle / (2.0 * site.radius)) - 1.0) * clamped(film.breakup)
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    drift = variation * positive(film.migration) * site.scale / (distance + site.radius)
    grade = vector("DOT_PRODUCT", down + vector("SCALE", vector("CROSS_PRODUCT", down, at_index(normal, "FACE", own)), drift), (beside - center) / distance)
    slope, brush = positive(grade), site.radius * (1.0 + 0.5 * variation)
    width = crossing.shared * on_corner(positive(film.edge_conductivity)) * clamped(stride / distance) * math("MINIMUM", site.area, crossing.facing(site.area))
    sideways = clamped(film.spreading) * brush / (brush + distance) * positive(1.0 - abs(grade))
    mesh, way = capture(mesh, "CORNER", {"Slope": width * slope, "Pull": width * slope ** math("MAXIMUM", film.channeling, 1.0), "Sideways": width * sideways})
    downhill, pull, across = (grouped_sum(way[name], own, "CORNER") for name in ("Slope", "Pull", "Sideways"))
    running = (way["Pull"] / pull * downhill + way["Sideways"]) / math("MAXIMUM", 1.0, (downhill + across) / site.area)
    mesh, way = capture(mesh, "CORNER", {"Running": running})
    arrived = arrivals * (pi * site.radius**2.0) / site.area
    mesh, face = capture(mesh, "FACE", {"Uptake": 1.0 - math("EXPONENT", -site.absorption * stride), "Arrived": arrived})

    def advanced(_: Expr, held: Wash) -> Wash:
        passed = way["Running"] * positive(held.moving - clamped(film.holdback))
        mesh, coat = capture(held.mesh, "FACE", {"Film": positive(held.moving - face_sum(crossing.net(passed)) / site.area)})
        wet, wet_beside = coat["Film"], crossing.facing(coat["Film"])
        border = clamped(0.5 * face_sum(crossing.shared * positive(wet - wet_beside) / (wet + wet_beside)))
        kept = wet * clamped(face["Uptake"] * (1.0 + clamped(film.rim) * border))
        mesh, left = capture(mesh, "FACE", {"moving": wet - kept, "peak": math("MAXIMUM", held.peak, wet - kept), "kept": held.kept + kept})
        return Wash(mesh=mesh, **left)

    steps = float_to_int(positive(math("MULTIPLY", film.travel, site.scale)) / stride, rounding_mode="CEILING")
    return repeat_zone(steps, Wash(mesh=mesh, moving=face["Arrived"], peak=face["Arrived"], kept=ZERO), advanced)


# --- [GROUP]


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.runoff"})
def runoff(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Donor,
    gravity: Annotated[Term, bpy.types.NodeSocketVector],
    attribute: Attribute,
    *,
    release: Release = Release(),
    film: Film = Film(),
    discharge: Discharge = Discharge(),
) -> Expr:
    """Run water over a receiver in streams, and publish separately conserved first-contact loads.

    Aperture area, loose edge length and isolated ports split a discharge in cubic meters per
    second, unless a feeder states edge rates or dated packets to relay. A positive flight time
    throws relayed water at its launch in world meters per second under gravity in meters per
    second squared, and the reach vector bounds every other cast. Lengths are in world units.

    Each impact divides its visual load among the guide heads in reach by distance and inlet
    radius, and what no guide takes runs down the steepest way over the faces.

    Returns:
        The receiver with live and retained film on its points and the supply in meters per second
        at its concentration in kilograms per cubic meter on its faces. Dated input adds a
        `Received` record on the faces and a `Packet` record on a point for each packet, landed or not.
    """
    integer = bpy.types.NodeSocketInt
    receiver, scale = receiver_transform(), positive(discharge.meters_per_unit)
    frame = composed(transform(scale=scale), transform(translation=-transformed((0.0, 0.0, 0.0), receiver)))
    metric_frame = composed(frame, receiver)
    explicit = column(film.receiver_chart, integer)
    chart = switched(explicit.at("Exists", bpy.types.NodeSocketBool), Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=integer), explicit)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    surface, face = capture(placed(geometry, metric_frame), "FACE", {"Face": INDEX, "Chart": chart, "Area": area})
    site = Site(
        surface=surface,
        face=face["Face"],
        chart=face["Chart"],
        area=face["Area"],
        frame=frame,
        scale=scale,
        pitch=math("MAXIMUM", discharge.resolution, 1e-5),
        radius=positive(math("MULTIPLY", film.width, scale)),
        intake=positive(math("MULTIPLY", film.intake, scale)),
        absorption=positive(film.uptake) * clamped(column_or(film.uptake_mask, 1.0)),
        blockers=located(release.blocker, frame),
    )
    mask = switched(compare("EQUAL", release.source_mask, ""), release.source_mask, attribute)
    impacts = flown(*emitted(source, release, discharge, mask, site), release, discharge, gravity, site)
    landed, packet = Packet.arriving(impacts, discharge.events_attribute, Fate.LANDED)

    unguided, painted, stroke, dried = guided(landed, packet, film, site)
    wash = washed(painted, unguided, film, gravity, site)

    def covered(held: Expr, name: Term, coverage: Expr, /) -> Expr:
        return accumulated(held, name, film.amount * sampled_index(wash.mesh, coverage, INDEX))

    distinct = switched(compare("EQUAL", film.retained_attribute, attribute), film.retained_attribute, "")
    soaked = covered(covered(geometry, attribute, wash.peak + stroke), distinct, wash.kept + dried)

    metric_area = sampled_index(surface, site.area, INDEX, domain="FACE")
    delivered = face_delivery(surface, landed, packet.face, Load(water=packet.water, salt=packet.salt))
    timed = compare("NOT_EQUAL", discharge.feeder_events, "")
    supplied = stored(switched(site.radius > 0.0, geometry, soaked), discharge.supply_attribute, switched(timed, delivered.water, 0.0) / metric_area, domain="FACE")
    output = stored(supplied, discharge.concentration_attribute, delivered.salt / delivered.water, domain="FACE")
    received = Received(received_water=delivered.water / metric_area, received_solute=delivered.salt / metric_area).published(output, discharge.events_attribute, "FACE")
    exported = boolean_math("AND", timed, compare("NOT_EQUAL", discharge.events_attribute, ""))
    return switched(scale > 0.0, geometry, switched(exported, output, joined(received, placed(impacts, inverted(metric_frame)))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Discharge", "Film", "Release", "runoff"]
