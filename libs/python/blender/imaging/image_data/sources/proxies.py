"""Linear-light image proxies and their source files."""

from functools import partial
import math
from pathlib import Path
import sys
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import identifier
from rasm.datablocks.rna.writes import written
from rasm.rasters.color.processors import converted
from rasm.rasters.files.buffers import Depth, fitted
from rasm.rasters.files.formats import Format, Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import Fault, Outcome
from rasm.records.fields import Case


class LongestSide(Case, frozen=True, kw_only=True):
    """Longest-side proxy bound."""

    pixels: Annotated[int, msgspec.Meta(ge=1, le=2**31 - 1)] = 2048

    def fitted(self, width: int, height: int) -> Option[tuple[int, int]]:
        """Returns sides rounded up, or Nothing for source within bound."""
        longest = max(width, height)
        return Some((width, height)).filter(lambda _: longest > self.pixels).map(lambda sides: ((sides[0] * self.pixels + longest - 1) // longest, (sides[1] * self.pixels + longest - 1) // longest))


class Scaled(Case, frozen=True, kw_only=True):
    """Proxy at fraction of each source side."""

    factor: Annotated[float, msgspec.Meta(ge=sys.float_info.min, lt=1.0)] = 0.5

    def fitted(self, width: int, height: int) -> Option[tuple[int, int]]:
        """Returns each scaled side rounded up to whole pixel."""
        return Some((math.ceil(width * self.factor), math.ceil(height * self.factor)))


def proxied(image: bpy.types.Image, namespace: str, downscale: Scaled | LongestSide, config: PyOpenColorIO.Config) -> Outcome[Option[str]]:
    """Points image at a linear-light proxy beside its source file, Nothing when the source fits."""
    key = identifier(namespace, "proxy")
    source = Path(option.of_optional(try_downcast(str, image.get(key))).default_with(lambda: bpy.path.abspath(image.filepath, library=image.library)))

    def linear(file: ImageFile, width: int, height: int) -> Outcome[NDArray[numpy.float32]]:
        def moved(values: NDArray[numpy.float32], direction: PyOpenColorIO.TransformDirection) -> Outcome[NDArray[numpy.float32]]:
            transform = PyOpenColorIO.ColorSpaceTransform(src=file.colorspace, dst=PyOpenColorIO.ROLE_SCENE_LINEAR, direction=direction)
            return converted(config, transform, values) if values.shape[2] in {3, 4} else Ok(values)

        return (
            moved(file.pixels, PyOpenColorIO.TRANSFORM_DIR_FORWARD)
            .bind(lambda values: fitted(values, (width, height), exact=True))
            .bind(lambda values: moved(values, PyOpenColorIO.TRANSFORM_DIR_INVERSE))
        )

    def proxy(row: Format, file: ImageFile, width: int, height: int) -> Outcome[str]:
        target = source.with_stem(f"{source.stem}.{width}x{height}")
        depth = row.depths[-1] if image.is_float else Depth.UINT8
        return (
            linear(file, width, height)
            .bind(lambda values: ImageFile(pixels=values, colorspace=file.colorspace, header=file.header).written(target, Storage(depth=depth), {}, config))
            .bind(lambda _: catch(image.__setitem__, exception=TypeError)(key, str(source)).map_error(partial(Fault.of, HostReason.REFUSED, image)))
            .bind(lambda _: written(image, ("filepath",), str(target)).map(lambda _: str(target)))
        )

    return Format.of(source).bind(
        lambda row: read_file(source, config).bind(
            lambda file: downscale.fitted(file.pixels.shape[1], file.pixels.shape[0]).map(lambda size: proxy(row, file, *size).map(Some)).default_value(Ok(NOTHING))
        )
    )


def restored(image: bpy.types.Image, namespace: str) -> Outcome[None]:
    """Points image back at its stored source path and removes the proxy property."""
    key = identifier(namespace, "proxy")
    return (
        option
        .of_optional(try_downcast(str, image.get(key)))
        .map(lambda source: written(image, ("filepath",), source).bind(lambda _: catch(image.pop, exception=KeyError)(key).map_error(partial(Fault.of, HostReason.REFUSED, image))).map(lambda _: None))
        .default_value(Ok(None))
    )


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["LongestSide", "Scaled", "proxied", "restored"]
