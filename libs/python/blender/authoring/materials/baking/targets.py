"""Allocate target images and bind temporary material slots on the receiver."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import cache
from itertools import chain

import bpy
from expression import Error, Ok, Some

from rasm.datablocks.ids.blocks import copied_block, kept_block
from rasm.datablocks.operators import called
from rasm.datablocks.snapshots.restoration import temporary
from rasm.materials.baking.passes import Bake
from rasm.nodes.trees.editing import tree_of
from rasm.records.faults import completed, Outcome


def _slots(scope: ExitStack, owner: bpy.types.Object, uv: int | None, /) -> Outcome[tuple[bpy.types.MaterialSlot, ...]]:
    def assigned(data: bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall, /) -> tuple[bpy.types.MaterialSlot, ...]:
        if not owner.material_slots:
            data.materials.append(None)
        scope.callback(setattr, owner, "active_material_index", owner.active_material_index)
        temporary(scope, owner, data=data)
        return chart(data)

    def chart(data: bpy.types.ID | None, /) -> tuple[bpy.types.MaterialSlot, ...]:
        if uv is not None and isinstance(data, bpy.types.Mesh):
            temporary(scope, data.uv_layers, active_index=uv)
        return tuple(owner.material_slots)

    data = owner.data
    changes_shared_chart = isinstance(data, bpy.types.Mesh) and uv is not None and data.uv_layers.active_index != uv and (data.users > 1 or data.library is not None)
    if isinstance(data, bpy.types.Mesh | bpy.types.Curve | bpy.types.MetaBall) and (not owner.material_slots or changes_shared_chart):
        return kept_block(copied_block(data), Ok, Some(scope)).map(assigned)
    return Ok(chart(data))


def mount_materials[T](
    scope: ExitStack, objects: tuple[bpy.types.Object, ...], describe: Callable[[bpy.types.ShaderNodeTree], Outcome[T]], uv: int | None = None, /
) -> Outcome[dict[bpy.types.Material | None, T]]:
    """Temporarily assign a working copy of each material and collect its bake targets."""

    @cache
    def copied(material: bpy.types.Material | None, /) -> Outcome[tuple[bpy.types.Material, T]]:
        made = Ok(bpy.data.materials.new(objects[0].name)) if material is None else copied_block(material)
        return kept_block(made, lambda block: tree_of(block).bind(describe).map(lambda value: (block, value)), Some(scope))

    def mount(slot: bpy.types.MaterialSlot, /) -> Outcome[tuple[bpy.types.Material | None, T]]:
        original = slot.material

        def installed(copy: tuple[bpy.types.Material, T], /) -> tuple[bpy.types.Material | None, T]:
            block, value = copy
            temporary(scope, slot, link="OBJECT", material=block)
            return original, value

        return copied(original).map(installed)

    return completed(_slots(scope, obj, uv) for obj in objects).bind(lambda slots: completed(map(mount, chain.from_iterable(slots))).map(dict[bpy.types.Material | None, T]))


def target_image(context: bpy.types.Context, scope: ExitStack, name: str, item: Bake, tiles: tuple[int, ...], /) -> Outcome[bpy.types.Image]:
    """Reuse the requested image or allocate a float image with the selected UDIM tiles."""
    if isinstance(item.image, bpy.types.Image):
        return Ok(item.image)
    width, height = item.image

    def tiled(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        first = image.tiles[0]
        with context.temp_override(edit_image=image):
            added = completed(called(bpy.ops.image.tile_add, {"number": number, "width": width, "height": height, "float": True, "alpha": False}) for number in sorted(set(tiles) - {first.number}))
        if isinstance(added, Error):
            return added
        if first.number not in tiles:
            image.tiles.remove(first)
        image.tiles.active_index = 0
        return Ok(image)

    return kept_block(Ok(bpy.data.images.new(name, width, height, float_buffer=True, is_data=item.is_data, tiled=bool(tiles))), tiled if tiles else Ok, Some(scope))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["mount_materials", "target_image"]
