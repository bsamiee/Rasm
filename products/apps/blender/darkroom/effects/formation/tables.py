"""Lattices for the bundled Khronos PBR Neutral and Tony McMapface tone maps."""

from functools import cache, partial
from importlib import resources
from pathlib import Path

import bpy
from expression import option
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.nodes.terms import Expr, vector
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
    name = PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME + PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT
    return option.of_optional(
        next((candidate for kind in ("LOCAL", "SYSTEM") if (candidate := Path(bpy.utils.resource_path(kind)) / "datafiles" / "colormanagement" / name).is_file()), None)
    ).to_result_with(partial(Fault.of, Reason.ABSENT, "Blender colormanagement", member=name))


@cache
def neutral_lut(config_file: Path) -> Outcome[tuple[Lattice, NDArray[numpy.float32], float]]:
    """Reads Blender's bundled Khronos PBR Neutral allocation and LUT."""
    view_name = "Khronos PBR Neutral sRGB"

    def extracted(config: PyOpenColorIO.Config) -> Outcome[tuple[Lattice, NDArray[numpy.float32], float]]:
        return option.of_optional(config.getViewTransform(view_name)).to_result_with(partial(Fault.of, Reason.ABSENT, config_file, member=view_name)).bind(partial(neutral_data, config))

    return called(PyOpenColorIO.Config.CreateFromFile, config_file, str(config_file)).bind(extracted)


def neutral_data(config: PyOpenColorIO.Config, view: PyOpenColorIO.ViewTransform, /) -> Outcome[tuple[Lattice, NDArray[numpy.float32], float]]:
    transform = view.getTransform(PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE)
    name = view.getName()

    def split(allocation: PyOpenColorIO.AllocationTransform, file: PyOpenColorIO.FileTransform) -> Outcome[tuple[Lattice, NDArray[numpy.float32], float]]:
        low, high, *offset = allocation.getVars()
        shaper = Logarithmic(low=low, span=high - low)
        return (
            cube_split(config, file)
            .bind(lambda parts: parts[1].to_result_with(partial(Fault.of, Reason.ABSENT, file.getSrc(), member="3D LUT")))
            .map(lambda table: (msgspec.structs.replace(table[0], shaper=shaper), table[1], sum(offset) - 2.0**low))
        )

    return joined(split, required_stage(name, PyOpenColorIO.AllocationTransform, transform), required_stage(name, PyOpenColorIO.FileTransform, transform))


def neutral_table(key: str, color: Expr, config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Applies the bundled PBR Neutral table with its authored logarithmic allocation."""

    def rendered(held: tuple[Lattice, NDArray[numpy.float32], float]) -> Outcome[Expr]:
        lattice, plane, shift = held
        return tabled(key, "Khronos PBR Neutral", lattice, plane, vector("ADD", color, (shift,) * 3), config)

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
