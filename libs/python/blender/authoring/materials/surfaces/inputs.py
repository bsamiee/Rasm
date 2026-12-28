"""Shader socket types, fallback values, and arithmetic and color matrices on literal or connected terms."""

from collections.abc import Iterable
from typing import Annotated, overload, TYPE_CHECKING

import bpy
import msgspec

from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import clamp, combine_xyz, elementwise, Expr, Input, vector_math
from rasm.nodes.groups.functions import node_group

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------

type Factor = Annotated[Input[float], bpy.types.NodeSocketFloatFactor]
type Ior = Annotated[Input[float], msgspec.Meta(ge=1.0, le=3.0)]
type Color = Annotated[Input, bpy.types.NodeSocketColor]

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]

# --- [OPERATIONS] -----------------------------------------------------------------------


def value_or[T](value: T | None, default: T, /) -> T:
    """Use the fallback only for an absent term, preserving zero and disconnected values."""
    return default if value is None else value


def ports(terms: Iterable[tuple[str, Input]], /) -> dict[str, Input]:
    """Collects the terms that are stated."""
    return {name: term for name, term in terms if term is not None}


@overload
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Input[float]) -> Input[float]: ...


@overload
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Input) -> Input: ...


def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Input) -> Input:
    """Computes an operation on literals, or on connected terms the node that remains once those deciding nothing are left out."""
    return simplified(elementwise(operation, *operands))


@overload
def product(first: Input[float], second: Input[float], /) -> Input[float]: ...


@overload
def product(first: Input, second: Input, /) -> Input: ...


def product(first: Input, second: Input, /) -> Input:
    """Multiplies two terms."""
    return arithmetic("MULTIPLY", first, second)


def lanes(color: Input, /) -> tuple[Input[float], Input[float], Input[float]]:
    """Red, green and blue of a color, or X, Y and Z of a vector."""
    match color:
        case Expr(socket_type=bpy.types.NodeSocketVector):
            return color["X"], color["Y"], color["Z"]
        case Expr():
            return color["Red"], color["Green"], color["Blue"]
        case (int() | float() as red, int() | float() as green, int() | float() as blue, *_):
            return red, green, blue
        case _:
            raise TypeError(color)


@overload
def unit_factor(value: Expr, /) -> Expr: ...


@overload
def unit_factor(value: Input, /) -> Expr | float: ...


def unit_factor(value: Input, /) -> Expr | float:
    """Restricts a factor to its physical interval."""
    return min(1.0, max(0.0, value)) if isinstance(value, int | float) else clamp(value)


# --- [COLOR]


@node_group(bpy.types.ShaderNodeTree, key="color_color_matrix", name=bpy.path.display_name("color_matrix"))
def color_matrix(color: ColorExpr, red: VectorExpr, green: VectorExpr, blue: VectorExpr, gain: Expr) -> ColorExpr:
    """Shared shader group multiplying color by matrix rows and gain."""
    return vector_math("SCALE", combine_xyz(*(vector_math("DOT_PRODUCT", color, row) for row in (red, green, blue))), gain)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["color_matrix"]
