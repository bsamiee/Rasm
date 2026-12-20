"""Compositor Viewer selection, capture sampling, and deferred frame delivery."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial, update_wrapper
from typing import Annotated, ClassVar, Final, Protocol, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block
import msgspec
import PyOpenColorIO

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.compositing.color.origins import entering_space
from rasm.compositing.color.transforms import COLOR_INPUT, COLOR_RESULT
from rasm.compositing.effects.entries import EXECUTING, Named
from rasm.compositing.effects.inputs import grouped
from rasm.compositing.effects.installation import VIEWER
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.ids.blocks import retained, tracked
from rasm.datablocks.ids.marks import Mark
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.rna.conditions import Condition, Job
from rasm.datablocks.rna.paths import rna_definition, rooted, Struct
from rasm.datablocks.rna.writes import written
from rasm.editors.images.render_viewer import render_viewer, render_viewer_image
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.rows import RowDraw
from rasm.editors.screens.areas import AreaQuery, areas
from rasm.editors.screens.arrangements import EditorState
from rasm.nodes.graphs.topology import End, INPUTS, OUTPUTS
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import created, removed
from rasm.nodes.trees.links import endpoints, linked_sockets, links_of
from rasm.nodes.trees.ownership import OwnedNodes
from rasm.rasters.color.processors import called
from rasm.rasters.color.viewing import captured_scene_source, converted_image
from rasm.rasters.files.images import ImageFile
from rasm.rasters.geometry.frames import Region
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.render_sessions.capture.results import INTERMEDIATES
from rasm.render_sessions.staging.preview import captured_input

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


type PendingReads = tuple[dict[Handle[bpy.types.Scene], PendingRead], Callable[[Handle[bpy.types.Scene], PendingRead, ImageFile], None]]


class Measure(Protocol):
    """Read of an entry's entering frame writing what it measures into the entry, its name titling the undo step."""

    __name__: str

    def __call__(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile, /) -> Outcome[bool]:
        """Measures the frame into the entry."""
        ...


# --- [MODELS] ---------------------------------------------------------------------------


class ViewTarget(Named):
    """Entry and group output to inspect."""

    node: Annotated[str, bpy.props.StringProperty(name="Node", description="Group node key holding the output", default=INPUTS)]
    socket: Annotated[str, bpy.props.StringProperty(name="Socket", description="Output socket key", default=COLOR_INPUT.key)]


class PendingRead(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Captured input encoding, crop, and consumer for one requested prefix read."""

    name: str
    encoding: Option[PyOpenColorIO.Processor]
    region: Option[Region]
    consume: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect, ImageFile], Outcome[Option[str]]]


# --- [SERVICES] -------------------------------------------------------------------------


class ViewerRead(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Owned prefix captures delivered to one pending consumer per scene, forgotten at file load."""

    @cached_property
    def pending(self) -> Resource[PendingReads]:
        """Pending reads and their scoped delivery queue."""
        return Resource(made=self.held, renewed=Some(lambda held: (dict[Handle[bpy.types.Scene], PendingRead](), held[1])))

    @contextmanager
    def held(self, identity: Identity) -> Generator[PendingReads]:
        """Keeps captured files deliverable while the declaration is acquired."""
        with identity.scheduler.deferred(partial(self.delivered, identity)) as deferred:
            yield dict[Handle[bpy.types.Scene], PendingRead](), deferred

    def entering(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        entry: bpy.types.SceneCompositorEffect,
        consume: Callable[[Identity, bpy.types.Scene, bpy.types.SceneCompositorEffect, ImageFile], Outcome[Option[str]]],
        region: Option[Region] = NOTHING,
        *,
        native: bool = False,
    ) -> Outcome[None]:
        """Captures the entry input and delivers working-space pixels or the original encoded samples."""

        def queued(encoding: Option[PyOpenColorIO.Processor], file: ImageFile) -> None:
            held, deferred = self.pending[identity]
            handle = Handle.of(scene)
            pending = held[handle] = PendingRead(name=entry.name, encoding=encoding, region=region, consume=consume)
            deferred(handle, pending, file)

        def prepared(config: PyOpenColorIO.Config, original: bpy.types.NodeTree, keyed_nodes: OwnedNodes, source: bpy.types.NodeSocket) -> Outcome[None]:
            return (
                entering_space(config, entry, source.identifier)
                .to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="encoding colorspace"))
                .bind(lambda space: (Ok(NOTHING) if native else captured_scene_source(config, space)).map(lambda encoding: (space, encoding)))
                .bind(lambda found: connected_viewer(identity, entry, keyed_nodes, source).bind(lambda _: captured_input(identity, scene, entry, original, found[0])).map(partial(queued, found[1])))
            )

        return joined(
            lambda config, nodes: prepared(config, *nodes),
            called(PyOpenColorIO.GetCurrentConfig, entry.name),
            grouped(entry).bind(lambda tree: (keyed_nodes := OwnedNodes.of(tree, identity.manifest.id)).socket(INPUTS, COLOR_INPUT.key, output=True).map(lambda source: (tree, keyed_nodes, source))),
        )

    def delivered(self, identity: Identity, handle: Handle[bpy.types.Scene], pending: PendingRead, file: ImageFile) -> Outcome[Option[str]]:
        """Consumes captured pixels while the capture is the scene's pending read."""
        held, _ = self.pending[identity]

        def consumed(current: PendingRead) -> Outcome[Option[str]]:
            del held[handle]
            cropped = current.region.map(lambda region: msgspec.structs.replace(file, pixels=file.pixels[region.window(*file.pixels.shape[:2])])).default_value(file)
            return handle.resolve().bind(
                lambda scene: (
                    option
                    .of_optional(scene.compositor_effects.get(current.name))
                    .map(
                        lambda entry: (
                            cleared_viewer(identity, entry)
                            .bind(lambda _: called(PyOpenColorIO.GetCurrentConfig, current.name))
                            .bind(lambda config: converted_image(config, bpy.data.colorspace.working_space, cropped, source=current.encoding))
                            .bind(lambda normalized: current.consume(identity, scene, entry, normalized))
                        )
                    )
                    .default_value(Ok(NOTHING))
                )
            )

        return option.of_optional(held.get(handle)).filter(lambda current: current is pending).map(consumed).default_value(Ok(NOTHING))

    def measuring(self, measure: Measure, /, *, icon: Option["rna_enums.IconItems"] = NOTHING, condition: Option[Condition] = NOTHING, native: bool = False) -> Operator[Named]:
        """Builds the command measuring the named entry's entering frame, available while no render runs and the condition holds."""
        running = Job(kind="RENDER")
        return Operator(
            form=Named,
            run=update_wrapper(partial(self.measured, measure, native=native), measure),
            options=frozenset(),
            icon=icon,
            condition=Some(condition.map(lambda held: running & held).default_value(running)),
        )

    def measured(self, measure: Measure, call: Call[Named], *, native: bool = False) -> Outcome[Answer]:
        """Views the named entry's input, the completed frame read by the measure."""
        title = bpy.path.display_name(measure.__name__)

        def consumed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
            return measure(identity, scene, entry, file).map(lambda wrote: Some(title) if wrote else NOTHING)

        return (
            rooted(bpy.types.Scene, call.context)
            .bind(
                lambda scene: (
                    option
                    .of_optional(scene.compositor_effects.get(call.properties.name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=call.properties.name))
                    .bind(lambda entry: self.entering(call.identity, scene, entry, consumed, native=native))
                )
            )
            .map(lambda _: Done())
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires pending deliveries and native prefix isolation resources."""
        return self.pending, INTERMEDIATES, EXECUTING


class Viewers(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Show or clear a pinned result in the compositor or Render Viewer."""

    rows: SceneEffects
    entering: ClassVar[End] = End(node=INPUTS, socket=COLOR_INPUT.key)
    leaving: ClassVar[End] = End(node=OUTPUTS, socket=COLOR_RESULT.key)
    ends: ClassVar[tuple[tuple[str, End], ...]] = (("Input", entering), ("Result", leaving))

    def entry(self, identity: Identity, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Finds a named offered or pinned entry."""
        keys = frozenset((*self.rows.keyed, *(row.ownership.key for row in self.rows.pinned)))
        return (
            option
            .of_optional(scene.compositor_effects.get(name))
            .filter(lambda entry: option.of_optional(entry.node_group).bind(partial(Mark.read, identity.manifest.id)).filter(lambda mark: mark.key in keys).is_some())
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def view_output(self, call: Call[ViewTarget]) -> Outcome[Answer]:
        """Shows the selected effect output in place of the stack result."""
        node_query = AreaQuery(space=bpy.types.SpaceNodeEditor, ui_type=Some(rna_definition(bpy.types.CompositorNodeTree).identifier))
        chosen = call.properties

        def viewed(entry: bpy.types.SceneCompositorEffect, keyed_nodes: OwnedNodes) -> Outcome[None]:
            entering = (
                option
                .of_optional(keyed_nodes.nodes.get(OUTPUTS))
                .bind(lambda output: option.of_optional(keyed_nodes.sockets[OUTPUTS].get(chosen.socket)).bind(lambda identifier: socket_at(output.inputs, identifier).to_option()))
                .bind(lambda socket: Block.of_seq(links_of(socket)).try_head().map(lambda link: endpoints(link)[1]))
                .to_result_with(partial(Fault.of, Reason.ABSENT, keyed_nodes.interface.tree.links, member=chosen.socket))
                if chosen.node == OUTPUTS
                else keyed_nodes.socket(chosen.node, chosen.socket, output=True)
            )
            return entering.bind(partial(connected_viewer, call.identity, entry, keyed_nodes))

        def focus_editors(node_state: EditorState, viewer_state: EditorState, manager: bpy.types.WindowManager) -> Outcome[Answer]:
            render_viewers = tuple(at for at in areas(manager.windows) if render_viewer(at.area.spaces.active).is_some())
            node_editors_open = node_query.located(manager.windows)
            applied_viewers = accumulated(viewer_state.applied(at) for at in render_viewers)
            applied_nodes = Block.of_seq(node_editors_open).try_head().map(lambda at: node_state.applied(at).map(lambda _: True)).default_value(Ok(False))
            return combined(
                lambda _viewers, has_node: Done() if has_node or render_viewers else Done(notes=(("INFO", "No compositor Node Editor or Render Viewer open"),)), applied_viewers, applied_nodes
            )

        return joined(
            lambda node_state, viewer_state, entry: (
                grouped(entry)
                .map(lambda tree: OwnedNodes.of(tree, call.identity.manifest.id))
                .bind(partial(viewed, entry))
                .bind(lambda _: rooted(bpy.types.WindowManager, call.context).bind(partial(focus_editors, node_state, viewer_state)))
            ),
            EditorState.of(bpy.types.SpaceNodeEditor, {("node_tree_sub_type",): "SCENE", ("show_backdrop",): True}),
            EditorState.of(bpy.types.SpaceImageEditor, {("render_display_compositor",): "ACTIVE_VIEWER"}),
            rooted(bpy.types.Scene, call.context).bind(lambda scene: self.entry(call.identity, scene, chosen.name)),
        )

    def clear_viewer(self, call: Call[Named]) -> Outcome[Answer]:
        """Remove effect Viewer to show stack result."""
        return (
            rooted(bpy.types.Scene, call.context)
            .bind(lambda scene: self.entry(call.identity, scene, call.properties.name))
            .bind(lambda entry: cleared_viewer(call.identity, entry).map(lambda removed: Done() if removed else Unchanged(reason=f"{entry.name} has no Viewer")))
        )

    @cached_property
    def viewing(self) -> Operator[ViewTarget]:
        """Command showing an entry's group output."""
        return Operator(form=ViewTarget, run=self.view_output, options=frozenset({"INTERNAL", "UNDO"}))

    @cached_property
    def clearing(self) -> Operator[Named]:
        """Command removing an entry's owned Viewer."""
        return Operator(form=Named, run=self.clear_viewer, options=frozenset({"INTERNAL", "UNDO"}))

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the entering-frame read and the view and clear commands."""
        return READ, self.viewing, self.clearing

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the row of Input, Result, and Clear buttons over the drawing entry."""
        return Ok(partial(self.shown, identity))

    def shown(self, identity: Identity, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
        """Draws the buttons viewing the entry's input and result and clearing its Viewer."""
        match holder:
            case bpy.types.SceneCompositorEffect() as entry:
                line = layout.row(align=True)
                viewed = (operator_button(line, identity, Placement(self.viewing, {"name": entry.name, "node": end.node, "socket": end.socket}), {"text": text}) for text, end in self.ends)
                identity.telemetry.faulted(accumulated((*viewed, operator_button(line, identity, Placement(self.clearing, {"name": entry.name}), {"text": "Clear"}))))
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def viewer_image(scene: bpy.types.Scene, context: bpy.types.Context | None = None) -> Option[bpy.types.Image]:
    """Resolve the active viewer image from the editor and scene."""
    from_space = option.of_optional(context).bind(lambda ctx: option.of_optional(try_downcast(bpy.types.SpaceImageEditor, ctx.space_data))).bind(lambda space: render_viewer_image(scene, space))
    return from_space.or_else_with(lambda: option.of_optional(scene.viewer_image))


def cleared_viewer(identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[bool]:
    """Removes owned Viewer, answering whether it existed."""

    def cleared(tree: bpy.types.NodeTree) -> Outcome[bool]:
        keyed_nodes = OwnedNodes.of(tree, identity.manifest.id)
        return option.of_optional(keyed_nodes.nodes.get(VIEWER)).map(lambda viewer: removed(tree, viewer).map(lambda _: True)).default_value(Ok(False))

    return grouped(entry).bind(cleared)


def connected_viewer(identity: Identity, entry: bpy.types.SceneCompositorEffect, keyed_nodes: OwnedNodes, source: bpy.types.NodeSocket) -> Outcome[None]:
    """Connects and activates the prepared native source, retaining the old Viewer until linking succeeds."""
    tree = keyed_nodes.interface.tree
    viewer = keyed_nodes.nodes.get(VIEWER)
    stale = tuple(link for link in tree.links if link.to_node == viewer) if viewer is not None else ()
    with ExitStack() as rollback:
        placed = (
            Ok(viewer)
            if viewer is not None
            else tracked(rollback, tree.nodes.remove, created(tree, bpy.types.CompositorNodeViewer)).bind(lambda node: Mark(key=VIEWER).write(identity.manifest.id, node).map(lambda _: node))
        )
        return retained(
            placed.bind(
                lambda node: (
                    socket_at(node.inputs, "Image")
                    .bind(lambda target: tracked(rollback, tree.links.remove, linked_sockets(tree, source, target, verify_limits=False)))
                    .bind(lambda link: accumulated(removed(tree, old) for old in stale if old != link))
                    .map(lambda _: node)
                )
            ),
            rollback,
        ).bind(lambda node: written(entry, ("is_active",), value=True).bind(lambda _: written(tree.nodes, ("active",), node)).map(lambda _: None))


# --- [COMPOSITION] ----------------------------------------------------------------------


READ: Final = ViewerRead()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["READ", "ViewTarget", "ViewerRead", "Viewers", "viewer_image"]
