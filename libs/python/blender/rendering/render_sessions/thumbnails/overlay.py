"""Draws the kept thumbnails beside their nodes in the editor."""

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
from rasm.editors.drawing.fonts import Align, FontStyle
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.resources.theme import display_color, Metrics, Spacing

from rasm.addons.lifecycle.identity import Identity
from rasm.editors.drawing.canvas import Canvas
from rasm.records.faults import Outcome
from rasm.records.traversal import grouped
from rasm.render_sessions.thumbnails.cache import Cell, THUMBNAILS
from rasm.render_sessions.thumbnails.settings import NODE_PREVIEWS, NodePreviews
from rasm.render_sessions.thumbnails.targets import Editor

# --- [TYPES] ----------------------------------------------------------------------------


class NodeThumbnails(msgspec.Struct, frozen=True, kw_only=True):
    """Thumbnails of the node editor being drawn."""

    identity: Identity

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[NodePreviews, tuple[Cell, ...]]]]:
        """Reads the preview settings and the editor's cells while previews show."""
        match bpy.context.space_data, bpy.context.scene:
            case bpy.types.SpaceNodeEditor() as space, bpy.types.Scene() as scene:
                cells = THUMBNAILS[self.identity].cells
                return NODE_PREVIEWS.read(self.identity).bind(
                    lambda settings: Editor.of(space, scene).map(lambda editor: editor.map(lambda found: (settings, cells.get(found, ())))) if settings.enabled else Ok(NOTHING)
                )
            case _:
                return Ok(NOTHING)

    def drawn(self, state: tuple[NodePreviews, tuple[Cell, ...]], canvas: Canvas) -> None:
        """Draws each node's pictures, the active node's last so they lie on top when enlarged."""
        (settings, shown), metrics, textures = state, canvas.metrics, THUMBNAILS[self.identity].textures
        style, colors = metrics.styles.widget, metrics.theme.node_editor
        points, pad, checker = metrics.font(style), metrics.spaced(Spacing.BUTTON_Y), metrics.checker()

        def cell(item: Cell, rect: Rect, view: bpy.types.View2D, *, labeled: bool) -> None:
            inner = Rect(x=rect.x + pad, y=rect.y + pad, width=rect.width - 2 * pad, height=rect.height - 2 * pad)
            canvas.frame(rect, fill=display_color(colors.node_backdrop), edge=display_color(colors.wire), radius=0.0)
            if settings.checker:
                canvas.checkered(inner, checker)
            for picture, value in textures.shown(item.key).to_list():
                canvas.picture(picture, inner, blend="ALPHA_PREMULT")
                for text in value.filter(lambda _: settings.show_values).map(lambda number: f"{number:.4g}").to_list():
                    if canvas.measured(text, FontStyle(size=points))[0] <= inner.width:
                        canvas.label(text, at=rect.center, color=canvas.theme.text_hi, style=FontStyle(size=style, align=Align.CENTER))
            if labeled:
                canvas.clipped(rect, lambda: canvas.label(item.label, at=(inner.x, inner.y), color=canvas.theme.text, style=FontStyle(size=points)), view=Some(view))

        def pictures(node: bpy.types.Node, cells: tuple[Cell, ...], view: bpy.types.View2D) -> None:
            frame, side = settings.placed(node, len(cells), metrics)
            for index, item in enumerate(cells):
                row, column = divmod(index, 2)
                cell(item, Rect(x=frame.x + column * side, y=frame.top - (row + 1) * side, width=side, height=side), view, labeled=len(cells) > 1)

        match canvas.space, bpy.context.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree), bpy.types.Region() as region:
                cells = grouped((item.node, item) for item in shown)
                active = tuple(option.of_optional(tree.nodes.active).to_list())
                seq.iter(lambda node: pictures(node, cells[node.name], region.view2d))(
                    node for node in (*(node for node in tree.nodes if node not in active), *active) if node.name in cells and node.width * metrics.scale >= metrics.unit / 2
                )
            case _:
                pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
