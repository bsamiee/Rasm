"""Tools that stain a surface: what a source throws straight onto it, and what runs down it from there."""

from functools import reduce
from math import pi
from typing import Annotated, Literal

import bpy
import msgspec.structs

from rasm.materials.surfaces.inputs import Factor
from rasm.materials.weathering.events import Crossing, Fate, Load, Packet, placed_normal, Received, ZERO
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.matrices import combine_transform, invert_matrix
from rasm.nodes.expressions.textures import Noise
from rasm.nodes.expressions.values import clamp, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.expressions.zones import foreach_zone, repeat_zone
from rasm.nodes.geometry.attributes import capture_attribute, INDEX, named_attribute, POSITION
from rasm.nodes.geometry.meshes import face_corner_sum, next_edge_value, object_geometry, raycast, sample_at_nearest, self_object_transform, sum_points_on_faces, transform_geometry
from rasm.nodes.groups.functions import node_group

# --- [TYPES] ----------------------------------------------------------------------------

type Attribute = Annotated[Input, bpy.types.NodeSocketString]
type Distance = Annotated[Input[float], bpy.types.NodeSocketFloatDistance]
type Donor = Annotated[Input, bpy.types.NodeSocketObject]


class Release(msgspec.Struct, frozen=True, kw_only=True):
    """Source, path and blockers of falling water."""

    reach: Annotated[Input, bpy.types.NodeSocketVectorTranslation] = (0.0, 0.0, -1.0)
    flight_time: Annotated[Input[float], bpy.types.NodeSocketFloatTime] = 0.0
    source_mask: Attribute = ""
    feeder: Donor = None
    feeder_release: Attribute = ""
    feeder_mask: Attribute = ""
    blocker: Donor = None


class Film(msgspec.Struct, frozen=True, kw_only=True):
    """Path, spread, uptake and retention on the receiver."""

    travel: Annotated[Distance, msgspec.Meta(ge=0.0, description="Farthest a stream runs over the surface, whatever height it fell from.")] = 2.0
    holdback: Annotated[Factor, msgspec.Meta(ge=0.0, le=1.0, description="Coverage a face gathers before its water moves on.")] = 0.05
    channeling: Annotated[Input[float], msgspec.Meta(ge=1.0, le=16.0, description="Preference for the steepest way down. One shares water by slope as a sheet, more gathers it in streams.")] = 6.0
    spreading: Annotated[Factor, msgspec.Meta(ge=0.0, le=1.0, description="Share of the moving film that runs across the slope within a brush width.")] = 0.05
    rim: Annotated[Factor, msgspec.Meta(ge=0.0, le=1.0, description="Extra uptake where a wet face borders a drier one, which outlines a dried stream.")] = 0.5
    guides: Donor = None
    intake: Distance = 0.10
    width: Distance = 0.06
    support: Distance = 0.0
    migration: Distance = 0.015
    breakup: Factor = 0.25
    uptake: Annotated[Input[float], msgspec.Meta(ge=0.0, description="Share of the film the surface takes, per meter it runs.")] = 0.45
    uptake_mask: Attribute = ""
    amount: Factor = 1.0
    receiver_chart: Attribute = ""
    edge_conductivity: Factor = 1.0
    retained_attribute: Attribute = ""


class Discharge(msgspec.Struct, frozen=True, kw_only=True):
    """Rate water leaves a source at, and the attributes that pass loads on."""

    rate: Annotated[Input[float], msgspec.Meta(description="Water the whole source releases, in cubic meters per second.")] = 0.0
    concentration: Input[float] = 0.0
    feeder_discharge: Attribute = ""
    feeder_solute: Attribute = ""
    feeder_velocity: Attribute = ""
    feeder_events: Annotated[Attribute, msgspec.Meta(description="Transport prefix of dated packets to relay from the feeder.")] = ""
    events_attribute: Annotated[Attribute, msgspec.Meta(description="Prefix for delivered loads and dated first-contact packets.")] = ""
    supply_attribute: Attribute = ""
    concentration_attribute: Attribute = ""
    meters_per_unit: Input[float] = 1.0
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


def fed(release: Release, mask: Input, site: Site, /) -> tuple[Expr, Expr]:
    """Places the feeder, and finds the share of its wet ports or faces that reaches a point of the source."""
    boolean = bpy.types.NodeSocketBool
    feeder = object_geometry(release.feeder, site.frame)
    coverage = named_attribute(switch(compare("EQUAL", release.feeder_mask, ""), release.feeder_mask, mask))
    marked = compare("NOT_EQUAL", release.feeder_release, "")
    ports = Expr.of(bpy.types.GeometryNodeMeshToPoints, feeder, named_attribute(release.feeder_release, boolean) & (coverage > 0.0), None, 0.0)
    faces = Expr.of(bpy.types.GeometryNodeSeparateGeometry, feeder, coverage > 0.0, domain="FACE")
    port, wet = (Expr.of(bpy.types.GeometryNodeProximity, target, None, POSITION, target_element=element) for target, element in ((ports, "POINTS"), (faces, "FACES")))
    nearby = switch(marked, wet.at("Is Valid", boolean), port.at("Is Valid", boolean))
    wetness = switch(marked, Expr.of(bpy.types.GeometryNodeSampleNearestSurface, faces, coverage, None, wet), sample_at_nearest(ports, coverage, POSITION))
    toward = switch(marked, wet, port) - POSITION
    distance = vector_math("LENGTH", toward)
    intercepted = raycast(Expr.of(bpy.types.GeometryNodeJoinGeometry, (feeder, site.blockers)), POSITION, vector_math("SCALE", vector_math("NORMALIZE", toward), positive(distance - site.clearance)))
    present = Expr.of(bpy.types.GeometryNodeAttributeDomainSize, Expr.of(bpy.types.GeometryNodeObjectInfo, release.feeder, True, socket="Geometry"), socket="Instance Count", component="INSTANCES")
    return feeder, switch(present > 0.0, 1.0, clamp(wetness) * (distance < site.intake) * (nearby & ~intercepted))


def openings(source: Input, mask: Input, site: Site, /) -> tuple[Expr, Expr, Expr]:
    """Samples the faces, loose edges and loose vertices of a source, with the open area and the whole area each sample stands for."""
    integer, spot = bpy.types.NodeSocketInt, site.pitch**2.0
    donor = object_geometry(source, site.frame)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    start = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=bpy.types.NodeSocketVector)
    length = vector_math("DISTANCE", start, start.at("Position 2", bpy.types.NodeSocketVector))
    loose_edge = Expr.of(bpy.types.GeometryNodeInputMeshEdgeNeighbors, socket="Face Count", socket_type=integer) < 1
    loose_vertex = Expr.of(bpy.types.GeometryNodeInputMeshVertexNeighbors, socket="Vertex Count", socket_type=integer) < 1
    large, whole = area > 4.0 * spot, ".runoff_aperture"
    scattered = Expr(
        kind=bpy.types.GeometryNodeDistributePointsOnFaces, inputs=(("Mesh", donor), ("Selection", large), ("Density", 1.0 / spot)), socket="Points", socket_type=bpy.types.NodeSocketGeometry
    )
    parts = (("FACE", area, ~large, "FACES"), ("EDGE", length * site.pitch, loose_edge, "EDGES"), ("POINT", spot, loose_vertex, "VERTICES"))
    stored = ((Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, donor, None, whole, share, domain=domain), selection, mode) for domain, share, selection, mode in parts)
    ports = (Expr.of(bpy.types.GeometryNodeMeshToPoints, mesh, selection, None, 0.0, mode=mode) for mesh, selection, mode in stored)
    samples = Expr.of(bpy.types.GeometryNodeJoinGeometry, (Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, scattered, None, whole, spot), *ports))
    return samples, clamp(named_attribute(mask, default=1.0)) * named_attribute(whole), named_attribute(whole)


def emitted(source: Input, release: Release, discharge: Discharge, mask: Input, site: Site, /) -> tuple[Expr, Packet]:
    """Emits the stated discharge over the openings of a source, or relays the outlets or dated packets of a feeder."""
    feeder, reached = fed(release, mask, site)
    samples, opened, whole = openings(source, release.source_mask, site)
    dose = opened * reached
    water = positive(discharge.rate) * dose / Expr.of(bpy.types.GeometryNodeAttributeStatistic, samples, None, opened, socket="Sum")
    stated, given = capture_attribute(
        samples, "POINT", Packet(water=water, salt=water * positive(discharge.concentration), share=dose / Expr.of(bpy.types.GeometryNodeAttributeStatistic, samples, None, whole, socket="Sum"))
    )
    drained, carried = (positive(named_attribute(name)) for name in (discharge.feeder_discharge, discharge.feeder_solute))
    relay, sent = capture_attribute(feeder, "EDGE", Packet(water=drained, salt=carried, launch=named_attribute(discharge.feeder_velocity, bpy.types.NodeSocketVector)))
    waiting, dated = Packet.arriving(feeder, discharge.feeder_events, Fate.RELEASED)
    timed, relayed = (compare("NOT_EQUAL", name, "") for name in (discharge.feeder_events, discharge.feeder_discharge))

    def supplied(manual: Input, outlet: Input, due: Input, /) -> Expr:
        return switch(timed, switch(relayed, manual, outlet), due)

    emitters = supplied(
        Expr.of(bpy.types.GeometryNodeSeparateGeometry, stated, given.share > 0.0), Expr.of(bpy.types.GeometryNodeMeshToPoints, relay, sent.water > 0.0, None, 0.0, mode="EDGES"), waiting
    )
    records = map(msgspec.structs.asdict, (given, sent, dated))
    load = Packet(**{name: supplied(*terms) for name, *terms in zip(Packet.__struct_fields__, *(record.values() for record in records), strict=True)})
    share = switch(timed | relayed, load.share, load.water / Expr.of(bpy.types.GeometryNodeAttributeStatistic, emitters, None, load.water, socket="Sum"))
    return capture_attribute(emitters, "POINT", msgspec.structs.replace(load, share=share))


def flown(emitters: Expr, packet: Packet, release: Release, discharge: Discharge, gravity: Input, site: Site, /) -> Expr:
    """Casts every emitter along its fall and returns its packet where the fall ends."""
    duration, position = positive(release.flight_time), bpy.types.NodeSocketVector
    bend = vector_math("SCALE", gravity, 0.5 * duration * duration)
    divisions = Expr.of(bpy.types.FunctionNodeFloatToInt, math("MAXIMUM", 1.0, math("SQRT", vector_math("LENGTH", bend) / (4.0 * site.clearance))), rounding_mode="CEILING")
    timed, relayed, moving = (compare("NOT_EQUAL", name, "") for name in (discharge.feeder_events, discharge.feeder_discharge, discharge.feeder_velocity))
    launched = (duration > 0.0) & (timed | (relayed & moving))
    displacement = switch(launched, vector_math("SCALE", release.reach, site.scale) - bend, vector_math("SCALE", packet.launch, duration))

    def cast(step: Expr, held: Flight) -> Flight:
        a, b = step / divisions, (step + 1.0) / divisions
        start = POSITION + vector_math("SCALE", displacement + vector_math("SCALE", bend, a), a)
        offset = vector_math("SCALE", displacement + vector_math("SCALE", bend, a + b), b - a)
        hit, shield = (raycast(target, start, offset, site.face) for target in (site.surface, site.blockers))
        nearer = compare("LESS_EQUAL", shield.at("Hit Distance"), hit.at("Hit Distance"))
        blocked = shield & (~hit | nearer)
        stops = hit | shield
        ends = stops | compare("GREATER_EQUAL", step + 1.0, divisions)
        distance = switch(blocked, hit.at("Hit Distance"), shield.at("Hit Distance"))
        place = switch(stops, start + offset, switch(blocked, hit.at("Hit Position", position), shield.at("Hit Position", position)))
        arrived = msgspec.structs.replace(
            packet,
            fate=switch(blocked, switch(hit, Fate.LOST.value, Fate.LANDED.value), Fate.BLOCKED.value),
            face=hit.at("Attribute", bpy.types.NodeSocketInt),
            start=packet.start + duration * (a + (b - a) * switch(stops, 1.0, distance / vector_math("LENGTH", offset))),
        )
        fallen = Expr.of(bpy.types.GeometryNodeSeparateGeometry, held.falling, ends)
        landing = Expr.of(bpy.types.GeometryNodeSetPosition, arrived.published(fallen, discharge.events_attribute, "POINT"), None, place)
        return Flight(falling=fallen.at("Inverted"), ended=Expr.of(bpy.types.GeometryNodeJoinGeometry, (held.ended, landing)))

    return repeat_zone(divisions, Flight(falling=emitters, ended=Expr.of(bpy.types.GeometryNodeSeparateGeometry, emitters, False)), cast).ended


# --- [SURFACE]


def guided(landed: Expr, packet: Packet, film: Film, site: Site, /) -> tuple[Expr, Expr, Expr, Expr]:
    """Divides each landing among the guide curves in reach, and returns what no guide took and the receiver with the wet and the dried part of the strokes the rest paints."""
    support = switch(compare("GREATER_THAN", film.support, 0.0), site.radius * 0.5, film.support * site.scale)
    cyclic = Expr.of(bpy.types.GeometryNodeInputSplineCyclic, socket_type=bpy.types.NodeSocketBool)
    bore = Expr.of(bpy.types.GeometryNodeInputRadius)
    routes = Expr.of(bpy.types.GeometryNodeSeparateGeometry, object_geometry(film.guides, site.frame), ~cyclic, domain="CURVE")
    head = Expr(kind=bpy.types.GeometryNodeSampleCurve, inputs=(("Curves", routes), ("Curve Index", INDEX), ("Value", bore)), socket="Position", socket_type=bpy.types.NodeSocketVector)
    foot = Expr.of(bpy.types.GeometryNodeProximity, site.surface, None, head)
    entrance = Inlet(
        position=foot, chart=Expr.of(bpy.types.GeometryNodeSampleNearestSurface, site.surface, site.chart, None, foot), opening=positive(head.at("Value")) * (foot.at("Distance") < support)
    )
    impact = Inlet(position=POSITION, chart=Expr.of(bpy.types.GeometryNodeSampleIndex, site.surface, site.chart, packet.face, domain="FACE"), opening=ZERO + 1.0)

    def taken(landing: Inlet, guide: Inlet) -> Expr:
        distance = vector_math("DISTANCE", landing.position, guide.position)
        return compare("EQUAL", landing.chart, guide.chart) * guide.opening * clamp(1.0 - distance / site.intake) * (distance < site.intake)

    def total(geometry: Expr, share: Expr, domain: Literal["CURVE", "POINT"]) -> tuple[Expr, dict[str, Expr]]:
        return Expr.of(bpy.types.GeometryNodeAttributeStatistic, geometry, None, share, socket="Sum", domain=domain), {}

    split = foreach_zone(landed, impact, lambda _, _element, landing: total(routes, taken(landing, entrance), "CURVE"))
    fed_curves = foreach_zone(routes, entrance, lambda _, _element, guide: total(split.geometry, packet.share * taken(impact, guide) / split.main, "POINT"), domain="CURVE")
    unguided = sum_points_on_faces(site.surface, split.geometry, packet.face, packet.share * compare("LESS_EQUAL", split.main, 0.0))

    arc = Expr.of(bpy.types.GeometryNodeSplineParameter, socket="Length")
    curves, track = capture_attribute(Expr.of(bpy.types.GeometryNodeSeparateGeometry, fed_curves.geometry, fed_curves.main > 0.0, domain="CURVE"), "POINT", {"Arc": arc, "Load": fed_curves.main})
    points = Expr(kind=bpy.types.GeometryNodeCurveToPoints, members={"mode": "LENGTH"}, inputs=(("Curve", curves), ("Length", site.pitch)), socket="Points", socket_type=bpy.types.NodeSocketGeometry)
    feet = Expr.of(bpy.types.GeometryNodeProximity, site.surface, None, POSITION)
    ground = {"Position": feet, "Chart": Expr.of(bpy.types.GeometryNodeSampleNearestSurface, site.surface, site.chart, None, feet), "Radius": bore}
    points, path = capture_attribute(points, "POINT", ground, selection=feet.at("Distance") < support)
    trail = Expr.of(bpy.types.GeometryNodeSetPosition, Expr.of(bpy.types.GeometryNodeSeparateGeometry, points, path["Radius"] > 0.0), None, path["Position"])
    near = Expr.of(bpy.types.GeometryNodeProximity, trail, path["Chart"], POSITION, site.chart, target_element="POINTS")
    travelled, rate, width = (sample_at_nearest(trail, field, near) for field in (track["Arc"], track["Load"], path["Radius"]))
    stroke = rate * near.at("Is Valid", bpy.types.NodeSocketBool) * clamp(1.0 - (near.at("Distance") / (site.radius * width)) ** 2.0) ** 2.0
    wet = math("EXPONENT", -site.absorption * travelled)
    surface, painted = capture_attribute(site.surface, "CORNER", {"Wet": stroke * wet, "Dried": stroke * (1.0 - wet)})
    return unguided, surface, painted["Wet"], painted["Dried"]


def washed(mesh: Expr, arrivals: Expr, film: Film, gravity: Input, site: Site, /) -> Wash:
    """Runs water from face to face in streams.

    Each face holds back a film, passes the rest on as fast as its slopes allow and mostly down the
    steepest, and keeps what it absorbs, more along the edge of a stream. Coverage times area is
    the same before and after every step, so a stream keeps its water over faces of any size.

    Returns:
        The mesh with the coverage that ran over each face and the coverage it kept.
    """
    own, down = Expr.of(bpy.types.GeometryNodeFaceOfCorner, INDEX), vector_math("NORMALIZE", gravity)
    mesh, crossing = Crossing.captured(mesh, site.chart)
    center, beside, middle = Expr.of(bpy.types.GeometryNodeFieldAtIndex, POSITION, own, domain="FACE"), crossing.facing(POSITION), next_edge_value(POSITION)
    distance = vector_math("DISTANCE", center, middle) + vector_math("DISTANCE", middle, beside)
    spacing = Expr.of(bpy.types.GeometryNodeAttributeStatistic, mesh, crossing.shared, distance, socket="Mean", domain="CORNER")
    stride = switch(spacing > 0.0, site.pitch, math("MINIMUM", site.pitch, spacing))

    variation = (2.0 * Noise(detail=1.0, scale=1.0).node(middle / (2.0 * site.radius)) - 1.0) * clamp(film.breakup)
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    drift = variation * positive(film.migration) * site.scale / (distance + site.radius)
    level = vector_math("CROSS_PRODUCT", down, Expr.of(bpy.types.GeometryNodeFieldAtIndex, normal, own, domain="FACE"))
    grade = vector_math("DOT_PRODUCT", down + vector_math("SCALE", level, drift), (beside - center) / distance)
    slope, brush = positive(grade), site.radius * (1.0 + 0.5 * variation)
    width = crossing.shared * next_edge_value(positive(film.edge_conductivity)) * clamp(stride / distance) * math("MINIMUM", site.area, crossing.facing(site.area))
    sideways = clamp(film.spreading) * brush / (brush + distance) * positive(1.0 - abs(grade))
    mesh, way = capture_attribute(mesh, "CORNER", {"Slope": width * slope, "Pull": width * slope ** math("MAXIMUM", film.channeling, 1.0), "Sideways": width * sideways})
    downhill, pull, across = (Expr.of(bpy.types.GeometryNodeAccumulateField, way[name], own, socket="Total", domain="CORNER") for name in ("Slope", "Pull", "Sideways"))
    running = (way["Pull"] / pull * downhill + way["Sideways"]) / math("MAXIMUM", 1.0, (downhill + across) / site.area)
    mesh, way = capture_attribute(mesh, "CORNER", {"Running": running})
    arrived = arrivals * (pi * site.radius**2.0) / site.area
    mesh, face = capture_attribute(mesh, "FACE", {"Uptake": 1.0 - math("EXPONENT", -site.absorption * stride), "Arrived": arrived})

    def advanced(_: Expr, held: Wash) -> Wash:
        passed = way["Running"] * positive(held.moving - clamp(film.holdback))
        mesh, coat = capture_attribute(held.mesh, "FACE", {"Film": positive(held.moving - face_corner_sum(crossing.net(passed)) / site.area)})
        wet, wet_beside = coat["Film"], crossing.facing(coat["Film"])
        border = clamp(0.5 * face_corner_sum(crossing.shared * positive(wet - wet_beside) / (wet + wet_beside)))
        kept = wet * clamp(face["Uptake"] * (1.0 + clamp(film.rim) * border))
        mesh, left = capture_attribute(mesh, "FACE", {"moving": wet - kept, "peak": math("MAXIMUM", held.peak, wet - kept), "kept": held.kept + kept})
        return Wash(mesh=mesh, **left)

    steps = Expr.of(bpy.types.FunctionNodeFloatToInt, positive(film.travel * site.scale) / stride, rounding_mode="CEILING")
    return repeat_zone(steps, Wash(mesh=mesh, moving=face["Arrived"], peak=face["Arrived"], kept=ZERO), advanced)


# --- [GROUPS]


def accumulated(geometry: Expr, attribute: Input, coverage: Expr, /) -> Expr:
    """Covers part of what an attribute leaves bare."""
    return Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, geometry, None, attribute, mix(clamp(coverage), named_attribute(attribute), 1.0))


@node_group(bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.deposit"})
def deposition(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Annotated[Input, bpy.types.NodeSocketObject],
    reach: Annotated[Input, bpy.types.NodeSocketVectorTranslation],
    attribute: Annotated[Input, bpy.types.NodeSocketString],
    *,
    blocker: Annotated[Input, bpy.types.NodeSocketObject] = None,
    source_mask: Annotated[Input, bpy.types.NodeSocketString] = "",
    amount: Annotated[Input[float], bpy.types.NodeSocketFloatFactor] = 1.0,
    falloff: Annotated[Input[float], bpy.types.NodeSocketFloatFactor] = 0.0,
    incidence: Annotated[Input[float], bpy.types.NodeSocketFloatFactor] = 0.0,
) -> Expr:
    """Accumulate directional exposure with source masking, occlusion and optional receiving incidence."""
    receiver = self_object_transform()
    frame = combine_transform(translation=-(receiver @ (0.0, 0.0, 0.0)))
    offset = vector_math("SCALE", reach, -1.0)
    position = frame @ receiver @ POSITION
    hit = raycast(object_geometry(source, frame), position, offset, named_attribute(source_mask, default=1.0))
    shield = raycast(object_geometry(blocker, frame), position, offset, INDEX)
    visible = hit & (~shield | (shield.at("Hit Distance") > hit.at("Hit Distance") * (1.0 - 1e-5)))
    facing = clamp(vector_math("DOT_PRODUCT", vector_math("NORMALIZE", placed_normal(receiver, "Normal")), vector_math("NORMALIZE", offset)))
    received = clamp(amount) * clamp(hit.at("Attribute")) * (1.0 - clamp(falloff) * hit.at("Hit Distance") / vector_math("LENGTH", offset))
    return accumulated(geometry, attribute, switch(visible, 0.0, received * mix(incidence, 1.0, facing)))


@node_group(bpy.types.GeometryNodeTree, members={"is_tool": True, "is_modifier": True, "is_type_mesh": True, "is_mode_object": True, "node_tool_idname": "geometry.runoff"})
def runoff(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    source: Donor,
    gravity: Annotated[Input, bpy.types.NodeSocketVector],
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
    receiver, scale = self_object_transform(), positive(discharge.meters_per_unit)
    frame = combine_transform(scale=scale) @ combine_transform(translation=-(receiver @ (0.0, 0.0, 0.0)))
    metric_frame = frame @ receiver
    explicit = named_attribute(film.receiver_chart, integer)
    chart = switch(explicit.at("Exists", bpy.types.NodeSocketBool), Expr.of(bpy.types.GeometryNodeInputMeshIsland, socket_type=integer), explicit)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area")
    surface, face = capture_attribute(transform_geometry(geometry, metric_frame), "FACE", {"Face": INDEX, "Chart": chart, "Area": area})
    site = Site(
        surface=surface,
        face=face["Face"],
        chart=face["Chart"],
        area=face["Area"],
        frame=frame,
        scale=scale,
        pitch=math("MAXIMUM", discharge.resolution, 1e-5),
        radius=positive(film.width * scale),
        intake=positive(film.intake * scale),
        absorption=positive(film.uptake) * clamp(named_attribute(film.uptake_mask, default=1.0)),
        blockers=object_geometry(release.blocker, frame),
    )
    mask = switch(compare("EQUAL", release.source_mask, ""), release.source_mask, attribute)
    impacts = flown(*emitted(source, release, discharge, mask, site), release, discharge, gravity, site)
    landed, packet = Packet.arriving(impacts, discharge.events_attribute, Fate.LANDED)

    unguided, painted, stroke, dried = guided(landed, packet, film, site)
    wash = washed(painted, unguided, film, gravity, site)

    def covered(held: Expr, name: Input, coverage: Expr, /) -> Expr:
        return accumulated(held, name, film.amount * Expr.of(bpy.types.GeometryNodeSampleIndex, wash.mesh, coverage, INDEX))

    distinct = switch(compare("EQUAL", film.retained_attribute, attribute), film.retained_attribute, "")
    soaked = covered(covered(geometry, attribute, wash.peak + stroke), distinct, wash.kept + dried)

    metric_area = Expr.of(bpy.types.GeometryNodeSampleIndex, surface, site.area, INDEX, domain="FACE")
    delivered = sum_points_on_faces(surface, landed, packet.face, Load(water=packet.water, salt=packet.salt))
    timed = compare("NOT_EQUAL", discharge.feeder_events, "")
    rates = ((discharge.supply_attribute, switch(timed, delivered.water, 0.0) / metric_area), (discharge.concentration_attribute, delivered.salt / delivered.water))
    output = reduce(lambda held, rate: Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, held, None, *rate, domain="FACE"), rates, switch(site.radius > 0.0, geometry, soaked))
    received = Received(received_water=delivered.water / metric_area, received_solute=delivered.salt / metric_area).published(output, discharge.events_attribute, "FACE")
    exported = timed & compare("NOT_EQUAL", discharge.events_attribute, "")
    return switch(scale > 0.0, geometry, switch(exported, output, Expr.of(bpy.types.GeometryNodeJoinGeometry, (received, transform_geometry(impacts, invert_matrix(metric_frame))))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Discharge", "Film", "Release", "deposition", "runoff"]
