"""Namespaced ownership marks on Blender IDs and nodes."""

from collections.abc import Iterator
from functools import partial
from typing import Annotated, Self

import bpy
from expression import NOTHING, Nothing, Ok, Option, option, Some
from expression.extra.result import catch
import idprop
import msgspec
from typing_extensions import TypeForm

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.references import collection_name
from rasm.datablocks.rna.values import converted_value, custom_read
from rasm.records.faults import Fault, Outcome
from rasm.records.stores import ContentHash

# --- [TYPES] ----------------------------------------------------------------------------

type Key = Annotated[str, msgspec.Meta(pattern=r"\A[a-z][a-z0-9]*(?:_[a-z0-9]+)*\Z")]


class Mark(msgspec.Struct, frozen=True, kw_only=True):
    """Purpose, source, content, and slot stored on a local or linked ID or node."""

    key: Key
    of: Option[bpy.types.ID] = NOTHING
    content: Option[ContentHash] = NOTHING
    slot: Option[int] = NOTHING

    @classmethod
    def read(cls, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Option[Self]:
        """Reads the namespace's mark. Missing or invalid keys yield Nothing. Optional fields decode independently."""
        match custom_read(holder, namespace):
            case Ok(idprop.types.IDPropertyGroup() as held):
                return mark_field(held, "key", Key).map(
                    lambda key: cls(key=key, of=mark_field(held, "of", bpy.types.ID), content=mark_field(held, "content", ContentHash), slot=mark_field(held, "slot", int))
                )
            case _:
                return NOTHING

    def write(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Outcome[None]:
        """Writes the mark's present fields under the supplied custom property name."""
        fields = {name: held for name, value in msgspec.structs.asdict(self).items() for held in (value.to_list() if isinstance(value, Some | Nothing) else (value,))}
        return catch(holder.__setitem__, exception=TypeError)(namespace, fields).map_error(partial(Fault.of, HostReason.REFUSED, namespace))


# --- [OPERATIONS] -----------------------------------------------------------------------


def prefix(namespace: str, /) -> str:
    """Returns the prefix of a namespace's declared property identifiers."""
    return f"{namespace.lower()}_"


def identifier(namespace: str, key: Key, /) -> str:
    """Returns the stable property identifier within a namespace."""
    return f"{prefix(namespace)}{key}"


def mark_field[V](held: idprop.types.IDPropertyGroup, name: str, kind: TypeForm[V], /) -> Option[V]:
    """Returns a stored mark field as kind, Nothing for an absent or invalid field."""
    value: object = held.get(name)
    return option.of_optional(value).bind(lambda stored: converted_value(stored, kind, name).to_option())


def local_marks[T: bpy.types.ID](data: bpy.types.BlendData, namespace: str, kind: type[T], /) -> Iterator[tuple[T, Mark]]:
    """Yields marked local blocks of kind in collection order."""
    return ((block, mark) for block in getattr(data, collection_name(kind)) if isinstance(block, kind) and block.library is None for mark in Mark.read(namespace, block).to_list())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Key", "Mark", "identifier", "local_marks", "prefix"]
