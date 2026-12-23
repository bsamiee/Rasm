"""Path-based RNA edits, value comparison, and native dependency order."""

from collections.abc import Iterable, Mapping
from types import MappingProxyType
from typing import Final

import bpy
from expression import Option

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import Native, rna_definition, RnaPath, Step, Struct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

LEADING: Final[Mapping[bpy.types.Property, int]] = MappingProxyType({
    struct.bl_rna.properties[name]: rank
    for rank, (struct, name) in enumerate((
        (bpy.types.RenderSettings, "engine"),
        (bpy.types.ImageFormatSettings, "media_type"),
        (bpy.types.ImageFormatSettings, "file_format"),
        (bpy.types.ImageFormatSettings, "color_management"),
        (bpy.types.ColorManagedInputColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedSequencerColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedDisplaySettings, "display_device"),
        (bpy.types.ColorManagedViewSettings, "view_transform"),
        (bpy.types.UnitSettings, "system"),
        (bpy.types.DriverTarget, "id_type"),
    ))
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def differing[K: RnaPath | Descriptor](root: Native, members: Mapping[K, Value]) -> dict[K, Value]:
    """Find members whose owners are absent or whose native values differ from the requested ones."""
    return {
        key: value
        for key, value in members.items()
        if not any(
            descriptor.equal(descriptor.read(owner), value)
            for owner, descriptor in (((holder, key) for holder in struct_at(root, key.owner).to_list()) if isinstance(key, Descriptor) else Descriptor.located(root, key).to_option().to_list())
        )
    }


def written(struct: Native, path: RnaPath, value: Value | bytes | Struct) -> Outcome[Option[Value | Struct]]:
    """Writes member at path through `Descriptor.write`."""
    return Descriptor.located(struct, path).bind(lambda found: found[1].write(found[0], value))


def sequenced[W](writes: Iterable[tuple[RnaPath, Native, Descriptor, W]]) -> tuple[tuple[RnaPath, Native, Descriptor, W], ...]:
    """Apply controlling properties first, then order dependents by owner path, declaration and array index."""

    def order(write: tuple[RnaPath, Native, Descriptor, W]) -> tuple[int, tuple[tuple[int, Step], ...], int, tuple[int, ...]]:
        path, owner, descriptor, _ = write
        steps = tuple((0 if isinstance(step, str) else 1 if isinstance(step, int) else 2, step) for step in path)
        return LEADING.get(descriptor.prop, len(LEADING)), steps, rna_definition(owner).properties.find(descriptor.prop.identifier), descriptor.coordinates

    return tuple(sorted(writes, key=order))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["differing", "sequenced", "written"]
