"""Compare, Switch, Menu Switch and Enable Output nodes, and choice per pixel."""

from collections.abc import Mapping
from enum import Enum
from functools import reduce
from typing import Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some

from rasm.nodes.expressions.values import broadcast, combine_color, elementwise, Expr, Input, math, socket_type_of
from rasm.nodes.interfaces.menus import Choice, MenuItem, MenuItems
from rasm.nodes.interfaces.socket_types import base_socket, DATA_TYPES

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type CompareMode = Literal["ELEMENT", "LENGTH", "AVERAGE", "DOT_PRODUCT", "DIRECTION"]

# --- [OPERATIONS] -----------------------------------------------------------------------


def switch(gate: Input[float], off: Input, on: Input, /) -> Expr:
    """Builds a native Switch with lazy evaluation for a single-value gate."""
    shape = socket_type_of(off, on)
    return Expr(
        kind=bpy.types.GeometryNodeSwitch,
        inputs=(("Switch", gate), ("False", broadcast(off, shape)), ("True", broadcast(on, shape))),
        members={"input_type": DATA_TYPES[shape]},
        socket="Output",
        socket_type=shape,
    )


def enable_output(enable: Input, value: Input, /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Pass the input through when enabled and use the socket default otherwise."""
    shape = socket_type.map(base_socket).default_with(lambda: socket_type_of(value))
    return Expr(kind=bpy.types.NodeEnableOutput, inputs=(("Enable", enable), ("Value", value)), members={"data_type": DATA_TYPES[shape]}, socket_type=shape)


def menu_switch[C: MenuItem | Choice](selector: Input | C, cases: Mapping[C, Input], /, *, socket_type: Option[type[bpy.types.NodeSocket]] = NOTHING) -> Expr:
    """Builds Menu Switch over items, enum members or case classes in case order, a selector given as one of them fixing the choice."""
    kind = socket_type.map(base_socket).default_with(lambda: socket_type_of(*cases.values()))
    chosen = MenuItem.of(selector) if isinstance(selector, MenuItem | Enum | type) else None
    cased = enumerate((broadcast(value, kind) for value in cases.values()), 1)
    return Expr(
        kind=bpy.types.GeometryNodeMenuSwitch,
        inputs=(*(() if selector is None or chosen is not None else (("Menu", selector),)), *cased),
        members={"data_type": DATA_TYPES[kind]},
        content=Some(MenuItems(items=tuple(map(MenuItem.of, cases)), selected=chosen)),
        socket="Output",
        socket_type=kind,
    )


def menu_switches[C: MenuItem | Choice](selector: Input | C, cases: Mapping[C, tuple[Input, ...]], /) -> tuple[Expr, *tuple[Expr, ...]]:
    """Selects each column using the same native menu's choice outputs."""
    head, *rest = zip(*cases.values(), strict=True)
    first = menu_switch(selector, dict(zip(cases, head, strict=True)))
    gates = tuple(first.at(index, bpy.types.NodeSocketBool) for index in range(1, len(cases) + 1))

    def chosen(column: tuple[Input, ...]) -> Expr:
        initial = menu_switch(None, dict[MenuItem, Input](), socket_type=Some(socket_type_of(*column)))
        return reduce(lambda held, case: switch(case[0], held, case[1]), zip(gates, column, strict=True), initial)

    return (first, *map(chosen, rest))


def where(gate: Input, on: Input, off: Input) -> Expr:
    """Selects each pixel by binary mask over both evaluated branches, dropping nonfinite values on the unselected branch."""

    def chosen(on: Input, off: Input) -> Expr:
        return elementwise("ADD", elementwise("DIVIDE", on, gate), elementwise("DIVIDE", off, math("SUBTRACT", 1.0, gate)))

    match socket_type_of(on, off):
        case bpy.types.NodeSocketColor as shape:
            sides = tuple(Expr.of(bpy.types.ShaderNodeSeparateColor, broadcast(side, shape), members={"mode": "RGB"}) for side in (on, off))
            return combine_color(*(chosen(*(side.at(channel) for side in sides)) for channel in ("Red", "Green", "Blue", "Alpha")))
        case _:
            return chosen(on, off)


def compare(
    operation: "rna_enums.NodeCompareOperationItems",
    a: Input,
    b: Input,
    /,
    *,
    data_type: type[bpy.types.NodeSocket] | None = None,
    mode: CompareMode = "ELEMENT",
    epsilon: Input[float] | None = None,
    angle: Input[float] | None = None,
    dot: Input[float] | None = None,
) -> Expr:
    """Compares native operands with optional tolerance, angle, or dot-product threshold."""
    carrier = socket_type_of(a, b) if data_type is None else base_socket(data_type)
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
        inputs=(("A", broadcast(a, shape)), ("B", broadcast(b, shape)), *thresholds),
        members={"data_type": DATA_TYPES[shape], "mode": mode, "operation": operation},
        socket="Result",
        socket_type=bpy.types.NodeSocketBool,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["compare", "enable_output", "menu_switch", "menu_switches", "switch", "where"]
