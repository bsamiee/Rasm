"""Navigate and edit the current tree in a native node editor."""

from collections.abc import Callable
from functools import partial
from typing import Self

import bpy
from expression import Error, identity, NOTHING, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.structs import struct_at
from rasm.editors.screens.areas import AreaRef, Located, retyped
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class NodeEditing(msgspec.Struct, frozen=True, kw_only=True):
    """The live node canvas and its current tree, cursor, and selected active node."""

    target: AreaRef
    space_address: int
    region_address: int
    depth: int
    cursor: tuple[float, float]
    tree: bpy.types.NodeTree
    active: Option[bpy.types.Node]

    @classmethod
    def of(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Captures the invoking node editor and its main region from any of its regions."""
        return Located.current(context).bind(Located.within).bind(cls._capture)

    @classmethod
    def open(cls, at: Located, tree: bpy.types.NodeTree, /) -> Outcome[Self]:
        """Opens a pinned tree root in the supplied area using its native editor type."""

        def shown(canvas: Located) -> Outcome[Self]:
            match canvas.area.spaces.active:
                case bpy.types.SpaceNodeEditor() as space:
                    with canvas.override:
                        space.pin = True
                        match space.node_tree:
                            case root if root == tree and len(space.path):
                                seq.iter(lambda _: space.path.pop())(range(len(space.path) - 1))
                            case _:
                                space.path.start(tree)
                    return cls._capture(canvas)
                case _:
                    return Error(Fault.of(Reason.ABSENT, canvas.area, member=bpy.types.SpaceNodeEditor))

        area = msgspec.structs.replace(at, region=NOTHING)
        return bpy_call(tree, lambda: retyped(tree.bl_idname, area).bind(lambda _: area.within()).bind(shown)).bind(identity)

    def navigate(self, *groups: bpy.types.Node, depth: int | None = None) -> Outcome[Self]:
        """Keeps the native path through `depth` crumbs, then enters the specified group instances in order."""

        def moved(at: Located, space: bpy.types.SpaceNodeEditor) -> Outcome[Self]:
            path = space.path
            retained = len(path) if depth is None else depth
            match retained:
                case index if 1 <= index <= len(path):
                    root = path[index - 1].node_tree
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, self.tree, retained, member=bpy.types.NodeTreePath))
            children = tuple(struct_at(group, ("node_tree",), bpy.types.NodeTree) for group in groups)

            def followed(children: tuple[bpy.types.NodeTree, ...]) -> Outcome[Self]:
                seq.iter(lambda _: path.pop())(range(len(path) - retained))
                seq.iter(lambda pair: path.append(pair[1], node=pair[0]))(zip(groups, children, strict=True))
                return self._capture(at)

            return accumulated(
                parent.filter(lambda tree: group.id_data == tree).bind(lambda _: child).to_result_with(partial(Fault.of, Reason.UNMET, group, member=bpy.types.NodeTreePath))
                for group, parent, child in zip(groups, (option.of_optional(root), *children), children)
            ).bind(followed)

        return self._in_editor(moved)

    def frame(self, *, selected: bool = False) -> Outcome[None]:
        """Frames all or selected nodes after the native canvas has drawn them."""
        operator = bpy.ops.node.view_selected if selected else bpy.ops.node.view_all
        return self._in_editor(lambda at, _: at.run(operator, accept=frozenset({"FINISHED"})))

    def edit[T](self, apply: Callable[[Self], Outcome[T]], /) -> Outcome[T]:
        """Applies a graph edit under the live canvas context with its current cursor and selection."""
        return self._in_editor(lambda at, _: self._capture(at).bind(apply))

    def move_cursor(self, x: int, y: int, /) -> Outcome[Self]:
        """Places the node cursor from main-region pixels under the live editor context."""
        return self._in_editor(lambda at, space: bpy_call(space, space.cursor_location_from_region, x, y).bind(lambda _: self._capture(at)))

    @classmethod
    def _capture(cls, at: Located) -> Outcome[Self]:
        match at.area.spaces.active, at.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree, cursor_location=cursor) as space, Some(region):
                return at.ref.map(
                    lambda target: cls(
                        target=target,
                        space_address=space.as_pointer(),
                        region_address=region.as_pointer(),
                        depth=len(space.path),
                        cursor=(cursor.x, cursor.y),
                        tree=tree,
                        active=option.of_optional(tree.nodes.active).filter(lambda node: node.select),
                    )
                ).to_result_with(partial(Fault.of, Reason.ABSENT, at.area, member=AreaRef))
            case bpy.types.SpaceNodeEditor() as space, _:
                return Error(Fault.of(Reason.ABSENT, space, member=bpy.types.NodeTree))
            case _:
                return Error(Fault.of(Reason.ABSENT, at.area, member=bpy.types.SpaceNodeEditor))

    def _in_editor[T](self, apply: Callable[[Located, bpy.types.SpaceNodeEditor], Outcome[T]], /) -> Outcome[T]:
        def invoked(at: Located) -> Outcome[T]:
            match at.area.spaces.active:
                case bpy.types.SpaceNodeEditor(edit_tree=tree) as space if space.as_pointer() == self.space_address and tree == self.tree:
                    with at.override:
                        return apply(at, space)
                case _:
                    return Error(Fault.of(Reason.ABSENT, at.area, member=bpy.types.SpaceNodeEditor))

        return Located.resolve(self.target, region_address=self.region_address).to_result_with(partial(Fault.of, Reason.ABSENT, self.target, member=bpy.types.Region)).bind(invoked)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodeEditing"]
