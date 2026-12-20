"""Read and author the UV charts and tangent frames of USD meshes bound to a material."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from functools import cache
from importlib import import_module
from itertools import accumulate, count, pairwise
from types import MappingProxyType

import bpy
from msgspec import Struct
import numpy
from numpy.typing import NDArray

from rasm.materials.exchange.bindings import geom, sdf, shade, TYPES, usd
from rasm.materials.exchange.exports.fields import Coordinates, float_values
from rasm.textures.errors import MaterialXError

# --- [CONSTANTS] ----------------------------------------------------------------------------

tf, vt = map(import_module, ("pxr.Tf", "pxr.Vt"))


# --- [MODELS] -------------------------------------------------------------------------------


class MeshCharts(Struct, frozen=True):
    """UV charts of one mesh prim.

    Attributes:
        path: Path of the mesh.
        names: Blender UV map name with its primvar, each remaining primvar under its own name.
        primary: Primvars the active render UV map can be, an empty name where none is identifiable.
    """

    path: object
    names: frozenset[tuple[str, str]]
    primary: frozenset[str]


class UvCharts(Struct, frozen=True):
    """UV charts every mesh of a material shares.

    Attributes:
        names: Primvar by Blender UV map name.
        primary: Primvar of the active render UV map, empty where the meshes disagree.
    """

    names: Mapping[str, str] = MappingProxyType({})
    primary: str = ""


class BoundMeshes(Struct, frozen=True):
    """Meshes bound to one material, whole or through a face subset.

    Attributes:
        stage: Stage holding the meshes.
        material: Path of the material.
        tangents: Authors a UV chart's tangent frame on a mesh prim once, returning its two primvar names.
        paths: Path of each mesh.
        charts: UV charts the meshes share.
    """

    stage: object
    material: object
    tangents: Callable[[object, str], tuple[str, str]]
    paths: tuple[object, ...] = ()
    charts: UvCharts = UvCharts()

    def unit_square(self, chart: str, /) -> Coordinates:
        """Maps the chart's range, widened to hold the unit square, onto the unit square."""
        ranges = tuple(
            (values.min(axis=0), values.max(axis=0))
            for path in self.paths
            for primvar in (geom.PrimvarsAPI(usd.Stage.GetPrimAtPath(self.stage, path)).FindPrimvarWithInheritance(chart),)
            for time in sample_times(primvar)
            if (uv := primvar.ComputeFlattened(time)) is not None and len(uv)
            for values in (numpy.asarray(uv, dtype=numpy.float64),)
        )
        low = numpy.min((numpy.zeros(2), *(minimum for minimum, _ in ranges)), axis=0)
        extent = numpy.max((numpy.ones(2), *(maximum for _, maximum in ranges)), axis=0) - low
        return Coordinates(chart, float_values(numpy.diag(1.0 / extent)), float_values(-low / extent))

    def world_scale(self, /) -> float:
        """Reads the uniform scale every mesh shares between its own space and world space, refusing an animated or sheared one."""
        transforms = geom.XformCache()

        def scale(path: object, /) -> float:
            if any(xform.TransformMightBeTimeVarying() for parent in sdf.Path.GetPrefixes(path) if (xform := geom.Xformable(usd.Stage.GetPrimAtPath(self.stage, parent)))):
                raise MaterialXError(path, "animated displacement frame")
            axes = numpy.asarray(transforms.GetLocalToWorldTransform(usd.Stage.GetPrimAtPath(self.stage, path)), dtype=numpy.float64)[:3, :3]
            metric = axes @ axes.T
            length = numpy.trace(metric) / 3.0
            if length <= 0.0 or not numpy.allclose(metric / length, numpy.eye(3), rtol=0.0, atol=1e-6):
                raise MaterialXError(path, "nonuniform displacement frame")
            return float(numpy.sqrt(length))

        match tuple(map(scale, self.paths)):
            case (first, *others) if numpy.allclose(others, first, rtol=1e-6, atol=0.0):
                return first
            case _:
                raise MaterialXError(self.material, "bindings require different displacement scales")

    def tangent_frame(self, chart: str, /) -> tuple[str, str]:
        """Authors the tangent and bitangent of a chart on each mesh, returning the primvar names the meshes share."""
        match tuple({self.tangents(editable_mesh(self.stage, path), chart) for path in self.paths}):
            case (names,):
                return names
            case _:
                raise MaterialXError(self.material, chart, "no tangent primvars shared by every mesh")

    def author_chart(self, coordinates: Coordinates, /) -> str:
        """Authors an affine map of a chart as a new UV primvar on each mesh, returning its name."""
        targets = tuple(geom.PrimvarsAPI(editable_mesh(self.stage, path)) for path in self.paths)
        if not targets:
            raise MaterialXError(coordinates.chart, "unbound affine texture chart")
        names = (f"preview_{coordinates.chart}_{index}" for index in count())
        name = next(name for name in names if not any(target.HasPrimvar(name) for target in targets))
        matrix = numpy.reshape(coordinates.matrix, (2, 2))
        for target in targets:
            original = target.FindPrimvarWithInheritance(coordinates.chart)
            placed = target.CreatePrimvar(name, original.GetTypeName(), original.GetInterpolation())
            for time in sample_times(original):
                if (uv := original.ComputeFlattened(time)) is not None:
                    placed.Set(vt.Vec2fArray.FromNumpy((numpy.asarray(uv) @ matrix.T + coordinates.offset).astype(numpy.float32)), time)
        return name


# --- [OPERATIONS] ---------------------------------------------------------------------------


# --- [CHARTS]


def sample_times(primvar: object, /) -> tuple[object, ...]:
    """Lists the default time and each authored sample of a primvar."""
    return (usd.TimeCode.Default(), *map(usd.TimeCode, geom.Primvar.GetTimeSamples(primvar)))


def mesh_charts(prim: object, meshes: tuple[bpy.types.Mesh, ...], /, *, renamed_uv: bool) -> MeshCharts:
    """Pairs the UV maps of a mesh prim's Blender meshes with its primvars."""
    names = {var.GetPrimvarName() for var in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance() if var.GetTypeName() in {TYPES.TexCoord2fArray, TYPES.Float2Array}}
    active = {uv.name for mesh in meshes if (uv := mesh.uv_layers.active_render) is not None}
    renamed = renamed_uv and "st" in names

    def primvar(chart: str, /) -> str:
        return "st" if renamed and chart in active else chart if chart in names else tf.MakeValidIdentifier(chart)

    charts = {uv.name: name for mesh in meshes for uv in mesh.uv_layers for name in (primvar(uv.name),) if name in names}
    primary = {"st"} if renamed else {name for chart, name in charts.items() if chart in active} or (names if len(names) == 1 else {""})
    return MeshCharts(usd.Prim.GetPath(prim), frozenset(({name: name for name in names} | charts).items()), frozenset(primary))


def bound_meshes(stage: object, prim_map: Mapping[object, Iterable[bpy.types.ID]], /, *, renamed_uv: bool) -> Callable[[object], BoundMeshes]:
    """Returns a reader of the meshes bound to a material by its path.

    Args:
        stage: Exported stage.
        prim_map: Data-blocks behind each prim path.
        renamed_uv: Whether the exporter writes the active render UV map as `st`.
    """
    bindings: defaultdict[object, list[MeshCharts]] = defaultdict(list)
    for prim in usd.PrimRange.Stage(stage, usd.TraverseInstanceProxies()):
        if prim.IsA(geom.Mesh):
            blocks = (block.data if isinstance(block, bpy.types.Object) else block for block in prim_map.get(prim.GetPath(), ()))
            charts = mesh_charts(prim, tuple(block for block in blocks if isinstance(block, bpy.types.Mesh)), renamed_uv=renamed_uv)
            for bound in (prim, *(subset.GetPrim() for subset in shade.MaterialBindingAPI(prim).GetMaterialBindSubsets())):
                material, _ = shade.MaterialBindingAPI(bound).ComputeBoundMaterial()
                if material:
                    bindings[material.GetPath()].append(charts)

    tangents = cache(author_tangents)

    def grouped(material: object, /) -> BoundMeshes:
        match bindings.get(material, []):
            case []:
                return BoundMeshes(stage, material, tangents)
            case meshes:
                primary = frozenset[str]().union(*(charts.primary for charts in meshes))
                shared = frozenset.intersection(*(charts.names for charts in meshes))
                return BoundMeshes(stage, material, tangents, tuple(dict.fromkeys(charts.path for charts in meshes)), UvCharts(dict(shared), next(iter(primary)) if len(primary) == 1 else ""))

    return grouped


# --- [TANGENTS]


def editable_mesh(stage: object, path: object, /) -> object:
    """Finds the mesh prim the root layer defines behind an instance proxy, or the prim itself outside an instance."""
    prim = usd.Stage.GetPrimAtPath(stage, path)
    if usd.Prim.IsInstanceProxy(prim):
        layer = usd.Stage.GetRootLayer(stage)
        sources = (usd.Stage.GetPrimAtPath(stage, spec.path) for spec in prim.GetPrimStack() if spec.layer == layer)
        prim = next((source for source in sources if source and not source.IsInstanceProxy()), None)
    if not prim:
        raise MaterialXError(path, "USD instance has no editable mesh source")
    return prim


def corner_values(values: object, interpolation: str, corners: object, counts: object, /) -> NDArray[numpy.float32]:
    """Expands the values of an interpolation to one per face corner."""
    array, indices = numpy.asarray(values, dtype=numpy.float32), numpy.asarray(corners)
    match interpolation:
        case "faceVarying":
            return array
        case "vertex" | "varying":
            return numpy.take(array, indices, axis=0)
        case "uniform":
            return numpy.repeat(array, numpy.asarray(counts), axis=0)
        case "constant":
            return numpy.repeat(array, indices.size, axis=0)
        case _:
            raise MaterialXError("unsupported corner interpolation", interpolation)


def author_tangents(prim: object, chart: str, /) -> tuple[str, str]:
    """Write tangent and bitangent face-corner primvars for every sample time of a UV chart."""
    mesh, primvars, path = geom.Mesh(prim), geom.PrimvarsAPI(prim), usd.Prim.GetPath(prim)
    uv = primvars.FindPrimvarWithInheritance(chart)
    if not uv or mesh.GetOrientationAttr().Get() != geom.Tokens.rightHanded:
        raise MaterialXError(path, chart, "unavailable UV tangent basis")
    pairs = ((f"{chart}_tangent_{index}", f"{chart}_bitangent_{index}") for index in count())
    names = next(pair for pair in pairs if not any(map(primvars.HasPrimvar, pair)))
    ports = tuple(primvars.CreatePrimvar(name, TYPES.Vector3fArray, geom.Tokens.faceVarying) for name in names)
    attributes = (mesh.GetFaceVertexIndicesAttr(), mesh.GetFaceVertexCountsAttr(), mesh.GetPointsAttr(), mesh.GetNormalsAttr())

    def author(time: object, /) -> None:
        corners, counts, points, normals = (attribute.Get(time) for attribute in attributes)
        faces = tuple(tuple(corners[start:end]) for start, end in pairwise(accumulate(counts, initial=0)))
        native = bpy.data.meshes.new(chart)
        try:
            native.from_pydata(tuple(map(tuple, points)), (), faces, shade_flat=False)
            layer = native.uv_layers.new(name=chart)
            if layer is None:
                raise MaterialXError(path, chart, "could not generate tangent basis")
            layer.uv.foreach_set("vector", corner_values(uv.ComputeFlattened(time), uv.GetInterpolation(), corners, counts).ravel())
            if normals is not None and len(normals):
                native.normals_split_custom_set(corner_values(normals, mesh.GetNormalsInterpolation(), corners, counts).tolist())
            native.calc_tangents(uvmap=layer.name)
            for port, field in zip(ports, ("tangent", "bitangent"), strict=True):
                vectors = numpy.empty((len(corners), 3), dtype=numpy.float32)
                native.loops.foreach_get(field, vectors.ravel())
                port.Set(vt.Vec3fArray.FromNumpy(vectors), time)
        finally:
            bpy.data.meshes.remove(native)

    times = sorted({time for attribute in (*attributes, uv) for time in attribute.GetTimeSamples()})
    for time in map(usd.TimeCode, times) if times else (usd.TimeCode.Default(),):
        author(time)
    return names


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["BoundMeshes", "UvCharts", "bound_meshes"]
