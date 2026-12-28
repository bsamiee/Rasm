"""Read and author the UV charts and tangent frames of USD meshes bound to a material."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from functools import cache
from importlib import import_module
from itertools import accumulate, count, pairwise
from math import atan2, cos, degrees, sin
from types import MappingProxyType
from typing import Self

import bpy
from msgspec import Struct
import numpy
from numpy.typing import NDArray

from rasm.materials.baking.positions import uv_densities
from rasm.textures.errors import MaterialXError

geom, sdf, shade, tf, usd, vt = map(import_module, ("pxr.UsdGeom", "pxr.Sdf", "pxr.UsdShade", "pxr.Tf", "pxr.Usd", "pxr.Vt"))

# --- [TYPES] ----------------------------------------------------------------------------


class Placement(Struct, frozen=True):
    """Affine map of one UV chart, its matrix row by row."""

    chart: str
    matrix: tuple[float, ...] = (1.0, 0.0, 0.0, 1.0)
    offset: tuple[float, ...] = (0.0, 0.0)

    @classmethod
    def of(cls, chart: str, matrix: NDArray[numpy.float64], offset: NDArray[numpy.float64], /) -> Self:
        """Places a chart by arrays, equal maps alike to seven decimals."""
        return cls(chart, float_values(numpy.round(matrix, 7) + 0.0), float_values(numpy.round(offset, 7) + 0.0))

    @property
    def linear(self) -> NDArray[numpy.float64]:
        """Matrix of the map."""
        return numpy.reshape(self.matrix, (2, 2))

    def unlaid(self, points: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        """Finds the chart coordinates this maps to some points."""
        return (points - self.offset) @ numpy.linalg.inv(self.linear).T

    def scale_rotation(self, /) -> tuple[float, float, float] | None:
        """Factors the map into U scale, V scale and degrees of rotation, absent for a sheared map."""
        a, b, c, d = self.matrix
        angle = atan2(c, a) if a or c else atan2(-b, d)
        ca, sa = cos(angle), sin(angle)
        sx, sy = a * ca + c * sa, d * ca - b * sa
        sheared = max(abs(b * ca + d * sa), abs(c * ca - a * sa)) > 1e-6 * max(abs(sx), abs(sy))
        return None if sheared else (sx, sy, degrees(angle))


class MeshCharts(Struct, frozen=True):
    """Named UV primvars, their density, the drawn ones and the bounds of one USD mesh."""

    path: object
    names: frozenset[tuple[str, str]]
    primary: frozenset[str]
    densities: Mapping[str, float]
    bounds: frozenset[tuple[tuple[float, float, float], tuple[float, float, float]]]


class BoundMeshes(Struct, frozen=True):
    """Meshes bound to one material directly or through a face subset.

    Attributes:
        stage: Stage of the meshes.
        material: Path of the material.
        tangents: Authors the tangents of a chart on a mesh.
        paths: Meshes the material is on.
        names: Primvar of each UV map every mesh has.
        primary: Drawn UV primvar, empty where the meshes differ.
        densities: Repeats of each primvar along one unit of the first mesh that has it.
        bounds: Corner and size of the box generated coordinates span, where the meshes share one.
    """

    stage: object
    material: object
    tangents: Callable[[object, str], tuple[str, str]]
    paths: tuple[object, ...] = ()
    names: Mapping[str, str] = MappingProxyType({})
    primary: str = ""
    densities: Mapping[str, float] = MappingProxyType({})
    bounds: tuple[tuple[float, float, float], tuple[float, float, float]] | None = None

    def unit_square(self, chart: str, /) -> Placement:
        """Maps the chart's range, widened to hold the unit square, onto the unit square."""
        ranges = tuple(
            (values.min(axis=0), values.max(axis=0))
            for path in self.paths
            for primvar in (geom.PrimvarsAPI(usd.Stage.GetPrimAtPath(self.stage, path)).FindPrimvarWithInheritance(chart),)
            for time in sample_times(primvar.GetTimeSamples(), include_default=True)
            if (uv := primvar.ComputeFlattened(time)) is not None and len(uv)
            for values in (numpy.asarray(uv, dtype=numpy.float64),)
        )
        low = numpy.min((numpy.zeros(2), *(minimum for minimum, _ in ranges)), axis=0)
        extent = numpy.max((numpy.ones(2), *(maximum for _, maximum in ranges)), axis=0) - low
        return Placement.of(chart, numpy.diag(1.0 / extent), -low / extent)

    def world_scale(self, /) -> float:
        """Reads the common distance scale across meshes and composed transform samples, including rigid animation."""

        def samples(path: object, /) -> Iterable[object]:
            transforms = tuple(geom.Xformable(usd.Stage.GetPrimAtPath(self.stage, parent)) for parent in sdf.Path.GetPrefixes(path))
            times = sample_times(time for frame in transforms if frame for time in frame.GetTimeSamples())
            return map(transforms[-1].ComputeLocalToWorldTransform, times)

        matrices = numpy.asarray(tuple(matrix for path in self.paths for matrix in samples(path)), dtype=numpy.float64).reshape(-1, 4, 4)
        scales = numpy.linalg.svdvals(matrices[:, :3, :3])
        if scales.size and scales[0, 0] > 0.0 and numpy.allclose(scales, scales[0, 0], rtol=1e-6, atol=0.0):
            return float(scales[0, 0])
        raise MaterialXError(self.material, "displacement requires one uniform scale across bindings and samples")

    def tangent_frame(self, chart: str, /) -> tuple[str, str]:
        """Authors the tangent and bitangent of a chart on each mesh, returning the primvar names the meshes share."""
        match tuple({self.tangents(editable_mesh(self.stage, path), chart) for path in self.paths}):
            case (names,):
                return names
            case _:
                raise MaterialXError(self.material, chart, "no tangent primvars shared by every mesh")

    def author_chart(self, placement: Placement, /) -> str:
        """Authors an affine map of a chart as a new UV primvar on each mesh, returning its name."""
        targets = tuple(geom.PrimvarsAPI(editable_mesh(self.stage, path)) for path in self.paths)
        if not targets:
            raise MaterialXError(placement.chart, "unbound affine texture chart")
        names = (f"preview_{placement.chart}_{index}" for index in count())
        name = next(name for name in names if not any(target.HasPrimvar(name) for target in targets))
        for target in targets:
            original = target.FindPrimvarWithInheritance(placement.chart)
            placed = target.CreatePrimvar(name, original.GetTypeName(), original.GetInterpolation())
            for time in sample_times(original.GetTimeSamples(), include_default=True):
                if (uv := original.ComputeFlattened(time)) is not None:
                    placed.Set(vt.Vec2fArray.FromNumpy((numpy.asarray(uv) @ placement.linear.T + placement.offset).astype(numpy.float32)), time)
        return name


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CHARTS]


def float_values(value: object, /) -> tuple[float, ...]:
    """Flattens numbers into a tuple of floats."""
    return tuple(numpy.asarray(value, dtype=numpy.float64).ravel().tolist())


def sample_times(times: Iterable[float], /, *, include_default: bool = False) -> tuple[object, ...]:
    """Lists authored samples in order, keeping a default for static attributes and primvars."""
    authored = tuple(map(usd.TimeCode, sorted(set(times))))
    return (usd.TimeCode.Default(), *authored) if include_default or not authored else authored


def bound_meshes(stage: object, prim_map: Mapping[object, Iterable[bpy.types.ID]], /, *, renamed_uv: bool) -> Callable[[object], BoundMeshes]:
    """Associate each material with the UV charts of its bound meshes."""
    bindings: defaultdict[object, list[MeshCharts]] = defaultdict(list)
    sites = {
        bound: prim
        for prim in usd.PrimRange.Stage(stage, usd.TraverseInstanceProxies())
        if prim.IsA(geom.Mesh)
        for bound in (prim, *(subset.GetPrim() for subset in shade.MaterialBindingAPI(prim).GetMaterialBindSubsets()))
    }
    materials, _ = shade.MaterialBindingAPI.ComputeBoundMaterials(list(sites))

    @cache
    def charts_at(prim: object, /) -> MeshCharts:
        blocks = (block.data if isinstance(block, bpy.types.Object) else block for block in prim_map.get(usd.Prim.GetPath(prim), ()))
        return drawn_charts(prim, tuple(block for block in blocks if isinstance(block, bpy.types.Mesh)), renamed_uv=renamed_uv)

    for prim, material in zip(sites.values(), materials, strict=True):
        if material:
            bindings[material.GetPath()].append(charts_at(prim))

    tangents = cache(author_tangents)

    def grouped(material: object, /) -> BoundMeshes:
        match bindings.get(material, []):
            case []:
                return BoundMeshes(stage, material, tangents)
            case meshes:
                primary = frozenset[str]().union(*(charts.primary for charts in meshes))
                shared = frozenset.intersection(*(charts.names for charts in meshes))
                densities = {name: density for charts in reversed(meshes) for name, density in charts.densities.items()}
                bounds = frozenset[tuple[tuple[float, float, float], tuple[float, float, float]]]().union(*(charts.bounds for charts in meshes))
                return BoundMeshes(
                    stage,
                    material,
                    tangents,
                    tuple(dict.fromkeys(charts.path for charts in meshes)),
                    dict(shared),
                    next(iter(primary)) if len(primary) == 1 else "",
                    densities,
                    next(iter(bounds)) if len(bounds) == 1 else None,
                )

    return grouped


def uv_names(prim: object, /) -> frozenset[str]:
    """Names the UV primvars a mesh can interpolate."""
    return frozenset(
        uv.GetPrimvarName()
        for uv in geom.PrimvarsAPI(prim).FindPrimvarsWithInheritance()
        if uv.GetTypeName() in {sdf.ValueTypeNames.TexCoord2fArray, sdf.ValueTypeNames.Float2Array} and uv.GetInterpolation() in {geom.Tokens.vertex, geom.Tokens.faceVarying, geom.Tokens.varying}
    )


def mesh_charts(stage: object, /) -> frozenset[str]:
    """Names every UV primvar of the meshes of a stage."""
    return frozenset(name for prim in usd.Stage.Traverse(stage) if prim.IsA(geom.Mesh) for name in uv_names(prim))


def drawn_charts(prim: object, meshes: tuple[bpy.types.Mesh, ...], /, *, renamed_uv: bool) -> MeshCharts:
    """Pairs the UV maps of a mesh prim's Blender meshes with its primvars."""
    names = uv_names(prim)
    active = {uv.name for mesh in meshes if (uv := mesh.uv_layers.active_render) is not None}
    renamed = renamed_uv and "st" in names

    def primvar(chart: str, /) -> str:
        return "st" if renamed and chart in active else chart if chart in names else tf.MakeValidIdentifier(chart)

    charts = {uv.name: name for mesh in meshes for uv in mesh.uv_layers for name in (primvar(uv.name),) if name in names}
    primary = {"st"} if renamed else {name for chart, name in charts.items() if chart in active} or (names if len(names) == 1 else {""})
    densities = {charts[chart]: density for mesh in meshes for chart, density in uv_densities(mesh).items() if chart in charts}
    spans = ((numpy.asarray(mesh.texspace_location, numpy.float64), numpy.asarray(mesh.texspace_size, numpy.float64)) for mesh in meshes)
    bounds = frozenset((float_values(center - size), float_values(2.0 * size)) for center, size in spans)
    return MeshCharts(usd.Prim.GetPath(prim), frozenset(({name: name for name in names} | charts).items()), frozenset(primary), densities, bounds)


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


def author_tangents(prim: object, chart: str, /) -> tuple[str, str]:
    """Write tangent and bitangent face-corner primvars for every sample time of a UV chart."""
    mesh, primvars, path = geom.Mesh(prim), geom.PrimvarsAPI(prim), usd.Prim.GetPath(prim)
    uv = primvars.FindPrimvarWithInheritance(chart)
    if not uv or mesh.GetOrientationAttr().Get() != geom.Tokens.rightHanded:
        raise MaterialXError(path, chart, "unavailable UV tangent basis")
    pairs = ((f"{chart}_tangent_{index}", f"{chart}_bitangent_{index}") for index in count())
    names = next(pair for pair in pairs if not any(map(primvars.HasPrimvar, pair)))
    ports = tuple(primvars.CreatePrimvar(name, sdf.ValueTypeNames.Vector3fArray, geom.Tokens.faceVarying) for name in names)
    attributes = (mesh.GetFaceVertexIndicesAttr(), mesh.GetFaceVertexCountsAttr(), mesh.GetPointsAttr(), mesh.GetNormalsAttr())

    def author(time: object, /) -> None:
        corners, counts, points, normals = (attribute.Get(time) for attribute in attributes)
        faces = tuple(tuple(corners[start:end]) for start, end in pairwise(accumulate(counts, initial=0)))
        with bpy.data.temp_data() as data:
            native = data.meshes.new(chart)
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

    for time in sample_times(time for attribute in (*attributes, uv) for time in attribute.GetTimeSamples()):
        author(time)
    return names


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
