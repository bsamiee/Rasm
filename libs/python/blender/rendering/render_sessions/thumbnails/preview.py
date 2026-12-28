"""Registers Geometry Nodes thumbnail controls, feeds, overlays, and exports."""

from collections.abc import Callable
from functools import cached_property, partial
from pathlib import Path
from typing import Annotated, ClassVar, Final

from bl_ui.space_node import NODE_MT_context_menu
import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO
from rasm.image_data.color.views import viewed
from rasm.image_data.sources.files import loaded
from rasm.image_data.sources.tags import Tag

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Save
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, tallied, Unchanged
from rasm.addons.input.keymaps import Chord, Keymap
from rasm.addons.lifecycle.callbacks import DepsgraphHandler, UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.rna.conditions import Condition, Equals, Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import written
from rasm.editors.drawing.overlays import Overlay, RedrawSignal
from rasm.editors.elements.menus import Append
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout, Row
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.nodes.graphs.topology import Graph
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import remove_file
from rasm.records.history import Retention
from rasm.render_sessions.capture.results import INTERMEDIATES
from rasm.render_sessions.previews.pending import PreviewJob
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue
from rasm.render_sessions.thumbnails.cache import THUMBNAIL_SUFFIX, THUMBNAILS
from rasm.render_sessions.thumbnails.jobs import schedule_thumbnails
from rasm.render_sessions.thumbnails.nodes import CLAY, lighting_for, rendered, SWATCH
from rasm.render_sessions.thumbnails.overlay import NodeThumbnails
from rasm.render_sessions.thumbnails.settings import NODE_EDITOR, NODE_EDITORS, NODE_PREVIEWS, NodePreviews
from rasm.render_sessions.thumbnails.targets import Editor, PreviewTarget, SETTING, targets

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_NODE: Final = Member(root=bpy.types.SpaceNodeEditor, path=("edit_tree", "nodes", "active"))

# --- [TYPES] ----------------------------------------------------------------------------


class ThumbnailExport(bpy.types.PropertyGroup):
    """Exported thumbnail size and image load after write."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Image side in pixels", subtype="PIXEL", min=256, max=2048, default=512)]
    opened: Annotated[bool, bpy.props.BoolProperty(name="Open Image", description="Load written image", default=True)]


class NodePreview(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-node preview controls and drawing for Geometry Nodes editors."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    preview: PreviewScene = PreviewScene()
    signal: RedrawSignal = msgspec.field(default_factory=RedrawSignal)
    key: ClassVar[Identifier] = NODE_PREVIEWS.key
    condition: ClassVar[Condition] = NODE_EDITOR

    # --- [COMMANDS]

    @cached_property
    def toggle(self) -> Operator[Empty]:
        """Command toggling node editor thumbnails."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.toggle_node_previews)

    @cached_property
    def enlarge(self) -> Operator[Empty]:
        """Command toggling the larger active node thumbnail."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.enlarge_node_preview)

    @cached_property
    def refresh(self) -> Operator[Empty]:
        """Command rendering every thumbnail again."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.refresh_node_previews)

    @cached_property
    def clear(self) -> Operator[Empty]:
        """Command removing cached and stored thumbnails."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.clear_node_previews)

    @cached_property
    def export(self) -> Operator[ThumbnailExport]:
        """Command writing the active node thumbnail to an image file."""
        active = Present(descriptor=Descriptor.of(ACTIVE_NODE.root, ACTIVE_NODE.path, bpy.types.PointerProperty))
        return Operator(
            form=ThumbnailExport,
            options=frozenset(),
            condition=Some(self.condition & active),
            invoke=Some(Save(extensions=lambda _: (THUMBNAIL_SUFFIX, *(suffix for row in Format.writable() for suffix in row.suffixes)))),
            run=self.export_node_preview,
        )

    def flipped(self, call: Call[Empty], change: Callable[[NodePreviews], Outcome[object]]) -> Outcome[Answer]:
        """Writes the change into the preference and refreshes thumbnails."""
        return NODE_PREVIEWS.read(call.identity).bind(change).bind(lambda _: self.signal.fired()).map(lambda _: PreviewQueue.invalidate(call.identity, feed=self.jobs)).map(lambda _: Done())

    def toggle_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Toggle node editor thumbnails."""
        return self.flipped(call, lambda held: written(held, ("enabled",), not held.enabled))

    def enlarge_node_preview(self, call: Call[Empty]) -> Outcome[Answer]:
        """Toggle the larger active node thumbnail on top."""
        return self.flipped(call, lambda held: written(held, ("use_enlarge",), not held.use_enlarge))

    def refresh_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Render every thumbnail again."""
        return self.rerendered(call.identity).map(lambda _: Done())

    def clear_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Remove every stored thumbnail, then render the shown ones again."""
        return THUMBNAILS[call.identity].paths().bind(lambda files: self.rerendered(call.identity, Some(files)).map(lambda _: Done(notes=(("INFO", f"Removed {len(files)} stored thumbnails"),))))

    def export_node_preview(self, call: Call[ThumbnailExport]) -> Outcome[Answer]:
        """Write the active node thumbnail to an image file in the scene display space."""
        shown = combined(context_member(call.context, bpy.types.SpaceNodeEditor), context_member(call.context, bpy.types.Scene)).bind(
            lambda space_node_editor, scene: Editor.of(space_node_editor, scene).bind(
                lambda editor: editor.bind(
                    lambda held: option.of_optional(space_node_editor.edit_tree).bind(lambda tree: option.of_optional(tree.nodes.active).map(lambda node: (held, tree, node)))
                ).to_result_with(partial(Fault.of, Reason.ABSENT, "SpaceNodeEditor.edit_tree.nodes", member="active"))
            )
        )

        def chosen(editor: Editor, tree: bpy.types.NodeTree, node: bpy.types.Node, settings: NodePreviews) -> Outcome[PreviewTarget]:
            return targets(call.identity, editor, tree, settings).bind(
                lambda found: option.of_optional(next((target for source, _socket, target in found if source == node), None)).to_result_with(
                    partial(Fault.of, Reason.ABSENT, tree.nodes, member=node.name)
                )
            )

        def wrote(target: PreviewTarget, settings: NodePreviews) -> Outcome[Path]:
            path = call.paths[0]
            lighting = lighting_for(target.kind, settings.lighting)
            config = PyOpenColorIO.GetCurrentConfig()

            def staged(scene: bpy.types.Scene, world: Graph, depth: Format) -> Outcome[Path]:
                view = viewed(scene)
                return (
                    rendered(call.identity, self.preview, target, call.properties.size, lighting, world)
                    .bind(lambda readback: readback.formed(view, config))
                    .bind(lambda readback: ImageFile(pixels=readback.plane, colorspace=readback.colorspace).written(path, Storage(depth=depth.depths[-1]), {}, config))
                )

            return combined(target.editor.scene.resolve(), lighting.prepared(), Format.of(path)).bind(lambda scene, prepared, depth: staged(scene, prepared[0], depth))

        return (
            combined(shown, NODE_PREVIEWS.read(call.identity))
            .bind(lambda shown_parts, node_previews: chosen(*shown_parts, node_previews).bind(lambda target: wrote(target, node_previews)))
            .bind(lambda name: loaded(str(name), Tag()).map(lambda _: name) if call.properties.opened else Ok(name))
            .map(lambda name: Done.wrote((name,)))
        )

    # --- [PREVIEWS]

    def jobs(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Returns a job for each thumbnail the node editors on screen lack."""
        return schedule_thumbnails(identity, self.preview, self.signal)

    def rerendered(self, identity: Identity, paths: Option[tuple[Path, ...]] = NOTHING) -> Outcome[None]:
        """Forgets the shown thumbnails, their failures and their files, or the supplied files, and asks for each again."""
        held = THUMBNAILS[identity]
        files = paths.default_with(lambda: tuple(held.path(key) for key in dict.fromkeys(cell.key for cells in held.cells.values() for cell in cells) if isinstance(key, bytes)))
        PreviewQueue.forced(identity, held.contents, feed=self.jobs)
        held.contents.clear()
        held.textures.cleared()
        return accumulated(remove_file(path) for path in files).bind(lambda _: self.signal.fired())

    # --- [SECTIONS]

    def section(self, header: tuple[Row, ...] = ()) -> Section:
        """Returns node previews section: the commands and the active node settings."""

        def enabled(identity: Identity) -> Outcome[tuple[Property, ...]]:
            member = Member(root=NodePreviews, path=("enabled",), reach=Some(lambda _context: NODE_PREVIEWS.read(identity).to_option()))
            return Ok((Property(target=member),))

        return Section(
            key=self.key,
            header=header,
            opened=True,
            rows=(
                Layout(builder=Some(enabled)),
                *(OperatorButton(target=row) for row in (self.refresh, self.clear, self.export)),
                Section(
                    key=f"{self.key}_active",
                    title=Some("Active Node"),
                    holder=Some(ACTIVE_NODE),
                    store=Some(
                        Store(attachment=SETTING, retention=self.retention, fields={"output": lambda member: Property(target=member, search=Some(Member(root=bpy.types.Node, path=("outputs",))))})
                    ),
                ),
            ),
        )

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns preview declarations, state, resources, overlay, and event-driven handlers."""

        def reread(followed: Callable[[NodePreviews], bool]) -> Outcome[None]:
            """Drops what targets were read with where the settings follow the event, so the queue's next read hashes them again."""
            return NODE_PREVIEWS.read(identity).map(lambda settings: THUMBNAILS[identity].contents.clear() if followed(settings) else None)

        def edited() -> Outcome[None]:
            return reread(lambda settings: settings.automatic)

        def changed(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            return Ok(None) if scene.session_uid in INTERMEDIATES[identity] else edited()

        thumbnails = NodeThumbnails(identity=identity)
        overlay = Overlay(area=NODE_EDITORS, read=thumbnails.read, draw=thumbnails.drawn, draw_type="POST_VIEW", triggers=(self.signal,))
        keymap = Keymap(
            keymap="Node Editor",
            bindings=((Chord(type="P", ctrl=1, alt=1), Placement(self.toggle)), (Chord(type="Z", ctrl=1, alt=1), Placement(self.enlarge)), (Chord(type="R", ctrl=1, alt=1), Placement(self.refresh))),
        )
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
            Append(
                target=NODE_MT_context_menu, rows=(OperatorButton(target=mark_node_previews), OperatorButton(target=self.export), OperatorButton(target=self.refresh)), condition=Some(self.condition)
            ),
            overlay,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=when_updated((bpy.types.ID,), changed)),
            *(UnitHandler(handlers=handlers, body=edited) for handlers in (bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
            UnitHandler(handlers=bpy.app.handlers.frame_change_post, body=lambda: reread(lambda settings: settings.frames)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Empty, condition=Some(NodePreview.condition & Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("edit_tree", "is_editable"), bpy.types.BoolProperty))))
def mark_node_previews(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle the node preview each selected node shows under the Marked scope."""
    match tuple(call.context.selected_nodes):
        case ():
            return Ok(Unchanged(reason="No node selected"))
        case nodes:
            edits = tuple(written(node, ("show_preview",), not node.show_preview) for node in nodes)
            return tallied(edits, (("INFO", f"Toggled {sum(edit.is_ok() for edit in edits)} node marks"),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodePreview", "mark_node_previews"]
