"""What objects and materials hold, counted to tell what a file no longer does."""

from collections import Counter
from collections.abc import Iterable, Iterator, Mapping
from itertools import chain
from pathlib import Path
import re
from types import MappingProxyType

import bpy
import mathutils

from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.records.faults import Fault, Reason
from rasm.records.iterables import grouped

# --- [OPERATIONS] -----------------------------------------------------------------------


def held_parts(blocks: Iterable[bpy.types.ID], /) -> Mapping[str, Counter[str]]:
    """Counts the parts of each object and material by its name: its layers, groups, modifiers, slots and custom properties, and the inputs of its surface."""
    rows = grouped((_key(block.name), tuple(_parts(block))) for block in blocks if isinstance(block, bpy.types.Object | bpy.types.Material))
    return MappingProxyType({name: Counter(chain.from_iterable(parts)) for name, parts in rows.items()})


def lost_parts(path: Path, exported: Mapping[str, Counter[str]], held: Mapping[str, Counter[str]], /) -> Mapping[str, tuple[Fault, ...]]:
    """Returns what was exported and is not in what a file gave back, by the name of the object or material."""
    lost = {name: tuple(parts - held[name]) if name in held else None for name, parts in exported.items()}
    return MappingProxyType({
        name: Fault.of(Reason.ABSENT, path, member=name) if missing is None else tuple(fault for part in missing for fault in Fault.of(Reason.ABSENT, name, member=part))
        for name, missing in lost.items()
        if missing != ()
    })


def _key(name: str, /) -> str:
    """Reads a name as every format spells it, without the number Blender adds to one already taken."""
    return re.sub(r"\W+", "_", re.sub(r"\.\d{3,}$", "", name))


def _parts(block: bpy.types.Object | bpy.types.Material, /) -> Iterator[str]:
    match block:
        case bpy.types.Object(type=kind, data=data):
            yield f"{kind.capitalize()} data"
            yield from chain.from_iterable(map(_named, filter(None, (block, data, getattr(data, "shape_keys", None)))))
            yield from map("custom property {}".format, block.keys())
            if (motion := block.animation_data) is not None and (motion.action is not None or motion.nla_tracks or motion.drivers):
                yield "animation"
        case bpy.types.Material(node_tree=bpy.types.NodeTree() as tree) if (output := tree.get_output_node("ALL")) is not None:
            for link in output.inputs[0].links or ():
                for socket in link.from_node.inputs if link.from_node is not None else ():
                    yield f"texture or node at {socket.name}" if socket.is_linked else f"{socket.name} {_shown(getattr(socket, 'default_value', None))}"
        case _:
            return


def _named(struct: BpyStruct, /) -> Iterator[str]:
    """Names each item of a struct's collections, a UV map or color as the attribute it is."""
    collections = (
        (prop.identifier, prop.fixed_type)
        for prop in rna_definition(struct).properties
        if isinstance(prop, bpy.types.CollectionProperty) and not prop.is_runtime and prop.fixed_type is not None and prop.fixed_type.name_property is not None
    )
    rows = dict.fromkeys(
        (kind.name, item.name)
        for member, kind in collections
        if not issubclass(type(kind), bpy.types.ID)
        for item in getattr(struct, member)
        if item is not None and item.name and not item.name.startswith(".")
    )
    attribute = bpy.types.Attribute.bl_rna.name
    return (f"{kind} {_key(name)}" for kind, name in rows if kind == attribute or (attribute, name) not in rows)


def _shown(value: object, /) -> str:
    """Rounds a value to what a text format keeps."""
    match value:
        case float():
            return f"{value:.3g}"
        case mathutils.Vector() | mathutils.Euler() | bpy.types.bpy_prop_array():
            return " ".join(map(_shown, value))
        case _:
            return str(value)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
