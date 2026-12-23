"""Named Boolean selection on the live meshes in Edit Mode."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from typing import Literal

import bmesh
from bmesh.types import BMEdge, BMEdgeSeq, BMesh, BMFace, BMFaceSeq, BMLayerItem, BMVert, BMVertSeq
import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.errors import attempt
from rasm.datablocks.ids.blocks import retained
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type _Element = BMVert | BMEdge | BMFace


class MeshSelection(msgspec.Struct, frozen=True, kw_only=True):
    """A named Boolean attribute on a mesh point, edge, or face domain."""

    name: str
    domain: Literal["POINT", "EDGE", "FACE"]

    def capture(self, context: bpy.types.Context, /) -> Outcome[dict[bpy.types.Mesh, int]]:
        """Stores visible selection in each edited mesh and returns counts by mesh."""
        with ExitStack() as rollback:

            def captured(edit: _MeshEdit) -> Outcome[tuple[bpy.types.Mesh, int]]:
                return self._stored(edit, rollback).bind(lambda layer: attempt(edit.mesh, edit.capture, layer, rollback))

            result = self._edits(context).bind(lambda edits: accumulated(map(captured, edits))).map(dict[bpy.types.Mesh, int])
            return retained(result, rollback)

    def recall(self, context: bpy.types.Context, /, *, combine: Callable[[bool, bool], bool] | None = None) -> Outcome[dict[bpy.types.Mesh, int]]:
        """Combine saved and current selection flags, replacing by default and leaving absent attributes untouched."""
        settings = context.tool_settings
        sync_uv = settings is not None and settings.use_uv_select_sync
        merge = combine if combine is not None else lambda _, stored: stored

        def selected(edits: tuple[_MeshEdit, ...]) -> dict[bpy.types.Mesh, int]:
            plans = tuple((edit, *edit.recalled(layer, merge)) for edit in edits if (layer := edit.layer) is not None)
            return {edit.mesh: edit.selected(removed, added, sync_uv=sync_uv) for edit, removed, added in plans}

        return self._edits(context).map(selected)

    def _edits(self, context: bpy.types.Context, /) -> Outcome[tuple["_MeshEdit", ...]]:
        return accumulated(self._edit(mesh) for item in context.objects_in_mode_unique_data if item.mode == "EDIT" and isinstance(mesh := item.data, bpy.types.Mesh))

    def _edit(self, mesh: bpy.types.Mesh, /) -> Outcome["_MeshEdit"]:
        attributes = mesh.attributes
        attribute = attributes[index] if (index := attributes.find(self.name)) >= 0 else None
        if attribute is not None and (attribute.data_type != "BOOLEAN" or attribute.domain != self.domain or attribute.is_internal):
            return Error(Fault.of(Reason.OUTSIDE, self.name, (mesh.name, attribute.data_type, attribute.domain), member=f"a named Boolean attribute on the {self.domain} domain"))

        edited = bmesh.from_edit_mesh(mesh)
        elements: BMVertSeq | BMEdgeSeq | BMFaceSeq
        match self.domain:
            case "POINT":
                elements = edited.verts
            case "EDGE":
                elements = edited.edges
            case "FACE":
                elements = edited.faces
        return Ok(_MeshEdit(mesh, edited, elements, elements.layers.bool.get(self.name)))

    def _stored(self, edit: "_MeshEdit", rollback: ExitStack, /) -> Outcome["BMLayerItem[bool]"]:
        def created() -> "BMLayerItem[bool]":
            attributes = edit.mesh.attributes
            active = attributes.active
            active_name = active.name if active is not None else None
            item = attributes.new(self.name, "BOOLEAN", self.domain)
            rollback.callback(_activate, attributes, active_name)
            rollback.callback(attributes.remove, item)
            _activate(attributes, active_name)
            if item.name != self.name or item.is_internal:
                raise ValueError(item.name)
            layer: BMLayerItem[bool] = edit.elements.layers.bool[item.name]
            return layer

        return Ok(edit.layer) if edit.layer is not None else attempt(self.name, created)


class _MeshEdit(msgspec.Struct, frozen=True):
    mesh: bpy.types.Mesh
    edited: BMesh
    elements: BMVertSeq | BMEdgeSeq | BMFaceSeq
    layer: "BMLayerItem[bool] | None"

    def capture(self, layer: "BMLayerItem[bool]", rollback: ExitStack, /) -> tuple[bpy.types.Mesh, int]:
        visible = tuple((element, element.select) for element in self.visible())
        changed = tuple((element, selected) for element, selected in visible if element[layer] != selected)
        if changed:
            rollback.callback(self._write, layer, changed, invert=True)
            self._write(layer, changed)
        return self.mesh, sum(selected for _, selected in visible)

    def _write(self, layer: "BMLayerItem[bool]", changed: tuple[tuple[_Element, bool], ...], /, *, invert: bool = False) -> None:
        for element, selected in changed:
            element[layer] = selected != invert
        self.updated()

    def recalled(self, layer: "BMLayerItem[bool]", combine: Callable[[bool, bool], bool], /) -> tuple[tuple[_Element, ...], tuple[_Element, ...]]:
        wanted = tuple((element, current, combine(current, element[layer])) for element in self.visible() for current in (element.select,))
        removed = tuple(element for element, current, selected in wanted if current and not selected)
        added = tuple(element for element, current, selected in wanted if selected and (removed or not current))
        return removed, added

    def selected(self, removed: tuple[_Element, ...], added: tuple[_Element, ...], /, *, sync_uv: bool) -> int:
        if removed or added:
            active = self.edited.faces.active
            active_was_selected = active is not None and active.select
            for elements, selected in ((removed, False), (added, True)):
                for element in elements:
                    element.select_set(selected)
            self.edited.select_flush_mode()
            if active_was_selected and (face := self.edited.faces.active) is not None and not face.select:
                self.edited.faces.active = None
            if sync_uv:
                self.edited.uv_select_sync_valid = False
            self.updated()
        return sum(element.select for element in self.visible())

    def visible(self) -> Iterator[_Element]:
        return (element for element in self.elements[:] if not element.hide)

    def updated(self) -> None:
        bmesh.update_edit_mesh(self.mesh, loop_triangles=False, destructive=False)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _activate(attributes: bpy.types.AttributeGroupMesh, name: str | None, /) -> None:
    active = attributes.active
    if (active.name if active is not None else None) != name:
        attributes.active = attributes[name] if name is not None else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MeshSelection"]
