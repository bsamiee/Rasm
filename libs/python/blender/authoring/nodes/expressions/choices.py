"""Socket comparisons and conditional selection."""

from collections.abc import Mapping
from functools import reduce
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some

from rasm.nodes.expressions.terms import broadcast_term, Expr, math, rgba, Scalar, Term, vector, widest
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
    chosen, selected = (None, selector) if isinstance(selector, MenuItem) else (selector, None)
    return Expr(
        kind=bpy.types.GeometryNodeMenuSwitch,
        inputs=(*(() if chosen is None else (("Menu", chosen),)), *enumerate((broadcast_term(value, kind) for value in cases.values()), 1)),
        members={"data_type": DATA_TYPES[kind]},
        content=Some(MenuItems(items=tuple(cases), selected=selected)),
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
    shape = widest(on, off)
    branches = ((off, math("SUBTRACT", 1.0, gate)), (on, gate))
    match shape:
        case bpy.types.NodeSocketColor:
            separated = tuple((Expr.of(bpy.types.ShaderNodeSeparateColor, broadcast_term(branch, shape), members={"mode": "RGB"}), mask) for branch, mask in branches)
            red, green, blue, alpha = (math("ADD", *(math("DIVIDE", parts.at(channel), mask) for parts, mask in separated)) for channel in ("Red", "Green", "Blue", "Alpha"))
            return rgba(red, green, blue, alpha)
        case _:
            operation = vector if shape is bpy.types.NodeSocketVector else math
            return operation("ADD", *(operation("DIVIDE", branch, mask) for branch, mask in branches))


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
    carrier = base_socket(data_type) if data_type is not None else widest(a, b)
    exact = operation in {"EQUAL", "NOT_EQUAL"}
    shape: type[bpy.types.NodeSocket]
    match carrier, operation:
        case _, "BRIGHTER" | "DARKER":
            shape = bpy.types.NodeSocketColor
        case bpy.types.NodeSocketBool, _:
            shape = bpy.types.NodeSocketInt
        case bpy.types.NodeSocketColor, _ if not exact:
            shape = bpy.types.NodeSocketVector
        case _:
            shape = carrier
    vector_mode = shape is bpy.types.NodeSocketVector
    extras = tuple(
        (address, value)
        for address, value, enabled in (
            ("Epsilon", epsilon, exact and shape in {bpy.types.NodeSocketFloat, bpy.types.NodeSocketVector, bpy.types.NodeSocketColor}),
            ("Angle", angle, vector_mode and mode == "DIRECTION"),
            ("C", dot, vector_mode and mode == "DOT_PRODUCT"),
        )
        if value is not None and enabled
    )
    return Expr(
        kind=bpy.types.FunctionNodeCompare,
        inputs=(("A", broadcast_term(a, shape)), ("B", broadcast_term(b, shape)), *extras),
        members={"data_type": DATA_TYPES[shape], "mode": mode, "operation": operation},
        socket="Result",
        socket_type=bpy.types.NodeSocketBool,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompareMode", "compare", "enable_output", "equal", "menu", "menus", "switched", "where"]
