"""The output of a material: its surface, volume and displacement, and the subdivision that gives relief a mesh to stand on."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Ok
import numpy
from numpy.typing import NDArray
from scipy.ndimage import map_coordinates

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import write
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.inputs import ports
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import OUTPUTS
from rasm.nodes.trees.editing import emptied
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import completed, Outcome, present
from rasm.records.transactions import commit, unwrap
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import beside, COVERAGE, MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, "displacement_method", bpy.types.EnumProperty)

# --- [OPERATIONS] -----------------------------------------------------------------------


def install_surface(
    material: bpy.types.Material | str,
    terms: Mapping[str, Input],
    namespace: str,
    /,
    *,
    targets: Mapping[Literal["EEVEE", "CYCLES"], Mapping[str, Input]] = MappingProxyType({}),
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None,
    aovs: Iterable[Expr] = (),
    scope: ExitStack | None = None,
) -> Outcome[bpy.types.Material]:
    """Gives a material the surface that some terms describe, as the outputs of `SurfaceFields` and `Textured` do.

    Args:
        material: Material to shade, or the name of a new one.
        terms: What goes to its output, by the names `surface`, `volume`, `displacement` and `thickness`. Any other is left alone.
        namespace: Owner of the nodes.
        targets: Terms that take the place of these in one render engine.
        method: How the displacement shows, by what moves the mesh where left out.
        aovs: Shader passes to write beside the surface.
        scope: Scope that takes the change back when it closes.

    Returns:
        The material.
    """
    if isinstance(material, str):
        made = bpy_call(material, bpy.data.materials.new, material).bind(emptied)
        return build_id(made, lambda held: install_surface(held, terms, namespace, targets=targets, method=method, aovs=aovs), scope)
    eevee = {"surface": terms["eevee_surface"]} if "eevee_surface" in terms else {}
    placed = {"ALL": terms} | ({"EEVEE": {**terms, **eevee}} if eevee else {})
    placed |= {target: {**placed.get(target, terms), **own} for target, own in targets.items()}
    outputs = tuple(
        Expr(
            kind=bpy.types.ShaderNodeOutputMaterial,
            inputs=tuple(ports((name.title(), held.get(name)) for name in ("surface", "volume", "displacement", "thickness")).items()),
            members={"target": target, "is_active_output": True},
            key=OUTPUTS if target == "ALL" else f"{OUTPUTS}_{target.lower()}",
        )
        for target, held in placed.items()
    )
    heights = tuple(term for held in placed.values() if (term := held.get("displacement")) is not None)
    object_maps = heights and all(isinstance(term, Expr) and term.kind is bpy.types.ShaderNodeDisplacement and term.members.get("space") == "OBJECT" for term in heights)
    mode = method or ("BOTH" if object_maps else "DISPLACEMENT" if heights else DISPLACEMENT_METHOD.prop.default)
    with ExitStack() as rollback:
        return commit(
            reconcile_tree((*outputs, *aovs), material, namespace, scope=rollback)
            .bind(lambda _: DISPLACEMENT_METHOD.write(material, mode))
            .map(lambda prior: prior.map(lambda value: rollback.callback(DISPLACEMENT_METHOD.write, material, value)))
            .map(lambda _: material),
            rollback,
            scope,
        )


def sheet_mesh(
    maps: MaterialMaps,
    points: NDArray[numpy.float64],
    normals: Plane,
    quads: NDArray[numpy.int32],
    chart: Plane,
    namespace: str,
    /,
    *,
    meters_per_unit: float = 1.0,
    scope: ExitStack | None = None,
) -> Outcome[bpy.types.Mesh | None]:
    """Lifts both faces of a free sheet along the normals of a grid and closes its edges, including those around openings.

    The grid runs across and down. Each quad starts at the upper left and runs down first. Its chart gives UV at
    every point. A height is measured from that point on the undisplaced body. Where no cell carries a sheet
    there is no second mesh.
    """
    cover = maps.sampled("sheet_coverage")
    if cover is None or cover.max() < 0.5:
        return Ok(None)
    face = MaterialMaps(
        maps.listing,
        {**{name: plane for name, plane in maps.values.items() if name.startswith(("sheet_", "reverse_"))}, COVERAGE: cover},
        maps.extent,
        uv_map=maps.uv_map,
    ).extended(2.0**0.5, periodic=maps.repeats if maps.uv_map is None else (False, False))
    uv = chart.reshape(-1, 2)
    mode: Literal["grid-wrap", "nearest"] = "grid-wrap" if maps.uv_map is None else "nearest"

    def read(name: str, /) -> Plane:
        plane = face[name][..., 0]
        height, width = plane.shape
        at = numpy.stack(((1.0 - uv[:, 1]) * height - 0.5, uv[:, 0] * width - 0.5))
        return map_coordinates(plane, at, order=1, mode=mode)

    rows, columns = points.shape[:2]
    held = read(COVERAGE)[quads].mean(axis=1) >= 0.5
    front = quads[held]
    if not len(front):
        return Ok(None)
    padded = numpy.pad(held.reshape(rows - 1, columns - 1), 1)
    beside_cells = (padded[1:-1, :-2], padded[2:, 1:-1], padded[1:-1, 2:], padded[:-2, 1:-1])
    boundary = numpy.vstack([front[~neighbor.ravel()[held]][:, [(side + 1) % 4, side]] for side, neighbor in enumerate(beside_cells)])
    active = numpy.zeros(len(uv), numpy.bool)
    active[front] = True
    index = numpy.cumsum(active, dtype=numpy.int32) - 1
    count = int(index[-1]) + 1
    sides = numpy.column_stack((index[boundary], index[boundary[:, ::-1]] + count))
    faces = numpy.vstack((index[front], index[front[:, ::-1]] + count, sides))
    support, outward = points.reshape(-1, 3)[active], normals.reshape(-1, 3)[active] / meters_per_unit
    vertices = numpy.vstack([support + outward * read(name)[active, None] for name in ("sheet_height", "reverse_height")])

    def fill(mesh: bpy.types.Mesh, /) -> Outcome[bpy.types.Mesh]:
        def shade(prefix: str, /) -> Outcome[bpy.types.Material]:
            color = face[f"{prefix}_color"]
            values = {
                "base_color": beside(color, numpy.ones((1, 1, 1), numpy.float32)),
                "conductor": beside(color, face[f"{prefix}_metalness"]),
                "specular_roughness": face[f"{prefix}_roughness"],
                "specular_ior": face["sheet_ior"],
            }
            surface = MaterialMaps(maps.listing, values, maps.extent, uv_map=maps.uv_map)
            name = f"{namespace} {prefix}"
            fields = SurfaceFields.from_maps(surface, name=name, uv_map=namespace)
            return install_surface(name, fields.outputs(meters_per_unit), namespace, scope=rollback)

        def applied(materials: tuple[bpy.types.Material, ...], /) -> bpy.types.Mesh:
            for material in materials:
                mesh.materials.append(material)
            mesh.polygons.foreach_set("material_index", (numpy.arange(len(faces)) >= len(front)).astype(numpy.int32))
            layer = unwrap(present(mesh, namespace, mesh.uv_layers.new(name=namespace)))
            layer.uv.foreach_set("vector", uv[active][faces % count].ravel())
            mesh.update()
            return mesh

        return write_mesh(mesh, vertices, faces).bind(lambda _: completed(map(shade, ("sheet", "reverse")))).bind(lambda pair: bpy_call(mesh, applied, pair))

    with ExitStack() as rollback:
        made = bpy_call(namespace, bpy.data.meshes.new, namespace)
        return commit(build_id(made, fill, rollback), rollback, scope)


# --- [SUBDIVISION]


def subdivided(receiver: bpy.types.Object, material: bpy.types.Material, spacing_m: float | None, namespace: str, /, *, meters_per_unit: float = 1.0, scope: ExitStack | None = None) -> Outcome[None]:
    """Divides an object until its edges are at most `spacing_m` meters long while a material on it asks for that, `None` ending the request.

    An object takes the finest spacing its slots ask for and keeps one modifier through renames, behind
    every other, as Cycles divides by the last one alone. Render engines divide it as they load the object,
    so the evaluated mesh stays as it was.

    Returns:
        Nothing, or the fault of a receiver that refuses the modifier.
    """
    with ExitStack() as rollback:
        return commit(bpy_call(receiver, _spaced, rollback, receiver, material, spacing_m, meters_per_unit, property_identifier(namespace, "surface_displacement")), rollback, scope)


def _spaced(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, spacing_m: float | None, meters_per_unit: float, key: str, /) -> None:
    _marked(scope, material, key, spacing_m)
    spacing = min((float(length) for slot in receiver.material_slots if slot.material is not None and (length := slot.material.get(key)) is not None), default=None)
    uid = receiver.get(key)
    held = next((item for item in receiver.modifiers if item.persistent_uid == uid and isinstance(item, bpy.types.SubsurfModifier)), None)
    if spacing is None:
        if held is not None:
            receiver.modifiers.remove(held)
        _marked(scope, receiver, key, None)
        return
    modifier = held or receiver.modifiers.new(material.name, "SUBSURF")
    if not isinstance(modifier, bpy.types.SubsurfModifier):
        raise TypeError(modifier)
    if held is None:
        scope.callback(receiver.modifiers.remove, modifier)
    unwrap(
        write(
            modifier,
            {
                "subdivision_type": "SIMPLE",
                "uv_smooth": "NONE",
                "levels": 0,
                "use_pin_to_last": True,
                "use_adaptive_subdivision": True,
                "adaptive_space": "OBJECT",
                "adaptive_object_edge_length": spacing / meters_per_unit / float(numpy.linalg.norm(numpy.asarray(receiver.matrix_world.to_3x3(), dtype=numpy.float64), ord=2)),
            },
            scope=scope,
        )
    )
    _marked(scope, receiver, key, modifier.persistent_uid)


def _marked(scope: ExitStack, owner: bpy.types.Object | bpy.types.Material, key: str, value: float | None, /) -> None:
    """Writes or clears a custom property and restores the one it replaced with the scope."""
    prior = owner.get(key)
    if value is None:
        owner.pop(key, None)
    else:
        owner[key] = value
    if prior is None:
        scope.callback(owner.pop, key, None)
    else:
        scope.callback(owner.__setitem__, key, prior)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["install_surface", "sheet_mesh"]
