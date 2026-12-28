"""Water and one species it dissolves on the faces of a mesh: how they run, soak in, dry and pass on under a name."""

from collections.abc import Callable
from functools import reduce
from math import cos, radians
from typing import Annotated, Self, TYPE_CHECKING

import bpy
import msgspec.structs

from rasm.materials.forming.fields import Amount, in_meters, Length, Share
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.values import clamp, combine_transform, combine_xyz, Expr, Input, invert_matrix, math, positive, transform_direction, vector_math
from rasm.nodes.expressions.zones import mapped, repeat_zone
from rasm.nodes.geometry.fields import capture_attribute, EdgeFaces, face_corner_sum, INDEX, named_attribute, next_edge_value, POSITION, self_object_transform, shader_attribute, sum_points_on_faces
from rasm.nodes.groups.definitions import node_group

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Seconds = Annotated[Input[float], bpy.types.NodeSocketFloatTimeAbsolute, msgspec.Meta(ge=0.0)]

# --- [CONTROLS]


class Flow(msgspec.Struct, frozen=True, kw_only=True):
    """Forces on the film and how freely it moves."""

    gravity: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Acceleration in the world", extra={"unit": "m/s2"})] = (0.0, 0.0, -9.80665)
    meters_per_unit: Annotated[Amount, msgspec.Meta(description="Meters in one unit of the scene")] = 1.0
    viscosity: Annotated[Amount, msgspec.Meta(description="Kinematic viscosity", extra={"unit": "m2/s"})] = 1.0e-6
    permeability: Annotated[Share, msgspec.Meta(description="How freely a face lets water pass, 0 where it stays as it landed")] = 1.0
    edge_conductivity: Annotated[Share, msgspec.Meta(description="How freely an edge between two faces does, 0 for a barrier")] = 1.0
    chart: Annotated[int | Expr, bpy.types.NodeSocketInt, msgspec.Meta(description="Part of the mesh a face belongs to. Water stays within one")] = 0
    outlet: Annotated[Share, msgspec.Meta(description="How freely water leaves over an open edge, 0 where it is sealed")] = 1.0


class Wetting(msgspec.Struct, frozen=True, kw_only=True):
    """Contact between film and surface."""

    surface_tension: Annotated[Amount, msgspec.Meta(description="Surface tension over the density of the liquid", extra={"unit": "m3/s2"})] = 7.28e-5
    depth: Annotated[Length, msgspec.Meta(description="Depth of a film that covers half of the relief, 0 for contact everywhere")] = 5.0e-5
    affinity: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="Cosine of the contact angle")] = cos(radians(40.0))
    contact_hysteresis: Annotated[Amount, msgspec.Meta(description="Cosine of the receding angle less that of the advancing one. 0 spreads water as a sheet, more holds it in streams")] = cos(
        radians(20.0)
    ) - cos(radians(60.0))
    pinning_depth: Annotated[Length, msgspec.Meta(description="Film that stays where it is, held by fine texture")] = 0.0


class Pores(msgspec.Struct, frozen=True, kw_only=True):
    """Water the body takes up."""

    pore_capacity: Annotated[Length, msgspec.Meta(description="Depth of water that fills the pores")] = 0.0015
    sorptivity: Annotated[Amount, msgspec.Meta(description="Depth taken up in the first second, growing with the root of time", extra={"unit": "m/s0.5"})] = 0.00012
    uptake_rate: Annotated[Amount, msgspec.Meta(description="Share of the room left that fills in a second after that", extra={"unit": "1/s"})] = 0.002
    pore_drying: Annotated[Amount, msgspec.Meta(description="Share of the water in the pores that dries in a second, its salt left at the face", extra={"unit": "1/s"})] = 0.00002


class Solute(msgspec.Struct, frozen=True, kw_only=True):
    """Salt, lime or metal the water carries."""

    concentration: Annotated[Amount, msgspec.Meta(description="Carried by the rain", extra={"unit": "kg/m3"})] = 0.4
    solubility: Annotated[Amount, msgspec.Meta(description="Most that water holds", extra={"unit": "kg/m3"})] = 200.0
    dissolution_rate: Annotated[Amount, msgspec.Meta(description="Share of the crystals that wetted water takes back in a second", extra={"unit": "1/s"})] = 0.02


# --- [ATTRIBUTES]


class Stored(msgspec.Struct, frozen=True, kw_only=True):
    """Record whose fields are attributes under one prefix, numbers unless their type names another socket."""

    @classmethod
    def read(cls, field: Callable[[str, type[bpy.types.NodeSocket]], Expr], /) -> Self:
        """Reads every field by name and socket type, whichever tree the reader works in."""
        return cls(**{held.name: field(held.name, next(iter(getattr(held.type, "__metadata__", ())), bpy.types.NodeSocketFloat)) for held in msgspec.structs.fields(cls)})

    @classmethod
    def under(cls, prefix: Input, /) -> Self:
        """Reads the fields stored under a prefix in the receiving geometry context, zero where it lacks them."""
        return cls.read(lambda name, kind: named_attribute(prefixed(prefix, name), kind))

    @classmethod
    def shaded(cls, prefix: str, /) -> Self:
        """Reads the fields stored under a prefix in a shader, zero where a mesh lacks them."""
        return cls.read(lambda name, kind: shader_attribute(f"{prefix}_{name}", kind))

    def published(self, geometry: Expr, prefix: Input, domain: "rna_enums.AttributeDomainItems", /) -> Expr:
        """Stores the fields under a prefix on a geometry domain."""
        rows = msgspec.structs.asdict(self).items()
        return reduce(lambda held, row: Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, held, None, prefixed(prefix, row[0]), row[1], domain=domain), rows, geometry)


class Load(Stored, frozen=True, kw_only=True):
    """Water and the salt in it: cubic meters and kilograms, or either per second or per square meter."""

    water: Expr
    salt: Expr

    def each(self, apply: Callable[[Expr], Expr], /) -> "Load":
        """Applies one operation to water and salt."""
        return Load(water=apply(self.water), salt=apply(self.salt))


class Packet(Load, frozen=True, kw_only=True):
    """Load on its way from a start on for a duration in seconds, with the velocity in meters per second it left an edge at, or the face it arrives on, counted from 1."""

    start: Expr
    duration: Expr
    launch: Annotated[Expr, bpy.types.NodeSocketVector] = combine_xyz()
    face: Annotated[Expr, bpy.types.NodeSocketInt] = Expr.of(bpy.types.FunctionNodeInputInt, socket_type=bpy.types.NodeSocketInt)


class Contents(Stored, frozen=True, kw_only=True):
    """What a face holds: depths in meters, loadings in kilograms per square meter, seconds of contact, and the way and speed of its film."""

    film: Expr
    pore_water: Expr
    dissolved: Expr
    residue: Expr
    pore_solute: Expr
    contact: Expr
    direction: Annotated[Expr, bpy.types.NodeSocketVector] = combine_xyz()
    velocity: Expr = math("ADD", 0.0, 0.0)


class Exposed(Contents, frozen=True, kw_only=True):
    """Contents with the filled share of the pores."""

    absorbed: Expr


class Budget(Stored, frozen=True, kw_only=True):
    """What reached and left a face in the last interval, for each square meter of its area."""

    received_water: Expr
    received_salt: Expr
    released_water: Expr
    released_salt: Expr
    evaporated_water: Expr


# --- [FACES]


class Face(msgspec.Struct, frozen=True, kw_only=True):
    """Face in meters, with the pressure gravity puts on a film of unit depth and the ease it moves with."""

    area: Expr
    normal: Expr
    center: Expr
    pressure: Expr
    mobility: Expr


class Crossing(msgspec.Struct, frozen=True, kw_only=True):
    """Way out of a face over the edge that follows each of its corners."""

    beside: Expr
    opposite: Expr
    shared: Expr
    boundary: Expr

    @classmethod
    def captured(cls, mesh: Input, chart: Input, /) -> tuple[Expr, "Crossing"]:
        """Finds the face beside each corner's edge and the corner it meets there, shared where both faces lie in one chart."""
        edges = EdgeFaces.of(chart)
        forward = compare("EQUAL", INDEX, next_edge_value(edges.first))
        beside, opposite = (switch(forward, next_edge_value(before), next_edge_value(after)) for before, after in ((edges.left, edges.right), (edges.first, edges.second)))
        return capture_attribute(mesh, "CORNER", cls(beside=beside, opposite=opposite, shared=next_edge_value(edges.shared), boundary=next_edge_value(edges.boundary)))

    def facing(self, value: Input, /) -> Expr:
        """Reads a face field on the other side."""
        return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, self.beside, domain="FACE")

    def across(self, value: Input, /) -> Expr:
        """Reads a corner field as the face on the other side states it."""
        return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, self.opposite, domain="CORNER")

    def net(self, leaving: Expr, /) -> Expr:
        """Takes what enters over shared edges from what leaves, so whatever one face gives another receives."""
        return leaving - self.shared * self.across(leaving)


class Way(msgspec.Struct, frozen=True, kw_only=True):
    """Edge a face meets after each of its corners, with the pull, rise and resistance a film meets on its way out."""

    outward: Expr
    lever: Expr
    length: Expr
    fall: Expr
    crest: Expr
    conductance: Expr
    coupling: Expr
    hysteresis: Expr


class March(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh with the stock of its faces and what crossed them so far, and the packets that ran off it."""

    mesh: Expr
    stock: Contents
    budget: Budget
    packets: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.GeometryNodeTree)
def transport(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    rain: Annotated[Amount, msgspec.Meta(description="Depth a place takes in a second while the rain lasts", extra={"unit": "m/s"})] = 0.0,
    *,
    arrivals: Annotated[Expr | None, bpy.types.NodeSocketGeometry, msgspec.Meta(description="Points under Arriving, each a `Packet` for one face")] = None,
    arriving: Annotated[Input, bpy.types.NodeSocketString] = "arriving",
    earlier: Annotated[Expr | None, bpy.types.NodeSocketGeometry, msgspec.Meta(description="The same faces as an earlier interval left them. Empty starts dry")] = None,
    attribute: Annotated[Input, bpy.types.NodeSocketString] = "water",
    begin: Seconds = 0.0,
    time: Seconds = 1.0,
    rain_time: Seconds = 1.0,
    wet_time: Annotated[Seconds, msgspec.Meta(description="Time in which water still arrives. Each step after it lasts a fiftieth longer than the one before, as the mesh dries")] = 1.0,
    step: Seconds = 1.0,
    evaporation: Annotated[Amount, msgspec.Meta(description="Depth a wetted face loses in a second", extra={"unit": "m/s"})] = 0.0,
    flow: Flow = Flow(),
    wetting: Wetting = Wetting(),
    pores: Pores = Pores(),
    solute: Solute = Solute(),
) -> Expr:
    """Lets an interval pass over a wet mesh, water and salt conserved.

    Use shape-regular faces that resolve the relief water runs by, triangulating
    nonplanar polygons. Adjacent faces exchange water across their shared
    conormal, including folded surfaces. Nonmanifold edges are sealed.
    Contact angle, texture depth, pores and gravity can vary over the mesh.

    Returns:
        Mesh whose faces hold an `Exposed` and a `Budget` record under the prefix, with a point for each
        step and open edge water ran over, which holds it as a `Packet`.
    """
    unit = positive(flow.meters_per_unit)
    wetting, pores, frame = in_meters(wetting, unit), in_meters(pores, unit), combine_transform(scale=unit) @ self_object_transform()
    inverse, determinant = invert_matrix(frame), Expr.of(bpy.types.FunctionNodeMatrixDeterminant, frame)

    # --- [GEOMETRY]

    covector = transform_direction(
        Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector),
        Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverse, socket_type=bpy.types.NodeSocketMatrix),
    )
    area, normal = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea) * abs(determinant) * vector_math("LENGTH", covector), vector_math("NORMALIZE", covector)
    pressure, mobility = positive(-vector_math("DOT_PRODUCT", flow.gravity, normal)), (area > 0.0) * positive(flow.permeability) / positive(flow.viscosity)
    held = Face(area=area, normal=normal, center=transform_direction(POSITION, frame), pressure=pressure, mobility=mobility)
    touched = msgspec.structs.replace(mapped(wetting, positive), affinity=clamp(wetting.affinity, -1.0, 1.0))
    falling = Load(water=positive(rain), salt=positive(rain) * positive(solute.concentration))
    mesh, (face, contact, pores, solute, falling) = capture_attribute(geometry, "FACE", (held, touched, mapped(pores, positive), mapped(solute, positive), falling))
    mesh, crossing = Crossing.captured(mesh, flow.chart)

    start = transform_direction(POSITION, frame)
    span = Expr.of(bpy.types.GeometryNodeFieldAtIndex, start, Expr.of(bpy.types.GeometryNodeOffsetCornerInFace, INDEX, 1), domain="CORNER") - start
    axis, length = vector_math("NORMALIZE", span), vector_math("LENGTH", span)
    outward = vector_math("NORMALIZE", vector_math("CROSS_PRODUCT", vector_math("SCALE", axis, math("SIGN", determinant)), face.normal))
    lever = start + span * 0.5 - face.center
    reach = abs(vector_math("DOT_PRODUCT", lever, outward))
    open_way = (face.mobility > 0.0) * switch(crossing.shared, 1.0, crossing.facing(face.mobility) > 0.0)
    joining = open_way * crossing.shared * next_edge_value(positive(flow.edge_conductivity))
    leaving = open_way * crossing.boundary * next_edge_value(positive(flow.outlet))
    resistance = reach / face.mobility + crossing.shared * crossing.across(reach) / crossing.facing(face.mobility)
    fall = vector_math("DOT_PRODUCT", flow.gravity, outward)
    ways = Way(
        outward=outward,
        lever=lever - vector_math("PROJECT", lever, face.normal),
        length=length,
        fall=fall,
        crest=-fall * reach,
        conductance=(joining + leaving) * length / (3.0 * resistance),
        coupling=joining * length / (reach + crossing.across(reach)),
        hysteresis=next_edge_value(positive(wetting.contact_hysteresis)),
    )
    mesh, way = capture_attribute(mesh, "CORNER", ways)
    beside = crossing.facing(face.normal)
    fold = crossing.shared * 0.5 * way.length * math("ARCTAN2", vector_math("DOT_PRODUCT", beside, way.outward), vector_math("DOT_PRODUCT", face.normal, beside))
    mesh, capillary = capture_attribute(mesh, "FACE", {"Damping": face_corner_sum(way.coupling) / face.area, "Curvature": face_corner_sum(fold) / face.area})
    own, edges = Expr.of(bpy.types.GeometryNodeFaceOfCorner, INDEX), EdgeFaces.of(flow.chart)
    mesh, rim = capture_attribute(mesh, "EDGE", {"Corner": edges.first, "Open": edges.boundary})

    # --- [STEPS]

    growth, packet, wet = 1.02, Packet.under(arriving), math("MINIMUM", positive(wet_time), positive(time))
    rest = positive(time) - wet
    even, later = (
        Expr.of(bpy.types.FunctionNodeFloatToInt, count, rounding_mode="CEILING") for count in (wet / positive(step), math("LOGARITHM", 1.0 + rest * (growth - 1.0) / positive(step), growth))
    )
    first = rest * (growth - 1.0) / (growth**later - 1.0)
    pouring = Expr.of(bpy.types.GeometryNodeAttributeDomainSize, arrivals, socket="Point Count", component="POINTCLOUD") > 0

    def fraction(rate: Input[float], seconds: Expr) -> Expr:
        return 1.0 - math("EXPONENT", -seconds * rate)

    def wetted(depth: Expr) -> Expr:
        return depth / (depth + contact.depth)

    def crossed(work: Expr, depth: Expr, elapsed: Expr) -> tuple[Expr, Expr]:
        """Moves the film by the head that overcomes contact hysteresis.

        A shared edge damps changes of head on both faces. An open edge drains a fraction of the passing film
        per second, applied to what remains at the end of the step so a long step cannot empty the face twice.

        Returns:
            Mesh and discharge in cubic meters per second over the edge after each corner.
        """
        mobile, relief = positive(depth - contact.pinning_depth), depth + contact.depth
        adhesion = contact.affinity * contact.depth / relief**2.0
        laplacian = face_corner_sum(way.coupling * (crossing.facing(depth) - depth)) / face.area
        bend, bound = capillary["Curvature"] - laplacian - adhesion, 2.0 * (capillary["Damping"] + abs(adhesion) / relief)
        heads = {"Potential": depth * face.pressure + bend * contact.surface_tension, "Slope": (face.pressure + bound * contact.surface_tension) / face.area}
        work, film = capture_attribute(work, "FACE", heads)

        head = film["Potential"] - crossing.shared * crossing.facing(film["Potential"]) - crossing.net(way.crest)
        resisted = way.hysteresis * contact.surface_tension * abs(wetted(depth) - crossing.shared * crossing.facing(wetted(depth)))
        excess = positive(head - resisted / math("MAXIMUM", mobile, contact.depth))
        passing = switch(way.crest > 0.0, mobile, positive(mobile - way.crest / face.pressure) * (face.pressure > 0.0))
        mobility = way.conductance * passing**3.0 * (excess > 0.0)
        demand = mobility * excess
        rate = demand / (passing * face.area)
        stiffness = switch(crossing.shared, rate, mobility * (film["Slope"] + crossing.facing(film["Slope"])) + 3.0 * rate)
        work, asked = capture_attribute(work, "CORNER", {"Demand": demand, "Stiffness": stiffness})
        work, damped = capture_attribute(work, "FACE", {"Rate": face_corner_sum(asked["Stiffness"] + crossing.shared * crossing.across(asked["Stiffness"]))})
        work, slowed = capture_attribute(work, "CORNER", {"Flux": asked["Demand"] / (1.0 + elapsed * math("MAXIMUM", damped["Rate"], crossing.shared * crossing.facing(damped["Rate"])))})
        demanded = Expr.of(bpy.types.GeometryNodeAccumulateField, slowed["Flux"], own, socket="Total", domain="CORNER")
        return work, slowed["Flux"] * math("MINIMUM", 1.0, mobile * face.area / (elapsed * demanded))

    def thrown(discharge: Expr, drift: Expr) -> Expr:
        """Finds how fast water leaves over an edge, by its discharge and whatever the step: as a film down a slope, or at critical depth over a level rim.

        The film is laminar up to a Reynolds number of about 3000, and has a friction factor of 0.03 above it.

        Returns:
            Velocity in the world, 0 where the work of adhesion exceeds its momentum, so that it drips.
        """
        width = discharge / way.length
        speed = (width * math("MAXIMUM", positive(way.fall) * math("MINIMUM", width * face.mobility / 3.0, 270.0), face.pressure)) ** (1.0 / 3.0)
        torn = speed * width > contact.surface_tension * (1.0 + contact.affinity)
        return vector_math("SCALE", vector_math("SCALE", way.outward, speed) + drift - vector_math("PROJECT", drift, way.outward), torn)

    def at_rim(value: Expr) -> Expr:
        return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, rim["Corner"], domain="CORNER") * rim["Open"]

    def advanced(iteration: Expr, held: March) -> March:
        stock, passed = held.stock, held.budget
        fed, longer = iteration < even, growth ** (iteration - even)
        elapsed = switch(fed, first * longer, wet / even)
        since = switch(fed, wet + first * (longer - 1.0) / (growth - 1.0), iteration * elapsed)
        raining, now = clamp((rain_time - since) / elapsed), begin + since
        overlap = positive(math("MINIMUM", now + elapsed, packet.start + packet.duration) - math("MAXIMUM", now, packet.start)) / packet.duration
        poured = sum_points_on_faces(mesh, arrivals, packet.face - 1, packet.each(lambda part: part * overlap)).each(lambda part: switch(pouring, 0.0, part) / face.area)
        rained = falling.each(lambda part: part * elapsed * raining)
        work, half = capture_attribute(held.mesh, "FACE", Load(water=0.5 * (rained.water + poured.water), salt=0.5 * (rained.salt + poured.salt)))

        depth, offered = stock.film + half.water, stock.dissolved + half.salt
        dissolved = math("MINIMUM", offered, depth * solute.solubility)
        redissolved = math("MINIMUM", stock.residue, positive(depth * solute.solubility - offered)) * fraction(solute.dissolution_rate, elapsed * wetted(depth))
        work, flux = crossed(work, depth, elapsed)
        work, given = capture_attribute(work, "CORNER", Load(water=flux, salt=flux * (dissolved + redissolved) / depth))
        net = given.each(lambda part: elapsed * face_corner_sum(crossing.net(part)) / face.area)
        gone = given.each(lambda part: elapsed * face_corner_sum(part * crossing.boundary) / face.area)

        remaining = positive(depth - net.water + half.water)
        contact_time = elapsed * 0.5 * (wetted(depth) + wetted(remaining))
        drained = fraction(pores.pore_drying, elapsed - contact_time)
        absorbed = stock.pore_water * (1.0 - drained)
        advance = contact_time * pores.sorptivity * pores.sorptivity
        front = advance / (math("SQRT", absorbed**2.0 + advance) + absorbed)
        room = positive(pores.pore_capacity - absorbed)
        fill = math("MINIMUM", remaining, math("MINIMUM", room, front + room * fraction(pores.uptake_rate, contact_time)))
        solution = positive(dissolved + redissolved - net.salt + half.salt)
        to_pores = fill / remaining * math("MINIMUM", solution, remaining * solute.solubility)
        film = positive(remaining - fill - contact_time * positive(evaporation))
        in_solution = math("MINIMUM", solution - to_pores, film * solute.solubility)
        velocity = face_corner_sum(vector_math("SCALE", way.lever, crossing.net(given.water))) / (face.area * math("MAXIMUM", depth, remaining))
        left = Contents(
            film=film,
            pore_water=absorbed + fill,
            dissolved=in_solution,
            residue=stock.residue - redissolved + (offered - dissolved) + (solution - to_pores - in_solution) + stock.pore_solute * drained,
            pore_solute=stock.pore_solute * (1.0 - drained) + to_pores,
            contact=stock.contact + contact_time,
            direction=vector_math("NORMALIZE", transform_direction(velocity, inverse)),
            velocity=vector_math("LENGTH", velocity),
        )
        tally = Budget(
            received_water=passed.received_water + 2.0 * half.water,
            received_salt=passed.received_salt + 2.0 * half.salt,
            released_water=passed.released_water + gone.water,
            released_salt=passed.released_salt + gone.salt,
            evaporated_water=passed.evaporated_water + (remaining - fill - film) + stock.pore_water * drained,
        )
        surface, (stock, budget, moved) = capture_attribute(work, "FACE", (left, tally, {"Drift": velocity}))
        surface, shed = capture_attribute(surface, "EDGE", {"water": at_rim(given.water) * elapsed, "salt": at_rim(given.salt) * elapsed, "launch": at_rim(thrown(given.water, moved["Drift"]))})
        points = Expr.of(bpy.types.GeometryNodeMeshToPoints, surface, shed["water"] > 0.0, None, 0.0, mode="EDGES")
        packets = Packet(start=now, duration=elapsed, **shed).published(points, prefixed(attribute, "packet"), "POINT")
        return March(mesh=surface, stock=stock, budget=budget, packets=Expr.of(bpy.types.GeometryNodeJoinGeometry, (held.packets, packets)))

    # --- [STATE]

    def before(field: Input) -> Expr:
        return positive(Expr.of(bpy.types.GeometryNodeSampleIndex, earlier, field, INDEX, domain="FACE"))

    prior, former = mapped(Exposed.under(attribute), before), before(named_attribute(prefixed(attribute, "area")))
    stretch = switch(former > 0.0, 1.0, former / face.area)
    pore_water, pore_solute = prior.pore_water * stretch, prior.pore_solute * stretch
    kept = math("MINIMUM", pore_water, pores.pore_capacity)
    kept_solute = pore_solute * (kept / pore_water)
    initial = Contents(
        film=prior.film * stretch + (pore_water - kept),
        pore_water=kept,
        dissolved=prior.dissolved * stretch + (pore_solute - kept_solute),
        residue=prior.residue * stretch,
        pore_solute=kept_solute,
        contact=prior.contact,
    )
    mesh, (stock, nothing) = capture_attribute(mesh, "FACE", (initial, Budget.read(lambda _name, _kind: math("ADD", 0.0, 0.0))))
    end = repeat_zone(
        Expr.of(bpy.types.FunctionNodeIntegerMath, even, later, operation="ADD"),
        March(mesh=mesh, stock=stock, budget=nothing, packets=Expr.of(bpy.types.GeometryNodeMeshToPoints, mesh, False)),
        advanced,
    )
    exposed = Exposed(**msgspec.structs.asdict(end.stock), absorbed=end.stock.pore_water / pores.pore_capacity)
    measured = Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, end.mesh, None, prefixed(attribute, "area"), face.area, domain="FACE")
    return Expr.of(bpy.types.GeometryNodeJoinGeometry, (end.budget.published(exposed.published(measured, attribute, "FACE"), attribute, "FACE"), end.packets))


def prefixed(prefix: Input, suffix: str, /) -> Expr:
    """Joins an attribute prefix and field name within a node tree."""
    string = bpy.types.NodeSocketString
    text = f"{prefix}_{suffix}" if isinstance(prefix, str) else suffix
    word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": text}, socket="String", socket_type=string)
    return word if isinstance(prefix, str) else Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Flow", "Pores", "Solute", "Wetting"]
