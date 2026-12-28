"""The Viewer that shows the picture in or out of an effect, and commands that set an effect from the picture that enters it."""

from contextlib import ExitStack
from functools import cached_property, partial, wraps
from typing import Annotated, ClassVar, Protocol, TYPE_CHECKING

import bpy
from expression import Ok, option
from expression.collections import Block
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.screens.arrangements import EditorState
from rasm.addons.screens.quads import PickPoint, rectangle_picker
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord
from rasm.compositing.effects.entries import PlacedEffect, VIEWER
from rasm.compositing.panels.effect_commands import EffectForm
from rasm.compositing.preparation.graph import entering_picture
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.conditions import Condition, JobRunning
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.datablocks.rna.writes import write
from rasm.nodes.groups.graphs import End, INPUTS, OUTPUTS
from rasm.nodes.trees.editing import new_node, remove_item
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import endpoints, links_of, new_link, socket_at
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Measure[R: CompositorRecord](Protocol):
    """Sets an effect from the picture that enters it, answering whether it changed. Its name and docstring are those of the command."""

    __name__: str

    def __call__(self, placed: PlacedEffect[R], file: ImageFile, /) -> Outcome[bool]:
        """Measures the frame into the entry."""
        ...


class ViewTarget(EffectForm):
    """Entry and group output to inspect."""

    node: Annotated[str, bpy.props.StringProperty(name="Node", description="Group node key holding the output", default=INPUTS)]
    socket: Annotated[str, bpy.props.StringProperty(name="Socket", description="Output socket key", default=COLOR_INPUT.key)]


class PickedSpot(PickPoint, EffectForm):
    """Entry, and the spot of the shown render that sets it."""

    radius: Annotated[int, bpy.props.IntProperty(name="Sample Radius", description="Pixels sampled each side of pick", min=0, max=3, default=2)]


class Viewers(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Show or clear a pinned result in the compositor or Render Viewer."""

    catalog: EffectCatalog
    entering: ClassVar[End] = End(node=INPUTS, socket=COLOR_INPUT.key)
    leaving: ClassVar[End] = End(node=OUTPUTS, socket=COLOR_RESULT.key)
    ends: ClassVar[tuple[tuple[str, End], ...]] = (("Input", entering), ("Result", leaving))

    def entry(self, addon: Addon, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Finds a named offered or pinned entry."""
        keys = frozenset((*self.catalog.keyed, *(pinned.ownership.key for pinned in self.catalog.pinned)))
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

        def viewed(entry: bpy.types.SceneCompositorEffect, keyed_nodes: KeyedTree) -> Outcome[None]:
            unlinked = partial(Fault.of, Reason.ABSENT, keyed_nodes.tree.links, member=chosen.socket)
            entering = (
                keyed_nodes.socket(OUTPUTS, chosen.socket, output=False).bind(lambda socket: Block.of_seq(links_of(socket)).try_head().map(lambda link: endpoints(link)[1]).to_result_with(unlinked))
                if chosen.node == OUTPUTS
                else keyed_nodes.socket(chosen.node, chosen.socket, output=True)
            )
            return entering.bind(partial(connected_viewer, call.addon, entry, keyed_nodes))

        def focus_editors(node_state: EditorState, viewer_state: EditorState, manager: bpy.types.WindowManager) -> Outcome[OperatorResult]:
            render_viewers = AreaQuery(space=bpy.types.SpaceImageEditor, ui_type="RENDER_VIEWER").areas(manager.windows)
            node_editors_open = node_query.areas(manager.windows)
            applied_viewers = accumulated(viewer_state.applied(at) for at in render_viewers)
            applied_nodes = Block.of_seq(node_editors_open).try_head().map(lambda at: node_state.applied(at).map(lambda _: True)).default_value(Ok(False))
            return combined(applied_viewers, applied_nodes).map(
                lambda _viewers, has_node: Finished() if has_node or render_viewers else Finished(reports=(("INFO", "No compositor Node Editor or Render Viewer open"),))
            )

        return combined(
            EditorState.of(bpy.types.SpaceNodeEditor, {"node_tree_sub_type": "SCENE", "show_backdrop": True}),
            EditorState.of(bpy.types.SpaceImageEditor, {"render_display_compositor": "ACTIVE_VIEWER"}),
            context_member(call.context, bpy.types.Scene).bind(lambda scene: self.entry(call.addon, scene, chosen.name)),
        ).bind(
            lambda node_state, viewer_state, entry: (
                KeyedTree
                .used_by(entry, call.addon.manifest.id)
                .bind(partial(viewed, entry))
                .bind(lambda _: context_member(call.context, bpy.types.WindowManager).bind(partial(focus_editors, node_state, viewer_state)))
            )
        )

    def clear_viewer(self, call: Call[EffectForm]) -> Outcome[OperatorResult]:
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
    def clearing(self) -> Operator[EffectForm]:
        """Command removing an entry's owned Viewer."""
        return Operator(form=EffectForm, run=self.clear_viewer, options=frozenset({"INTERNAL", "UNDO"}))

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the view and clear commands."""
        return self.viewing, self.clearing

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Returns the row of Input, Result, and Clear buttons over the drawing entry."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, context: bpy.types.Context, holder: BpyStruct, addon: Addon) -> None:
        """Draws the buttons viewing the entry's input and result and clearing its Viewer."""
        match holder:
            case bpy.types.SceneCompositorEffect() as entry:
                line = layout.row(align=True)
                for text, end in self.ends:
                    Button(OperatorCall(self.viewing, {"name": entry.name, "node": end.node, "socket": end.socket}), text=text).draw(line, context, addon)
                Button(OperatorCall(self.clearing, {"name": entry.name}), text="Clear").draw(line, context, addon)
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def measuring[R: CompositorRecord](
    effect: CompositorEffect[R], measure: Measure[R], /, *, spot: bool = False, icon: "rna_enums.IconItems | None" = None, condition: Condition | None = None, native: bool = False
) -> CompositorEffect[R]:
    """Returns the effect with a command that sets it from the picture entering it, or only from the spot a person clicks on in the shown render.

    The command is available while no render runs and the condition holds. A `native` measure gets the picture as it is encoded, any other in the working space.
    """

    def measured[F: EffectForm](call: Call[F], region: Rectangle | None = None) -> Outcome[OperatorResult]:
        changed = EffectForm.placed(call, effect).bind(lambda held: entering_picture(held, region=region, native=native).bind(partial(measure, held)))
        return changed.map(lambda wrote: Finished() if wrote else Cancelled(reason=f"{call.properties.name} has these values"))

    @wraps(measure)
    def whole(call: Call[EffectForm]) -> Outcome[OperatorResult]:
        return measured(call)

    @wraps(measure)
    def picked(call: Call[PickedSpot], box: Rect) -> Outcome[OperatorResult]:
        return measured(call, Rectangle(left=box.x, bottom=box.y, right=box.right, top=box.top))

    idle = ~JobRunning(kind="RENDER")
    command = rectangle_picker("EYEDROPPER", PickedSpot, picked) if spot else Operator(form=EffectForm, run=whole)
    ready = msgspec.structs.replace(command, icon="EYEDROPPER" if spot and icon is None else icon, condition=idle if condition is None else idle & condition)
    return msgspec.structs.replace(effect, registers=(*effect.registers, ready))


def cleared_viewer(addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Outcome[bool]:
    """Removes owned Viewer, answering whether it existed."""

    def cleared(keys: KeyedTree) -> Outcome[bool]:
        return option.of_optional(keys.nodes.get(VIEWER)).map(lambda viewer: remove_item(keys.tree, viewer).map(lambda _: True)).default_value(Ok(False))

    return KeyedTree.used_by(entry, addon.manifest.id).bind(cleared)


def connected_viewer(addon: Addon, entry: bpy.types.SceneCompositorEffect, keyed_nodes: KeyedTree, source: bpy.types.NodeSocket) -> Outcome[None]:
    """Connects and activates the prepared native source, retaining the old Viewer until linking succeeds."""
    tree = keyed_nodes.tree
    viewer = keyed_nodes.nodes.get(VIEWER)
    stale = tuple(link for link in tree.links if link.to_node == viewer) if viewer is not None else ()
    with ExitStack() as rollback:
        placed = (
            Ok(viewer)
            if viewer is not None
            else remove_on_exit(rollback, tree.nodes.remove, new_node(tree, bpy.types.CompositorNodeViewer)).bind(
                lambda node: OwnershipTag(key=VIEWER).write(addon.manifest.id, node).map(lambda _: node)
            )
        )
        return commit(
            placed.bind(
                lambda node: (
                    socket_at(node.inputs, "Image")
                    .bind(lambda target: remove_on_exit(rollback, tree.links.remove, new_link(tree, source, target, verify_limits=False)))
                    .bind(lambda link: accumulated(remove_item(tree, old) for old in stale if old != link))
                    .map(lambda _: node)
                )
            ),
            rollback,
        ).bind(lambda node: write(entry, {"is_active": True}).bind(lambda _: write(tree.nodes, {"active": node})).map(lambda _: None))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Measure", "measuring"]
