"""Compare Darkroom's installed renders at RGB8 and HALF storage precision."""

from argparse import ArgumentParser
from collections.abc import Callable
from math import prod
from pathlib import Path
from shutil import copyfile
from sys import stdout
from tempfile import mkdtemp

import numpy
from numpy.typing import NDArray
import OpenEXR
from PIL import Image

# --- [CONSTANTS] ------------------------------------------------------------------------

_RGB = "RGB"
_NATIVE_SAMPLE = numpy.dtype(numpy.float32)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _verify[S: (numpy.uint8, numpy.float16)](artifacts: Path, write: Callable[[Path, NDArray[S | numpy.float32]], None], path: Path, expected: NDArray[S], actual: NDArray[S], context: str, /) -> None:
    finite = numpy.isfinite(actual)
    changed = numpy.any(~finite | (actual != expected), axis=-1)
    if changed.any():
        difference = numpy.full_like(actual, numpy.inf, dtype=numpy.float32)
        numpy.subtract(actual, expected, dtype=numpy.float32, where=finite & numpy.isfinite(expected), out=difference)
        numpy.abs(difference, out=difference)
        y, x, channel = numpy.unravel_index(difference.argmax(), difference.shape)
        artifacts.mkdir(parents=True, exist_ok=True)
        folder = Path(mkdtemp(prefix=f"{path.stem}-", dir=artifacts))
        copyfile(path, folder / f"actual{path.suffix}")
        write(folder / f"expected{path.suffix}", expected)
        write(folder / f"difference{path.suffix}", difference)
        raise AssertionError(
            f"{path} {context}, changed pixels {numpy.count_nonzero(changed)}/{changed.size} (allowed 0). "
            f"Worst ({x}, {y}) {_RGB[channel]}, expected {expected[y, x, channel]:.9g}, actual {actual[y, x, channel]:.9g}, "
            f"difference {difference[y, x, channel]:.9g} (allowed 0). Expected, actual and absolute difference in {folder}"
        )


# --- [COMPOSITION] ----------------------------------------------------------------------


def _verify_frame(artifacts: Path, png_path: Path, exr_path: Path, native_path: Path, phase: float, /) -> str:
    with Image.open(png_path, formats=["PNG"]) as image:
        numpy.testing.assert_equal((image.size, image.mode, image.tile[0].args), ((80, 64), _RGB, _RGB), err_msg=f"{png_path} size, mode, and 8-bit truecolor storage")
        numpy.testing.assert_equal("transparency" in image.info, desired=False, err_msg=f"{png_path} PNG has a transparent color")
        formed = numpy.asarray(image, dtype=numpy.uint8)
    height, width, components = formed.shape
    nodes, weights = numpy.polynomial.legendre.leggauss(32)
    centers = height / 2 - (numpy.arange(height, dtype=numpy.float64) + 0.5)
    light = numpy.square(numpy.sin(numpy.pi * (phase + (centers[:, None] + nodes / 2) / (min(width, height) / 4))))
    signal = numpy.where(light <= 0.0031308, light * 12.92, 1.055 * numpy.power(light, 1 / 2.4) - 0.055)
    stripes = numpy.broadcast_to(numpy.rint((signal @ weights) * (numpy.iinfo(numpy.uint8).max / 2)).astype(numpy.uint8)[:, None, None], formed.shape)
    _verify(artifacts, lambda target, pixels: Image.fromarray(pixels.astype(numpy.uint8, copy=False)).save(target), png_path, stripes, formed, f"RGB8 stripe at phase {phase} cycles")
    native_shape = height, width, components + 1
    data = native_path.read_bytes()
    numpy.testing.assert_equal(len(data), prod(native_shape) * _NATIVE_SAMPLE.itemsize, err_msg=f"{native_path} Rhino RGBA byte count")
    rgb, alpha = numpy.split(numpy.frombuffer(data, dtype=_NATIVE_SAMPLE).reshape(native_shape), (components,), axis=-1)
    invalid = ~((alpha >= 0) & (alpha <= 1))
    if invalid.any():
        y, x, _ = numpy.unravel_index(invalid.argmax(), invalid.shape)
        raise AssertionError(f"{native_path} alpha at ({x}, {y}) expected [0, 1], actual {alpha[y, x, 0]:.9g}")
    expected = (rgb / numpy.where(alpha > 0, alpha, 1)).astype(numpy.float16)
    with OpenEXR.File(str(exr_path), separate_channels=True) as image:
        numpy.testing.assert_equal(len(image.parts), 1, err_msg=f"{exr_path} part count")
        header = image.header()
        window = ((0, 0), (width - 1, height - 1))
        numpy.testing.assert_array_equal([header["dataWindow"], header["displayWindow"]], [window, window], err_msg=f"{exr_path} data/display windows")
        numpy.testing.assert_equal(header["compression"], OpenEXR.ZIP_COMPRESSION, err_msg=f"{exr_path} compression")
        numpy.testing.assert_equal(header.get("colorInteropID"), "lin_rec709_scene", err_msg=f"{exr_path} color space")
        channels = image.channels()
        numpy.testing.assert_equal(channels.keys(), set(_RGB), err_msg=f"{exr_path} channels")
        ordered = tuple(channels[name] for name in _RGB)
        numpy.testing.assert_equal(
            tuple((channel.xSampling, channel.ySampling, channel.type()) for channel in ordered), ((1, 1, OpenEXR.HALF),) * len(ordered), err_msg=f"{exr_path} RGB sampling and storage"
        )
        linear = numpy.stack(tuple(channel.pixels for channel in ordered), axis=-1)
    _verify(
        artifacts,
        lambda target, pixels: OpenEXR.File({"compression": OpenEXR.ZIP_COMPRESSION}, {_RGB: numpy.ascontiguousarray(pixels)}).write(str(target)),
        exr_path,
        expected,
        linear,
        f"HALF beauty from {native_path.name}",
    )
    assert numpy.any(expected != expected[:, :1, :]), f"{native_path} scene-linear beauty has no horizontal contrast across the sphere"
    return f"{png_path.name} phase {phase} cycles, exact RGB8. {exr_path.name} exact HALF RGB ZIP against {native_path.name}.\n"


def _main() -> None:
    parser = ArgumentParser()
    parser.add_argument("--frame", action="append", nargs=4, required=True, metavar=("PNG", "EXR", "RHINO_RGBA", "PHASE"))
    parser.add_argument("--artifacts", type=Path, required=True)
    args = parser.parse_args()
    stdout.writelines(_verify_frame(args.artifacts, Path(png), Path(exr), Path(native), float(phase)) for png, exr, native, phase in args.frame)


if __name__ == "__main__":
    _main()
