"""Thumbnails beside Geometry Nodes: their commands, feeds and exports, and the drawing over the node editor."""

from collections.abc import Callable
from functools import cached_property, partial
from pathlib import Path
from typing import Annotated, ClassVar, Final

from bl_ui.space_node import NODE_MT_context_menu
import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.drawing.text import TextStyle
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Content
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.menus import Append
from rasm.addons.operators.files import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.theme import display_color, Spacing
from rasm.datablocks.rna.conditions import Condition, Equals, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view
from rasm.image_data.images import load_image
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.files import remove_file
from rasm.records.history import Retention
from rasm.records.iterables import grouped
from rasm.render.node_previews.rendering import Cell, CLAY, CONTENTS, draw_picture, lighting_for, Picture, picture_files, picture_path, rendered, SUFFIX, SWATCH, Thumbnail, wanted_pictures
from rasm.render.node_previews.targets import Editor, NODE_EDITOR, NODE_EDITORS, NODE_PREVIEWS, NodePreviews, SETTING, targets
from rasm.render.previews.feeds import PictureFeed
from rasm.render.previews.scene import PreviewScene

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_NODE: Final = DataPath(bpy.types.SpaceNodeEditor, "edit_tree.nodes.active")

# --- [TYPES] ----------------------------------------------------------------------------

type Thumbnails = tuple[NodePreviews, tuple[tuple[Cell, Option[Picture]], ...]]


class ThumbnailExport(bpy.types.PropertyGroup):
    """Exported thumbnail size and image load after write."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Image side in pixels", subtype="PIXEL", min=256, max=2048, default=512)]
    opened: Annotated[bool, bpy.props.BoolProperty(name="Open Image", description="Load written image", default=True)]


class NodePreview(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Pictures of node outputs in Geometry Nodes editors, with the commands and the panel that control them."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None
    preview: PreviewScene = PreviewScene()
    key: ClassVar[Identifier] = NODE_PREVIEWS.key
    condition: ClassVar[Condition] = NODE_EDITOR

    @cached_property
    def pictures(self) -> PictureFeed[Cell, Thumbnail, Picture]:
        """What the node editors on screen show, drawn between draws."""
        return PictureFeed(
            wanted=lambda addon, _context: wanted_pictures(addon, self.preview, self.pictures.requests(addon)),
            make=lambda addon, cell, picture: draw_picture(addon, self.preview, cell, picture),
            limit=64,
            rank=lambda cell: cell.rank,
            playback=True,
        )

    # --- [COMMANDS]

    def _followed(self, addon: Addon, /) -> Outcome[None]:
        """Draws the editors by the preferences as they are now, and makes what they newly show."""
        self.pictures.refresh(addon)
        return self.pictures.changed(addon).fired()

    @cached_property
    def cache(self) -> tuple[Operator, Operator]:
        """Commands refreshing the shown thumbnails and clearing every stored picture."""

        def removed(addon: Addon, paths: tuple[Path, ...]) -> Outcome[None]:
            CONTENTS[addon].clear()
            return accumulated(map(remove_file, paths)).map(lambda _: self.pictures.refresh(addon, again=True))

        def refresh_node_previews(call: Call) -> Outcome[None]:
            """Render every thumbnail again."""
            paths = (picture_path(call.addon, picture) for picture in self.pictures.requests(call.addon).values())
            return removed(call.addon, tuple(path for path in paths if path is not None))

        def clear_node_previews(call: Call) -> Outcome[OperatorResult]:
            """Remove every stored thumbnail, then render the shown ones again."""
            return picture_files(call.addon).bind(lambda files: removed(call.addon, files).map(lambda _: Finished(reports=(("INFO", f"Removed {len(files)} stored thumbnails"),))))

        command = Operator.of(options=frozenset(), condition=self.condition)
        return command(refresh_node_previews), command(clear_node_previews)

    @cached_property
    def export(self) -> Operator[ThumbnailExport]:
        """Command writing the active node thumbnail to an image file."""
        active = Present(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ACTIVE_NODE.path, bpy.types.PointerProperty))
        file = SaveFile(extensions=lambda _: (SUFFIX, *(suffix for row in Format.writable() for suffix in row.suffixes)))

        @Operator.of(ThumbnailExport, options=frozenset(), condition=self.condition & active, invoke=file)
        def export_node_preview(call: Call[ThumbnailExport]) -> Outcome[OperatorResult]:
            """Write the active node thumbnail to an image file in the scene display space."""
            addon, path = call.addon, call.paths[0]

            def wrote(space: bpy.types.SpaceNodeEditor, scene: bpy.types.Scene, settings: NodePreviews, form: Format) -> Outcome[Path]:
                if (tree := space.edit_tree) is None or (node := tree.nodes.active) is None:
                    return Error(Fault.of(Reason.ABSENT, space, member=ACTIVE_NODE.path))
                return (
                    Editor
                    .of(space, scene)
                    .bind(lambda held: present(space, Editor, held))
                    .bind(lambda editor: targets(addon, editor, tree, settings))
                    .bind(lambda rows: present(node, "preview output", rows.get(node)).map(lambda outputs: outputs[0][1]))
                    .bind(lambda target: rendered(addon, self.preview, target, call.properties.size, lighting_for(target.kind, settings.lighting), display_view(scene)))
                    .bind(lambda read: ImageFile(pixels=read.plane, colorspace=read.colorspace).written(path, Storage(depth=form.depths[-1]), {}, PyOpenColorIO.GetCurrentConfig()))
                )

            shown = combined(context_member(call.context, bpy.types.SpaceNodeEditor), context_member(call.context, bpy.types.Scene), NODE_PREVIEWS.read(addon), Format.of(path))
            return shown.bind(wrote).bind(lambda name: load_image(name).map(lambda _: name) if call.properties.opened else Ok(name)).map(lambda name: Finished.wrote((name,)))

        return export_node_preview

    # --- [SECTIONS]

    def panel(self, header: tuple[Content, ...] = ()) -> Panel:
        """Returns node previews panel: the commands and the active node settings."""
        return Panel(
            key=self.key,
            items=(
                Property(DataPath(NODE_PREVIEWS, "enabled")),
                *map(Button, (*self.cache, self.export)),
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

    def shown(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[Thumbnails]]:
        """Reads the settings and the cells of the node editor being drawn, each with its picture once there is one, nothing while previews are off."""
        match context.space_data, context.scene:
            case bpy.types.SpaceNodeEditor() as space, bpy.types.Scene() as scene:

                def held(settings: NodePreviews, editor: Option[Editor]) -> Option[Thumbnails]:
                    if not settings.enabled or (active := editor.to_optional()) is None:
                        return NOTHING
                    cells = (cell for cell in self.pictures.requests(addon) if active == cell.target.editor)
                    return Some((settings, tuple((cell, self.pictures.shown(addon, cell).bind(lambda made: made.to_option())) for cell in cells)))

                return combined(NODE_PREVIEWS.read(addon), Editor.of(space, scene)).map(held)
            case _:
                return Ok(NOTHING)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers what the pictures are drawn from and by."""
        return (self.preview, SETTING, CONTENTS, NODE_PREVIEWS, CLAY, SWATCH, self.pictures)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns the commands with their shortcuts and menu entries, and the drawing over the editors, which follows the preferences."""

        def switch(member: str, key: Identifier, description: str) -> Operator:
            return Operator(
                key=key,
                description=description,
                options=frozenset(),
                condition=self.condition,
                run=lambda call: NODE_PREVIEWS.read(call.addon).bind(lambda held: write(held, {member: not getattr(held, member)})).bind(lambda _: self._followed(call.addon)),
            )

        refresh, clear = self.cache
        toggle = switch("enabled", "toggle_node_previews", "Toggle node editor thumbnails")
        enlarge = switch("use_enlarge", "enlarge_node_preview", "Toggle the larger active node thumbnail on top")
        return (
            Keymap("Node Editor", ((Chord(type="P", ctrl=1, alt=1), toggle), (Chord(type="Z", ctrl=1, alt=1), enlarge), (Chord(type="R", ctrl=1, alt=1), refresh))),
            clear,
            Append(target=NODE_MT_context_menu, items=(Button(mark_node_previews), Button(self.export), Button(refresh)), condition=self.condition),
            Overlay(area=NODE_EDITORS, read=self.shown, draw=draw_thumbnails, draw_type="POST_VIEW", triggers=(self.pictures.changed(addon),)),
            Subscription(NODE_PREVIEWS, None, partial(self._followed, addon)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_thumbnails(state: Thumbnails, canvas: Canvas, /) -> None:
    """Draws each node's pictures, the active node's last so they lie on top when enlarged."""
    (settings, shown), metrics = state, canvas.metrics
    colors, pad = metrics.theme.node_editor, metrics.spaced(Spacing.BUTTON_Y)
    plain = TextStyle(shadow=None)

    def framed(cell: Cell, made: Option[Picture], rect: Rect, *, labeled: bool) -> None:
        inner = Rect(rect.x + pad, rect.y + pad, rect.width - 2 * pad, rect.height - 2 * pad)
        canvas.boxes(RoundedRect(rect=rect, fill=display_color(colors.node_backdrop), edge=display_color(colors.wire)))
        if settings.checker:
            canvas.checkered(inner)
        for picture, value in made.to_list():
            canvas.image(picture, inner)
            for text in value.filter(lambda _: settings.show_values).map(lambda number: f"{number:.4g}").to_list():
                if canvas.text_size(text, plain)[0] <= inner.width:
                    canvas.text(text, rect.center, color=canvas.theme.text_hi, anchor=(0.5, 0.0))
        if labeled:
            canvas.clipped(rect, lambda: canvas.text(cell.label, (inner.x, inner.y), style=plain), in_view=True)

    if not isinstance(canvas.space, bpy.types.SpaceNodeEditor) or (tree := canvas.space.edit_tree) is None:
        return
    cells = grouped((cell.target.node, (cell, made)) for cell, made in shown)
    visible = (node for name in cells if (node := tree.nodes.get(name)) is not None and node.width * metrics.scale >= metrics.unit / 2)
    for node in sorted(visible, key=lambda node: node == tree.nodes.active):
        outputs = cells[node.name]
        frame, side = settings.placed(node, len(outputs), metrics)
        for index, (cell, made) in enumerate(outputs):
            row, column = divmod(index, settings.columns)
            framed(cell, made, Rect(frame.x + column * side, frame.top - (row + 1) * side, side, side), labeled=len(outputs) > 1)


@Operator.of(condition=NodePreview.condition & Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, "edit_tree.is_editable", bpy.types.BoolProperty)))
def mark_node_previews(call: Call) -> Outcome[OperatorResult]:
    """Toggle the node preview each selected node shows under the Marked scope."""
    edits = tuple(write(node, {"show_preview": not node.show_preview}) for node in call.context.selected_nodes)
    if not edits:
        return Ok(Cancelled(reason="No node selected"))
    return Finished.of(edits, reports=(("INFO", f"Toggled {sum(edit.is_ok() for edit in edits)} node marks"),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodePreview"]
