"""Compare Darkroom's installed renders at RGB8 and HALF storage precision."""

from argparse import ArgumentParser
from collections import deque
from collections.abc import Callable
from functools import partial
from importlib import import_module
from itertools import starmap
from pathlib import Path
from shutil import copyfile
from sys import stdout
from tempfile import mkdtemp

import numpy
from numpy.typing import NDArray
from PIL import Image

# --- [TYPES] ----------------------------------------------------------------------------

type StoredPixels = NDArray[numpy.uint8 | numpy.float16]

# --- [CONSTANTS] ------------------------------------------------------------------------

_OPENEXR = import_module("OpenEXR")
_WIDTH = 80
_HEIGHT = 64
_RGB = "RGB"
_RGB8 = numpy.iinfo(numpy.uint8)
_NATIVE_SAMPLE = numpy.dtype("<f4")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _verify(artifacts: Path, write: Callable[[Path, NDArray[numpy.generic]], None], path: Path, expected: StoredPixels, actual: StoredPixels, context: str, /) -> None:
    valid = numpy.isfinite(actual) & numpy.isfinite(expected)
    changed = int(numpy.count_nonzero(numpy.any(~valid | (actual != expected), axis=2)))
    match changed:
        case 0:
            pass
        case _:
            difference = numpy.abs(numpy.subtract(actual, expected, dtype=numpy.float32, where=valid, out=numpy.full(actual.shape, numpy.inf, dtype=numpy.float32)))
            y, x, channel = numpy.unravel_index(difference.argmax(), difference.shape)
            artifacts.mkdir(parents=True, exist_ok=True)
            folder = Path(mkdtemp(prefix=f"{path.stem}-", dir=artifacts))
            copyfile(path, folder / f"actual{path.suffix}")
            write(folder / f"expected{path.suffix}", expected)
            write(folder / f"difference{path.suffix}", difference)
            raise AssertionError(
                f"{path} {context}, changed pixels {changed}/{actual.shape[0] * actual.shape[1]} (allowed 0). "
                f"Worst ({x}, {y}) {_RGB[channel]}, expected {expected[y, x, channel]:.9g}, actual {actual[y, x, channel]:.9g}, "
                f"difference {difference[y, x, channel]:.9g} (allowed 0). Expected, actual and absolute difference in {folder}"
            )


# --- [COMPOSITION] ----------------------------------------------------------------------


def _verify_frame(artifacts: Path, png: str, exr: str, reference: str, phase: str, /) -> None:
    png_path, exr_path, native_path = Path(png), Path(exr), Path(reference)
    nodes, weights = numpy.polynomial.legendre.leggauss(32)
    centers = _HEIGHT / 2 - (numpy.arange(_HEIGHT, dtype=numpy.float64) + 0.5)
    light = numpy.square(numpy.sin(numpy.pi * (float(phase) + (centers[:, None] + nodes / 2) / (min(_WIDTH, _HEIGHT) / 4))))
    signal = numpy.where(light <= 0.0031308, light * 12.92, 1.055 * numpy.power(light, 1 / 2.4) - 0.055)
    stripes = numpy.broadcast_to(numpy.rint((signal @ weights) * (_RGB8.max / 2)).astype(numpy.uint8)[:, None, None], (_HEIGHT, _WIDTH, len(_RGB)))
    with Image.open(png_path, formats=["PNG"]) as image:
        numpy.testing.assert_equal((image.size, image.mode, image.tile[0].args), ((_WIDTH, _HEIGHT), _RGB, _RGB), err_msg=f"{png_path} size, mode, and 8-bit truecolor storage")
        numpy.testing.assert_equal("transparency" in image.info, desired=False, err_msg=f"{png_path} PNG has a transparent color")
        formed = numpy.asarray(image, dtype=numpy.uint8)
    _verify(artifacts, lambda target, pixels: Image.fromarray(pixels.astype(numpy.uint8)).save(target), png_path, stripes, formed, f"RGB8 stripe at phase {phase} cycles")
    data = native_path.read_bytes()
    numpy.testing.assert_equal(len(data), _HEIGHT * _WIDTH * 4 * _NATIVE_SAMPLE.itemsize, err_msg=f"{native_path} Rhino RGBA byte count")
    rgba = numpy.frombuffer(data, dtype=_NATIVE_SAMPLE).reshape(_HEIGHT, _WIDTH, 4)
    rgb, alpha = rgba[..., :3], rgba[..., 3:]
    invalid = ~numpy.isfinite(alpha) | (alpha < 0) | (alpha > 1)
    y, x, _ = numpy.unravel_index(invalid.argmax(), invalid.shape)
    assert not invalid.any(), f"{native_path} alpha at ({x}, {y}) expected [0, 1], actual {alpha[y, x, 0]:.9g}"
    expected = numpy.asarray(numpy.divide(rgb, numpy.where(alpha > 0, alpha, 1)), dtype=numpy.float16)
    with _OPENEXR.File(str(exr_path), separate_channels=True) as image:
        numpy.testing.assert_equal(len(image.parts), 1, err_msg=f"{exr_path} part count")
        header = image.header()
        window = ((0, 0), (_WIDTH - 1, _HEIGHT - 1))
        numpy.testing.assert_array_equal([header["dataWindow"], header["displayWindow"]], [window, window], err_msg=f"{exr_path} data/display windows")
        numpy.testing.assert_equal(header["compression"], _OPENEXR.ZIP_COMPRESSION, err_msg=f"{exr_path} compression")
        numpy.testing.assert_equal(header.get("colorInteropID"), "lin_rec709_scene", err_msg=f"{exr_path} color space")
        channels = image.channels()
        numpy.testing.assert_equal(sorted(channels), sorted(_RGB), err_msg=f"{exr_path} channels")
        ordered = tuple(channels[name] for name in _RGB)
        numpy.testing.assert_equal(tuple((channel.xSampling, channel.ySampling) for channel in ordered), ((1, 1),) * len(ordered), err_msg=f"{exr_path} RGB sampling")
        numpy.testing.assert_equal(tuple(channel.pixels.dtype for channel in ordered), (numpy.dtype(numpy.float16),) * len(ordered), err_msg=f"{exr_path} RGB storage")
        linear = numpy.stack(tuple(numpy.asarray(channel.pixels, dtype=numpy.float16) for channel in ordered), axis=-1)
    _verify(
        artifacts,
        lambda target, pixels: _OPENEXR.File({"compression": _OPENEXR.ZIP_COMPRESSION}, {_RGB: numpy.ascontiguousarray(pixels)}).write(str(target)),
        exr_path,
        expected,
        linear,
        f"HALF beauty from {native_path.name}",
    )
    assert numpy.any(expected != expected[:, :1, :]), f"{native_path} scene-linear beauty has no horizontal contrast across the sphere"
    stdout.write(f"{png_path.name} phase {phase} cycles, exact RGB8. {exr_path.name} exact HALF RGB ZIP against {native_path.name}.\n")


def _main() -> None:
    parser = ArgumentParser()
    parser.add_argument("--frame", action="append", nargs=4, required=True, metavar=("PNG", "EXR", "RHINO_RGBA", "PHASE"))
    parser.add_argument("--artifacts", type=Path, required=True)
    args = parser.parse_args()
    deque(starmap(partial(_verify_frame, args.artifacts), args.frame), maxlen=0)


if __name__ == "__main__":
    _main()
