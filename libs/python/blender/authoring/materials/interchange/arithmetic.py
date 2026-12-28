"""Blender math operations shared by MaterialX reading and writing."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

from rasm.nodes.expressions.values import is_vector_operation

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

SCALAR_OPERATIONS: Final[Mapping[str, "rna_enums.NodeMathItems"]] = MappingProxyType({
    **{mode.lower(): mode for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER", "FLOOR", "CEIL", "SQRT", "SIGN", "ROUND", "TRUNC")},
    "atan2": "ARCTAN2",
    "absval": "ABSOLUTE",
    "min": "MINIMUM",
    "max": "MAXIMUM",
    "sin": "SINE",
    "cos": "COSINE",
    "tan": "TANGENT",
    "asin": "ARCSINE",
    "acos": "ARCCOSINE",
    "exp": "EXPONENT",
    "modulo": "FLOORED_MODULO",
})
VECTOR_OPERATIONS: Final[Mapping[str, "rna_enums.NodeVecMathItems"]] = MappingProxyType({
    **{name: mode for name, mode in SCALAR_OPERATIONS.items() if is_vector_operation(mode)},
    "normalize": "NORMALIZE",
    "distance": "DISTANCE",
    "dotproduct": "DOT_PRODUCT",
    "crossproduct": "CROSS_PRODUCT",
    "magnitude": "LENGTH",
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
