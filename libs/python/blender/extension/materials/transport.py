"""Conservative film and solute transport on a mesh."""

from collections.abc import Callable, Mapping
from functools import reduce
from typing import Annotated, Literal, TYPE_CHECKING

import bpy
from msgspec import Meta

from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.matrices import composed, inverted, transform, transformed
from rasm.blender.nodes.sampling import at_index, column, POSITION, stored, STORED_ATTRIBUTES
from rasm.blender.nodes.terms import boolean_math, capture, compare, Expr, float_to_int, integer_math, math, repeat_zone, Scalar, simulation_zone, switched, Term, vector, xyz
from rasm.blender.nodes.zones import SocketItem

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


def positive(value: Scalar) -> Expr:
    return math("MAXIMUM", value, 0.0)


def prefixed(prefix: Term, suffix: str, /) -> Expr:
    string = bpy.types.NodeSocketString
    word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": suffix}, socket="String", socket_type=string)
    return Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)


def published(geometry: Expr, prefix: Term, fields: Mapping[str, Expr], /, *, domain: "rna_enums.AttributeDomainItems") -> Expr:
    return reduce(lambda mesh, field: stored(mesh, prefixed(prefix, field[0]), field[1], domain=domain), fields.items(), geometry)


def selected(geometry: Expr, selection: Term, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSeparateGeometry, geometry, selection, members={"domain": domain}, socket_type=bpy.types.NodeSocketGeometry)


def points(mesh: Expr, *, selection: Term = True, mode: Literal["VERTICES", "EDGES", "FACES"] = "VERTICES") -> Expr:
    return Expr.of(bpy.types.GeometryNodeMeshToPoints, mesh, selection, POSITION, 0.0, members={"mode": mode}, socket_type=bpy.types.NodeSocketGeometry)


def mesh_count(mesh: Term, domain: Literal["FACE", "EDGE"], /) -> Expr:
    return Expr.of(bpy.types.GeometryNodeAttributeDomainSize, mesh, members={"component": "MESH"}, socket=f"{domain.title()} Count", socket_type=bpy.types.NodeSocketInt)


def together(*geometries: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeJoinGeometry, inputs=tuple(("Geometry", geometry) for geometry in geometries), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def sampled_index(geometry: Expr, field: Expr, index: Expr, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, index, members={"data_type": STORED_ATTRIBUTES[field.socket_type][0], "domain": domain}, socket_type=field.socket_type)


def grouped_sum(value: Expr, group: Expr, domain: "rna_enums.AttributeDomainItems", /) -> Expr:
    return Expr.of(bpy.types.GeometryNodeAccumulateField, value, group, members={"data_type": STORED_ATTRIBUTES[value.socket_type][0], "domain": domain}, socket="Total", socket_type=value.socket_type)


def face_of(corner: Expr) -> Expr:
    return Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner, socket="Face Index", socket_type=bpy.types.NodeSocketInt)


def edge_faces(chart: Term) -> tuple[Expr, Expr, Expr, Expr, Expr, Expr]:
    first, second = (Expr(kind=bpy.types.GeometryNodeCornersOfEdge, inputs=(("Sort Index", order),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt) for order in (0, 1))
    left, right = face_of(first), face_of(second)
    count = first.at("Total", bpy.types.NodeSocketInt)
    same_chart = compare("EQUAL", at_index(chart, "FACE", left), at_index(chart, "FACE", right))
    shared = boolean_math("AND", compare("EQUAL", count, 2), boolean_math("AND", compare("NOT_EQUAL", left, right), same_chart))
    return first, second, left, right, shared, compare("EQUAL", count, 1)


def on_corner(value: Expr) -> Expr:
    edge = Expr.of(bpy.types.GeometryNodeEdgesOfCorner, socket="Next Edge Index", socket_type=bpy.types.NodeSocketInt)
    return at_index(value, "EDGE", edge)


def face_sum(value: Expr) -> Expr:
    face = face_of(Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt))
    corner = Expr(kind=bpy.types.GeometryNodeCornersOfFace, inputs=(("Sort Index", 0),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt)
    return at_index(grouped_sum(value, face, "CORNER"), "CORNER", corner)


def face_delivery(mesh: Expr, records: Expr, destination: Expr, value: Expr) -> Expr:
    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt)
    faces = Expr.of(bpy.types.GeometryNodePoints, mesh_count(mesh, "FACE"), socket_type=bpy.types.NodeSocketGeometry)
    sites, owner = capture(faces, "POINT", {"Face": index, "Owner": compare("GREATER_EQUAL", index, 0)})
    arrivals, arrival = capture(records, "POINT", {"Face": destination, "Value": value})
    group = integer_math("ADD", owner["Face"], arrival["Face"])
    merged, sums = capture(together(sites, arrivals), "POINT", {"Total": grouped_sum(arrival["Value"], group, "POINT")})
    return sampled_index(selected(merged, owner["Owner"]), sums["Total"], index)


def packet_cloud(geometry: Expr, prefix: Term, selection: Expr) -> Expr:
    cloud = Expr.of(bpy.types.GeometryNodeSeparateComponents, geometry, socket="Point Cloud", socket_type=bpy.types.NodeSocketGeometry)
    present = boolean_math("AND", compare("NOT_EQUAL", prefix, ""), packet(prefix, "mass")["X"] > 0.0)
    return selected(cloud, boolean_math("AND", present, selection))


def packet(prefix: Term, field: str, socket: type[bpy.types.NodeSocket] = bpy.types.NodeSocketVector) -> Expr:
    return column(prefixed(prefix, field), socket)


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


@grouped(
    kind=bpy.types.GeometryNodeTree,
    members={"is_modifier": True},
    panels={
        "exposure": ("initial_attribute", "initial_geometry", "events_attribute", "release_events", "start_time", "wet_time", "dry_time", "time_step", "evaporation"),
        "flow": ("gravity", "meters_per_unit", "viscosity", "permeability", "edge_conductivity", "chart", "outlet"),
        "wetting": ("surface_tension", "wetting_depth", "wetting_affinity", "contact_hysteresis", "pinning_depth"),
        "pores": ("pore_capacity", "sorptivity", "uptake_rate", "pore_drying"),
        "solute": ("concentration", "solubility", "dissolution_rate"),
    },
)
def transport(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    supply: Annotated[Scalar, Meta(description="Film input per unit area in meters per second. Evaluated on faces.")],
    *,
    attribute: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Prefix for the film, pore, deposit and discharge attributes.")] = "water",
    initial_attribute: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Prefix of an earlier exposure to continue. Empty starts with dry stock.")] = "",
    initial_geometry: Annotated[Expr | None, bpy.types.NodeSocketGeometry, Meta(description="Previous exposure mesh with the same face order. Empty reads the input mesh.")] = None,
    events_attribute: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Prefix of first-contact packets from Runoff on this face topology.")] = "",
    release_events: Annotated[bool | Expr, bpy.types.NodeSocketBool, Meta(description="Publish dated outlet packets for first-contact relay.")] = False,
    start_time: Annotated[Scalar, Meta(description="Exposure interval start in seconds on the packet timeline.")] = 0.0,
    wet_time: Annotated[Scalar, Meta(description="Seconds of continuous supply.")] = 1.0,
    dry_time: Annotated[Scalar, Meta(description="Seconds after supply ends.")] = 0.0,
    time_step: Annotated[Scalar, Meta(description="Maximum step length in seconds. Zero suspends transport.")] = 1.0 / 24.0,
    evaporation: Annotated[Scalar, Meta(description="Evaporation from fully wetted film in meters per second.")] = 0.0,
    gravity: Annotated[Term, bpy.types.NodeSocketVector, Meta(description="World gravity in meters per second squared.")] = (0.0, 0.0, -9.80665),
    meters_per_unit: Annotated[Scalar, Meta(description="Physical length of one world coordinate unit in meters.")] = 1.0,
    viscosity: Annotated[Scalar, Meta(description="Kinematic viscosity in square meters per second.")] = 1.0e-6,
    permeability: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative face mobility. Zero closes surface flow across its edges.")] = 1.0,
    edge_conductivity: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative surface mobility across shared edges. Zero creates a barrier.")] = 1.0,
    chart: Annotated[int | Expr, bpy.types.NodeSocketInt, Meta(description="Wettable face region. Shared edges connect faces of equal chart ID.")] = 0,
    outlet: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative discharge mobility on one-face boundary edges. Zero seals the edge.")] = 0.0,
    surface_tension: Annotated[Scalar, Meta(description="Surface tension divided by liquid density, in cubic meters per second squared.")] = 7.28e-5,
    wetting_depth: Annotated[Scalar, Meta(description="Surface relief depth at half coverage in meters. Zero models continuous surface contact.")] = 0.0,
    wetting_affinity: Annotated[Scalar, Meta(description="Cosine of the equilibrium contact angle. A face field can describe different exposed phases.")] = 0.0,
    contact_hysteresis: Annotated[Scalar, Meta(description="Difference between receding and advancing contact-angle cosines, evaluated on edges.")] = 0.0,
    pinning_depth: Annotated[Scalar, Meta(description="Immobile surface film stored in unresolved texture, in meters.")] = 0.0,
    pore_capacity: Annotated[Scalar, Meta(description="Accessible pore storage as equivalent liquid depth in meters.")] = 0.0,
    sorptivity: Annotated[Scalar, Meta(description="Primary uptake in meters per square root second. Capacity limits wet-front advance.")] = 0.0,
    uptake_rate: Annotated[Scalar, Meta(description="Secondary approach rate to pore saturation in inverse seconds.")] = 1.0,
    pore_drying: Annotated[Scalar, Meta(description="Pore drying rate in inverse seconds. Drying transports solute to the pore mouth.")] = 0.0,
    concentration: Annotated[Scalar, Meta(description="Solute supplied in kilograms per cubic meter of liquid.")] = 0.0,
    solubility: Annotated[Scalar, Meta(description="Maximum dissolved mass in kilograms per cubic meter of film.")] = 1.0,
    dissolution_rate: Annotated[Scalar, Meta(description="Redissolution rate of wetted surface crystals in inverse seconds.")] = 1.0,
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
    owner = Expr.of(bpy.types.GeometryNodeSelfObject, socket_type=bpy.types.NodeSocketObject)
    world = Expr.of(bpy.types.GeometryNodeObjectInfo, owner, socket="Transform", socket_type=matrix)
    frame = composed(transform(scale=positive(meters_per_unit)), world)
    inverse = inverted(frame)
    normal_frame = Expr.of(bpy.types.FunctionNodeTransposeMatrix, inverse, socket_type=matrix)
    original_normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=direction)
    covector = transformed(original_normal, normal_frame, kind=bpy.types.FunctionNodeTransformDirection)
    determinant = Expr.of(bpy.types.FunctionNodeMatrixDeterminant, frame)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea) * abs(determinant) * vector("LENGTH", covector)
    normal = vector("NORMALIZE", covector)
    pressure = positive(-vector("DOT_PRODUCT", gravity, normal))
    center = transformed(POSITION, frame, kind=bpy.types.FunctionNodeTransformDirection)
    mesh, face = capture(geometry, "FACE", {"Area": area, "Normal": normal, "Pressure": pressure, "Center": center})

    first, second, left, right, shared, release = edge_faces(chart)

    def sides(value: Term) -> tuple[Expr, Expr]:
        return at_index(value, "FACE", left), at_index(value, "FACE", right)

    left_area, right_area = sides(face["Area"])
    joined = shared * positive(edge_conductivity)
    opening = joined + release * positive(outlet)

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
    left_crest, right_crest = (-vector("DOT_PRODUCT", gravity, outward) * distance for outward, distance in ((left_outward, left_distance), (right_outward, right_distance)))
    left_mobility, right_mobility = sides(positive(permeability) / positive(viscosity))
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
    storage = cell_area * positive(pore_capacity)
    pinned = cell_area * positive(pinning_depth)
    tension, texture = positive(surface_tension), positive(wetting_depth)
    affinity = math("MAXIMUM", -1.0, math("MINIMUM", wetting_affinity, 1.0))
    mesh, capillary = capture(mesh, "FACE", {"Damping": face_sum(on_corner(edge["Coupling"])) / cell_area, "Curvature": face_sum(on_corner(edge["Curvature"])) / cell_area})
    soluble = positive(solubility)
    supply_rate = positive(supply) * cell_area
    drying, uptake, dissolution = (positive(rate) for rate in (pore_drying, uptake_rate, dissolution_rate))
    exposure, rest, step_size = (positive(interval) for interval in (wet_time, dry_time, time_step))
    wet_steps, dry_steps = (float_to_int(interval / step_size, rounding_mode="CEILING") for interval in (exposure, rest))
    has_events = compare("NOT_EQUAL", events_attribute, "")
    interval, mass = (packet(events_attribute, field) for field in ("interval", "mass"))
    destination = packet(events_attribute, "face", integer)
    landed = compare("GREATER_EQUAL", destination, 0)
    arrivals = packet_cloud(geometry, events_attribute, landed)
    empty = points(mesh, selection=False)

    def fraction(rate: Expr, elapsed: Expr) -> Expr:
        return 1.0 - math("EXPONENT", -elapsed * rate)

    def wetted(depth: Expr) -> Expr:
        return depth / (depth + texture)

    def step(iteration: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        wet = compare("LESS_THAN", iteration, wet_steps)
        elapsed = switched(wet, rest / dry_steps, exposure / wet_steps)
        begin = start_time + switched(wet, exposure + (iteration - wet_steps) * elapsed, iteration * elapsed)
        overlap = positive(math("MINIMUM", begin + elapsed, interval["X"] + interval["Y"]) - math("MAXIMUM", begin, interval["X"]))
        delivered = switched(has_events, xyz(), face_delivery(mesh, arrivals, destination, vector("SCALE", mass, overlap / interval["Y"])))
        continuous = supply_rate * elapsed * wet
        incoming = 0.5 * (continuous + delivered["X"])
        incoming_salt = 0.5 * (continuous * positive(concentration) + delivered["Y"])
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
        threshold = tension * positive(contact_hysteresis) * contact / math("MAXIMUM", mobile_depth, at_index(texture, "FACE", donor))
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
        wetting = positive(sorptivity) ** 2.0 * contact_time
        front = wetting / (math("SQRT", absorbed_depth**2.0 + wetting) + absorbed_depth)
        pore_room = positive(storage - absorbed)
        capacity = front * cell_area + pore_room * fraction(uptake, contact_time)
        pore_fill = math("MINIMUM", remaining, math("MINIMUM", pore_room, capacity))
        solute = positive(mobile_salt - elapsed * net["Y"] + incoming_salt)
        to_pores = (pore_fill / remaining) * math("MINIMUM", solute, remaining * soluble)
        film = positive(remaining - pore_fill - contact_time * cell_area * positive(evaporation))
        in_solution = math("MINIMUM", solute - to_pores, film * soluble)
        drained_salt = salts["Y"] * pore_loss
        crystals = salts["X"] - redissolved + (offered - dissolved) + (solute - to_pores - in_solution) + drained_salt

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
        mass = sampled_index(surface, outputs["Release"], index, domain="EDGE") * elapsed
        launch = sampled_index(surface, outputs["Launch"], index, domain="EDGE")
        parcels, parcel = capture(parcels, "POINT", {"Mass": mass, "Launch": launch})
        history = published(
            selected(parcels, parcel["Mass"]["X"] > 0.0),
            attribute,
            {"face": integer_math("SUBTRACT", 0, 3), "mass": parcel["Mass"], "launch": parcel["Launch"], "interval": xyz(begin, elapsed)},
            domain="POINT",
        )
        return {"Geometry": surface, **updated, **outputs, "Events": switched(release_events, empty, together(held["Events"], history))}

    continuing = compare("NOT_EQUAL", initial_attribute, "")
    supplied = mesh_count(initial_geometry, "FACE")
    previous = switched(supplied > 0.0, geometry, initial_geometry)

    def previous_field(field: Expr) -> Expr:
        return sampled_index(previous, field, index, domain="FACE")

    def read(field: str) -> Expr:
        return switched(continuing, 0.0, positive(previous_field(packet(initial_attribute, field, bpy.types.NodeSocketFloat))))

    prior_area = packet(initial_attribute, "area", bpy.types.NodeSocketFloat)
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


__all__ = ["simulate", "transport"]
