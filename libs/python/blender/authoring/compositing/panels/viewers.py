"""Compositor Viewer selection, capture sampling, and deferred frame delivery."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial, update_wrapper, wraps
from typing import Annotated, ClassVar, Final, Protocol, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Block
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.compositing.effects.entries import COLOR_INPUT, COLOR_RESULT, EXECUTING, Named
from rasm.compositing.effects.inputs import grouped
from rasm.compositing.effects.installation import VIEWER
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.preparation.input import captured_input
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Condition, JobRunning
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import written
from rasm.editors.image_editor.quads import PickPoint, rectangle_picker
from rasm.editors.image_editor.viewers import RENDER_VIEWER, shown_image
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.rows import RowDraw
from rasm.editors.rectangles import Rect
from rasm.editors.screens.areas import AreaQuery
from rasm.editors.screens.arrangements import EditorState
from rasm.nodes.graphs.topology import End, INPUTS, OUTPUTS
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import created, removed
from rasm.nodes.trees.links import endpoints, linked_sockets, links_of
from rasm.nodes.trees.ownership import OwnedNodes
from rasm.rasters.color.processors import called
from rasm.rasters.color.viewing import captured_scene_source, converted_image
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.capture.color_origins import entering_space
from rasm.render.capture.results import INTERMEDIATES

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Measure(Protocol):
    """Read of an entry's entering frame writing what it measures into the entry, its name titling the undo step."""

    __name__: str

    def __call__(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile, /) -> Outcome[bool]:
        """Measures the frame into the entry."""
        ...


class ViewTarget(Named):
    """Entry and group output to inspect."""

    node: Annotated[str, bpy.props.StringProperty(name="Node", description="Group node key holding the output", default=INPUTS)]
    socket: Annotated[str, bpy.props.StringProperty(name="Socket", description="Output socket key", default=COLOR_INPUT.key)]


class PickedSpot(PickPoint, Named):
    """Entry, and the spot of the shown render that sets it."""

    radius: Annotated[int, bpy.props.IntProperty(name="Sample Radius", description="Pixels sampled each side of pick", min=0, max=3, default=2)]


class PendingRead(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Captured input encoding, crop, and consumer for one requested prefix read."""

    name: str
    encoding: Option[PyOpenColorIO.Processor]
    region: Option[Rectangle]
    consume: Callable[[Addon, bpy.types.Scene, bpy.types.SceneCompositorEffect, ImageFile], Outcome[Option[str]]]


type PendingReads = tuple[dict[IdReference[bpy.types.Scene], PendingRead], Callable[[IdReference[bpy.types.Scene], PendingRead, ImageFile], None]]


class ViewerRead(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Owned prefix captures delivered to one pending consumer per scene, forgotten at file load."""

    @cached_property
    def _pending(self) -> Resource[PendingReads]:
        """Pending reads and their scoped delivery queue."""
        return Resource(made=self._held, renewed=lambda held: (dict[IdReference[bpy.types.Scene], PendingRead](), held[1]))

    @contextmanager
    def _held(self, addon: Addon) -> Generator[PendingReads]:
        """Keeps captured files deliverable while the declaration is acquired."""
        with addon.scheduler.deferred(partial(self._delivered, addon)) as deferred:
            yield dict[IdReference[bpy.types.Scene], PendingRead](), deferred

    def entering(
        self,
        addon: Addon,
        scene: bpy.types.Scene,
        entry: bpy.types.SceneCompositorEffect,
        consume: Callable[[Addon, bpy.types.Scene, bpy.types.SceneCompositorEffect, ImageFile], Outcome[Option[str]]],
        region: Option[Rectangle] = NOTHING,
        *,
        native: bool = False,
    ) -> Outcome[None]:
        """Captures the entry input and delivers working-space pixels or the original encoded samples."""

        def queued(encoding: Option[PyOpenColorIO.Processor], file: ImageFile) -> None:
            held, deferred = self._pending[addon]
            handle = IdReference.of(scene)
            pending = held[handle] = PendingRead(name=entry.name, encoding=encoding, region=region, consume=consume)
            deferred(handle, pending, file)

        def prepared(config: PyOpenColorIO.Config, keyed_nodes: OwnedNodes, source: bpy.types.NodeSocket) -> Outcome[None]:
            return (
                entering_space(config, entry, source.identifier)
                .to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="encoding colorspace"))
                .bind(lambda space: (Ok(NOTHING) if native else captured_scene_source(config, space)).map(lambda encoding: (space, encoding)))
                .bind(lambda found: connected_viewer(addon, entry, keyed_nodes, source).bind(lambda _: captured_input(addon, scene, entry, found[0])).map(partial(queued, found[1])))
            )

        return combined(
            called(PyOpenColorIO.GetCurrentConfig, entry.name),
            grouped(entry).bind(lambda tree: (keyed_nodes := OwnedNodes.of(tree, addon.manifest.id)).socket(INPUTS, COLOR_INPUT.key, output=True).map(lambda source: (keyed_nodes, source))),
        ).bind(lambda config, nodes: prepared(config, *nodes))

    def _delivered(self, addon: Addon, handle: IdReference[bpy.types.Scene], pending: PendingRead, file: ImageFile) -> Outcome[Option[str]]:
        """Consumes captured pixels while the capture is the scene's pending read."""
        held, _ = self._pending[addon]

        def consumed(current: PendingRead) -> Outcome[Option[str]]:
            del held[handle]
            cropped = current.region.map(lambda region: msgspec.structs.replace(file, pixels=file.pixels[region.window(*file.pixels.shape[:2])])).default_value(file)
            return handle.resolve().bind(
                lambda scene: (
                    option
                    .of_optional(scene.compositor_effects.get(current.name))
                    .map(
                        lambda entry: (
                            cleared_viewer(addon, entry)
                            .bind(lambda _: called(PyOpenColorIO.GetCurrentConfig, current.name))
                            .bind(lambda config: converted_image(config, bpy.data.colorspace.working_space, cropped, source=current.encoding))
                            .bind(lambda normalized: current.consume(addon, scene, entry, normalized))
                        )
                    )
                    .default_value(Ok(NOTHING))
                )
            )

        return option.of_optional(held.get(handle)).filter(lambda current: current is pending).map(consumed).default_value(Ok(NOTHING))

    def measuring(self, measure: Measure, /, *, icon: "rna_enums.IconItems | None" = None, condition: Condition | None = None, native: bool = False) -> Operator[Named]:
        """Builds the command measuring the named entry's entering frame, available while no render runs and the condition holds."""
        running = ~JobRunning(kind="RENDER")
        return Operator(
            form=Named, run=update_wrapper(partial(self.measured, measure, native=native), measure), options=frozenset(), icon=icon, condition=running if condition is None else running & condition
        )

    def picking(self, measure: Measure, /) -> Operator[PickedSpot]:
        """Builds the command measuring the spot clicked on in the shown render, as it enters the named entry."""

        @wraps(measure)
        def picked(call: Call[PickedSpot], box: Rect) -> Outcome[OperatorResult]:
            return self.measured(measure, call, region=Some(Rectangle(left=box.x, bottom=box.y, right=box.right, top=box.top)))

        return msgspec.structs.replace(rectangle_picker("EYEDROPPER", PickedSpot, picked), icon="EYEDROPPER", options=frozenset())

    def measured(self, measure: Measure, call: Call[Named], *, native: bool = False, region: Option[Rectangle] = NOTHING) -> Outcome[OperatorResult]:
        """Views the named entry's input, the completed frame read by the measure."""
        title = bpy.path.display_name(measure.__name__)

        def consumed(addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
            return measure(addon, scene, entry, file).map(lambda wrote: Some(title) if wrote else NOTHING)

        return (
            context_member(call.context, bpy.types.Scene)
            .bind(
                lambda scene: (
                    option
                    .of_optional(scene.compositor_effects.get(call.properties.name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=call.properties.name))
                    .bind(lambda entry: self.entering(call.addon, scene, entry, consumed, region, native=native))
                )
            )
            .map(lambda _: Finished())
        )

    def declarations(self, _addon: Addon) -> Declarations:
        """Acquires pending deliveries and native prefix isolation resources."""
        return self._pending, INTERMEDIATES, EXECUTING


class Viewers(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Show or clear a pinned result in the compositor or Render Viewer."""

    rows: SceneEffects
    entering: ClassVar[End] = End(node=INPUTS, socket=COLOR_INPUT.key)
    leaving: ClassVar[End] = End(node=OUTPUTS, socket=COLOR_RESULT.key)
    ends: ClassVar[tuple[tuple[str, End], ...]] = (("Input", entering), ("Result", leaving))

    def entry(self, addon: Addon, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Finds a named offered or pinned entry."""
        keys = frozenset((*self.rows.keyed, *(row.ownership.key for row in self.rows.pinned)))
        return (
            option
            .of_optional(scene.compositor_effects.get(name))
            .filter(lambda entry: option.of_optional(entry.node_group).bind(partial(OwnershipTag.read, addon.manifest.id)).filter(lambda mark: mark.key in keys).is_some())
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def view_output(self, call: Call[ViewTarget]) -> Outcome[OperatorResult]:
        """Shows the selected effect output in place of the stack result."""
        node_query = AreaQuery(space=bpy.types.SpaceNodeEditor, ui_type=rna_definition(bpy.types.CompositorNodeTree).identifier)
        chosen = call.properties

        def viewed(entry: bpy.types.SceneCompositorEffect, keyed_nodes: OwnedNodes) -> Outcome[None]:
            entering = (
                option
                .of_optional(keyed_nodes.nodes.get(OUTPUTS))
                .bind(lambda output: option.of_optional(keyed_nodes.sockets[OUTPUTS].inputs.get(chosen.socket)).bind(lambda identifier: socket_at(output.inputs, identifier).to_option()))
                .bind(lambda socket: Block.of_seq(links_of(socket)).try_head().map(lambda link: endpoints(link)[1]))
                .to_result_with(partial(Fault.of, Reason.ABSENT, keyed_nodes.interface.tree.links, member=chosen.socket))
                if chosen.node == OUTPUTS
                else keyed_nodes.socket(chosen.node, chosen.socket, output=True)
            )
            return entering.bind(partial(connected_viewer, call.addon, entry, keyed_nodes))

        def focus_editors(node_state: EditorState, viewer_state: EditorState, manager: bpy.types.WindowManager) -> Outcome[OperatorResult]:
            render_viewers = AreaQuery(space=bpy.types.SpaceImageEditor, shows=RENDER_VIEWER).areas(manager.windows)
            node_editors_open = node_query.areas(manager.windows)
            applied_viewers = accumulated(viewer_state.applied(at) for at in render_viewers)
            applied_nodes = Block.of_seq(node_editors_open).try_head().map(lambda at: node_state.applied(at).map(lambda _: True)).default_value(Ok(False))
            return combined(applied_viewers, applied_nodes).map(
                lambda _viewers, has_node: Finished() if has_node or render_viewers else Finished(reports=(("INFO", "No compositor Node Editor or Render Viewer open"),))
            )

        return combined(
            EditorState.of(bpy.types.SpaceNodeEditor, {("node_tree_sub_type",): "SCENE", ("show_backdrop",): True}),
            EditorState.of(bpy.types.SpaceImageEditor, {("render_display_compositor",): "ACTIVE_VIEWER"}),
            context_member(call.context, bpy.types.Scene).bind(lambda scene: self.entry(call.addon, scene, chosen.name)),
        ).bind(
            lambda node_state, viewer_state, entry: (
                grouped(entry)
                .map(lambda tree: OwnedNodes.of(tree, call.addon.manifest.id))
                .bind(partial(viewed, entry))
                .bind(lambda _: context_member(call.context, bpy.types.WindowManager).bind(partial(focus_editors, node_state, viewer_state)))
            )
        )

    def clear_viewer(self, call: Call[Named]) -> Outcome[OperatorResult]:
        """Remove effect Viewer to show stack result."""
        return (
            context_member(call.context, bpy.types.Scene)
            .bind(lambda scene: self.entry(call.addon, scene, call.properties.name))
            .bind(lambda entry: cleared_viewer(call.addon, entry).map(lambda removed: Finished() if removed else Cancelled(reason=f"{entry.name} has no Viewer")))
        )

    @cached_property
    def viewing(self) -> Operator[ViewTarget]:
        """Command showing an entry's group output."""
        return Operator(form=ViewTarget, run=self.view_output, options=frozenset({"INTERNAL", "UNDO"}))

    @cached_property
    def clearing(self) -> Operator[Named]:
        """Command removing an entry's owned Viewer."""
        return Operator(form=Named, run=self.clear_viewer, options=frozenset({"INTERNAL", "UNDO"}))

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the entering-frame read and the view and clear commands."""
        return READ, self.viewing, self.clearing

    def drawn(self, addon: Addon, /) -> Outcome[RowDraw]:
        """Returns the row of Input, Result, and Clear buttons over the drawing entry."""
        return Ok(partial(self.shown, addon))

    def shown(self, addon: Addon, layout: bpy.types.UILayout, holder: BpyStruct, _context: bpy.types.Context) -> None:
        """Draws the buttons viewing the entry's input and result and clearing its Viewer."""
        match holder:
            case bpy.types.SceneCompositorEffect() as entry:
                line = layout.row(align=True)
                viewed = (operator_button(line, addon, OperatorCall(self.viewing, {"name": entry.name, "node": end.node, "socket": end.socket}), {"text": text}) for text, end in self.ends)
                addon.log.faults(accumulated((*viewed, operator_button(line, addon, OperatorCall(self.clearing, {"name": entry.name}), {"text": "Clear"}))))
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def viewer_image(scene: bpy.types.Scene, context: bpy.types.Context | None = None) -> Option[bpy.types.Image]:
    """Resolve the active viewer image from the editor and scene."""
    from_space = option.of_optional(context).bind(lambda held: shown_image(held.space_data, scene))
    return from_space.or_else_with(lambda: option.of_optional(scene.viewer_image))


def cleared_viewer(addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Outcome[bool]:
    """Removes owned Viewer, answering whether it existed."""

    def cleared(tree: bpy.types.NodeTree) -> Outcome[bool]:
        keyed_nodes = OwnedNodes.of(tree, addon.manifest.id)
        return option.of_optional(keyed_nodes.nodes.get(VIEWER)).map(lambda viewer: removed(tree, viewer).map(lambda _: True)).default_value(Ok(False))

    return grouped(entry).bind(cleared)


def connected_viewer(addon: Addon, entry: bpy.types.SceneCompositorEffect, keyed_nodes: OwnedNodes, source: bpy.types.NodeSocket) -> Outcome[None]:
    """Connects and activates the prepared native source, retaining the old Viewer until linking succeeds."""
    tree = keyed_nodes.interface.tree
    viewer = keyed_nodes.nodes.get(VIEWER)
    stale = tuple(link for link in tree.links if link.to_node == viewer) if viewer is not None else ()
    with ExitStack() as rollback:
        placed = (
            Ok(viewer)
            if viewer is not None
            else remove_on_exit(rollback, tree.nodes.remove, created(tree, bpy.types.CompositorNodeViewer)).bind(
                lambda node: OwnershipTag(key=VIEWER).write(addon.manifest.id, node).map(lambda _: node)
            )
        )
        return commit(
            placed.bind(
                lambda node: (
                    socket_at(node.inputs, "Image")
                    .bind(lambda target: remove_on_exit(rollback, tree.links.remove, linked_sockets(tree, source, target, verify_limits=False)))
                    .bind(lambda link: accumulated(removed(tree, old) for old in stale if old != link))
                    .map(lambda _: node)
                )
            ),
            rollback,
        ).bind(lambda node: written(entry, ("is_active",), value=True).bind(lambda _: written(tree.nodes, ("active",), node)).map(lambda _: None))


# --- [COMPOSITION] ----------------------------------------------------------------------

READ: Final = ViewerRead()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["READ", "Measure", "ViewTarget", "ViewerRead", "Viewers", "viewer_image"]
