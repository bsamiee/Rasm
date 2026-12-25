"""Simulate film and solute transport over a mesh."""

from collections.abc import Callable
from math import cos, radians
from typing import Annotated

import bpy
import msgspec.structs

from rasm.materials.weathering.events import event_value, Exposed, Fate, Load, Packet, published
from rasm.nodes.expressions.choices import compare, switched
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import clamped, Expr, float_to_int, integer_math, math, positive, Scalar, Term, vector, xyz
from rasm.nodes.geometry.fields import at_index, capture, POSITION
from rasm.nodes.geometry.matrices import composed, inverted, transform, transformed
from rasm.nodes.geometry.meshes import EdgeFaces, element_count, element_points, face_delivery, face_of, face_sum, joined, on_corner, selected
from rasm.nodes.geometry.queries import receiver_transform, sampled_index
from rasm.nodes.geometry.zones import simulation_zone
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Exposure(msgspec.Struct, frozen=True, kw_only=True):
    """Interval of supply and drying, and the state it continues."""

    initial_attribute: Annotated[Term, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix of an earlier exposure to continue. Empty starts with dry stock.")] = ""
    initial_geometry: Annotated[Expr | None, bpy.types.NodeSocketGeometry, msgspec.Meta(description="Previous exposure mesh with the same face order. Empty reads the input mesh.")] = None
    events_attribute: Annotated[Term, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix of first-contact packets from Runoff on this face topology.")] = ""
    release_events: Annotated[bool | Expr, bpy.types.NodeSocketBool, msgspec.Meta(description="Publish dated outlet packets for first-contact relay.")] = False
    start_time: Annotated[Scalar, msgspec.Meta(description="Exposure interval start in seconds on the packet timeline.")] = 0.0
    wet_time: Annotated[Scalar, msgspec.Meta(description="Seconds of continuous supply.")] = 1.0
    dry_time: Annotated[Scalar, msgspec.Meta(description="Seconds after supply ends.")] = 0.0
    time_step: Annotated[Scalar, msgspec.Meta(description="Maximum step length in seconds. Zero suspends transport.")] = 1.0 / 24.0
    evaporation: Annotated[Scalar, msgspec.Meta(description="Evaporation from fully wetted film in meters per second.")] = 0.0


class Flow(msgspec.Struct, frozen=True, kw_only=True):
    """Forces and mobility of the film."""

    gravity: Annotated[Term, bpy.types.NodeSocketVector, msgspec.Meta(description="World gravity in meters per second squared.")] = (0.0, 0.0, -9.80665)
    meters_per_unit: Annotated[Scalar, msgspec.Meta(description="Physical length of one world coordinate unit in meters.")] = 1.0
    viscosity: Annotated[Scalar, msgspec.Meta(description="Kinematic viscosity in square meters per second.")] = 1.0e-6
    permeability: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, msgspec.Meta(description="Relative face mobility. Zero closes surface flow across its edges.")] = 1.0
    edge_conductivity: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, msgspec.Meta(description="Relative surface mobility across shared edges. Zero creates a barrier.")] = 1.0
    chart: Annotated[int | Expr, bpy.types.NodeSocketInt, msgspec.Meta(description="Wettable face region. Shared edges connect faces of equal chart ID.")] = 0
    outlet: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, msgspec.Meta(description="Relative discharge mobility on one-face boundary edges. Zero seals the edge.")] = 0.0


class Wetting(msgspec.Struct, frozen=True, kw_only=True):
    """Contact between film and surface."""

    surface_tension: Annotated[Scalar, msgspec.Meta(description="Surface tension divided by liquid density, in cubic meters per second squared.")] = 7.28e-5
    depth: Annotated[Scalar, msgspec.Meta(description="Surface relief depth at half coverage in meters. Zero models continuous surface contact.")] = 5.0e-5
    affinity: Annotated[Scalar, msgspec.Meta(description="Cosine of the equilibrium contact angle. A face field can describe different exposed phases.")] = cos(radians(40.0))
    contact_hysteresis: Annotated[
        Scalar, msgspec.Meta(description="Difference between receding and advancing contact-angle cosines, evaluated on edges. Zero spreads water as a sheet, and more holds it in streams.")
    ] = cos(radians(20.0)) - cos(radians(60.0))
    pinning_depth: Annotated[Scalar, msgspec.Meta(description="Immobile surface film stored in unresolved texture, in meters.")] = 0.0


class Pores(msgspec.Struct, frozen=True, kw_only=True):
    """Storage and uptake under the surface."""

    pore_capacity: Annotated[Scalar, msgspec.Meta(description="Accessible pore storage as equivalent liquid depth in meters.")] = 0.0
    sorptivity: Annotated[Scalar, msgspec.Meta(description="Primary uptake in meters per square root second. Capacity limits wet-front advance.")] = 0.0
    uptake_rate: Annotated[Scalar, msgspec.Meta(description="Secondary approach rate to pore saturation in inverse seconds.")] = 1.0
    pore_drying: Annotated[Scalar, msgspec.Meta(description="Pore drying rate in inverse seconds. Drying transports solute to the pore mouth.")] = 0.0


class Solute(msgspec.Struct, frozen=True, kw_only=True):
    """Dissolved species the water carries."""

    concentration: Annotated[Scalar, msgspec.Meta(description="Solute supplied in kilograms per cubic meter of liquid.")] = 0.0
    solubility: Annotated[Scalar, msgspec.Meta(description="Maximum dissolved mass in kilograms per cubic meter of film.")] = 1.0
    dissolution_rate: Annotated[Scalar, msgspec.Meta(description="Redissolution rate of wetted surface crystals in inverse seconds.")] = 1.0


class Moment(msgspec.Struct, frozen=True):
    """Geometry at a time in seconds."""

    geometry: Expr
    time: Expr


class Face(msgspec.Struct, frozen=True, kw_only=True):
    """Geometry of a face in meters, with the pressure gravity puts on a film of unit depth."""

    area: Expr
    normal: Expr
    pressure: Expr
    center: Expr


class Edge(msgspec.Struct, frozen=True, kw_only=True):
    """Sides of an edge and the resistance, pull and height a film meets across it."""

    left: Expr
    right: Expr
    shared: Expr
    outlet: Expr
    elevation: Expr
    left_crest: Expr
    right_crest: Expr
    conductance: Expr
    coupling: Expr
    curvature: Expr
    launch: Expr
    length: Expr
    axis: Expr
    midpoint: Expr


class Store(msgspec.Struct, frozen=True, kw_only=True):
    """What a face holds between steps, water in cubic meters and salt in kilograms, with its exchanges since the start."""

    film: Expr
    pores: Expr
    dissolved: Expr
    crystals: Expr
    pore_salt: Expr
    contact: Expr
    velocity: Expr
    received: Load
    evaporated: Expr


class Outflow(msgspec.Struct, frozen=True, kw_only=True):
    """What leaves over an open edge: the rate, the sum since the start and the speed it leaves with."""

    rate: Load
    total: Load
    launch: Expr


class March(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh with its stores and outflows, and the packets released so far."""

    geometry: Expr
    store: Store
    outflow: Outflow
    packets: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


def simulate(geometry: Expr, advance: Callable[[Moment, Expr], Expr], /, *, start_time: Scalar = 0.0) -> Expr:
    """Cache a transport advance over Blender's frame intervals.

    The callback takes the previous mesh with its time, and Blender's Delta
    Time in seconds. Pass those into transport as initial_geometry,
    start_time and the wet or dry interval. Evaluate supply
    and first-contact events on the current pose in the callback. The mesh
    must retain face order, or the callback must remap the carried fields.

    Returns:
        Geometry at the current simulation time with the updated transport state.
    """
    start = Moment(geometry=geometry, time=math("ADD", start_time, 0.0))
    return simulation_zone(start, lambda elapsed, held: Moment(geometry=advance(held, elapsed), time=held.time + elapsed)).geometry


@grouped(kind=bpy.types.GeometryNodeTree, members={"is_modifier": True})
def transport(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    supply: Annotated[Scalar, msgspec.Meta(description="Film input per unit area in meters per second. Evaluated on faces.")],
    *,
    attribute: Annotated[Term, bpy.types.NodeSocketString, msgspec.Meta(description="Prefix for the film, pore, deposit and discharge attributes.")] = "water",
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
        Mesh with face film, pinned and pore_water depths in meters, absorbed
        saturation, dissolved, pore_solute and residue loadings in kilograms
        per square meter, wet contact in seconds, velocity in meters per second
        and local flow direction. Edge release and release_solute are cubic
        meters and kilograms per second, release_velocity is in world meters
        per second, and the interval's release_volume and released_solute are
        cubic meters and kilograms. Received water, solute and evaporation
        record the interval's exchanges per square meter. When enabled,
        outlet packets carry launch velocity, interval start and duration,
        water volume and solute mass on the geometry's point cloud.
    """
    integer, direction, matrix = bpy.types.NodeSocketInt, bpy.types.NodeSocketVector, bpy.types.NodeSocketMatrix
    frame = composed(transform(scale=positive(flow.meters_per_unit)), receiver_transform())
    inverse = inverted(frame)
    normal_frame = Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverse, socket_type=matrix)
    original_normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=direction)
    covector = transformed(original_normal, normal_frame, kind=bpy.types.FunctionNodeTransformDirection)
    determinant = Expr.of(bpy.types.FunctionNodeMatrixDeterminant, frame)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea) * abs(determinant) * vector("LENGTH", covector)
    normal = vector("NORMALIZE", covector)
    pressure = positive(-vector("DOT_PRODUCT", flow.gravity, normal))
    center = transformed(POSITION, frame, kind=bpy.types.FunctionNodeTransformDirection)
    mesh, face = capture(geometry, "FACE", Face(area=area, normal=normal, pressure=pressure, center=center))

    faces = EdgeFaces.of(flow.chart)
    shared, outlet, sides = faces.shared, faces.boundary, faces.sides

    left_area, right_area = sides(face.area)
    crossing = shared * positive(flow.edge_conductivity)
    opening = crossing + outlet * positive(flow.outlet)

    ends = Expr(kind=bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=direction)
    start, end = (transformed(ends.at(f"Position {side}", direction), frame, kind=bpy.types.FunctionNodeTransformDirection) for side in (1, 2))
    span = end - start
    axis = vector("NORMALIZE", span)
    length = vector("LENGTH", span)
    midpoint = (start + end) * 0.5
    left_normal, right_normal = sides(face.normal)
    left_center, right_center = sides(face.center)

    def outward(corner: Expr, facing: Expr) -> Expr:
        vertex = Expr.of(bpy.types.GeometryNodeVertexOfCorner, corner, socket="Vertex Index", socket_type=integer)
        winding = compare("EQUAL", vertex, ends.at("Vertex Index 1", integer))
        tangent = vector("SCALE", axis, switched(winding, -1.0, 1.0) * math("SIGN", determinant))
        return vector("NORMALIZE", vector("CROSS_PRODUCT", tangent, facing))

    left_outward, right_outward = outward(faces.first, left_normal), outward(faces.second, right_normal)
    left_distance, right_distance = (abs(vector("DOT_PRODUCT", midpoint - center, normal)) for center, normal in ((left_center, left_outward), (right_center, right_outward)))
    left_crest, right_crest = (-vector("DOT_PRODUCT", flow.gravity, outward) * distance for outward, distance in ((left_outward, left_distance), (right_outward, right_distance)))
    left_mobility, right_mobility = sides(positive(flow.permeability) / positive(flow.viscosity))
    resistance = left_distance / left_mobility + shared * right_distance / right_mobility
    active = (left_area > 0.0) * (left_mobility > 0.0) * switched(shared, 1.0, (right_area > 0.0) * (right_mobility > 0.0))
    angle = math("ARCTAN2", vector("DOT_PRODUCT", right_normal, left_outward), vector("DOT_PRODUCT", left_normal, right_normal))
    mesh, edge = capture(
        mesh,
        "EDGE",
        Edge(
            left=faces.left,
            right=faces.right,
            shared=shared,
            outlet=outlet,
            elevation=shared * right_crest - left_crest,
            left_crest=positive(left_crest),
            right_crest=positive(right_crest),
            conductance=active * opening * length / (3.0 * resistance),
            coupling=active * crossing * length / (left_distance + right_distance),
            curvature=shared * 0.5 * length * angle,
            launch=left_outward,
            length=length,
            axis=axis,
            midpoint=midpoint,
        ),
    )
    faces = msgspec.structs.replace(faces, left=edge.left, right=edge.right, shared=edge.shared, boundary=edge.outlet)
    shared, sides = faces.shared, faces.sides

    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=integer)
    orientation = switched(compare("EQUAL", face_of(index), on_corner(faces.left)), -1.0, 1.0)
    lever = on_corner(edge.midpoint) - face.center
    tangent_lever = lever - vector("PROJECT", lever, face.normal)

    cell_area = face.area
    storage = cell_area * positive(pores.pore_capacity)
    pinned = cell_area * positive(wetting.pinning_depth)
    tension, texture = positive(wetting.surface_tension), positive(wetting.depth)
    affinity = clamped(wetting.affinity, -1.0, 1.0)
    mesh, capillary = capture(mesh, "FACE", {"Damping": face_sum(on_corner(edge.coupling)) / cell_area, "Curvature": face_sum(on_corner(edge.curvature)) / cell_area})
    soluble = positive(solute.solubility)
    supplied_rate = positive(supply) * cell_area
    supplied = Load(supplied_rate, supplied_rate * positive(solute.concentration))
    drying, secondary, dissolution = (positive(rate) for rate in (pores.pore_drying, pores.uptake_rate, solute.dissolution_rate))
    soaking, rest, step_size = (positive(interval) for interval in (exposure.wet_time, exposure.dry_time, exposure.time_step))
    wet_steps, dry_steps = (float_to_int(interval / step_size, rounding_mode="CEILING") for interval in (soaking, rest))
    dated = compare("NOT_EQUAL", exposure.events_attribute, "")
    arriving = Packet.read(exposure.events_attribute)
    arrivals = arriving.waiting(geometry, exposure.events_attribute, Fate.LANDED)

    def fraction(rate: Expr, elapsed: Expr) -> Expr:
        return 1.0 - math("EXPONENT", -elapsed * rate)

    def wetted(depth: Expr) -> Expr:
        return depth / (depth + texture)

    def arrived(begin: Expr, elapsed: Expr) -> Load:
        overlap = positive(math("MINIMUM", begin + elapsed, arriving.start + arriving.duration) - math("MAXIMUM", begin, arriving.start))
        return face_delivery(mesh, arrivals, arriving.face, arriving.load.each(lambda held: held * overlap / arriving.duration)).each(lambda held: switched(dated, 0.0, held))

    def crossed(work: Expr, depth: Expr, volume: Expr, mobile_salt: Expr, elapsed: Expr) -> tuple[Expr, Load, Expr]:
        """Moves the film over each edge by the head that overcomes contact hysteresis, no face giving more than it holds."""
        left_depth, right_depth = sides(depth)
        laplacian = face_sum(orientation * on_corner(edge.coupling * (right_depth - left_depth))) / cell_area
        adhesion = affinity * texture / (depth + texture) ** 2.0
        potential = depth * face.pressure + tension * (capillary["Curvature"] - laplacian - adhesion)
        head_left, head_right = sides(potential)
        head = edge.elevation + head_left - shared * head_right
        driving = switched(shared, positive(head), head)
        from_left = driving > 0.0
        donor = switched(from_left, faces.right, faces.left)

        def given(value: Expr) -> Expr:
            return at_index(value, "FACE", donor)

        mobile_volume = positive(volume - pinned)
        mobile_depth, donor_pressure = given(mobile_volume / cell_area), given(face.pressure)
        crest = switched(from_left, edge.right_crest, edge.left_crest)
        depth_at_crest = switched(crest > 0.0, mobile_depth, positive(mobile_depth - crest / donor_pressure) * (donor_pressure > 0.0))
        contact = abs(wetted(left_depth) - shared * wetted(right_depth))
        threshold = tension * positive(wetting.contact_hysteresis) * contact / math("MAXIMUM", mobile_depth, given(texture))
        mobility = edge.conductance * depth_at_crest**3.0
        demand = mobility * math("SIGN", driving) * positive(abs(driving) - threshold)
        capillary_bound = 2.0 * tension * (capillary["Damping"] + abs(adhesion) / (depth + texture))
        left_slope, right_slope = sides((face.pressure + capillary_bound) / cell_area)
        stiffness = mobility * (left_slope + shared * right_slope) + 3.0 * abs(demand) / (depth_at_crest * given(cell_area))
        work, requested = capture(work, "EDGE", {"Demand": demand, "Stiffness": stiffness, "Depth": depth_at_crest})
        left_damping, right_damping = sides(face_sum(on_corner(requested["Stiffness"])))
        work, limited = capture(work, "EDGE", {"Rate": requested["Demand"] / (1.0 + elapsed * math("MAXIMUM", left_damping, shared * right_damping))})
        outgoing = face_sum(positive(orientation * on_corner(limited["Rate"])))
        flux = limited["Rate"] * math("MINIMUM", 1.0, given(mobile_volume) / given(elapsed * outgoing))
        work, discharge = capture(work, "EDGE", Load(flux, flux * given(mobile_salt / volume)))
        return work, discharge, requested["Depth"]

    def released(surface: Expr, outflow: Outflow, begin: Expr, elapsed: Expr) -> Expr:
        """Turns the water leaving each open edge into a packet at its middle."""

        def carried(value: Expr) -> Expr:
            return sampled_index(surface, value, index, domain="EDGE")

        points = Expr.of(bpy.types.GeometryNodePoints, element_count(surface, "EDGE"), carried(POSITION), 0.0, socket_type=bpy.types.NodeSocketGeometry)
        points, leaving = capture(points, "POINT", {"Launch": carried(outflow.launch)})
        points, load = capture(points, "POINT", outflow.rate.each(lambda rate: carried(rate) * elapsed))
        packet = Packet(fate=integer_math("ADD", Fate.RELEASED.value, 0), face=integer_math("ADD", 0, 0), load=load, start=begin, duration=elapsed, launch=leaving["Launch"])
        return packet.published(selected(points, load.water > 0.0), attribute)

    def step(iteration: Expr, held: March) -> March:
        store = held.store
        wet = compare("LESS_THAN", iteration, wet_steps)
        elapsed = switched(wet, rest / dry_steps, soaking / wet_steps)
        begin = exposure.start_time + switched(wet, soaking + (iteration - wet_steps) * elapsed, iteration * elapsed)
        half = (supplied.each(lambda rate: rate * elapsed * wet) + arrived(begin, elapsed)).each(lambda load: 0.5 * load)
        volume = store.film + half.water
        depth = volume / cell_area
        offered = store.dissolved + half.salt
        soluble_mass = volume * soluble
        dissolved = math("MINIMUM", offered, soluble_mass)
        redissolved = math("MINIMUM", store.crystals, positive(soluble_mass - offered)) * fraction(dissolution, elapsed * wetted(depth))
        mobile_salt = dissolved + redissolved
        work, discharge, edge_depth = crossed(held.geometry, depth, volume, mobile_salt, elapsed)

        advected = discharge.each(lambda rate: on_corner(rate) * orientation)
        net = advected.each(face_sum)
        remaining = positive(volume - elapsed * net.water + half.water)
        contact_time = elapsed * 0.5 * (wetted(depth) + wetted(remaining / cell_area))
        pore_loss = fraction(drying, elapsed - contact_time)
        absorbed = store.pores * (1.0 - pore_loss)
        absorbed_depth = absorbed / cell_area
        advance = positive(pores.sorptivity) ** 2.0 * contact_time
        front = advance / (math("SQRT", absorbed_depth**2.0 + advance) + absorbed_depth)
        pore_room = positive(storage - absorbed)
        capacity = front * cell_area + pore_room * fraction(secondary, contact_time)
        pore_fill = math("MINIMUM", remaining, math("MINIMUM", pore_room, capacity))
        mobile_solute = positive(mobile_salt - elapsed * net.salt + half.salt)
        to_pores = (pore_fill / remaining) * math("MINIMUM", mobile_solute, remaining * soluble)
        film = positive(remaining - pore_fill - contact_time * cell_area * positive(exposure.evaporation))
        in_solution = math("MINIMUM", mobile_solute - to_pores, film * soluble)
        drained_salt = store.pore_salt * pore_loss

        surface, left_behind = capture(
            work,
            "FACE",
            Store(
                film=film,
                pores=absorbed + pore_fill,
                dissolved=in_solution,
                crystals=store.crystals - redissolved + (offered - dissolved) + (mobile_solute - to_pores - in_solution) + drained_salt,
                pore_salt=store.pore_salt - drained_salt + to_pores,
                contact=store.contact + contact_time,
                velocity=face_sum(vector("SCALE", tangent_lever, advected.water)) / math("MAXIMUM", volume, remaining),
                received=store.received + half + half,
                evaporated=store.evaporated + remaining - pore_fill - film + store.pores - absorbed,
            ),
        )
        rate = discharge.each(lambda flux: flux * edge.outlet)
        normal_speed = rate.water / (edge.length * edge_depth)
        along_edge = vector("PROJECT", at_index(left_behind.velocity, "FACE", faces.left), edge.axis)
        launch = vector("SCALE", edge.launch, normal_speed) + vector("SCALE", along_edge, normal_speed > 0.0)
        surface, outflow = capture(surface, "EDGE", Outflow(rate=rate, total=held.outflow.total + rate.each(lambda flux: flux * elapsed), launch=launch))
        packets = joined(held.packets, released(surface, outflow, begin, elapsed))
        return March(geometry=surface, store=left_behind, outflow=outflow, packets=switched(exposure.release_events, held.packets, packets))

    continuing = compare("NOT_EQUAL", exposure.initial_attribute, "")
    previous = switched(element_count(exposure.initial_geometry, "FACE") > 0.0, geometry, exposure.initial_geometry)

    def previous_field(field: Expr) -> Expr:
        return sampled_index(previous, field, index, domain="FACE")

    prior = Exposed.read(lambda name, kind: switched(continuing, 0.0, previous_field(event_value(exposure.initial_attribute, name, kind))))
    prior_area = event_value(exposure.initial_attribute, "area")
    original_area = switched(previous_field(prior_area.at("Exists", bpy.types.NodeSocketBool)), cell_area, previous_field(prior_area))
    saved_pores, saved_salt = (field * original_area for field in (prior.pore_water, prior.pore_solute))
    initial_pores = math("MINIMUM", saved_pores, storage)
    initial_salt = saved_salt * (initial_pores / saved_pores)
    zero = math("ADD", 0.0, 0.0)
    nothing = Load(zero, zero)
    mesh, starting = capture(
        mesh,
        "FACE",
        Store(
            film=prior.film * original_area + saved_pores - initial_pores,
            pores=initial_pores,
            dissolved=prior.dissolved * original_area + saved_salt - initial_salt,
            crystals=prior.residue * original_area,
            pore_salt=initial_salt,
            contact=prior.contact,
            velocity=xyz(),
            received=nothing,
            evaporated=zero,
        ),
    )
    start = March(geometry=mesh, store=starting, outflow=Outflow(rate=nothing, total=nothing, launch=xyz()), packets=element_points(mesh, selection=False))
    result = repeat_zone(integer_math("ADD", wet_steps, dry_steps), start, step)
    store, outflow = result.store, result.outflow
    local = transformed(store.velocity, inverse, kind=bpy.types.FunctionNodeTransformDirection)
    fields = published(
        result.geometry,
        attribute,
        msgspec.structs.asdict(
            Exposed(
                area=cell_area,
                film=store.film / cell_area,
                pinned=math("MINIMUM", store.film, pinned) / cell_area,
                absorbed=store.pores / storage,
                pore_water=store.pores / cell_area,
                dissolved=store.dissolved / cell_area,
                residue=store.crystals / cell_area,
                pore_solute=store.pore_salt / cell_area,
                contact=store.contact,
                direction=vector("NORMALIZE", local),
                velocity=vector("LENGTH", store.velocity),
                received_water=store.received.water / cell_area,
                received_solute=store.received.salt / cell_area,
                evaporated_water=store.evaporated / cell_area,
            )
        ),
        domain="FACE",
    )
    discharged = published(
        fields,
        attribute,
        {"release": outflow.rate.water, "release_solute": outflow.rate.salt, "release_velocity": outflow.launch, "release_volume": outflow.total.water, "released_solute": outflow.total.salt},
        domain="EDGE",
    )
    return joined(discharged, result.packets)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["simulate", "transport"]
