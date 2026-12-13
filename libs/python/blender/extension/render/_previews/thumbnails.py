"""Node editor thumbnails: the cells each editor shows, the demands and per-package preview state behind them, and the overlay drawing them beside their nodes."""

from collections.abc import Hashable
from contextlib import nullcontext
from itertools import groupby
import math
from typing import ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.imaging.color.processors import DisplayView
from rasm.records import Outcome

from ...data._lifecycle.identity import Identity
from ...data._lifecycle.registration import Resource
from ...data._rna.snapshots import Snapshot
from ...ui._drawing.canvas import Align, Canvas, DrawType, FontStyle, Rect
from ...ui._resources.previews import Textures
from ...ui._resources.theme import display_color, Metrics, Spacing
from .queue import Demands
from .scenes import PreviewLighting
from .targets import Editor, NODE_PREVIEWS, NodePreviews, Position, PreviewTarget, RenderKind

# --- [MODELS] ---------------------------------------------------------------------------


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Node thumbnail cell."""

    node: str
    key: Hashable
    label: str
    value: Option[float] = NOTHING


class ThumbnailSettings(msgspec.Struct, frozen=True, kw_only=True):
    """Settings a thumbnail's content hash covers."""

    kind: RenderKind
    socket: str
    engine: Snapshot
    size: int
    lighting: PreviewLighting
    view: DisplayView
    frame: tuple[float, ...]
    host: tuple[tuple[int, ...], bytes]
    config: str


# --- [SERVICES] -------------------------------------------------------------------------


class _NodeState:
    """Per-package target demands and editor cells."""

    __slots__ = ("cells", "demands")

    def __init__(self) -> None:
        """Holds no demand or cell."""
        self.demands: Demands[PreviewTarget] = Demands()
        self.cells: dict[Editor, tuple[Cell, ...]] = {}


NODE_STATES: Final = Resource[_NodeState](made=lambda _identity: nullcontext(_NodeState()), renewed=Some(lambda _held: _NodeState()))
NODE_TEXTURES: Final = Resource[Textures[Option[float]]](made=lambda _identity: nullcontext(Textures()))


class NodeThumbnails(msgspec.Struct, frozen=True, kw_only=True):
    """Drawn part placing cells beside nodes."""

    draw_type: ClassVar[DrawType] = "POST_VIEW"
    identity: Identity

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[NodePreviews, tuple[Cell, ...]]]]:
        """Reads the node preview preference and editor cells while previews show."""
        match bpy.context.space_data, bpy.context.scene:
            case bpy.types.SpaceNodeEditor() as space, bpy.types.Scene() as scene:
                return NODE_PREVIEWS.read(self.identity).bind(
                    lambda settings: (
                        Editor.of(space, scene).map(lambda editor: editor.map(lambda found: (settings, NODE_STATES[self.identity].cells.get(found, ())))) if settings.enabled else Ok(NOTHING)
                    )
                )
            case _:
                return Ok(NOTHING)

    def drawn(self, state: tuple[NodePreviews, tuple[Cell, ...]], canvas: Canvas) -> None:
        """Draws cells beside nodes, active node grid last."""
        (settings, shown), metrics = state, canvas.metrics
        theme, style = metrics.preferences.themes[0], metrics.preferences.ui_styles[0].widget
        cache, points, pad, gap, checker = NODE_TEXTURES[self.identity], metrics.font(style), metrics.spaced(Spacing.BUTTON_Y), metrics.spaced(Spacing.TEMPLATE), metrics.checker()
        position = Position[settings.position]

        def cell(item: Cell, rect: Rect, *, labeled: bool, view: bpy.types.View2D) -> None:
            inner = Rect(x=rect.x + pad, y=rect.y + pad, width=rect.width - 2 * pad, height=rect.height - 2 * pad)
            center = (rect.x + rect.width / 2, rect.y + rect.height / 2)
            canvas.frame(rect, fill=display_color(theme.node_editor.node_backdrop), edge=display_color(theme.node_editor.wire), radius=0.0)
            match settings.checker:
                case True:
                    canvas.checkered(inner, checker)
                case False:
                    pass
            cache.shown(item.key).map(lambda held: canvas.picture(held[0], inner, blend="ALPHA_PREMULT"))
            (
                item.value
                .filter(lambda _: settings.show_values)
                .map(lambda value: f"{value:.4g}")
                .filter(lambda text: canvas.measured(text, FontStyle(size=points))[0] <= inner.width)
                .map(lambda text: canvas.label(text, at=center, color=canvas.theme.text_hi, style=FontStyle(size=style, align=Align.CENTER)))
            )
            match labeled:
                case True:
                    with Canvas.clipped(rect, view=Some(view)):
                        canvas.label(item.label, at=(inner.x, inner.y), color=canvas.theme.text, style=FontStyle(size=points))
                case False:
                    pass

        def grid(node: bpy.types.Node, cells: tuple[Cell, ...], grown: float, view: bpy.types.View2D) -> None:
            columns, scale = 2 if len(cells) > 1 else 1, metrics.scale
            left, top = node.location_absolute[0] * scale, node.location_absolute[1] * scale
            side = node.width * scale * settings.scale * grown / columns
            width, height = side * columns, side * math.ceil(len(cells) / columns)
            match position:
                case Position.ABOVE:
                    x, y = left, top + gap
                case Position.BELOW:
                    x, y = left, top - node.dimensions[1] - gap - height
                case Position.LEFT:
                    x, y = left - gap - width, top - height
                case Position.RIGHT:
                    x, y = left + node.dimensions[0] + gap, top - height
            seq.iter(lambda pair: cell(pair[0], pair[1], labeled=columns > 1, view=view))(
                (item, Rect(x=x + (index % columns) * side, y=y + height - (index // columns + 1) * side, width=side, height=side)) for index, item in enumerate(cells)
            )

        match canvas.space, bpy.context.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree), bpy.types.Region() as region:
                pass
            case _:
                return

        def name(item: Cell) -> str:
            return item.node

        cells = {node: tuple(items) for node, items in groupby(sorted(shown, key=name), key=name)}
        active = tuple(option.of_optional(tree.nodes.active).filter(lambda _: settings.use_enlarge).to_list())
        seq.iter(lambda node: grid(node, cells[node.name], settings.enlarge if node in active else 1.0, region.view2d))(
            node for node in (*tuple(node for node in tree.nodes if node not in active), *active) if node.name in cells and node.width * metrics.scale >= metrics.unit / 2
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NODE_STATES", "NODE_TEXTURES", "Cell", "NodeThumbnails", "ThumbnailSettings"]
