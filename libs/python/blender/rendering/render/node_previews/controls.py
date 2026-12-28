"""Thumbnails beside Geometry Nodes: their commands, feeds and exports, and the drawing over the node editor."""

from collections.abc import Callable
from functools import cached_property, partial
from pathlib import Path
from typing import Annotated, ClassVar, Final

from bl_ui.space_node import NODE_MT_context_menu
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.drawing.text import TextStyle
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Content
from rasm.addons.layout.properties import Property
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.menus import Append
from rasm.addons.operators.file_browser import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declarations
from rasm.addons.theme import display_color, Metrics, Spacing
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.conditions import Condition, Equals, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.image_data.color.management import display_view
from rasm.image_data.images import load_image
from rasm.nodes.groups.graphs import Graph
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import remove_file
from rasm.records.history import Retention
from rasm.records.iterables import grouped
from rasm.render.capture.results import INTERMEDIATES
from rasm.render.node_previews.jobs import Cell, schedule_thumbnails, THUMBNAIL_SUFFIX, THUMBNAILS
from rasm.render.node_previews.rendering import CLAY, lighting_for, rendered, SWATCH
from rasm.render.node_previews.targets import Editor, NODE_EDITOR, NODE_EDITORS, NODE_PREVIEWS, NodePreviews, PreviewTarget, SETTING, targets
from rasm.render.previews.pending import PreviewJob
from rasm.render.previews.queue import PreviewFeed, PreviewQueue
from rasm.render.previews.scene import PreviewScene

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_NODE: Final = DataPath(bpy.types.SpaceNodeEditor, "edit_tree.nodes.active")

# --- [TYPES] ----------------------------------------------------------------------------


class ThumbnailExport(bpy.types.PropertyGroup):
    """Exported thumbnail size and image load after write."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Image side in pixels", subtype="PIXEL", min=256, max=2048, default=512)]
    opened: Annotated[bool, bpy.props.BoolProperty(name="Open Image", description="Load written image", default=True)]


class NodePreview(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-node preview controls and drawing for Geometry Nodes editors."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None
    preview: PreviewScene = PreviewScene()
    signal: RedrawSignal = msgspec.field(default_factory=RedrawSignal)
    key: ClassVar[Identifier] = NODE_PREVIEWS.key
    condition: ClassVar[Condition] = NODE_EDITOR

    # --- [COMMANDS]

    @cached_property
    def toggle(self) -> Operator:
        """Command toggling node editor thumbnails."""
        return Operator(options=frozenset(), condition=self.condition, run=self.toggle_node_previews)

    @cached_property
    def enlarge(self) -> Operator:
        """Command toggling the larger active node thumbnail."""
        return Operator(options=frozenset(), condition=self.condition, run=self.enlarge_node_preview)

    @cached_property
    def refresh(self) -> Operator:
        """Command rendering every thumbnail again."""
        return Operator(options=frozenset(), condition=self.condition, run=self.refresh_node_previews)

    @cached_property
    def clear(self) -> Operator:
        """Command removing cached and stored thumbnails."""
        return Operator(options=frozenset(), condition=self.condition, run=self.clear_node_previews)

    @cached_property
    def export(self) -> Operator[ThumbnailExport]:
        """Command writing the active node thumbnail to an image file."""
        active = Present(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ACTIVE_NODE.path, bpy.types.PointerProperty))
        return Operator(
            form=ThumbnailExport,
            options=frozenset(),
            condition=self.condition & active,
            invoke=SaveFile(extensions=lambda _: (THUMBNAIL_SUFFIX, *(suffix for row in Format.writable() for suffix in row.suffixes))),
            run=self.export_node_preview,
        )

    def flipped(self, call: Call, change: Callable[[NodePreviews], Outcome[object]]) -> Outcome[OperatorResult]:
        """Writes the change into the preference and refreshes thumbnails."""
        return NODE_PREVIEWS.read(call.addon).bind(change).bind(lambda _: self.signal.fired()).map(lambda _: PreviewQueue.invalidate(call.addon, feed=self.jobs)).map(lambda _: Finished())

    def toggle_node_previews(self, call: Call) -> Outcome[OperatorResult]:
        """Toggle node editor thumbnails."""
        return self.flipped(call, lambda held: write(held, {"enabled": not held.enabled}))

    def enlarge_node_preview(self, call: Call) -> Outcome[OperatorResult]:
        """Toggle the larger active node thumbnail on top."""
        return self.flipped(call, lambda held: write(held, {"use_enlarge": not held.use_enlarge}))

    def refresh_node_previews(self, call: Call) -> Outcome[OperatorResult]:
        """Render every thumbnail again."""
        return self.rerendered(call.addon).map(lambda _: Finished())

    def clear_node_previews(self, call: Call) -> Outcome[OperatorResult]:
        """Remove every stored thumbnail, then render the shown ones again."""
        return THUMBNAILS[call.addon].paths().bind(lambda files: self.rerendered(call.addon, Some(files)).map(lambda _: Finished(reports=(("INFO", f"Removed {len(files)} stored thumbnails"),))))

    def export_node_preview(self, call: Call[ThumbnailExport]) -> Outcome[OperatorResult]:
        """Write the active node thumbnail to an image file in the scene display space."""
        shown = combined(context_member(call.context, bpy.types.SpaceNodeEditor), context_member(call.context, bpy.types.Scene)).bind(
            lambda space_node_editor, scene: Editor.of(space_node_editor, scene).bind(
                lambda editor: editor.bind(
                    lambda held: option.of_optional(space_node_editor.edit_tree).bind(lambda tree: option.of_optional(tree.nodes.active).map(lambda node: (held, tree, node)))
                ).to_result_with(partial(Fault.of, Reason.ABSENT, "SpaceNodeEditor.edit_tree.nodes", member="active"))
            )
        )

        def chosen(editor: Editor, tree: bpy.types.NodeTree, node: bpy.types.Node, settings: NodePreviews) -> Outcome[PreviewTarget]:
            return targets(call.addon, editor, tree, settings).bind(
                lambda found: option.of_optional(next((target for source, _socket, target in found if source == node), None)).to_result_with(
                    partial(Fault.of, Reason.ABSENT, tree.nodes, member=node.name)
                )
            )

        def wrote(target: PreviewTarget, settings: NodePreviews) -> Outcome[Path]:
            path = call.paths[0]
            lighting = lighting_for(target.kind, settings.lighting)
            config = PyOpenColorIO.GetCurrentConfig()

            def staged(scene: bpy.types.Scene, world: Graph, depth: Format) -> Outcome[Path]:
                view = display_view(scene)
                return (
                    rendered(call.addon, self.preview, target, call.properties.size, lighting, world)
                    .bind(lambda readback: readback.formed(view, config))
                    .bind(lambda readback: ImageFile(pixels=readback.plane, colorspace=readback.colorspace).written(path, Storage(depth=depth.depths[-1]), {}, config))
                )

            return combined(target.editor.scene.resolve(), lighting.prepared(), Format.of(path)).bind(lambda scene, prepared, depth: staged(scene, prepared[0], depth))

        return (
            combined(shown, NODE_PREVIEWS.read(call.addon))
            .bind(lambda shown_parts, node_previews: chosen(*shown_parts, node_previews).bind(lambda target: wrote(target, node_previews)))
            .bind(lambda name: load_image(name).map(lambda _: name) if call.properties.opened else Ok(name))
            .map(lambda name: Finished.wrote((name,)))
        )

    # --- [PREVIEWS]

    def jobs(self, addon: Addon, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Returns a job for each thumbnail the node editors on screen lack."""
        return schedule_thumbnails(addon, self.preview, self.signal)

    def rerendered(self, addon: Addon, paths: Option[tuple[Path, ...]] = NOTHING) -> Outcome[None]:
        """Forgets the shown thumbnails, their failures and their files, or the supplied files, and asks for each again."""
        held = THUMBNAILS[addon]
        files = paths.default_with(lambda: tuple(held.path(key) for key in dict.fromkeys(cell.key for cells in held.cells.values() for cell in cells) if isinstance(key, bytes)))
        PreviewQueue.forced(addon, held.contents, feed=self.jobs)
        held.contents.clear()
        held.textures.cleared()
        return accumulated(remove_file(path) for path in files).bind(lambda _: self.signal.fired())

    # --- [SECTIONS]

    def panel(self, header: tuple[Content, ...] = ()) -> Panel:
        """Returns node previews panel: the commands and the active node settings."""
        return Panel(
            key=self.key,
            items=(
                Property(NODE_PREVIEWS.path("enabled")),
                *(Button(row) for row in (self.refresh, self.clear, self.export)),
                Panel(
                    key=f"{self.key}_active",
                    title="Active Node",
                    items=(Form(SETTING, retention=self.retention, controls={"output": lambda member: Property(member, search=DataPath(bpy.types.Node, "outputs"))}),),
                    data=ACTIVE_NODE,
                    default_closed=True,
                ),
            ),
            header=header,
        )

    # --- [REGISTRATION]

    def declarations(self, addon: Addon) -> Declarations:
        """Returns preview declarations, state, resources, overlay, and event-driven handlers."""

        def reread(followed: Callable[[NodePreviews], bool]) -> Outcome[None]:
            """Drops what targets were read with where the settings follow the event, so the queue's next read hashes them again."""
            return NODE_PREVIEWS.read(addon).map(lambda settings: THUMBNAILS[addon].contents.clear() if followed(settings) else None)

        def edited() -> Outcome[None]:
            return reread(lambda settings: settings.automatic)

        def changed(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            return Ok(None) if scene.session_uid in INTERMEDIATES[addon] else edited()

        thumbnails = NodeThumbnails(addon=addon)
        overlay = Overlay(area=NODE_EDITORS, read=thumbnails.read, draw=thumbnails.drawn, draw_type="POST_VIEW", triggers=(self.signal,))
        keymap = Keymap("Node Editor", ((Chord(type="P", ctrl=1, alt=1), self.toggle), (Chord(type="Z", ctrl=1, alt=1), self.enlarge), (Chord(type="R", ctrl=1, alt=1), self.refresh)))
        return (
            self.preview,
            INTERMEDIATES,
            SETTING,
            THUMBNAILS,
            NODE_PREVIEWS,
            keymap,
            CLAY,
            SWATCH,
            PreviewFeed(feed=self.jobs),
            self.toggle,
            self.enlarge,
            self.refresh,
            self.clear,
            mark_node_previews,
            self.export,
            Append(target=NODE_MT_context_menu, items=(Button(mark_node_previews), Button(self.export), Button(self.refresh)), condition=self.condition),
            overlay,
            Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), changed)),
            *(Handler(handlers, edited) for handlers in (bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
            Handler(bpy.app.handlers.frame_change_post, lambda: reread(lambda settings: settings.frames)),
        )


class NodeThumbnails(msgspec.Struct, frozen=True, kw_only=True):
    """Thumbnails of the node editor being drawn."""

    addon: Addon

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[NodePreviews, tuple[Cell, ...]]]]:
        """Reads the preview settings and the editor's cells while previews show."""
        match bpy.context.space_data, bpy.context.scene:
            case bpy.types.SpaceNodeEditor() as space, bpy.types.Scene() as scene:
                cells = THUMBNAILS[self.addon].cells
                return NODE_PREVIEWS.read(self.addon).bind(
                    lambda settings: Editor.of(space, scene).map(lambda editor: editor.map(lambda found: (settings, cells.get(found, ())))) if settings.enabled else Ok(NOTHING)
                )
            case _:
                return Ok(NOTHING)

    def drawn(self, state: tuple[NodePreviews, tuple[Cell, ...]], canvas: Canvas) -> None:
        """Draws each node's pictures, the active node's last so they lie on top when enlarged."""
        (settings, shown), metrics, textures = state, canvas.metrics, THUMBNAILS[self.addon].textures
        colors, pad = metrics.theme.node_editor, metrics.spaced(Spacing.BUTTON_Y)
        plain = TextStyle(shadow=None)

        def cell(item: Cell, rect: Rect, *, labeled: bool) -> None:
            inner = Rect(rect.x + pad, rect.y + pad, rect.width - 2 * pad, rect.height - 2 * pad)
            canvas.boxes(RoundedRect(rect=rect, fill=display_color(colors.node_backdrop), edge=display_color(colors.wire)))
            if settings.checker:
                canvas.checkered(inner)
            for picture, value in textures.shown(item.key).to_list():
                canvas.image(picture, inner)
                for text in value.filter(lambda _: settings.show_values).map(lambda number: f"{number:.4g}").to_list():
                    if canvas.text_size(text, plain)[0] <= inner.width:
                        canvas.text(text, rect.center, color=canvas.theme.text_hi, anchor=(0.5, 0.0))
            if labeled:
                canvas.clipped(rect, lambda: canvas.text(item.label, (inner.x, inner.y), style=plain), in_view=True)

        def pictures(node: bpy.types.Node, cells: tuple[Cell, ...]) -> None:
            frame, side = settings.placed(node, len(cells), metrics)
            for index, item in enumerate(cells):
                row, column = divmod(index, 2)
                cell(item, Rect(frame.x + column * side, frame.top - (row + 1) * side, side, side), labeled=len(cells) > 1)

        match canvas.space:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree):
                cells = grouped((item.node, item) for item in shown)
                active = tuple(option.of_optional(tree.nodes.active).to_list())
                seq.iter(lambda node: pictures(node, cells[node.name]))(
                    node for node in (*(node for node in tree.nodes if node not in active), *active) if node.name in cells and node.width * metrics.scale >= metrics.unit / 2
                )
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(condition=NodePreview.condition & Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, "edit_tree.is_editable", bpy.types.BoolProperty)))
def mark_node_previews(call: Call) -> Outcome[OperatorResult]:
    """Toggle the node preview each selected node shows under the Marked scope."""
    match tuple(call.context.selected_nodes):
        case ():
            return Ok(Cancelled(reason="No node selected"))
        case nodes:
            edits = tuple(write(node, {"show_preview": not node.show_preview}) for node in nodes)
            return Finished.of(edits, reports=(("INFO", f"Toggled {sum(edit.is_ok() for edit in edits)} node marks"),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodePreview", "mark_node_previews"]
