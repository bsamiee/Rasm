"""Socket comparisons and conditional selection."""

from collections.abc import Mapping
from functools import reduce
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some

from rasm.nodes.expressions.terms import broadcast_term, elementwise, Expr, math, rgba, Scalar, Term, widest
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type CompareMode = Literal["ELEMENT", "LENGTH", "AVERAGE", "DOT_PRODUCT", "DIRECTION"]

# --- [OPERATIONS] -----------------------------------------------------------------------


def switched(gate: Scalar, off: Term, on: Term, /) -> Expr:
    """Builds a native Switch with lazy evaluation for a single-value gate."""
    shape = widest(off, on)
    return Expr(
        kind=bpy.types.GeometryNodeSwitch,
        inputs=(("Switch", gate), ("False", broadcast_term(off, shape)), ("True", broadcast_term(on, shape))),
        members={"input_type": DATA_TYPES[shape]},
        socket="Output",
        socket_type=shape,
    )


def enable_output(enable: Term, value: Term, /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Pass the input through when enabled and use the socket default otherwise."""
    shape = socket_type.map(base_socket).default_with(lambda: widest(value))
    return Expr(kind=bpy.types.NodeEnableOutput, inputs=(("Enable", enable), ("Value", value)), members={"data_type": DATA_TYPES[shape]}, socket_type=shape)


def menu(selector: Term | MenuItem, cases: Mapping[MenuItem, Term], /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Menu Switch over items in case order."""
    kind = socket_type.map(base_socket).default_with(lambda: widest(*cases.values()))
    cased = enumerate((broadcast_term(value, kind) for value in cases.values()), 1)
    chosen = () if selector is None or isinstance(selector, MenuItem) else (("Menu", selector),)
    return Expr(
        kind=bpy.types.GeometryNodeMenuSwitch,
        inputs=(*chosen, *cased),
        members={"data_type": DATA_TYPES[kind]},
        content=Some(MenuItems(items=tuple(cases), selected=selector if isinstance(selector, MenuItem) else None)),
        socket="Output",
        socket_type=kind,
    )


def menus(selector: Term | MenuItem, cases: Mapping[MenuItem, tuple[Term, ...]], /) -> tuple[Expr, *tuple[Expr, ...]]:
    """Selects each column using the same native menu's choice outputs."""
    head, *rest = zip(*cases.values(), strict=True)
    switch = menu(selector, dict(zip(cases, head, strict=True)))
    gates = tuple(switch.at(index, bpy.types.NodeSocketBool) for index in range(1, len(cases) + 1))

    def chosen(column: tuple[Term, ...]) -> Expr:
        initial = menu(None, {}, socket_type=Some(widest(*column)))
        return reduce(lambda held, case: switched(case[0], held, case[1]), zip(gates, column, strict=True), initial)

    return (switch, *map(chosen, rest))


def where(gate: Term, on: Term, off: Term) -> Expr:
    """Selects each pixel by binary mask over both evaluated branches, dropping nonfinite values on the unselected branch."""

    def chosen(on: Term, off: Term) -> Expr:
        return elementwise("ADD", elementwise("DIVIDE", on, gate), elementwise("DIVIDE", off, math("SUBTRACT", 1.0, gate)))

    match widest(on, off):
        case bpy.types.NodeSocketColor as shape:
            sides = tuple(Expr.of(bpy.types.ShaderNodeSeparateColor, broadcast_term(side, shape), members={"mode": "RGB"}) for side in (on, off))
            return rgba(*(chosen(*(side.at(channel) for side in sides)) for channel in ("Red", "Green", "Blue", "Alpha")))
        case _:
            return chosen(on, off)


def equal(a: Scalar, b: Scalar, /) -> Expr:
    """Builds exact float Compare of two scalars."""
    return compare("EQUAL", a, b, data_type=bpy.types.NodeSocketFloat, epsilon=0.0)


def compare(
    operation: "rna_enums.NodeCompareOperationItems",
    a: Term,
    b: Term,
    /,
    *,
    data_type: type[bpy.types.NodeSocket] | None = None,
    mode: CompareMode = "ELEMENT",
    epsilon: Scalar | None = None,
    angle: Scalar | None = None,
    dot: Scalar | None = None,
) -> Expr:
    """Compares native operands with optional tolerance, angle, or dot-product threshold."""
    carrier = widest(a, b) if data_type is None else base_socket(data_type)
    shape: type[bpy.types.NodeSocket]
    match carrier, operation:
        case _, "BRIGHTER" | "DARKER":
            shape = bpy.types.NodeSocketColor
        case bpy.types.NodeSocketBool, _:
            shape = bpy.types.NodeSocketInt
        case bpy.types.NodeSocketColor, "LESS_THAN" | "LESS_EQUAL" | "GREATER_THAN" | "GREATER_EQUAL":
            shape = bpy.types.NodeSocketVector
        case _:
            shape = carrier
    thresholds = ((address, value) for address, value in (("Epsilon", epsilon), ("Angle", angle), ("C", dot)) if value is not None)
    return Expr(
        kind=bpy.types.FunctionNodeCompare,
        inputs=(("A", broadcast_term(a, shape)), ("B", broadcast_term(b, shape)), *thresholds),
        members={"data_type": DATA_TYPES[shape], "mode": mode, "operation": operation},
        socket="Result",
        socket_type=bpy.types.NodeSocketBool,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompareMode", "compare", "enable_output", "equal", "menu", "menus", "switched", "where"]
