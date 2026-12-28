"""Simulation and For Each Element regions."""

from collections.abc import Callable
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Option
import msgspec

from rasm.nodes.expressions.regions import carried_zone, declared, projected, region_input, region_output, Terms, wired
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.interfaces.zones import ZoneSection
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Empty(msgspec.Struct, frozen=True):
    """Record without values, for a body that generates nothing."""


class ForeachResult[M: Terms, G: Terms](msgspec.Struct, frozen=True, kw_only=True):
    """Original geometry with the record of each element, and the joined records the bodies generated."""

    geometry: Expr
    main: M
    generated: G


# --- [OPERATIONS] -----------------------------------------------------------------------


def simulation_zone[S: Terms](state: S, body: Callable[[Expr, S], S], /, *, skip: Term = False, key: Option[Identifier] = NOTHING) -> S:
    """Carries a record through frame updates, the body reading the seconds since the last one, a field stored on the domain its annotation names, points without one."""
    pair = (bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeSimulationOutput)
    return carried_zone(pair, ZoneSection.STATE, state, ("Delta Time", bpy.types.NodeSocketFloat), body, key, final=(("Skip", skip),))


def foreach_zone[S: Terms, M: Terms, G: Terms](
    geometry: Term,
    fields: S,
    body: Callable[[Expr, Expr | None, S], tuple[M, G]],
    /,
    *,
    domain: "rna_enums.AttributeDomainItems" = "POINT",
    selection: Term = True,
    inspection_index: int = 0,
    key: Option[Identifier] = NOTHING,
) -> ForeachResult[M, G]:
    """Applies a body on selected elements, which returns a record for the element and one of generated geometry, each followed by its fields."""
    entry = region_input(bpy.types.GeometryNodeForeachGeometryElementInput, key, ("Geometry", geometry), ("Selection", selection), *wired(ZoneSection.INPUT, fields))
    main, generated = body(
        entry.at("Index", bpy.types.NodeSocketInt, structure_type="SINGLE"),
        None if domain == "CORNER" else entry.at("Element", bpy.types.NodeSocketGeometry),
        projected(fields, entry, ZoneSection.INPUT, lambda _: "SINGLE"),
    )
    content = declared((ZoneSection.INPUT, fields), (ZoneSection.MAIN, main), (ZoneSection.GENERATION, generated))
    members, results = {"domain": domain, "inspection_index": inspection_index}, (*wired(ZoneSection.MAIN, main), *wired(ZoneSection.GENERATION, generated))
    output = region_output(bpy.types.GeometryNodeForeachGeometryElementOutput, entry, key, content, members, *results)
    return ForeachResult(
        geometry=output.at("Geometry", bpy.types.NodeSocketGeometry),
        main=projected(main, output, ZoneSection.MAIN, lambda _: "FIELD"),
        generated=projected(generated, output, ZoneSection.GENERATION, lambda item: "AUTO" if item.kind is bpy.types.NodeSocketGeometry else "FIELD"),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Empty", "ForeachResult", "foreach_zone", "simulation_zone"]
