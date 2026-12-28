"""Open, navigate and edit the tree a node editor shows."""

from collections.abc import Callable
from typing import Self

import bpy
from expression import Error, identity, NOTHING, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import Fault, Outcome, present, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class NodeEditor(msgspec.Struct, frozen=True, kw_only=True):
    """A node editor with the tree, cursor and selected active node it held when read."""

    target: AreaRef
    cursor: tuple[float, float]
    tree: bpy.types.NodeTree
    active: Option[bpy.types.Node]

    @classmethod
    def of(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Reads the context's node editor from any of its regions."""
        return EditorArea.current(context).bind(EditorArea.within).bind(cls._read)

    @classmethod
    def open(cls, at: EditorArea, tree: bpy.types.NodeTree, /) -> Outcome[Self]:
        """Shows a tree pinned in an area, switching the area to the tree's editor."""

        def shown(canvas: EditorArea) -> Outcome[Self]:
            match canvas.area.spaces.active:
                case bpy.types.SpaceNodeEditor() as space:
                    with canvas.override:
                        space.pin = True
                        match space.node_tree:
                            case root if root == tree and len(space.path):
                                seq.iter(lambda _: space.path.pop())(range(len(space.path) - 1))
                            case _:
                                space.path.start(tree)
                    return cls._read(canvas)
                case _:
                    return Error(Fault.of(Reason.ABSENT, canvas.area, member=bpy.types.SpaceNodeEditor))

        area = msgspec.structs.replace(at, region=NOTHING)
        return bpy_call(tree, lambda: area.retyped(tree.bl_idname).bind(lambda _: area.within()).bind(shown)).bind(identity)

    def frame(self, *, selected: bool = False) -> Outcome[None]:
        """Fits every node, or the selected ones, in the editor once it has drawn them."""
        operator = bpy.ops.node.view_selected if selected else bpy.ops.node.view_all
        return self._in_editor(lambda at, _: at.run(operator, accept=frozenset({"FINISHED"})))

    def edit[T](self, apply: Callable[[Self], Outcome[T]], /) -> Outcome[T]:
        """Applies an edit in the editor's context, given its current cursor and selection."""
        return self._in_editor(lambda at, _: self._read(at).bind(apply))

    @classmethod
    def _read(cls, at: EditorArea) -> Outcome[Self]:
        match at.area.spaces.active, at.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree, cursor_location=cursor), Some():
                active = option.of_optional(tree.nodes.active).filter(lambda node: node.select)
                return present(at.area, AreaRef, at.region_ref).map(lambda target: cls(target=target, cursor=(cursor.x, cursor.y), tree=tree, active=active))
            case bpy.types.SpaceNodeEditor() as space, _:
                return Error(Fault.of(Reason.ABSENT, space, member=bpy.types.NodeTree))
            case _:
                return Error(Fault.of(Reason.ABSENT, at.area, member=bpy.types.SpaceNodeEditor))

    def _in_editor[T](self, apply: Callable[[EditorArea, bpy.types.SpaceNodeEditor], Outcome[T]], /) -> Outcome[T]:
        def invoked(at: EditorArea) -> Outcome[T]:
            match at.area.spaces.active:
                case bpy.types.SpaceNodeEditor(edit_tree=tree) as space if tree == self.tree:
                    with at.override:
                        return apply(at, space)
                case _:
                    return Error(Fault.of(Reason.ABSENT, at.area, member=bpy.types.SpaceNodeEditor))

        return present(self.target, bpy.types.Region, self.target.resolve()).bind(invoked)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodeEditor"]
