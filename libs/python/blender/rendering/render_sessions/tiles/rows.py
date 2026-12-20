"""Displays a compositor entry's requested icon in the current panel."""

import bpy
from expression import Ok, Some
from expression.collections import seq

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.rna.paths import Struct
from rasm.editors.layout.rows import ConditionalRow, RowDraw
from rasm.editors.resources.theme import Metrics
from rasm.records.faults import Outcome
from rasm.render_sessions.tiles.previews import EffectTiles


class EntryTile(ConditionalRow, frozen=True, kw_only=True):
    """Tile of the output a compositor entry holder leaves, as wide as a panel in its region up to the height Blender opens a preview at."""

    tiles: EffectTiles

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Returns the tiles rendering the output."""
        return (self.tiles,)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the draw recording the entry output's tile at panel width, bounded by the preview height, and drawing its published icon."""

        def shown(layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
            match holder, context.region:
                case bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name), bpy.types.Region(width=width):
                    metrics = Metrics.read()
                    side = min(width - 2.0 * metrics.margin, metrics.preview)
                    seq.iter(lambda icon: layout.template_icon(icon_value=icon, scale=side / metrics.unit))(self.tiles.icon(identity, scene, f"entry {name}", name, Some(round(side))).to_list())
                case _:
                    pass

        return Ok(shown)


__all__ = ["EntryTile"]
