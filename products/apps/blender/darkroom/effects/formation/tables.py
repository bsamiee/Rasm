"""Lattices for the bundled Khronos PBR Neutral and Tony McMapface tone maps."""

from functools import cache, partial
from importlib import resources
from pathlib import Path

import bpy
from expression import option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.nodes.terms import Expr, math, vector, xyz
from rasm.blender.render.compositor.color_ops import AXES
from rasm.blender.render.compositor.luts import tabled
from rasm.imaging.color.luts import cube_split, Lattice, Logarithmic
from rasm.imaging.color.processors import called, color_space, processor, staged
from rasm.imaging.files.buffers import applied
from rasm.records.faults import Fault, joined, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def required_stage[T: PyOpenColorIO.Transform](name: str, kind: type[T], transform: PyOpenColorIO.Transform, /) -> Outcome[T]:
    return staged(kind, transform).to_result_with(partial(Fault.of, Reason.ABSENT, name, member=kind))


def bundled_colormanagement() -> Outcome[Path]:
    """Locates the OCIO config of Blender's bundled color management."""
    return option.of_optional(
        next((candidate for kind in ("LOCAL", "SYSTEM") if (candidate := Path(bpy.utils.resource_path(kind)) / "datafiles" / "colormanagement" / "config.ocio").is_file()), None)
    ).to_result_with(partial(Fault.of, Reason.ABSENT, "Blender colormanagement", member="config.ocio"))


@cache
def neutral_lut(config_file: Path) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
    """Reads Blender's bundled Khronos PBR Neutral allocation and LUT."""
    view_name = "Khronos PBR Neutral sRGB"

    def extracted(config: PyOpenColorIO.Config) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
        return option.of_optional(config.getViewTransform(view_name)).to_result_with(partial(Fault.of, Reason.ABSENT, config_file, member=view_name)).bind(partial(neutral_data, config))

    return called(PyOpenColorIO.Config.CreateFromFile, config_file, str(config_file)).bind(extracted)


def neutral_data(config: PyOpenColorIO.Config, view: PyOpenColorIO.ViewTransform, /) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
    transform = view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE)
    name = view.getName()

    def split(allocation: PyOpenColorIO.AllocationTransform, file: PyOpenColorIO.FileTransform) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
        return (
            cube_split(config, file)
            .bind(lambda parts: parts[1].to_result_with(partial(Fault.of, Reason.ABSENT, file.getSrc(), member="3D LUT")))
            .map(lambda table: (tuple(allocation.getVars()), *table))
        )

    return joined(split, required_stage(name, PyOpenColorIO.AllocationTransform, transform), required_stage(name, PyOpenColorIO.FileTransform, transform))


def allocated(color: Expr, variables: tuple[float, ...], /) -> Expr:
    """Encodes straight RGB through an OCIO base-2 logarithmic allocation transform."""
    match variables:
        case (low, high):
            shifted, floor = color, 2.0**low
        case (low, high, offset):
            shifted, floor = vector("ADD", color, (offset,) * 3), float(numpy.finfo(numpy.float32).tiny)
        case _:
            return color

    span = high - low
    positive = vector("MAXIMUM", shifted, (floor,) * 3)
    logged = xyz(*(math("LOGARITHM", positive[axis], 2.0) for axis in AXES))
    return vector("MULTIPLY_ADD", logged, (1.0 / span,) * 3, (-low / span,) * 3)


def neutral_table(key: str, color: Expr, config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Applies Blender's PBR Neutral lut and allocation to linear Rec.709."""

    def rendered(held: tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]) -> Outcome[Expr]:
        allocation, lattice, plane = held
        return tabled(key, "Khronos PBR Neutral", lattice, plane, allocated(color, allocation), config)

    return bundled_colormanagement().bind(neutral_lut).bind(rendered)


@cache
def tony_lut() -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
    """Bakes the bundled Tony McMapface config into a linear Rec.709 lattice."""
    with resources.as_file(resources.files(__name__).joinpath("tony")) as folder:
        path = folder / "config.ocio"
        return called(PyOpenColorIO.Config.CreateFromFile, path, str(path)).bind(lambda config: color_space(config, "TonyMcMapface Base").bind(partial(baked_tony, config)))


def baked_tony(config: PyOpenColorIO.Config, space: PyOpenColorIO.ColorSpace, /) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
    linear = config.getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR)
    name = space.getName()
    authored = space.getTransform(PyOpenColorIO.COLORSPACE_DIR_FROM_REFERENCE)

    def baked(allocation: PyOpenColorIO.AllocationTransform, encoding: PyOpenColorIO.ColorSpaceTransform) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
        low, high = allocation.getVars()
        transform = PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=linear, dst=name), PyOpenColorIO.GroupTransform([encoding], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)])
        return processor(config, transform).bind(partial(sampled_tony, name, Logarithmic(low=low, span=high - low)))

    return joined(baked, required_stage(name, PyOpenColorIO.AllocationTransform, authored), required_stage(name, PyOpenColorIO.ColorSpaceTransform, authored))


def sampled_tony(name: str, shaper: Logarithmic, built: PyOpenColorIO.Processor, /) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
    def baked(lattice: Lattice) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
        cpu = built.getDefaultCPUProcessor()
        return lattice.samples().map(lambda plane: (lattice, applied(cpu, plane)))

    return required_stage(name, PyOpenColorIO.Lut3DTransform, built.createGroupTransform()).map(lambda table: Lattice(size=table.getGridSize(), shaper=shaper)).bind(baked)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["neutral_table", "tony_lut"]
