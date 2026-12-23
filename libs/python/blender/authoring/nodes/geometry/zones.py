"""Simulation and For Each Element regions."""

from collections.abc import Callable, Iterable, Mapping
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Option
import msgspec

from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.regions import bind_sockets, carry_region, project_sockets, region_input, region_output, wire_sockets
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class ForeachResult(msgspec.Struct, frozen=True, kw_only=True):
    """Original geometry with main result fields and separate generation results."""

    geometry: Expr
    main: Mapping[str, Expr]
    generated: Mapping[str, Expr]


# --- [OPERATIONS] -----------------------------------------------------------------------


def simulation_zone(
    state: Iterable[tuple[SocketItem, Term]], body: Callable[[Expr, Mapping[str, Expr]], Mapping[str, Term]], /, *, skip: Term = False, key: Option[Key] = NOTHING
) -> Mapping[str, Expr]:
    """Carries simulation state through frame updates, using Blender's capture domain for each declared field."""
    return carry_region(
        (bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeSimulationOutput), ZoneSection.STATE, state, ("Delta Time", bpy.types.NodeSocketFloat), body, key, final=(("Skip", skip),)
    )


def foreach_zone(
    geometry: Term,
    fields: Iterable[tuple[SocketItem, Term]],
    main: Iterable[SocketItem],
    generated: Iterable[SocketItem],
    body: Callable[[Expr, Expr | None, Mapping[str, Expr]], tuple[Mapping[str, Term], Mapping[str, Term]]],
    /,
    *,
    domain: "rna_enums.AttributeDomainItems" = "POINT",
    selection: Term = True,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> ForeachResult:
    """Applies a body on selected elements and returns original geometry, main fields, and joined generated geometry with its fields."""
    entries = tuple(fields)
    inputs, main_ports, generated_ports = tuple(item for item, _ in entries), tuple(main), tuple(generated)
    entry = region_input(bpy.types.GeometryNodeForeachGeometryElementInput, key, ("Geometry", geometry), ("Selection", selection), *wire_sockets(ZoneSection.INPUT, entries))
    original, new = body(
        entry.at("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),
        None if domain == "CORNER" else entry.at("Element", bpy.types.NodeSocketGeometry),
        project_sockets(entry, ZoneSection.INPUT, inputs, structure_type="SINGLE"),
    )
    output = region_output(
        bpy.types.GeometryNodeForeachGeometryElementOutput,
        entry,
        key,
        ZoneItems(sections=((ZoneSection.INPUT, inputs), (ZoneSection.MAIN, main_ports), (ZoneSection.GENERATION, generated_ports))),
        {"domain": domain, "inspection_index": inspection_index},
        *bind_sockets(ZoneSection.MAIN, main_ports, original),
        *bind_sockets(ZoneSection.GENERATION, generated_ports, new),
    )
    return ForeachResult(
        geometry=output.at("Geometry", bpy.types.NodeSocketGeometry),
        main=project_sockets(output, ZoneSection.MAIN, main_ports, structure_type="FIELD"),
        generated=project_sockets(output, ZoneSection.GENERATION, generated_ports),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ForeachResult", "foreach_zone", "simulation_zone"]
