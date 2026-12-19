"""Finite-volume film transport on a mesh."""

from collections.abc import Mapping
from functools import reduce
from typing import Annotated, Literal

import bpy
from msgspec import Meta

from ..nodes.groups import grouped
from ..nodes.sampling import at_index, POSITION, stored, STORED_ATTRIBUTES
from ..nodes.terms import boolean_math, capture, compare, Expr, float_to_int, integer_math, math, repeat_zone, Scalar, switched, Term, vector, xyz


def positive(value: Scalar) -> Expr:
    return math("MAXIMUM", value, 0.0)


def published(geometry: Expr, prefix: Term, fields: Mapping[str, Expr], /, *, domain: Literal["FACE", "EDGE"]) -> Expr:
    def store(mesh: Expr, field: tuple[str, Expr]) -> Expr:
        suffix, value = field
        string = bpy.types.NodeSocketString
        word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": suffix}, socket="String", socket_type=string)
        name = Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=string)
        return stored(mesh, name, value, domain=domain)

    return reduce(store, fields.items(), geometry)


@grouped(
    kind=bpy.types.GeometryNodeTree,
    members={"is_modifier": True},
    panels={
        "exposure": ("wet_time", "dry_time", "time_step", "evaporation"),
        "flow": ("gravity", "meters_per_unit", "viscosity", "permeability", "edge_conductivity", "chart", "outlet"),
        "retention": ("pinning_depth", "pore_capacity", "uptake_rate", "pore_drying"),
        "solute": ("concentration", "solubility", "dissolution_rate"),
    },
)
def transport(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    supply: Annotated[Scalar, Meta(description="Film input per unit area in meters per second. Evaluated on faces.")],
    *,
    attribute: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Prefix for the film, pore, deposit and discharge attributes.")] = "water",
    wet_time: Annotated[Scalar, Meta(description="Seconds of continuous supply.")] = 1.0,
    dry_time: Annotated[Scalar, Meta(description="Seconds after supply ends.")] = 0.0,
    time_step: Annotated[Scalar, Meta(description="Maximum step length in seconds. Zero suspends transport.")] = 1.0 / 24.0,
    evaporation: Annotated[Scalar, Meta(description="Exposed film loss in meters per second.")] = 0.0,
    gravity: Annotated[Term, bpy.types.NodeSocketVector, Meta(description="Gravity in mesh coordinates, in meters per second squared.")] = (0.0, 0.0, -9.80665),
    meters_per_unit: Annotated[Scalar, Meta(description="Physical length of one mesh coordinate unit in meters.")] = 1.0,
    viscosity: Annotated[Scalar, Meta(description="Kinematic viscosity in square meters per second.")] = 1.0e-6,
    permeability: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative face mobility. Zero closes flow across its edges.")] = 1.0,
    edge_conductivity: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative mobility across shared edges. Zero creates a barrier.")] = 1.0,
    chart: Annotated[int | Expr, bpy.types.NodeSocketInt, Meta(description="Wettable face region. Shared edges connect faces of equal chart ID.")] = 0,
    outlet: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative discharge mobility on one-face boundary edges. Zero seals the edge.")] = 0.0,
    pinning_depth: Annotated[Scalar, Meta(description="Immobile surface film depth in meters.")] = 0.0,
    pore_capacity: Annotated[Scalar, Meta(description="Pore water capacity as equivalent film depth in meters.")] = 0.0,
    uptake_rate: Annotated[Scalar, Meta(description="Approach rate to pore saturation in inverse seconds.")] = 1.0,
    pore_drying: Annotated[Scalar, Meta(description="Pore drying rate in inverse seconds. Drying carries solute to the pore mouth.")] = 0.0,
    concentration: Annotated[Scalar, Meta(description="Solute supplied in kilograms per cubic meter of liquid.")] = 0.0,
    solubility: Annotated[Scalar, Meta(description="Maximum dissolved mass in kilograms per cubic meter of film.")] = 1.0,
    dissolution_rate: Annotated[Scalar, Meta(description="Redissolution rate of wetted surface crystals in inverse seconds.")] = 1.0,
) -> Expr:
    """Replay a wet exposure and drying interval from dry initial conditions.

    Use shape-regular faces on the mesh that defines the hydraulic relief.
    Conormal gravity, two-point pressure and a crest reconstructed from each
    face drive laminar film flux. Label wettable charts on faces and mark free
    boundary edges to release liquid. Unmarked boundaries and nonmanifold
    edges are sealed. Face fields carry film and pinned depth in meters, pore
    saturation, crystal loading in kilograms per square meter, and a
    mesh-local tangent flow direction. Edge release and release_solute are
    discharge rates in cubic meters and kilograms per second during the final step.

    Returns:
        Mesh carrying the final water, solute and discharge fields.
    """
    integer = bpy.types.NodeSocketInt
    direction = bpy.types.NodeSocketVector
    scale = positive(meters_per_unit)
    area = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea) * scale**2.0
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket_type=direction)
    pressure = positive(-vector("DOT_PRODUCT", gravity, normal))
    dry_state = xyz()
    frame, face = capture(geometry, "FACE", {"Area": area, "Pressure": pressure, "State": dry_state})

    def face_of(corner: Expr) -> Expr:
        return Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner, socket="Face Index", socket_type=integer)

    first, second = (Expr(kind=bpy.types.GeometryNodeCornersOfEdge, inputs=(("Sort Index", order),), socket="Corner Index", socket_type=integer) for order in (0, 1))
    count = first.at("Total", integer)
    left, neighbor = face_of(first), face_of(second)
    pair = boolean_math("AND", compare("EQUAL", count, 2), compare("NOT_EQUAL", left, neighbor))
    right = switched(pair, left, neighbor)

    def sides(value: Term) -> tuple[Expr, Expr]:
        return at_index(value, "FACE", left), at_index(value, "FACE", right)

    left_area, right_area = sides(face["Area"])
    left_chart, right_chart = sides(chart)
    shared = boolean_math("AND", pair, compare("EQUAL", left_chart, right_chart))
    release = compare("EQUAL", count, 1)

    ends = Expr(kind=bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=direction)
    span = ends.at("Position 2", direction) - ends
    axis = vector("NORMALIZE", span)
    offsets = (center - ends for center in sides(POSITION))
    left_offset, right_offset = (offset - vector("SCALE", axis, vector("DOT_PRODUCT", axis, offset)) for offset in offsets)
    left_crest, right_crest = (vector("DOT_PRODUCT", gravity, offset) * scale for offset in (left_offset, right_offset))
    left_mobility, right_mobility = sides(positive(permeability) / positive(viscosity))
    left_resistance, right_resistance = (vector("LENGTH", offset) / mobility for offset, mobility in ((left_offset, left_mobility), (right_offset, right_mobility)))
    opening = shared * positive(edge_conductivity) + release * positive(outlet)
    active = math("MINIMUM", math("MINIMUM", left_area, right_area), math("MINIMUM", left_mobility, right_mobility)) > 0.0
    conductance = active * opening * vector("LENGTH", span) / (3.0 * (left_resistance + pair * right_resistance))
    mesh, edge = capture(
        frame,
        "EDGE",
        {
            "Left": left,
            "Right": right,
            "Connected": shared,
            "Release": release,
            "Elevation": shared * right_crest - left_crest,
            "Conductance": conductance,
            "Crests": xyz(positive(left_crest), positive(right_crest)),
            "Left Outward": vector("NORMALIZE", -left_offset),
            "Right Outward": vector("NORMALIZE", -right_offset),
        },
    )

    index = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=integer)
    corner_face = face_of(index)
    corner_edge = Expr.of(bpy.types.GeometryNodeEdgesOfCorner, socket="Next Edge Index", socket_type=integer)
    face_corner = Expr(kind=bpy.types.GeometryNodeCornersOfFace, inputs=(("Sort Index", 0),), socket="Corner Index", socket_type=integer)

    def incident(value: Expr) -> Expr:
        return at_index(value, "EDGE", corner_edge)

    on_left = compare("EQUAL", corner_face, incident(edge["Left"]))
    orientation = switched(on_left, -1.0, 1.0)
    outward = switched(on_left, incident(edge["Right Outward"]), incident(edge["Left Outward"]))

    def total(value: Expr) -> Expr:
        corners = Expr(
            kind=bpy.types.GeometryNodeAccumulateField,
            inputs=(("Value", value), ("Group Index", corner_face)),
            members={"domain": "CORNER", "data_type": STORED_ATTRIBUTES[value.socket_type][0]},
            socket="Total",
            socket_type=value.socket_type,
        )
        return at_index(corners, "CORNER", face_corner)

    cell_area = face["Area"]
    storage = cell_area * positive(pore_capacity)
    pinned = cell_area * positive(pinning_depth)
    pressure_slope = face["Pressure"] / cell_area
    soluble = positive(solubility)
    supply_rate = positive(supply) * cell_area
    drying_rate, uptake, dissolution = (positive(rate) for rate in (pore_drying, uptake_rate, dissolution_rate))
    exposure, rest, step_size = (positive(interval) for interval in (wet_time, dry_time, time_step))
    wet_steps, dry_steps = (float_to_int(interval / step_size, rounding_mode="CEILING") for interval in (exposure, rest))
    iterations = integer_math("ADD", wet_steps, dry_steps)

    def step(iteration: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        wet = compare("LESS_THAN", iteration, wet_steps)
        age = switched(wet, integer_math("SUBTRACT", iteration, wet_steps), iteration) * step_size
        elapsed = math("MINIMUM", step_size, positive(switched(wet, rest, exposure) - age))
        incoming = supply_rate * elapsed * wet
        state, salt = held["State"], held["Solutes"]
        present = state["X"] + incoming
        dry_fraction = 1.0 - math("EXPONENT", -elapsed * drying_rate)
        absorbed = state["Y"] * (1.0 - dry_fraction)
        pore_fill = math("MINIMUM", present, positive(storage - absorbed) * (1.0 - math("EXPONENT", -elapsed * uptake)))
        volume = present - pore_fill

        offered = state["Z"] + incoming * positive(concentration)
        soluble_mass = present * soluble
        dissolved = math("MINIMUM", offered, soluble_mass)
        redissolved = math("MINIMUM", salt["X"], positive(soluble_mass - offered)) * (1.0 - math("EXPONENT", -elapsed * dissolution))
        concentration_in_film = (dissolved + redissolved) / present
        in_pores = pore_fill * concentration_in_film

        left_index, right_index = edge["Left"], edge["Right"]
        joined = edge["Connected"]
        left_slope, right_slope = (at_index(pressure_slope, "FACE", cell) for cell in (left_index, right_index))
        pressure_head = volume * pressure_slope
        head_left, head_right = (at_index(pressure_head, "FACE", cell) for cell in (left_index, right_index))
        head = edge["Elevation"] + head_left - joined * head_right
        driving = switched(joined, positive(head), head)
        from_left = driving > 0.0
        donor = switched(from_left, right_index, left_index)
        crest = switched(from_left, edge["Crests"]["Y"], edge["Crests"]["X"])
        donor_area = at_index(cell_area, "FACE", donor)
        donor_pressure = at_index(face["Pressure"], "FACE", donor)
        mobile_depth = at_index(positive(volume - pinned) / cell_area, "FACE", donor)
        depth_at_crest = switched(crest > 0.0, mobile_depth, positive(donor_pressure * mobile_depth - crest) / donor_pressure)
        mobility = edge["Conductance"] * depth_at_crest**3.0
        demand = mobility * driving
        stiffness = mobility * (left_slope + joined * right_slope) + 3.0 * abs(demand) / (depth_at_crest * donor_area)
        work, requested = capture(held["Geometry"], "EDGE", {"Demand": demand, "Stiffness": stiffness})
        damping = total(incident(requested["Stiffness"]))
        damping_left, damping_right = (at_index(damping, "FACE", cell) for cell in (left_index, right_index))
        rate = requested["Demand"] / (1.0 + elapsed * math("MAXIMUM", damping_left, damping_right))
        discharge = xyz(rate, rate * at_index(concentration_in_film, "FACE", donor))
        advected = vector("SCALE", incident(discharge), orientation)
        net = total(advected)
        flow = vector("NORMALIZE", total(vector("SCALE", outward, advected["X"])))
        film = positive(volume - elapsed * (net["X"] + cell_area * positive(evaporation)))
        solute = positive(dissolved + redissolved - in_pores - elapsed * net["Y"])
        in_solution = math("MINIMUM", solute, film * soluble)
        drained_salt = salt["Y"] * dry_fraction
        crystals = (salt["X"] - redissolved) + (offered - dissolved) + (solute - in_solution) + drained_salt
        retained = xyz(film, absorbed + pore_fill, in_solution)
        deposits = xyz(crystals, salt["Y"] - drained_salt + in_pores)

        surface, fields = capture(work, "FACE", {"State": retained, "Solutes": deposits, "Direction": flow})
        updated, outputs = capture(surface, "EDGE", {"Release": vector("SCALE", discharge, edge["Release"])})
        return {"Geometry": updated, **fields, **outputs}

    initial = {"Geometry": mesh, "State": face["State"], "Solutes": dry_state, "Direction": dry_state, "Release": dry_state}
    result = repeat_zone(iterations, tuple((name, term.socket_type, term) for name, term in initial.items()), step)
    state, release_rates = result["State"], result["Release"]
    fields = published(
        result["Geometry"],
        attribute,
        {
            "film": state["X"] / cell_area,
            "pinned": math("MINIMUM", state["X"], pinned) / cell_area,
            "absorbed": state["Y"] / storage,
            "residue": result["Solutes"]["X"] / cell_area,
            "direction": result["Direction"],
        },
        domain="FACE",
    )
    return published(fields, attribute, {"release": release_rates["X"], "release_solute": release_rates["Y"]}, domain="EDGE")


__all__ = ["transport"]
