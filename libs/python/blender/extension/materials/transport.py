"""Finite-volume film transport on a mesh."""

from collections.abc import Mapping
from functools import reduce
from typing import Annotated

import bpy
from msgspec import Meta

from ..nodes.groups import grouped
from ..nodes.sampling import at_index, POSITION, stored, STORED_ATTRIBUTES
from ..nodes.terms import boolean_math, capture, compare, Expr, float_to_int, math, repeat_zone, Scalar, switched, Term, vector, xyz

# --- [FIELDS] ---------------------------------------------------------------------------------


def face_of_corner(corner: Expr) -> Expr:
    return Expr(kind=bpy.types.GeometryNodeFaceOfCorner, inputs=(("Corner Index", corner),), socket="Face Index", socket_type=bpy.types.NodeSocketInt)


def sum_by_face(value: Expr, face: Expr, first_corner: Expr, /) -> Expr:
    totals = Expr(
        kind=bpy.types.GeometryNodeAccumulateField,
        inputs=(("Value", value), ("Group Index", face)),
        members={"domain": "CORNER", "data_type": STORED_ATTRIBUTES[value.socket_type][0]},
        socket="Total",
        socket_type=value.socket_type,
    )
    return at_index(totals, "CORNER", first_corner)


def published(geometry: Expr, prefix: Term, fields: Mapping[str, Expr], /) -> Expr:
    def store(mesh: Expr, field: tuple[str, Expr]) -> Expr:
        suffix, value = field
        word = Expr(kind=bpy.types.FunctionNodeInputString, members={"string": suffix}, socket="String", socket_type=bpy.types.NodeSocketString)
        name = Expr(kind=bpy.types.GeometryNodeStringJoin, inputs=(("Delimiter", "_"), ("Strings", prefix), ("Strings", word)), socket="String", socket_type=bpy.types.NodeSocketString)
        return stored(mesh, name, value, domain="FACE")

    return reduce(store, fields.items(), geometry)


# --- [TRANSPORT] ------------------------------------------------------------------------------


@grouped(
    kind=bpy.types.GeometryNodeTree,
    members={"is_modifier": True},
    panels={
        "exposure": ("wet_time", "dry_time", "time_step", "evaporation"),
        "flow": ("gravity", "meters_per_unit", "viscosity", "permeability", "edge_conductivity"),
        "retention": ("pinning_depth", "pore_capacity", "uptake_rate", "pore_drying"),
        "solute": ("concentration", "solubility"),
    },
)
def transport(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    supply: Annotated[Scalar, Meta(description="Film input per unit area in meters per second. Evaluated on faces.")],
    *,
    attribute: Annotated[Term, bpy.types.NodeSocketString, Meta(description="Prefix for film, pinned, absorbed and residue attributes.")] = "water",
    wet_time: Annotated[Scalar, Meta(description="Seconds of continuous supply.")] = 1.0,
    dry_time: Annotated[Scalar, Meta(description="Seconds after supply ends.")] = 0.0,
    time_step: Annotated[Scalar, Meta(description="Positive maximum step length in seconds.")] = 1.0 / 24.0,
    evaporation: Annotated[Scalar, Meta(description="Exposed film loss in meters per second.")] = 0.0,
    gravity: Annotated[Term, bpy.types.NodeSocketVector, Meta(description="Gravity in the mesh coordinate frame, in meters per second squared.")] = (0.0, 0.0, -9.80665),
    meters_per_unit: Annotated[Scalar, Meta(description="Physical length of one mesh coordinate unit in meters.")] = 1.0,
    viscosity: Annotated[Scalar, Meta(description="Kinematic viscosity in square meters per second.")] = 1.0e-6,
    permeability: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative face mobility. Zero closes shared edges around a face.")] = 1.0,
    edge_conductivity: Annotated[Scalar, bpy.types.NodeSocketFloatFactor, Meta(description="Relative mobility on shared edges. Zero creates a barrier.")] = 1.0,
    pinning_depth: Annotated[Scalar, Meta(description="Immobile surface film depth in meters.")] = 0.0,
    pore_capacity: Annotated[Scalar, Meta(description="Pore water capacity as equivalent film depth in meters.")] = 0.0,
    uptake_rate: Annotated[Scalar, Meta(description="Approach rate to pore saturation in inverse seconds.")] = 1.0,
    pore_drying: Annotated[Scalar, Meta(description="Pore drying rate in inverse seconds.")] = 0.0,
    concentration: Annotated[Scalar, Meta(description="Solute supplied in kilograms per cubic meter of liquid.")] = 0.0,
    solubility: Annotated[Scalar, Meta(description="Maximum dissolved mass in kilograms per cubic meter of film.")] = 1.0,
) -> Expr:
    """Replays a wet exposure and drying interval from dry initial conditions.

    Use a mesh with evenly shaped faces at routing scale. Gravity and pressure
    head drive laminar film flux across edges with two distinct incident faces.
    Open and nonmanifold edges stop flow. The indicated relief and face normals
    come from the mesh. Each step debits outgoing volume and dissolved mass
    before adding the same transfers to neighboring faces. Pinned water remains
    available to uptake and evaporation. Residue re-dissolves up to solubility.

    Absorbed saturation connects directly to a material. Map film depth and
    residue loading to the material's response ranges.

    Returns:
        The mesh with face attributes for film and pinned depth in meters,
        absorbed pore saturation and residue in kilograms per square meter.
    """
    index = Expr(kind=bpy.types.GeometryNodeInputIndex, socket="Index", socket_type=bpy.types.NodeSocketInt)
    scale = math("MAXIMUM", meters_per_unit, 0.0)
    area = Expr(kind=bpy.types.GeometryNodeInputMeshFaceArea, socket="Area") * scale**2.0
    normal = Expr(kind=bpy.types.GeometryNodeInputNormal, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    pressure_per_depth = math("MAXIMUM", -vector("DOT_PRODUCT", gravity, normal), 0.0)
    frame, face = capture(geometry, "FACE", {"Area": area, "Pressure": pressure_per_depth, "State": xyz()})

    corner = bpy.types.GeometryNodeCornersOfEdge
    first = Expr(kind=corner, inputs=(("Sort Index", 0),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt)
    second = Expr(kind=corner, inputs=(("Sort Index", 1),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt)
    left, right = face_of_corner(first), face_of_corner(second)
    paired = boolean_math("AND", compare("EQUAL", first.at("Total", bpy.types.NodeSocketInt), 2), compare("NOT_EQUAL", left, right))
    adjacent_area = math("MINIMUM", at_index(face["Area"], "FACE", left), at_index(face["Area"], "FACE", right))
    open_edge = boolean_math("AND", paired, adjacent_area > 0.0)

    ends = Expr(kind=bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=bpy.types.NodeSocketVector)
    span = ends.at("Position 2", bpy.types.NodeSocketVector) - ends
    axis = vector("NORMALIZE", span)
    left_offset, right_offset = (at_index(POSITION, "FACE", face_index) - ends for face_index in (left, right))
    across_left, across_right = (vector("LENGTH", vector("CROSS_PRODUCT", axis, offset)) for offset in (left_offset, right_offset))
    across = across_left + across_right
    offset = right_offset - left_offset
    along = vector("DOT_PRODUCT", axis, offset)
    spacing = math("SQRT", across * across + along * along)
    elevation = vector("DOT_PRODUCT", gravity, offset) * scale
    mobility = math("MAXIMUM", permeability, 0.0) / math("MAXIMUM", viscosity, 0.0)
    left_mobility, right_mobility = (at_index(mobility, "FACE", face_index) for face_index in (left, right))
    shared_mobility = 2.0 * left_mobility * right_mobility / (left_mobility + right_mobility)
    conductance = shared_mobility * math("MAXIMUM", edge_conductivity, 0.0) * vector("LENGTH", span) / (3.0 * spacing)
    mesh, edge = capture(frame, "EDGE", {"Left": left, "Right": right, "Elevation": elevation, "Conductance": switched(open_edge, 0.0, conductance)})

    corner_face = face_of_corner(index)
    corner_edge = Expr(kind=bpy.types.GeometryNodeEdgesOfCorner, socket="Next Edge Index", socket_type=bpy.types.NodeSocketInt)
    face_corner = Expr(kind=bpy.types.GeometryNodeCornersOfFace, inputs=(("Sort Index", 0),), socket="Corner Index", socket_type=bpy.types.NodeSocketInt)
    orientation = switched(compare("EQUAL", corner_face, at_index(edge["Left"], "EDGE", corner_edge)), -1.0, 1.0)
    storage = face["Area"] * math("MAXIMUM", pore_capacity, 0.0)
    pinned = face["Area"] * math("MAXIMUM", pinning_depth, 0.0)
    soluble = math("MAXIMUM", solubility, 0.0)
    wet_duration = math("MAXIMUM", wet_time, 0.0)
    duration = wet_duration + math("MAXIMUM", dry_time, 0.0)
    iterations = float_to_int(duration / math("MAXIMUM", time_step, 0.0), rounding_mode="CEILING")

    def step(iteration: Expr, held: Mapping[str, Expr]) -> Mapping[str, Expr]:
        age = iteration * time_step
        elapsed = math("MINIMUM", time_step, math("MAXIMUM", duration - age, 0.0))
        wet = math("MINIMUM", elapsed, math("MAXIMUM", wet_duration - age, 0.0))
        previous = held["State"]
        incoming = math("MAXIMUM", supply, 0.0) * face["Area"] * wet
        absorbed = previous["Y"] * math("EXPONENT", -elapsed * math("MAXIMUM", pore_drying, 0.0))
        unfilled = math("MAXIMUM", storage - absorbed, 0.0)
        pore_fill = math("MINIMUM", previous["X"] + incoming, unfilled * (1.0 - math("EXPONENT", -elapsed * math("MAXIMUM", uptake_rate, 0.0))))
        volume = previous["X"] + incoming - pore_fill
        solute = previous["Z"] + incoming * math("MAXIMUM", concentration, 0.0)
        dissolved_concentration = math("MINIMUM", solute / volume, soluble)

        mobile = math("MAXIMUM", volume - pinned, 0.0)
        pressure = face["Pressure"] * volume / face["Area"]
        head_difference = edge["Elevation"] + (at_index(pressure, "FACE", edge["Left"]) - at_index(pressure, "FACE", edge["Right"]))
        donor = switched(head_difference > 0.0, edge["Right"], edge["Left"])
        requested = elapsed * edge["Conductance"] * head_difference * at_index(mobile / face["Area"], "FACE", donor) ** 3.0
        leaving = sum_by_face(math("MAXIMUM", orientation * at_index(requested, "EDGE", corner_edge), 0.0), corner_face, face_corner)
        transferred = requested * at_index(math("MINIMUM", 1.0, mobile / leaving), "FACE", donor)
        flux = xyz(transferred, transferred * at_index(dissolved_concentration, "FACE", donor))
        net = sum_by_face(vector("SCALE", at_index(flux, "EDGE", corner_edge), orientation), corner_face, face_corner)

        film = math("MAXIMUM", volume - net["X"] - elapsed * face["Area"] * math("MAXIMUM", evaporation, 0.0), 0.0)
        state = xyz(film, absorbed + pore_fill, math("MAXIMUM", solute - net["Y"], 0.0))
        updated, captured = capture(held["Geometry"], "FACE", {"State": state})
        return {"Geometry": updated, "State": captured["State"]}

    result = repeat_zone(iterations, (("Geometry", bpy.types.NodeSocketGeometry, mesh), ("State", bpy.types.NodeSocketVector, face["State"])), step)
    state = result["State"]
    return published(
        result["Geometry"],
        attribute,
        {
            "film": state["X"] / face["Area"],
            "pinned": math("MINIMUM", state["X"], pinned) / face["Area"],
            "absorbed": state["Y"] / storage,
            "residue": math("MAXIMUM", state["Z"] - soluble * state["X"], 0.0) / face["Area"],
        },
    )


__all__ = ["transport"]
