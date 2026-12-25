"""Simulation and For Each Element regions."""

from collections.abc import Callable
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Option
import msgspec

from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.regions import carried_zone, items, projected, region_input, region_output, wired
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.interfaces.zones import ZoneItems, ZoneSection

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Empty(msgspec.Struct, frozen=True):
    """Record without values, for a body that generates nothing."""


class ForeachResult[M: msgspec.Struct, G: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
    """Original geometry with the record of each element, and the joined records the bodies generated."""

    geometry: Expr
    main: M
    generated: G


# --- [OPERATIONS] -----------------------------------------------------------------------


def simulation_zone[S: msgspec.Struct](state: S, body: Callable[[Expr, S], S], /, *, skip: Term = False, key: Option[Key] = NOTHING) -> S:
    """Carries a record through frame updates, the body reading the seconds since the last one."""
    return carried_zone(
        (bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeSimulationOutput), ZoneSection.STATE, state, ("Delta Time", bpy.types.NodeSocketFloat), body, key, final=(("Skip", skip),)
    )


def foreach_zone[S: msgspec.Struct, M: msgspec.Struct, G: msgspec.Struct](
    geometry: Term,
    fields: S,
    body: Callable[[Expr, Expr | None, S], tuple[M, G]],
    /,
    *,
    domain: "rna_enums.AttributeDomainItems" = "POINT",
    selection: Term = True,
    inspection_index: int = 0,
    key: Option[Key] = NOTHING,
) -> ForeachResult[M, G]:
    """Applies a body on selected elements, which returns a record for the element and one of generated geometry with its fields."""
    entry = region_input(bpy.types.GeometryNodeForeachGeometryElementInput, key, ("Geometry", geometry), ("Selection", selection), *wired(ZoneSection.INPUT, fields))
    main, generated = body(
        entry.at("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),
        None if domain == "CORNER" else entry.at("Element", bpy.types.NodeSocketGeometry),
        projected(fields, entry, ZoneSection.INPUT, structure_type="SINGLE"),
    )
    output = region_output(
        bpy.types.GeometryNodeForeachGeometryElementOutput,
        entry,
        key,
        ZoneItems(sections=((ZoneSection.INPUT, items(fields)), (ZoneSection.MAIN, items(main)), (ZoneSection.GENERATION, items(generated)))),
        {"domain": domain, "inspection_index": inspection_index},
        *wired(ZoneSection.MAIN, main),
        *wired(ZoneSection.GENERATION, generated),
    )
    return ForeachResult(
        geometry=output.at("Geometry", bpy.types.NodeSocketGeometry),
        main=projected(main, output, ZoneSection.MAIN, structure_type="FIELD"),
        generated=projected(generated, output, ZoneSection.GENERATION),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Empty", "ForeachResult", "foreach_zone", "simulation_zone"]
