"""Resolve authored shader sockets and fallback values."""

from collections.abc import Mapping

from expression import option

from rasm.materials.surfaces.closures import Bsdf, bsdf_socket, stock_default
from rasm.nodes.expressions.terms import Term


def socket_name(kind: Bsdf, role: str, /) -> str:
    """Resolve a shader role to its native socket name."""
    return bsdf_socket(kind, role) or role


def value_or[T](value: T | None, default: T, /) -> T:
    """Use the fallback only for an absent term, preserving zero and disconnected values."""
    return default if value is None else value


def input_value(kind: Bsdf, role: str, native: Mapping[str, Term], /) -> Term:
    """Read a shader input or the node's default for the selected BSDF."""
    socket = socket_name(kind, role)
    return option.of_optional(native.get(socket)).default_with(lambda: stock_default(kind, socket))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["input_value", "socket_name", "value_or"]
