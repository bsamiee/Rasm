"""Native view layer Cryptomatte names and scene-linear display colors."""

from enum import auto, Enum
from functools import partial
from typing import Annotated

import bpy
from expression import NOTHING, Option

from rasm.datablocks.rna.enums import enum_choices
from rasm.rasters.files.cryptomatte import Matte
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_outputs.view_layers.passes import CryptomatteKind
from rasm.render_outputs.view_layers.selection import layer_of

# --- [TYPES] ----------------------------------------------------------------------------


class Recolor(Enum):
    """Colors an ID recolor writes onto layer names."""

    SPREAD = auto()
    SHUFFLE = auto()


class Recoloring(bpy.types.PropertyGroup):
    """Colors an ID recolor writes."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Colors", description="Evenly spaced hues, or the held colors shuffled among names", items=enum_choices(Recolor))]


# --- [OPERATIONS] -----------------------------------------------------------------------


def named_entities(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> tuple[tuple[str, bpy.types.Object | bpy.types.Material, tuple[float, float, float]], ...]:
    """Returns name, block, and scene-linear color per Cryptomatte name of a layer in name order."""
    shown = (item for item in layer.objects if not item.hide_render and item.data is not None)

    blocks: dict[str, bpy.types.Object | bpy.types.Material]
    match entity:
        case CryptomatteKind.OBJECT:
            blocks = {item.name: item for item in shown}
        case CryptomatteKind.ASSET:
            blocks = {root.name: root for root in map(_topmost, shown)}
        case _:
            blocks = {held.name: held for held in ((layer.material_override,) if layer.material_override else (slot.material for item in shown for slot in item.material_slots if slot.material))}
    return tuple((name, block, (color[0], color[1], color[2])) for name, block in sorted(blocks.items()) for color in (block.diffuse_color if isinstance(block, bpy.types.Material) else block.color,))


def _topmost(item: bpy.types.Object, /) -> bpy.types.Object:
    return item if item.parent is None else _topmost(item.parent)


def located_matte(scene: bpy.types.Scene, matte: Matte, layer: Option[str] = NOTHING) -> Outcome[tuple[bpy.types.ViewLayer, CryptomatteKind]]:
    """Resolves the matte's native namespace, or a routed file's known layer and bare pass name."""
    owner, _, bare = matte.name.rpartition(".")
    absent = partial(Fault.of, Reason.ABSENT, matte.file.path, member=matte.name)
    return (
        layer
        .map(lambda name: layer_of(scene, name))
        .default_with(lambda: layer_of(scene, owner).map_error(lambda _: absent()))
        .filter_with(lambda held: owner in {"", held.name}, lambda _: absent())
        .bind(lambda held: CryptomatteKind.named(bare).to_result_with(absent).map(lambda entity: (held, entity)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Recolor", "Recoloring", "located_matte", "named_entities"]
