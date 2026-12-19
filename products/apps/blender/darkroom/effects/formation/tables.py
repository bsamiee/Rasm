"""Lattices for the bundled Khronos PBR Neutral and Tony McMapface tone maps."""

from functools import cache, partial
from importlib import resources
from pathlib import Path

import bpy
from expression import option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.nodes.terms import Expr, math, xyz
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
        def split_lut(allocation: PyOpenColorIO.AllocationTransform, file_tx: PyOpenColorIO.FileTransform) -> Outcome[tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]]:
            return (
                cube_split(config, file_tx)
                .bind(lambda parts: parts[1].to_result_with(partial(Fault.of, Reason.ABSENT, file_tx.getSrc(), member="3D LUT")))
                .map(lambda held: (tuple(allocation.getVars()), held[0], held[1]))
            )

        return (
            option
            .of_optional(config.getViewTransform(view_name))
            .to_result_with(partial(Fault.of, Reason.ABSENT, config_file, member=view_name))
            .map(lambda view: view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE))
            .bind(lambda stated: joined(split_lut, required_stage(view_name, PyOpenColorIO.AllocationTransform, stated), required_stage(view_name, PyOpenColorIO.FileTransform, stated)))
        )

    return called(PyOpenColorIO.Config.CreateFromFile, config_file, str(config_file)).bind(extracted)


def allocated(color: Expr, variables: tuple[float, ...]) -> Expr:
    """Encodes straight RGB through an OCIO base-2 logarithmic allocation transform."""
    match variables:
        case (low, high):
            return encoded(color, low, high, 0.0, 2.0**low)
        case (low, high, offset):
            return encoded(color, low, high, offset, float(numpy.finfo(numpy.float32).tiny))
        case _:
            return color


def encoded(color: Expr, low: float, high: float, offset: float, floor: float) -> Expr:
    span = high - low
    channels = (color[axis] for axis in AXES)
    return xyz(*(math("MULTIPLY_ADD", math("LOGARITHM", math("MAXIMUM", term if offset == 0.0 else term + offset, floor), 2.0), 1.0 / span, -low / span) for term in channels))


def neutral_table(key: str, color: Expr, config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Applies Blender's PBR Neutral lut and allocation to linear Rec.709."""

    def rendered(held: tuple[tuple[float, ...], Lattice, NDArray[numpy.float32]]) -> Outcome[Expr]:
        allocation, lattice, plane = held
        return tabled(key, "Khronos PBR Neutral", lattice, plane, allocated(color, allocation), config)

    return bundled_colormanagement().bind(neutral_lut).bind(rendered)


@cache
def tony_lut() -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
    """Bakes the bundled Tony McMapface config into a linear Rec.709 lattice."""
    name = "TonyMcMapface Base"

    def sampled(config: PyOpenColorIO.Config) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
        linear = config.getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR)

        def baked(allocation: PyOpenColorIO.AllocationTransform, encoding: PyOpenColorIO.ColorSpaceTransform) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
            low, high = allocation.getVars()
            transform = PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=linear, dst=name), PyOpenColorIO.ColorSpaceTransform(src=encoding.getDst(), dst=linear)])

            def read(built: PyOpenColorIO.Processor) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
                def samples(table: PyOpenColorIO.Lut3DTransform) -> Outcome[tuple[Lattice, NDArray[numpy.float32]]]:
                    lattice = Lattice(size=table.getGridSize(), shaper=Logarithmic(low=low, span=high - low))
                    cpu = built.getDefaultCPUProcessor()
                    return lattice.samples().map(lambda plane: (lattice, applied(cpu, plane)))

                return required_stage(name, PyOpenColorIO.Lut3DTransform, built.createGroupTransform()).bind(samples)

            return processor(config, transform).bind(read)

        return (
            color_space(config, name)
            .map(lambda space: space.getTransform(PyOpenColorIO.COLORSPACE_DIR_FROM_REFERENCE))
            .bind(lambda transform: joined(baked, required_stage(name, PyOpenColorIO.AllocationTransform, transform), required_stage(name, PyOpenColorIO.ColorSpaceTransform, transform)))
        )

    with resources.as_file(resources.files(__name__).joinpath("tony")) as folder:
        path = folder / "config.ocio"
        return called(PyOpenColorIO.Config.CreateFromFile, path, str(path)).bind(sampled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["neutral_table", "tony_lut"]
