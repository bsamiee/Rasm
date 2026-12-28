"""Simulate film and solute transport over a mesh."""

from collections.abc import Callable
from math import cos, radians
from typing import Annotated

import bpy
import msgspec.structs
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.matrices import combine_transform, invert_matrix, multiply_matrices, transform_direction
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, float_to_integer, Input, integer_math, math, positive, vector_math
from rasm.nodes.expressions.zones import mapped, repeat_zone, simulation_zone
from rasm.nodes.geometry.attributes import capture_attribute, evaluate_at_index, INDEX, POSITION
from rasm.nodes.groups.functions import node_group

from rasm.materials.weathering.events import Contents, Crossing, Exposed, Fate, Load, Packet, Stored, ZERO
from rasm.nodes.geometry.meshes import accumulate_field, domain_size, EdgeFaces, face_corner_sum, face_of_corner, join_geometry, mesh_to_points, next_edge_value, sum_points_on_faces
from rasm.nodes.geometry.queries import sample_index, self_object_transform

# --- [TYPES] ----------------------------------------------------------------------------


class Exposure(msgspec.Struct, frozen=True, kw_only=True):
    """Interval of supply and drying, and the state it continues."""

    initial_attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix of an earlier exposure to continue. Empty starts with dry stock.")] = ""
    initial_geometry: Annotated[Expr | None, bpy.types.NodeSocketGeometry, msgspec.Meta(description="Previous exposure mesh with the same face order. Empty reads the input mesh.")] = None
    events_attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix of first-contact packets from Runoff on this face topology.")] = ""
    release_events: Annotated[bool | Expr, bpy.types.NodeSocketBool, msgspec.Meta(description="Publish dated outlet packets for first-contact relay.")] = False
    start_time: Annotated[Input[float], msgspec.Meta(description="Exposure interval start in seconds on the packet timeline.")] = 0.0
    wet_time: Annotated[Input[float], msgspec.Meta(description="Seconds of continuous supply.")] = 1.0
    dry_time: Annotated[Input[float], msgspec.Meta(description="Seconds after supply ends.")] = 0.0
    time_step: Annotated[Input[float], msgspec.Meta(description="Maximum step length in seconds. Zero suspends transport.")] = 1.0 / 24.0
    evaporation: Annotated[Input[float], msgspec.Meta(description="Evaporation from fully wetted film in meters per second.")] = 0.0


class Flow(msgspec.Struct, frozen=True, kw_only=True):
    """Forces and mobility of the film."""

    gravity: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="World gravity in meters per second squared.")] = (0.0, 0.0, -9.80665)
    meters_per_unit: Annotated[Input[float], msgspec.Meta(description="Physical length of one world coordinate unit in meters.")] = 1.0
    viscosity: Annotated[Input[float], msgspec.Meta(description="Kinematic viscosity in square meters per second.")] = 1.0e-6
    permeability: Annotated[Input[float], bpy.types.NodeSocketFloatFactor, msgspec.Meta(description="Relative face mobility. Zero closes surface flow across its edges.")] = 1.0
    edge_conductivity: Annotated[Input[float], bpy.types.NodeSocketFloatFactor, msgspec.Meta(description="Relative surface mobility across shared edges. Zero creates a barrier.")] = 1.0
    chart: Annotated[int | Expr, bpy.types.NodeSocketInt, msgspec.Meta(description="Wettable face region. Shared edges connect faces of equal chart ID.")] = 0
    outlet: Annotated[Input[float], bpy.types.NodeSocketFloatFactor, msgspec.Meta(description="Relative discharge mobility on one-face boundary edges. Zero seals the edge.")] = 0.0


class Wetting(msgspec.Struct, frozen=True, kw_only=True):
    """Contact between film and surface."""

    surface_tension: Annotated[Input[float], msgspec.Meta(description="Surface tension divided by liquid density, in cubic meters per second squared.")] = 7.28e-5
    depth: Annotated[Input[float], msgspec.Meta(description="Surface relief depth at half coverage in meters. Zero models continuous surface contact.")] = 5.0e-5
    affinity: Annotated[Input[float], msgspec.Meta(description="Cosine of the equilibrium contact angle. A face field can describe different exposed phases.")] = cos(radians(40.0))
    contact_hysteresis: Annotated[
        Input[float], msgspec.Meta(description="Difference between receding and advancing contact-angle cosines, evaluated on edges. Zero spreads water as a sheet, and more holds it in streams.")
    ] = cos(radians(20.0)) - cos(radians(60.0))
    pinning_depth: Annotated[Input[float], msgspec.Meta(description="Immobile surface film stored in unresolved texture, in meters.")] = 0.0


class Pores(msgspec.Struct, frozen=True, kw_only=True):
    """Storage and uptake under the surface."""

    pore_capacity: Annotated[Input[float], msgspec.Meta(description="Accessible pore storage as equivalent liquid depth in meters.")] = 0.0
    sorptivity: Annotated[Input[float], msgspec.Meta(description="Primary uptake in meters per square root second. Capacity limits wet-front advance.")] = 0.0
    uptake_rate: Annotated[Input[float], msgspec.Meta(description="Secondary approach rate to pore saturation in inverse seconds.")] = 1.0
    pore_drying: Annotated[Input[float], msgspec.Meta(description="Pore drying rate in inverse seconds. Drying transports solute to the pore mouth.")] = 0.0


class Solute(msgspec.Struct, frozen=True, kw_only=True):
    """Dissolved species the water carries."""

    concentration: Annotated[Input[float], msgspec.Meta(description="Solute supplied in kilograms per cubic meter of liquid.")] = 0.0
    solubility: Annotated[Input[float], msgspec.Meta(description="Maximum dissolved mass in kilograms per cubic meter of film.")] = 1.0
    dissolution_rate: Annotated[Input[float], msgspec.Meta(description="Redissolution rate of wetted surface crystals in inverse seconds.")] = 1.0


class Face(msgspec.Struct, frozen=True, kw_only=True):
    """Face in meters, with the pressure gravity puts on a film of unit depth and the ease it moves with."""

    area: Expr
    normal: Expr
    center: Expr
    pressure: Expr
    mobility: Expr


class Way(msgspec.Struct, frozen=True, kw_only=True):
    """Edge a face meets after each of its corners, with the rise, resistance and pull a film meets on its way out."""

    outward: Expr
    axis: Expr
    lever: Expr
    length: Expr
    crest: Expr
    conductance: Expr
    coupling: Expr
    hysteresis: Expr


class Outflow(Stored, frozen=True, kw_only=True):
    """What leaves over an open edge per second and since the start, water in cubic meters and salt in kilograms, with its speed in meters per second."""

    release: Expr = ZERO
    release_solute: Expr = ZERO
    release_velocity: Annotated[Expr, bpy.types.NodeSocketVector] = combine_xyz()
    release_volume: Expr = ZERO
    released_solute: Expr = ZERO


class March(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh with the stock of its faces and the outflow of its edges, and the packets released so far."""

    mesh: Expr
    stock: Contents
    outflow: Outflow
    packets: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


def simulate(geometry: Expr, advance: Callable[[Expr, Expr, Expr], Expr], /, *, start_time: Input[float] = 0.0) -> Expr:
    """Cache a transport advance over Blender's frame intervals.

    The callback takes the previous mesh, its time and Blender's Delta Time, both in seconds. Pass
    those into transport as initial_geometry, start_time and the wet or dry interval. Evaluate supply
    and first-contact events on the current pose in the callback. The mesh
    must retain face order, or the callback must remap the carried fields.

    Returns:
        Geometry at the current simulation time with the updated transport state.
    """
    start = {"geometry": geometry, "time": math("ADD", start_time, 0.0)}
    return simulation_zone(start, lambda elapsed, held: {"geometry": advance(held["geometry"], held["time"], elapsed), "time": held["time"] + elapsed})["geometry"]


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def transport(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    supply: Annotated[Input[float], msgspec.Meta(description="Film input per unit area in meters per second. Evaluated on faces.")],
    *,
    attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix for the film, pore, deposit and discharge attributes.")] = "water",
    exposure: Exposure = Exposure(),
    flow: Flow = Flow(),
    wetting: Wetting = Wetting(),
    pores: Pores = Pores(),
    solute: Solute = Solute(),
) -> Expr:
    """Propagate water and one soluble species through wet and dry exposure.

    Use shape-regular faces that resolve the hydraulic relief, triangulating
    nonplanar polygons. Adjacent faces exchange water across their shared
    conormal, including folded surfaces. Unmarked boundaries and nonmanifold
    edges are sealed. Contact angle, texture depth and pore properties can
    vary spatially with the exposed material.

    Returns:
        Mesh whose faces hold an `Exposed` record and whose edges hold an `Outflow` record under the
        prefix, received, evaporated and released amounts counting this interval alone, with a
        `Packet` record on a point for each outlet and step when enabled.
    """
    frame = multiply_matrices(combine_transform(scale=positive(flow.meters_per_unit)), self_object_transform())
    inverse, determinant = invert_matrix(frame), Expr.of(bpy.types.FunctionNodeMatrixDeterminant, frame)

    def turned(value: Input, source: Expr) -> Expr:
        return transform_direction(value, source)

    # --- [GEOMETRY]

    upright = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    covector = turned(upright, Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverse, socket_type=bpy.types.NodeSocketMatrix))
    area, normal = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea) * abs(determinant) * vector_math("LENGTH", covector), vector_math("NORMALIZE", covector)
    pressure, mobility = positive(-vector_math("DOT_PRODUCT", flow.gravity, normal)), (area > 0.0) * positive(flow.permeability) / positive(flow.viscosity)
    held = Face(area=area, normal=normal, center=turned(POSITION, frame), pressure=pressure, mobility=mobility)
    touched = msgspec.structs.replace(mapped(wetting, positive), affinity=clamp(wetting.affinity, -1.0, 1.0))
    mesh, (face, contact, pores, solute) = capture_attribute(geometry, "FACE", (held, touched, mapped(pores, positive), mapped(solute, positive)))
    mesh, crossing = Crossing.captured(mesh, flow.chart)

    start = turned(POSITION, frame)
    span = evaluate_at_index(start, "CORNER", Expr.of(bpy.types.GeometryNodeOffsetCornerInFace, INDEX, 1, socket_type=bpy.types.NodeSocketInt)) - start
    axis, length = vector_math("NORMALIZE", span), vector_math("LENGTH", span)
    outward = vector_math("NORMALIZE", vector_math("CROSS_PRODUCT", vector_math("SCALE", axis, math("SIGN", determinant)), face.normal))
    lever = start + span * 0.5 - face.center
    reach = abs(vector_math("DOT_PRODUCT", lever, outward))
    open_way = (face.mobility > 0.0) * switch(crossing.shared, 1.0, crossing.facing(face.mobility) > 0.0)
    joining = open_way * crossing.shared * next_edge_value(positive(flow.edge_conductivity))
    leaving = open_way * crossing.boundary * next_edge_value(positive(flow.outlet))
    resistance = reach / face.mobility + crossing.shared * crossing.across(reach) / crossing.facing(face.mobility)
    ways = Way(
        outward=outward,
        axis=axis,
        lever=lever - vector_math("PROJECT", lever, face.normal),
        length=length,
        crest=-vector_math("DOT_PRODUCT", flow.gravity, outward) * reach,
        conductance=(joining + leaving) * length / (3.0 * resistance),
        coupling=joining * length / (reach + crossing.across(reach)),
        hysteresis=next_edge_value(positive(wetting.contact_hysteresis)),
    )
    mesh, way = capture_attribute(mesh, "CORNER", ways)
    beside = crossing.facing(face.normal)
    fold = crossing.shared * 0.5 * way.length * math("ARCTAN2", vector_math("DOT_PRODUCT", beside, way.outward), vector_math("DOT_PRODUCT", face.normal, beside))
    mesh, capillary = capture_attribute(mesh, "FACE", {"Damping": face_corner_sum(way.coupling) / face.area, "Curvature": face_corner_sum(fold) / face.area})
    edges, own = EdgeFaces.of(flow.chart), face_of_corner(INDEX)
    mesh, rim = capture_attribute(mesh, "EDGE", {"Corner": edges.first, "Open": edges.boundary})

    # --- [INTERVALS]

    soaking, rest, longest = (positive(interval) for interval in (exposure.wet_time, exposure.dry_time, exposure.time_step))
    wet_steps, dry_steps = (float_to_integer(interval / longest, rounding_mode="CEILING") for interval in (soaking, rest))
    dated = compare("NOT_EQUAL", exposure.events_attribute, "")
    arrivals, arriving = Packet.arriving(geometry, exposure.events_attribute, Fate.LANDED)

    def fraction(rate: Input[float], elapsed: Expr) -> Expr:
        return 1.0 - math("EXPONENT", -elapsed * rate)

    def wetted(depth: Expr) -> Expr:
        return depth / (depth + contact.depth)

    def crossed(work: Expr, depth: Expr, elapsed: Expr) -> tuple[Expr, Expr, Expr]:
        """Moves the film out over each edge by the head that overcomes contact hysteresis, no face giving more than is mobile, with the depth it has there."""
        mobile, relief = positive(math("SUBTRACT", depth, contact.pinning_depth)), depth + contact.depth
        adhesion = math("MULTIPLY", contact.affinity, contact.depth) / relief**2.0
        laplacian = face_corner_sum(way.coupling * (crossing.facing(depth) - depth)) / face.area
        bend, bound = capillary["Curvature"] - laplacian - adhesion, 2.0 * (capillary["Damping"] + abs(adhesion) / relief)
        heads = {"Potential": depth * face.pressure + bend * contact.surface_tension, "Slope": (face.pressure + bound * contact.surface_tension) / face.area}
        work, film = capture_attribute(work, "FACE", heads)

        head = film["Potential"] - crossing.shared * crossing.facing(film["Potential"]) - crossing.net(way.crest)
        held = way.hysteresis * contact.surface_tension * abs(wetted(depth) - crossing.shared * crossing.facing(wetted(depth)))
        excess = positive(head - held / math("MAXIMUM", mobile, contact.depth))
        passing = switch(way.crest > 0.0, mobile, positive(mobile - way.crest / face.pressure) * (face.pressure > 0.0))
        mobility = way.conductance * passing**3.0 * (excess > 0.0)
        demand = mobility * excess
        stiffness = mobility * (film["Slope"] + crossing.shared * crossing.facing(film["Slope"])) + 3.0 * demand / (passing * face.area)
        work, asked = capture_attribute(work, "CORNER", {"Demand": demand, "Stiffness": stiffness})
        work, damped = capture_attribute(work, "FACE", {"Rate": face_corner_sum(asked["Stiffness"] + crossing.shared * crossing.across(asked["Stiffness"]))})
        work, slowed = capture_attribute(work, "CORNER", {"Flux": asked["Demand"] / (1.0 + elapsed * math("MAXIMUM", damped["Rate"], crossing.shared * crossing.facing(damped["Rate"])))})
        return work, slowed["Flux"] * math("MINIMUM", 1.0, mobile * face.area / (elapsed * accumulate_field(slowed["Flux"], own, "CORNER"))), passing

    def step(iteration: Expr, held: March) -> March:
        stock = held.stock
        wet = compare("LESS_THAN", iteration, wet_steps)
        elapsed = switch(wet, rest / dry_steps, soaking / wet_steps)
        begin = exposure.start_time + switch(wet, soaking + (iteration - wet_steps) * elapsed, iteration * elapsed)
        overlap = positive(math("MINIMUM", begin + elapsed, arriving.start + arriving.duration) - math("MAXIMUM", begin, arriving.start))
        landed = sum_points_on_faces(mesh, arrivals, arriving.face, arriving.each(lambda part: part * overlap / arriving.duration)).each(lambda part: switch(dated, 0.0, part) / face.area)
        rain = elapsed * wet * positive(supply)
        work, half = capture_attribute(held.mesh, "FACE", Load(water=0.5 * (rain + landed.water), salt=0.5 * (rain * solute.concentration + landed.salt)))

        depth, offered = stock.film + half.water, stock.dissolved + half.salt
        dissolved = math("MINIMUM", offered, depth * solute.solubility)
        redissolved = math("MINIMUM", stock.residue, positive(depth * solute.solubility - offered)) * fraction(solute.dissolution_rate, elapsed * wetted(depth))
        work, flux, passing = crossed(work, depth, elapsed)
        work, given = capture_attribute(work, "CORNER", Load(water=flux, salt=flux * (dissolved + redissolved) / depth))
        net = given.each(lambda part: elapsed * face_corner_sum(crossing.net(part)) / face.area)

        remaining = positive(depth - net.water + half.water)
        contact_time = elapsed * 0.5 * (wetted(depth) + wetted(remaining))
        drained = fraction(pores.pore_drying, elapsed - contact_time)
        absorbed = stock.pore_water * (1.0 - drained)
        advance = contact_time * pores.sorptivity * pores.sorptivity
        front = advance / (math("SQRT", absorbed**2.0 + advance) + absorbed)
        room = positive(math("SUBTRACT", pores.pore_capacity, absorbed))
        fill = math("MINIMUM", remaining, math("MINIMUM", room, front + room * fraction(pores.uptake_rate, contact_time)))
        solution = positive(dissolved + redissolved - net.salt + half.salt)
        to_pores = fill / remaining * math("MINIMUM", solution, remaining * solute.solubility)
        film = positive(remaining - fill - contact_time * positive(exposure.evaporation))
        in_solution = math("MINIMUM", solution - to_pores, film * solute.solubility)
        velocity = face_corner_sum(vector_math("SCALE", way.lever, crossing.net(given.water))) / (face.area * math("MAXIMUM", depth, remaining))
        left = Contents(
            film=film,
            pore_water=absorbed + fill,
            dissolved=in_solution,
            residue=stock.residue - redissolved + (offered - dissolved) + (solution - to_pores - in_solution) + stock.pore_solute * drained,
            pore_solute=stock.pore_solute * (1.0 - drained) + to_pores,
            contact=stock.contact + contact_time,
            direction=vector_math("NORMALIZE", turned(velocity, inverse)),
            velocity=vector_math("LENGTH", velocity),
            received_water=stock.received_water + 2.0 * half.water,
            received_solute=stock.received_solute + 2.0 * half.salt,
            evaporated_water=stock.evaporated_water + (remaining - fill - film) + stock.pore_water * drained,
        )
        surface, left = capture_attribute(work, "FACE", left)

        speed = given.water / (way.length * passing)
        launch = vector_math("SCALE", way.outward, speed) + vector_math("SCALE", vector_math("PROJECT", evaluate_at_index(velocity, "FACE", own), way.axis), speed > 0.0)
        rate = given.each(lambda part: evaluate_at_index(part, "CORNER", rim["Corner"]) * rim["Open"])
        released = Outflow(
            release=rate.water,
            release_solute=rate.salt,
            release_velocity=vector_math("SCALE", evaluate_at_index(launch, "CORNER", rim["Corner"]), rim["Open"]),
            release_volume=held.outflow.release_volume + rate.water * elapsed,
            released_solute=held.outflow.released_solute + rate.salt * elapsed,
        )
        surface, released = capture_attribute(surface, "EDGE", released)
        packet = Packet(water=released.release * elapsed, salt=released.release_solute * elapsed, start=begin, duration=elapsed, launch=released.release_velocity)
        packets = packet.published(mesh_to_points(surface, selection=released.release > 0.0, mode="EDGES"), attribute, "POINT")
        return March(mesh=surface, stock=left, outflow=released, packets=switch(exposure.release_events, held.packets, join_geometry(held.packets, packets)))

    # --- [STATE]

    nothing = mesh_to_points(mesh, selection=False)
    earlier = switch(domain_size(exposure.initial_geometry, "FACE") > 0.0, geometry, exposure.initial_geometry)
    source = switch(compare("NOT_EQUAL", exposure.initial_attribute, ""), nothing, earlier)
    prior = mapped(Exposed.under(exposure.initial_attribute), lambda field: positive(sample_index(source, field, INDEX, domain="FACE")))
    stretch = switch(prior.area > 0.0, 1.0, prior.area / face.area)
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
    mesh, initial = capture_attribute(mesh, "FACE", initial)
    end = repeat_zone(integer_math("ADD", wet_steps, dry_steps), March(mesh=mesh, stock=initial, outflow=Outflow(), packets=nothing), step)
    exposed = Exposed(**msgspec.structs.asdict(end.stock), area=face.area, pinned=math("MINIMUM", end.stock.film, contact.pinning_depth), absorbed=end.stock.pore_water / pores.pore_capacity)
    return join_geometry(end.outflow.published(exposed.published(end.mesh, attribute, "FACE"), attribute, "EDGE"), end.packets)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exposure", "Flow", "Pores", "Solute", "Wetting", "simulate", "transport"]
