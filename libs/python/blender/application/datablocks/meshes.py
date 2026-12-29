"""Meshes written from arrays in Object Mode, and named selections of the ones in Edit Mode."""

from collections.abc import Callable, Iterable, Sequence
from contextlib import ExitStack
from itertools import chain
from typing import Literal

import bmesh
from bmesh.types import BMEdge, BMEdgeSeq, BMesh, BMFace, BMFaceSeq, BMLayerItem, BMVert, BMVertSeq
import bpy
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.descriptors import Descriptor, member_values
from rasm.datablocks.rna.values import storable
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class MeshSelection(msgspec.Struct, frozen=True, kw_only=True):
    """A selection of points, edges or faces kept under a name, as a Boolean attribute of each mesh in Edit Mode."""

    name: str
    domain: Literal["POINT", "EDGE", "FACE"]

    def capture(self, context: bpy.types.Context, /) -> Outcome[dict[bpy.types.Mesh, int]]:
        """Stores which visible elements are selected, and returns how many by mesh. A fault leaves every mesh as it was."""
        with ExitStack() as rollback:

            def stored(mesh: bpy.types.Mesh, elements: BMVertSeq | BMEdgeSeq | BMFaceSeq) -> tuple[bpy.types.Mesh, int]:
                layers = elements.layers.bool
                layer: BMLayerItem[bool] | None = layers.get(self.name)
                if layer is None:
                    layer = layers.new(self.name)
                    rollback.callback(layers.remove, layer)
                held = tuple((element, element[layer]) for element in elements[:] if not element.hide)
                rollback.callback(marked, mesh, layer, held)
                marked(mesh, layer, tuple((element, element.select) for element, _ in held))
                return mesh, sum(element.select for element, _ in held)

            def marked(mesh: bpy.types.Mesh, layer: "BMLayerItem[bool]", values: tuple[tuple[BMVert | BMEdge | BMFace, bool], ...]) -> None:
                for element, value in values:
                    element[layer] = value
                bmesh.update_edit_mesh(mesh, loop_triangles=False, destructive=False)

            return commit(self._edited(context).bind(lambda edits: accumulated(bpy_call(mesh, stored, mesh, elements) for mesh, _, elements in edits)).map(dict[bpy.types.Mesh, int]), rollback)

    def recall(self, context: bpy.types.Context, /, *, combine: Callable[[bool, bool], bool] = lambda _, stored: stored) -> Outcome[dict[bpy.types.Mesh, int]]:
        """Selects what `combine` makes of whether an element is selected and was stored, the stored selection by default, and returns how many by mesh. A mesh that stored none stays as it is."""
        settings = context.tool_settings

        def selected(mesh: bpy.types.Mesh, edited: BMesh, elements: BMVertSeq | BMEdgeSeq | BMFaceSeq, layer: "BMLayerItem[bool]") -> int:
            wanted = tuple((element, combine(element.select, element[layer])) for element in elements[:] if not element.hide)
            if any(element.select != value for element, value in wanted):
                active = edited.faces.active
                led = active is not None and active.select
                for value in (False, True):
                    for element, chosen in wanted:
                        if chosen == value:
                            element.select_set(value)
                edited.select_flush_mode()
                if led and (face := edited.faces.active) is not None and not face.select:
                    edited.faces.active = None
                if settings is not None and settings.use_uv_select_sync:
                    edited.uv_select_sync_valid = False
                bmesh.update_edit_mesh(mesh, loop_triangles=False, destructive=False)
            return sum(element.select for element, _ in wanted)

        return self._edited(context).map(
            lambda edits: {mesh: selected(mesh, edited, elements, layer) for mesh, edited, elements in edits if (layer := elements.layers.bool.get(self.name)) is not None}
        )

    def _edited(self, context: bpy.types.Context, /) -> Outcome[tuple[tuple[bpy.types.Mesh, BMesh, BMVertSeq | BMEdgeSeq | BMFaceSeq], ...]]:
        """Lists each mesh in Edit Mode once with the elements of the domain, a fault where the name is an attribute of another kind."""

        def edited(mesh: bpy.types.Mesh) -> Outcome[tuple[bpy.types.Mesh, BMesh, BMVertSeq | BMEdgeSeq | BMFaceSeq]]:
            held = mesh.attributes.get(self.name)
            if held is not None and (held.data_type != "BOOLEAN" or held.domain != self.domain or held.is_internal):
                return Error(Fault.of(Reason.OUTSIDE, self.name, (mesh.name, held.data_type, held.domain), member=f"a Boolean attribute of the {self.domain} domain"))
            grid = bmesh.from_edit_mesh(mesh)
            return Ok((mesh, grid, grid.verts if self.domain == "POINT" else grid.edges if self.domain == "EDGE" else grid.faces))

        return accumulated(edited(mesh) for item in context.objects_in_mode_unique_data if item.mode == "EDIT" and isinstance(mesh := item.data, bpy.types.Mesh))


# --- [OPERATIONS] -----------------------------------------------------------------------


def write_mesh(
    mesh: bpy.types.Mesh,
    vertices: Sequence[Sequence[float]] | NDArray[numpy.float32 | numpy.float64],
    faces: Iterable[Sequence[int]] | NDArray[numpy.int32 | numpy.int64],
    /,
    *,
    edges: Iterable[Sequence[int]] | NDArray[numpy.int32 | numpy.int64] = (),
) -> Outcome[bool]:
    """Gives a mesh these vertices, faces and loose edges, keeping its attributes and shading when only coordinates differ.

    New faces are shaded flat. A mesh in Edit Mode, a coordinate Blender cannot store, a face of fewer than three corners and an index past the vertices are faults before the first write,
    as Blender empties the first and crashes on the last.

    Returns:
        Whether the mesh changed.
    """
    corners, sizes = _face_corners(faces)
    loose = numpy.asarray(edges if isinstance(edges, numpy.ndarray) else tuple(edges), dtype=numpy.int64).reshape(-1, 2)
    count = len(vertices)

    def same(collection: str, member: str, wanted: NDArray[numpy.int32 | numpy.int64], /) -> bool:
        return len(getattr(mesh, collection)) == len(wanted) and numpy.array_equal(member_values(mesh, collection, member, numpy.int32), wanted)

    def same_edges() -> bool:
        is_loose = member_values(mesh, "edges", "is_loose", numpy.bool_)
        if not len(loose):
            return not is_loose.any()
        held, wanted = (numpy.sort(pairs, axis=1).astype(numpy.int64, copy=False) @ (count, 1) for pairs in (member_values(mesh, "edges", "vertices", numpy.int32), loose))
        return bool(numpy.isin(held[is_loose], wanted).all() and numpy.isin(wanted, held).all())

    def written(coordinates: NDArray[numpy.float32]) -> bool:
        starts = numpy.cumulative_sum(sizes, dtype=numpy.int32, include_initial=True)[:-1]
        if len(mesh.vertices) == count and same("polygons", "loop_start", starts) and same("loops", "vertex_index", corners) and same_edges():
            if changed := not numpy.array_equal(member_values(mesh, "vertices", "co", numpy.float32), coordinates):
                mesh.vertices.foreach_set("co", coordinates.reshape(-1))
                mesh.update()
            return changed

        mesh.clear_geometry()
        for held, size in ((mesh.vertices, count), (mesh.edges, len(loose)), (mesh.loops, len(corners)), (mesh.polygons, len(sizes))):
            held.add(size)
        mesh.vertices.foreach_set("co", coordinates.reshape(-1))
        mesh.edges.foreach_set("vertices", numpy.ascontiguousarray(loose.reshape(-1), dtype=numpy.uint32))
        mesh.polygons.foreach_set("loop_start", starts.view(numpy.uint32))
        mesh.loops.foreach_set("vertex_index", numpy.ascontiguousarray(corners, dtype=numpy.uint32))
        mesh.shade_flat()
        mesh.update(calc_edges=bool(len(sizes)), calc_edges_loose=bool(len(loose)))
        return True

    indices = tuple(part for part in (corners, loose) if part.size)
    low = min((int(part.min()) for part in indices), default=0)
    high = max((int(part.max()) for part in indices), default=-1)
    return (
        combined(
            storable(Descriptor.of(bpy.types.MeshVertex, "co", bpy.types.FloatProperty).prop, numpy.asarray(vertices, dtype=numpy.float64).reshape(-1, 3)),
            Error(Fault.of(Reason.UNMET, mesh, member="Object Mode")) if mesh.is_editmode else Ok(None),
            Ok(None) if (sizes >= 3).all() else Error(Fault.of(Reason.OUTSIDE, mesh, int(sizes.min()), member="faces of three or more corners")),
            Ok(None) if low >= 0 and high < count else Error(Fault.of(Reason.OUTSIDE, mesh, (low, high), member=f"vertex indices below {count}")),
        )
        .map(lambda coordinates, *_: coordinates)
        .bind(lambda coordinates: bpy_call(mesh, written, coordinates))
    )


def _face_corners(faces: Iterable[Sequence[int]] | NDArray[numpy.int32 | numpy.int64], /) -> tuple[NDArray[numpy.int64], NDArray[numpy.int32]]:
    """Returns the vertex of every corner, face after face, and the corner count of each face."""
    if isinstance(faces, numpy.ndarray) and faces.ndim == 2:
        return numpy.asarray(faces, dtype=numpy.int64).ravel(), numpy.full(len(faces), faces.shape[1], dtype=numpy.int32)
    held = tuple(faces)
    sizes = numpy.fromiter(map(len, held), dtype=numpy.int32, count=len(held))
    return numpy.fromiter(chain.from_iterable(held), dtype=numpy.int64, count=int(sizes.sum())), sizes


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MeshSelection", "write_mesh"]
