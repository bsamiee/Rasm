"""Locks that keep an effect, its flags or single inputs from setups, by the name of its scene effect."""

from typing import Final

import bpy

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Layout
from rasm.addons.panels import Panel
from rasm.datablocks.rna.structs import BpyStruct
from rasm.nodes.trees.keys import KeyedTree
from rasm.render.compositor_effects import COLOR_INPUT, Enabled
from rasm.render.sets.locks import Locking

# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_entry_locks(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
    """Draws the lock of each enable flag and visible input of a compositor entry, inputs named under their panel."""

    def named(item: bpy.types.NodeTreeInterfaceSocket) -> str:
        match item.parent:
            case bpy.types.NodeTreeInterfacePanel(name=str(panel)) if panel:
                return f"{panel} > {item.name}"
            case _:
                return item.name

    match data:
        case bpy.types.SceneCompositorEffect() as entry:
            for keys in addon.log.to_option(KeyedTree.used_by(entry, addon.manifest.id)).to_list():
                inputs = ((key, item) for (side, key), item in keys.resolved.items() if side in {"INPUT", "TOGGLE"} and isinstance(item, bpy.types.NodeTreeInterfaceSocket))
                for name, key in (
                    *((descriptor.prop.name, descriptor.path) for enabled in Enabled for descriptor in (enabled.descriptor,)),
                    *((named(item), key) for key, item in inputs if key != COLOR_INPUT.key and not item.hide_in_modifier),
                ):
                    line = layout.row(align=True)
                    line.label(text=name)
                    ENTRY_LOCKS.draw_toggle(key, line, context, entry, addon)
        case _:
            pass


# --- [COMPOSITION] ----------------------------------------------------------------------

ENTRY_LOCKS: Final = Locking(key="entry_locks")
ENTRY_LOCK_PANEL: Final = Panel(key=ENTRY_LOCKS.key, items=(Layout(draw_entry_locks, prerequisites=(ENTRY_LOCKS.operator,)),), default_closed=True)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ENTRY_LOCKS", "ENTRY_LOCK_PANEL"]
