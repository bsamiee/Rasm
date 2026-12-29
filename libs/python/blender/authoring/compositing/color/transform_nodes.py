"""OpenColorIO transforms computed by compositor nodes, the tables that hold what no node computes, and LUT files read again once they change."""

import atexit
from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache, partial, reduce
from itertools import groupby
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from typing import Annotated, Final

import bpy
from expression import Ok, Some
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.compositing.color.curves import curve
from rasm.compositing.color.transforms import gamut_compressed, logged, slope_offset_power, space_item
from rasm.compositing.operations.coordinates import uv_mapped
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.conditions import where
from rasm.nodes.expressions.values import clamp, combine_matrix, combine_xyz, Expr, math, positive, vector_math, XYZ
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.curves import CurvePoints
from rasm.nodes.settings.images import image_texture
from rasm.rasters.color.lattices import Lattice, Logarithmic, Rational, Uniform
from rasm.rasters.color.processors import converted, optimized_group, processor
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import read_with
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

TILES: Final = Ownership(kind=bpy.types.Image, key="table", persistence=Persistence.USED)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TRANSFORMS]


def transform_nodes(key: Identifier, name: str, config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, color: Expr, *, size: int = Lattice().size) -> Outcome[Expr]:
    """Applies a transform to straight RGB through its optimized operations in order.

    Matrices, ranges, logarithms, exponents, CDLs, ACES gamut compression, 1D curves and 3D tables
    each take the nodes that compute them. Any other run of operations is sampled over nonnegative
    light into one table of `size` nodes along each axis.

    Returns:
        Transformed RGB, or the fault of the transform or table that failed to build.
    """

    def classified(item: tuple[int, PyOpenColorIO.Transform]) -> tuple[int, Callable[[Expr], Outcome[Expr]] | None] | None:
        index, operation = item
        nodes = operation_nodes(config, operation)
        return (index, nodes) if nodes is not None or isinstance(operation, PyOpenColorIO.Lut3DTransform) else None

    def runs(operations: Iterable[PyOpenColorIO.Transform]) -> Iterator[Callable[[Expr], Outcome[Expr]]]:
        for index, (kind, run) in enumerate(groupby(enumerate(operations), key=classified)):
            if kind is not None and kind[1] is not None:
                yield kind[1]
                continue
            tables = [operation for _, operation in run]
            first = tables[0]
            lattice = Lattice(size=first.getGridSize()) if isinstance(first, PyOpenColorIO.Lut3DTransform) else Lattice(size=size, shaper=Rational())
            yield partial(latticed, item_key(key, index), name, config, PyOpenColorIO.GroupTransform(tables), lattice)

    return processor(config, transform).map(optimized_group).bind(lambda operations: reduce(lambda held, step: held.bind(step), runs(operations), Ok(color)))


def operation_nodes(config: PyOpenColorIO.Config, operation: PyOpenColorIO.Transform) -> Callable[[Expr], Outcome[Expr]] | None:
    """Nodes of one compiled operation, None for an operation only a table can hold."""
    forward = operation.getDirection() == PyOpenColorIO.TRANSFORM_DIR_FORWARD
    match operation:
        case PyOpenColorIO.MatrixTransform() if forward:
            cells = numpy.column_stack((numpy.reshape(operation.getMatrix(), (4, 4))[:3, :3], operation.getOffset()[:3]))
            linear = combine_matrix({(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(cells)})
            return lambda color: Ok(linear @ color)
        case PyOpenColorIO.RangeTransform() if forward:
            return lambda color: Ok(ranged(operation, color))
        case PyOpenColorIO.LogAffineTransform() | PyOpenColorIO.LogCameraTransform():
            return lambda color: Ok(per_channel(color, logged(operation, forward=forward)))
        case PyOpenColorIO.ExponentTransform():
            return lambda color: Ok(raised(operation, color, forward=forward))
        case PyOpenColorIO.ExponentWithLinearTransform() if operation.getNegativeStyle() == PyOpenColorIO.NEGATIVE_LINEAR:
            return lambda color: Ok(raised_from_line(operation, color, forward=forward))
        case PyOpenColorIO.CDLTransform() if forward and operation.getStyle() == PyOpenColorIO.CDL_NO_CLAMP:
            return lambda color: Ok(slope_offset_power(color, combine_xyz(*operation.getSlope()), combine_xyz(*operation.getOffset()), combine_xyz(*operation.getPower()), operation.getSat()))
        case PyOpenColorIO.FixedFunctionTransform() if forward and operation.getStyle() == PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13:
            cyan, magenta, yellow, cyan_threshold, magenta_threshold, yellow_threshold, power = operation.getParams()
            return lambda color: Ok(gamut_compressed(color, limits=(cyan, magenta, yellow), thresholds=(cyan_threshold, magenta_threshold, yellow_threshold), power=power))
        case PyOpenColorIO.Lut1DTransform() if forward and not operation.getInputHalfDomain() and operation.getHueAdjust() == PyOpenColorIO.HUE_NONE:
            return lambda color: curved(config, operation, (0.0, 1.0)).map(lambda shape: curve(shape, color))
        case _:
            return None


def per_channel(color: Expr, response: Callable[[Expr, int], Expr]) -> Expr:
    """Joins the response of each channel, given its value and index."""
    return combine_xyz(*(response(color[axis], index) for index, axis in enumerate(XYZ)))


def ranged(operation: PyOpenColorIO.RangeTransform, color: Expr) -> Expr:
    """Fits an input range to an output range, held inside it unless the operation leaves values free."""
    entering = tuple(value for held, value in ((operation.hasMinInValue(), operation.getMinInValue()), (operation.hasMaxInValue(), operation.getMaxInValue())) if held)
    leaving = tuple(value for held, value in ((operation.hasMinOutValue(), operation.getMinOutValue()), (operation.hasMaxOutValue(), operation.getMaxOutValue())) if held)
    scale = (leaving[1] - leaving[0]) / (entering[1] - entering[0]) if len(entering) == 2 else 1.0
    fitted = vector_math("MULTIPLY_ADD", color, (scale,) * 3, (leaving[0] - scale * entering[0],) * 3)
    if operation.getStyle() == PyOpenColorIO.RANGE_NO_CLAMP:
        return fitted
    low = leaving[0] if operation.hasMinOutValue() else -float(numpy.finfo(numpy.float32).max)
    high = leaving[-1] if operation.hasMaxOutValue() else float(numpy.finfo(numpy.float32).max)
    return clamp(fitted, low, high)


def raised(operation: PyOpenColorIO.ExponentTransform, color: Expr, *, forward: bool) -> Expr:
    """Raises each channel to its exponent, negative light clamped, mirrored or passed as the operation states."""
    red, green, blue, _ = operation.getValue()
    exponents = (red, green, blue) if forward else (1.0 / red, 1.0 / green, 1.0 / blue)
    match operation.getNegativeStyle():
        case PyOpenColorIO.NEGATIVE_MIRROR:
            return vector_math("MULTIPLY", vector_math("SIGN", color), vector_math("POWER", vector_math("ABSOLUTE", color), exponents))
        case PyOpenColorIO.NEGATIVE_PASS_THRU:
            return vector_math("ADD", vector_math("POWER", positive(color), exponents), vector_math("MINIMUM", color, (0.0, 0.0, 0.0)))
        case _:
            return vector_math("POWER", positive(color), exponents)


def raised_from_line(operation: PyOpenColorIO.ExponentWithLinearTransform, color: Expr, *, forward: bool) -> Expr:
    """Raises each channel to its exponent above a straight run from zero, as sRGB and Rec.709 encode."""

    def response(value: Expr, at: int) -> Expr:
        gamma, offset = max(operation.getGamma()[at], 1.0 + 1e-6), max(operation.getOffset()[at], 1e-6)
        joint = (offset * gamma / ((gamma - 1.0) * (1.0 + offset))) ** gamma
        rise = joint * (gamma - 1.0) / offset
        if forward:
            power = math("POWER", math("MULTIPLY_ADD", value, 1.0 / (1.0 + offset), offset / (1.0 + offset)), gamma)
            return where(value < offset / (gamma - 1.0), value * rise, power)
        return where(value < joint, value / rise, math("MULTIPLY_ADD", math("POWER", value, 1.0 / gamma), 1.0 + offset, -offset))

    return per_channel(color, response)


# --- [TABLES]


def tabled(key: Identifier, name: str, lattice: Lattice, plane: NDArray[numpy.float32], source: Expr, config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Samples packed outputs at lattice-encoded coordinates."""
    match lattice.shaper:
        case Uniform(low=low, high=high):
            scale = max(abs(low), abs(high))
            encoded = vector_math("DIVIDE", vector_math("SUBTRACT", vector_math("DIVIDE", source, (scale,) * 3), (low / scale,) * 3), (high / scale - low / scale,) * 3)
        case Logarithmic(low=low, span=span):
            tiny = float(numpy.finfo(numpy.float32).tiny)
            encoded = combine_xyz(*(math("MULTIPLY_ADD", math("LOGARITHM", math("MAXIMUM", source[axis] + 2.0**low, tiny), 2.0), 1.0 / span, -low / span) for axis in XYZ))
        case Rational():
            positive = vector_math("MAXIMUM", source, (0.0,) * 3)
            encoded = positive / (positive + (1.0,) * 3)

    def sampled_table(data: str) -> Expr:
        image = GeneratedImage(ownership=TILES, content=content_hash(Lattice, lattice, arrays=(plane,)), name=name, pixels=lambda: Ok(Some(plane)), settings=ImageSettings(colorspace=data))
        return tetrahedral(encoded, image_texture(image).keyed(key), float(lattice.size))

    return space_item(config, PyOpenColorIO.ROLE_DATA).map(sampled_table)


@node_group(bpy.types.CompositorNodeTree, key="grades_tetrahedral")
def tetrahedral(encoded: Annotated[Expr, bpy.types.NodeSocketVector], tile: Annotated[Expr, bpy.types.NodeSocketColor], size: Expr | float) -> Mapping[Identifier, Expr]:
    """Tetrahedral interpolation of a packed table tile at encoded coordinates over the table's cube size."""
    limit = size - 1.0
    limits = combine_xyz(limit, limit, limit)
    index = vector_math("MINIMUM", vector_math("MAXIMUM", (0.0, 0.0, 0.0), encoded * limits), limits)
    base = vector_math("FLOOR", index)
    fraction = index - base
    red, green, blue = fraction["X"], fraction["Y"], fraction["Z"]
    red_over_green, green_over_blue, red_over_blue = red > green, green > blue, red > blue
    largest = red_over_green * red_over_blue, (1.0 - red_over_green) * green_over_blue
    smallest = (1.0 - red_over_green) * (1.0 - red_over_blue), red_over_green * (1.0 - green_over_blue)
    toward, away = combine_xyz(*largest, 1.0 - (largest[0] + largest[1])), combine_xyz(*smallest, 1.0 - (smallest[0] + smallest[1]))
    high, low = vector_math("DOT_PRODUCT", fraction, toward), vector_math("DOT_PRODUCT", fraction, away)
    middle = vector_math("DOT_PRODUCT", fraction, (1.0, 1.0, 1.0)) - high - low
    opposite = vector_math("ADD", base, (1.0, 1.0, 1.0))
    reciprocal = 1.0 / size
    square = reciprocal * reciprocal
    cells: tuple[tuple[Expr | float, ...], ...] = (
        (square, reciprocal, 0.0, square * 0.5),
        (0.0, 0.0, -reciprocal, math("MULTIPLY_ADD", reciprocal, -0.5, 1.0)),
        (0.0, 0.0, 0.0, 1.0),
        (0.0, 0.0, 0.0, 1.0),
    )
    addressing = combine_matrix({(row, column): cell for row, row_cells in enumerate(cells, 1) for column, cell in enumerate(row_cells, 1)})
    vertices = (base, vector_math("MINIMUM", base + toward, limits), vector_math("MINIMUM", opposite - away, limits), vector_math("MINIMUM", opposite, limits))

    def lookup(vertex: Expr, weight: Expr) -> Expr:
        mapped = uv_mapped(tile, addressing @ vertex, interpolation="Nearest", extension=("Extend", "Extend"))
        return vector_math("SCALE", mapped, weight)

    terms = tuple(map(lookup, vertices, (1.0 - high, high - middle, middle - low, low)))
    return {"color": sum(terms[1:], terms[0])}


def latticed(key: Identifier, name: str, config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, lattice: Lattice, source: Expr) -> Outcome[Expr]:
    """Samples a transform with no node form at the lattice's nodes into a tetrahedral table of the straight RGB source."""
    return lattice.samples().bind(lambda samples: converted(config, transform_op, samples)).bind(lambda plane: tabled(key, name, lattice, plane, source, config))


def curved(config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, domain: tuple[float, float], count: int = 257) -> Outcome[CurvePoints]:
    """Samples each channel on an unoptimized grey ramp, holding the ends outside the samples and keeping identity grades visible."""
    ramp = numpy.linspace(*domain, count, dtype=numpy.float32)

    def tables(built: PyOpenColorIO.Processor) -> CurvePoints:
        plane = numpy.repeat(ramp[:, None], 3, axis=1)
        if plane.size:
            built.getOptimizedCPUProcessor(PyOpenColorIO.OPTIMIZATION_NONE).applyRGB(plane)
        inputs = tuple(map(float, ramp))
        maps = tuple(tuple(zip(inputs, map(float, channel), strict=True)) for channel in plane.T)
        low, high = min(0.0, float(plane.min())), max(1.0, float(plane.max()))
        return CurvePoints(maps=(*maps, ((low, low), (high, high))), clip=(inputs[0], low, inputs[-1], high), extend="HORIZONTAL", tone="STANDARD")

    return processor(config, transform_op).map(tables)


# --- [FILES]


@cache
def _session() -> tuple[Path, dict[str, tuple[tuple[int, int, int, int, int], str]]]:
    """Keeps the temporary folder and the last stamp and active path of each LUT for this Blender session."""
    base = Path(bpy.app.tempdir) if bpy.app.tempdir and Path(bpy.app.tempdir).is_dir() else None
    folder = TemporaryDirectory(prefix="luts_", dir=base)
    atexit.register(folder.cleanup)
    return Path(folder.name), {}


def reloaded(path: str, config: PyOpenColorIO.Config, /) -> Outcome[str]:
    """Returns a resolved LUT path bypassing OCIO's C++ file cache on disk changes via stamp-keyed session aliases without global cache eviction."""
    resolved = Path(bpy.path.abspath(path)).resolve()
    folder, files = _session()
    name = str(resolved)

    def held(status: os.stat_result) -> Outcome[str]:
        stamp = (status.st_dev, status.st_ino, status.st_mtime_ns, status.st_ctime_ns, status.st_size)
        previous, active = files.setdefault(name, (stamp, name))
        if previous == stamp:
            return Ok(active)
        config.clearProcessorCache()
        alias = folder / f"{content_hash(PyOpenColorIO.FileTransform, name, stamp).hex()}{resolved.suffix}"

        def record(_: object) -> str:
            if active not in {name, str(alias)}:
                Path(active).unlink(missing_ok=True)
            files[name] = stamp, str(alias)
            return str(alias)

        linked = Ok(None) if alias.exists() else catch(alias.symlink_to, exception=OSError)(resolved).or_else_with(lambda _: catch(alias.hardlink_to, exception=OSError)(resolved))
        return (
            linked
            .or_else_with(lambda _: catch(shutil.copy2, exception=OSError)(resolved, alias).map(lambda _: None))
            .bind(catch(record, exception=OSError))
            .map_error(partial(Fault.of, Reason.UNWRITABLE, alias))
        )

    return read_with(Path.stat, resolved).bind(held)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["transform_nodes"]
