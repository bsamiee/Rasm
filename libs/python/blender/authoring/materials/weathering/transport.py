"""Simulate film and solute transport over a mesh."""

from collections.abc import Callable, Mapping
from typing import Annotated

import bpy
import msgspec

from rasm.materials.weathering.exposure import receiver_transform
from rasm.materials.weathering.meshes import edge_faces, face_delivery, face_of, face_sum, mesh_count, on_corner, packet, packet_cloud, points, positive, published, sampled_index, selected, together
from rasm.nodes.expressions.choices import compare, switched
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import Expr, float_to_int, integer_math, math, Scalar, Term, vector, xyz
from rasm.nodes.geometry.fields import at_index, capture, POSITION
from rasm.nodes.geometry.matrices import composed, inverted, transform, transformed
from rasm.nodes.geometry.zones import simulation_zone
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.interfaces.zones import SocketItem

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
    depth: Annotated[Scalar, msgspec.Meta(description="Surface relief depth at half coverage in meters. Zero models continuous surface contact.")] = 0.0
    affinity: Annotated[Scalar, msgspec.Meta(description="Cosine of the equilibrium contact angle. A face field can describe different exposed phases.")] = 0.0
    contact_hysteresis: Annotated[Scalar, msgspec.Meta(description="Difference between receding and advancing contact-angle cosines, evaluated on edges.")] = 0.0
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def simulate(geometry: Expr, advance: Callable[[Expr, Expr, Expr], Expr], /, *, start_time: Scalar = 0.0) -> Expr:
    """Cache a transport advance over Blender's frame intervals.

    The callback takes the previously evaluated mesh, the start time in
    seconds and Blender's Delta Time. Pass those into transport as
    initial_geometry, start_time and the wet or dry interval. Evaluate supply
    and first-contact events on the current pose in the callback. The mesh
    must retain face order, or the callback must remap the carried fields.

    Returns:
        Geometry at the current simulation time with the updated transport state.
    """
    state = ((SocketItem.of("Geometry", bpy.types.NodeSocketGeometry), geometry), (SocketItem.of("Time", bpy.types.NodeSocketFloat), start_time))
    return simulation_zone(state, lambda elapsed, held: {"Geometry": advance(held["Geometry"], held["Time"], elapsed), "Time": held["Time"] + elapsed})["Geometry"]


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
    mesh, face = capture(geometry, "FACE", {"Area": area, "Normal": normal, "Pressure": pressure, "Center": center})

    first, second, left, right, shared, release = edge_faces(flow.chart)

    def sides(value: Term) -> tuple[Expr, Expr]:
        return at_index(value, "FACE", left), at_index(value, "FACE", right)

    left_area, right_area = sides(face["Area"])
    joined = shared * positive(flow.edge_conductivity)
    opening = joined + release * positive(flow.outlet)

    ends = Expr(kind=bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=direction)
    start, end = (transformed(ends.at(f"Position {side}", direction), frame, kind=bpy.types.FunctionNodeTransformDirection) for side in (1, 2))
    span = end - start
    axis = vector("NORMALIZE", span)
    length = vector("LENGTH", span)
    midpoint = (start + end) * 0.5
    left_normal, right_normal = sides(face["Normal"])
    left_center, right_center = sides(face["Center"])

    def outward(corner: Expr, facing: Expr) -> Expr:
        vertex = Expr.of(bpy.types.GeometryNodeVertexOfCorner, corner, socket="Vertex Index", socket_type=integer)
        winding = compare("EQUAL", vertex, ends.at("Vertex Index 1", integer))
        tangent = vector("SCALE", axis, switched(winding, -1.0, 1.0) * math("SIGN", determinant))
        return vector("NORMALIZE", vector("CROSS_PRODUCT", tangent, facing))

    left_outward, right_outward = outward(first, left_normal), outward(second, right_normal)
    left_distance, right_distance = (abs(vector("DOT_PRODUCT", midpoint - center, normal)) for center, normal in ((left_center, left_outward), (right_center, right_outward)))
    left_crest, right_crest = (-vector("DOT_PRODUCT", flow.gravity, outward) * distance for outward, distance in ((left_outward, left_distance), (right_outward, right_distance)))
    left_mobility, right_mobility = sides(positive(flow.permeability) / positive(flow.viscosity))
    resistance = left_distance / left_mobility + shared * right_distance / right_mobility
    active = (left_area > 0.0) * (left_mobility > 0.0) * switched(shared, 1.0, (right_area > 0.0) * (right_mobility > 0.0))
    angle = math("ARCTAN2", vector("DOT_PRODUCT", right_normal, left_outward), vector("DOT_PRODUCT", left_normal, right_normal))
    mesh, edge = capture(
        mesh,
        "EDGE",
        {
            "Left": left,
            "Right": right,
            "Shared": shared,
            "Outlet": release,
            "Elevation": shared * right_crest - left_crest,
            "Crests": xyz(positive(left_crest), positive(right_crest)),
            "Conductance": active * opening * length / (3.0 * resistance),
            "Coupling": active * joined * length / (left_distance + right_distance),
            "Curvature": shared * 0.5 * length * angle,
            "Launch": left_outward,
            "Length": length,
            "Axis": axis,
            "Midpoint": midpoint,
        },
    )
    left, right, shared, release = (edge[name] for name in ("Left", "Right", "Shared", "Outlet"))

    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=integer)
    orientation = switched(compare("EQUAL", face_of(index), on_corner(left)), -1.0, 1.0)
    lever = on_corner(edge["Midpoint"]) - face["Center"]
    tangent_lever = lever - vector("PROJECT", lever, face["Normal"])

    cell_area = face["Area"]
    storage = cell_area * positive(pores.pore_capacity)
    pinned = cell_area * positive(wetting.pinning_depth)
    tension, texture = positive(wetting.surface_tension), positive(wetting.depth)
    affinity = math("MAXIMUM", -1.0, math("MINIMUM", wetting.affinity, 1.0))
    mesh, capillary = capture(mesh, "FACE", {"Damping": face_sum(on_corner(edge["Coupling"])) / cell_area, "Curvature": face_sum(on_corner(edge["Curvature"])) / cell_area})
    soluble = positive(solute.solubility)
    supply_rate = positive(supply) * cell_area
    drying, uptake, dissolution = (positive(rate) for rate in (pores.pore_drying, pores.uptake_rate, solute.dissolution_rate))
    soaking, rest, step_size = (positive(interval) for interval in (exposure.wet_time, exposure.dry_time, exposure.time_step))
    wet_steps, dry_steps = (float_to_int(interval / step_size, rounding_mode="CEILING") for interval in (soaking, rest))
    has_events = compare("NOT_EQUAL", exposure.events_attribute, "")
    interval, incoming_mass = (packet(exposure.events_attribute, field) for field in ("interval", "mass"))
    destination = packet(exposure.events_attribute, "face", integer)
    landed = compare("GREATER_EQUAL", destination, 0)
    arrivals = packet_cloud(geometry, exposure.events_attribute, landed)
    empty = points(mesh, selection=False)

    def fraction(rate: Expr, elapsed: Expr) -> Expr:
        return 1.0 - math("EXPONENT", -elapsed * rate)

    def wetted(depth: Expr) -> Expr:
        return depth / (depth + texture)

    def step(iteration: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        wet = compare("LESS_THAN", iteration, wet_steps)
        elapsed = switched(wet, rest / dry_steps, soaking / wet_steps)
        begin = exposure.start_time + switched(wet, soaking + (iteration - wet_steps) * elapsed, iteration * elapsed)
        overlap = positive(math("MINIMUM", begin + elapsed, interval["X"] + interval["Y"]) - math("MAXIMUM", begin, interval["X"]))
        delivered = switched(has_events, xyz(), face_delivery(mesh, arrivals, destination, vector("SCALE", incoming_mass, overlap / interval["Y"])))
        continuous = supply_rate * elapsed * wet
        incoming = 0.5 * (continuous + delivered["X"])
        incoming_salt = 0.5 * (continuous * positive(solute.concentration) + delivered["Y"])
        state, salts = held["State"], held["Solutes"]
        volume = state["X"] + incoming
        depth = volume / cell_area
        offered = state["Z"] + incoming_salt
        soluble_mass = volume * soluble
        dissolved = math("MINIMUM", offered, soluble_mass)
        redissolved = math("MINIMUM", salts["X"], positive(soluble_mass - offered)) * fraction(dissolution, elapsed * wetted(depth))
        mobile_salt = dissolved + redissolved

        left_depth, right_depth = sides(depth)
        laplacian = face_sum(orientation * on_corner(edge["Coupling"] * (right_depth - left_depth))) / cell_area
        adhesion = affinity * texture / (depth + texture) ** 2.0
        potential = depth * face["Pressure"] + tension * (capillary["Curvature"] - laplacian - adhesion)
        head_left, head_right = sides(potential)
        head = edge["Elevation"] + head_left - shared * head_right
        driving = switched(shared, positive(head), head)
        from_left = driving > 0.0
        donor = switched(from_left, right, left)
        mobile_volume = positive(volume - pinned)
        mobile_depth = at_index(mobile_volume / cell_area, "FACE", donor)
        crest = switched(from_left, edge["Crests"]["Y"], edge["Crests"]["X"])
        donor_area = at_index(cell_area, "FACE", donor)
        donor_pressure = at_index(face["Pressure"], "FACE", donor)
        depth_at_crest = switched(crest > 0.0, mobile_depth, positive(mobile_depth - crest / donor_pressure) * (donor_pressure > 0.0))
        contact = abs(wetted(left_depth) - shared * wetted(right_depth))
        threshold = tension * positive(wetting.contact_hysteresis) * contact / math("MAXIMUM", mobile_depth, at_index(texture, "FACE", donor))
        gradient = math("SIGN", driving) * positive(abs(driving) - threshold)
        mobility = edge["Conductance"] * depth_at_crest**3.0
        demand = mobility * gradient
        capillary_bound = 2.0 * tension * (capillary["Damping"] + abs(adhesion) / (depth + texture))
        left_slope, right_slope = sides((face["Pressure"] + capillary_bound) / cell_area)
        stiffness = mobility * (left_slope + shared * right_slope) + 3.0 * abs(demand) / (depth_at_crest * donor_area)
        work, requested = capture(held["Geometry"], "EDGE", {"Demand": demand, "Stiffness": stiffness, "Depth": depth_at_crest})
        left_damping, right_damping = sides(face_sum(on_corner(requested["Stiffness"])))
        rate = requested["Demand"] / (1.0 + elapsed * math("MAXIMUM", left_damping, shared * right_damping))
        work, limited = capture(work, "EDGE", {"Rate": rate})
        rate = limited["Rate"]
        outgoing = face_sum(positive(orientation * on_corner(rate)))
        budget = math("MINIMUM", 1.0, at_index(mobile_volume, "FACE", donor) / at_index(elapsed * outgoing, "FACE", donor))
        flux = rate * budget
        discharge = xyz(flux, flux * at_index(mobile_salt / volume, "FACE", donor))
        work, transferred = capture(work, "EDGE", {"Discharge": discharge})
        discharge = transferred["Discharge"]
        advected = vector("SCALE", on_corner(discharge), orientation)
        net = face_sum(advected)
        remaining = positive(volume - elapsed * net["X"] + incoming)
        velocity = face_sum(vector("SCALE", tangent_lever, advected["X"])) / math("MAXIMUM", volume, remaining)
        contact_time = elapsed * 0.5 * (wetted(depth) + wetted(remaining / cell_area))
        pore_loss = fraction(drying, elapsed - contact_time)
        absorbed = state["Y"] * (1.0 - pore_loss)
        absorbed_depth = absorbed / cell_area
        uptake = positive(pores.sorptivity) ** 2.0 * contact_time
        front = uptake / (math("SQRT", absorbed_depth**2.0 + uptake) + absorbed_depth)
        pore_room = positive(storage - absorbed)
        capacity = front * cell_area + pore_room * fraction(uptake, contact_time)
        pore_fill = math("MINIMUM", remaining, math("MINIMUM", pore_room, capacity))
        mobile_solute = positive(mobile_salt - elapsed * net["Y"] + incoming_salt)
        to_pores = (pore_fill / remaining) * math("MINIMUM", mobile_solute, remaining * soluble)
        film = positive(remaining - pore_fill - contact_time * cell_area * positive(exposure.evaporation))
        in_solution = math("MINIMUM", mobile_solute - to_pores, film * soluble)
        drained_salt = salts["Y"] * pore_loss
        crystals = salts["X"] - redissolved + (offered - dissolved) + (mobile_solute - to_pores - in_solution) + drained_salt

        surface, updated = capture(
            work,
            "FACE",
            {
                "State": xyz(film, absorbed + pore_fill, in_solution),
                "Solutes": xyz(crystals, salts["Y"] - drained_salt + to_pores, salts["Z"] + contact_time),
                "Velocity": velocity,
                "Exchange": held["Exchange"] + xyz(2.0 * incoming, 2.0 * incoming_salt, remaining - pore_fill - film + state["Y"] - absorbed),
            },
        )
        released = vector("SCALE", discharge, release)
        normal_speed = released["X"] / (edge["Length"] * requested["Depth"])
        along_edge = vector("PROJECT", at_index(updated["Velocity"], "FACE", left), edge["Axis"])
        launch = vector("SCALE", edge["Launch"], normal_speed) + vector("SCALE", along_edge, normal_speed > 0.0)
        surface, outputs = capture(surface, "EDGE", {"Release": released, "Released": held["Released"] + released * elapsed, "Launch": launch})
        positions = sampled_index(surface, POSITION, index, domain="EDGE")
        parcels = Expr.of(bpy.types.GeometryNodePoints, mesh_count(surface, "EDGE"), positions, 0.0, socket_type=bpy.types.NodeSocketGeometry)
        released_mass = sampled_index(surface, outputs["Release"], index, domain="EDGE") * elapsed
        launch = sampled_index(surface, outputs["Launch"], index, domain="EDGE")
        parcels, parcel = capture(parcels, "POINT", {"Mass": released_mass, "Launch": launch})
        history = published(
            selected(parcels, parcel["Mass"]["X"] > 0.0),
            attribute,
            {"face": integer_math("SUBTRACT", 0, 3), "mass": parcel["Mass"], "launch": parcel["Launch"], "interval": xyz(begin, elapsed)},
            domain="POINT",
        )
        return {"Geometry": surface, **updated, **outputs, "Events": switched(exposure.release_events, empty, together(held["Events"], history))}

    continuing = compare("NOT_EQUAL", exposure.initial_attribute, "")
    supplied = mesh_count(exposure.initial_geometry, "FACE")
    previous = switched(supplied > 0.0, geometry, exposure.initial_geometry)

    def previous_field(field: Expr) -> Expr:
        return sampled_index(previous, field, index, domain="FACE")

    def read(field: str) -> Expr:
        return switched(continuing, 0.0, positive(previous_field(packet(exposure.initial_attribute, field, bpy.types.NodeSocketFloat))))

    prior_area = packet(exposure.initial_attribute, "area", bpy.types.NodeSocketFloat)
    original_area = switched(previous_field(prior_area.at("Exists", bpy.types.NodeSocketBool)), cell_area, previous_field(prior_area))
    saved_pores = read("pore_water") * original_area
    saved_salt = read("pore_solute") * original_area
    initial_pores = math("MINIMUM", saved_pores, storage)
    initial_salt = saved_salt * (initial_pores / saved_pores)
    mesh, starting = capture(
        mesh,
        "FACE",
        {
            "State": xyz(read("film") * original_area + saved_pores - initial_pores, initial_pores, read("dissolved") * original_area + saved_salt - initial_salt),
            "Solutes": xyz(read("residue") * original_area, initial_salt, read("contact")),
        },
    )
    initial = {"Geometry": mesh, **starting, **dict.fromkeys(("Velocity", "Exchange", "Release", "Released", "Launch"), xyz()), "Events": empty}
    iterations = integer_math("ADD", wet_steps, dry_steps)
    result = repeat_zone(iterations, tuple((name, term.socket_type, term) for name, term in initial.items()), step)
    state, salts, velocity = (result[name] for name in ("State", "Solutes", "Velocity"))
    exchanges = result["Exchange"] / cell_area
    local = transformed(velocity, inverse, kind=bpy.types.FunctionNodeTransformDirection)
    fields = published(
        result["Geometry"],
        attribute,
        {
            "area": cell_area,
            "film": state["X"] / cell_area,
            "pinned": math("MINIMUM", state["X"], pinned) / cell_area,
            "absorbed": state["Y"] / storage,
            "pore_water": state["Y"] / cell_area,
            "dissolved": state["Z"] / cell_area,
            "residue": salts["X"] / cell_area,
            "pore_solute": salts["Y"] / cell_area,
            "contact": salts["Z"],
            "direction": vector("NORMALIZE", local),
            "velocity": vector("LENGTH", velocity),
            "received_water": exchanges["X"],
            "received_solute": exchanges["Y"],
            "evaporated_water": exchanges["Z"],
        },
        domain="FACE",
    )
    rates, totals = result["Release"], result["Released"]
    discharged = published(
        fields, attribute, {"release": rates["X"], "release_solute": rates["Y"], "release_velocity": result["Launch"], "release_volume": totals["X"], "released_solute": totals["Y"]}, domain="EDGE"
    )
    return together(discharged, result["Events"])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["simulate", "transport"]
