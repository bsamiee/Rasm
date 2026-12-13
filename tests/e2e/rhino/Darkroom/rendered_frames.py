"""Compare Darkroom's installed renders at RGB8 and HALF storage precision."""

from argparse import ArgumentParser
from collections import deque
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
_PNG_IHDR_SAMPLE_OFFSET = 24
_PNG_TRUECOLOR = 2

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REFERENCES]


def _stripes(phase: float, /) -> NDArray[numpy.uint8]:
    """Integrate the opaque, sRGB-encoded sine over each pixel before quantizing."""
    nodes, weights = numpy.polynomial.legendre.leggauss(32)
    centers = _HEIGHT / 2 - (numpy.arange(_HEIGHT, dtype=numpy.float64) + 0.5)
    wavelength = min(_WIDTH, _HEIGHT) / 4
    cycles = phase + (centers[:, None] + nodes / 2) / wavelength
    light = numpy.square(numpy.sin(numpy.pi * cycles))
    signal = numpy.where(light <= 0.0031308, light * 12.92, 1.055 * numpy.power(light, 1 / 2.4) - 0.055)
    codes = numpy.rint((signal @ weights) * (_RGB8.max / 2)).astype(numpy.uint8)
    return numpy.broadcast_to(codes[:, None, None], (_HEIGHT, _WIDTH, len(_RGB)))


def _native_half(path: Path, /) -> NDArray[numpy.float16]:
    data = path.read_bytes()
    numpy.testing.assert_equal(len(data), _HEIGHT * _WIDTH * 4 * _NATIVE_SAMPLE.itemsize, err_msg=f"{path} Rhino RGBA byte count")
    rgba = numpy.frombuffer(data, dtype=_NATIVE_SAMPLE).reshape(_HEIGHT, _WIDTH, 4)
    rgb, alpha = rgba[..., :3], rgba[..., 3:]
    invalid = ~numpy.isfinite(alpha) | (alpha < 0) | (alpha > 1)
    match bool(invalid.any()):
        case True:
            y, x, _ = numpy.argwhere(invalid)[0]
            raise AssertionError(f"{path} alpha at ({x}, {y}) expected [0, 1], actual {alpha[y, x, 0]:.9g}")
        case False:
            pass
    straight = numpy.divide(rgb, numpy.where(alpha > 0, alpha, 1))
    return numpy.asarray(straight, dtype=numpy.float16)


# --- [DECODING]


def _formed(path: Path, /) -> NDArray[numpy.uint8]:
    with path.open("rb") as stream:
        stream.seek(_PNG_IHDR_SAMPLE_OFFSET)
        numpy.testing.assert_equal(tuple(stream.read(2)), (_RGB8.bits, _PNG_TRUECOLOR), err_msg=f"{path} PNG bit depth and color type")
        with Image.open(stream, formats=["PNG"]) as image:
            numpy.testing.assert_equal((image.size, image.mode), ((_WIDTH, _HEIGHT), _RGB), err_msg=str(path))
            numpy.testing.assert_equal("transparency" in image.info, desired=False, err_msg=f"{path} PNG has a transparent color")
            return numpy.asarray(image, dtype=numpy.uint8)


def _linear(path: Path, /) -> NDArray[numpy.float16]:
    with _OPENEXR.File(str(path), separate_channels=True) as image:
        numpy.testing.assert_equal(len(image.parts), 1, err_msg=f"{path} part count")
        header = image.header()
        window = ((0, 0), (_WIDTH - 1, _HEIGHT - 1))
        names = ("dataWindow", "displayWindow")
        numpy.testing.assert_array_equal([header[name] for name in names], [window, window], err_msg=f"{path} data/display windows")
        numpy.testing.assert_equal(header["compression"], _OPENEXR.ZIP_COMPRESSION, err_msg=f"{path} compression")
        numpy.testing.assert_equal(header.get("colorInteropID"), "lin_rec709_scene", err_msg=f"{path} color space")
        channels = image.channels()
        numpy.testing.assert_equal(sorted(channels), sorted(_RGB), err_msg=f"{path} channels")
        ordered = tuple(channels[name] for name in _RGB)
        numpy.testing.assert_equal(tuple((channel.xSampling, channel.ySampling) for channel in ordered), ((1, 1),) * len(ordered), err_msg=f"{path} RGB sampling")
        numpy.testing.assert_equal(tuple(channel.pixels.dtype for channel in ordered), (numpy.dtype(numpy.float16),) * len(ordered), err_msg=f"{path} RGB storage")
        pixels = tuple(numpy.asarray(channel.pixels, dtype=numpy.float16) for channel in ordered)
    return numpy.stack(pixels, axis=-1)


# --- [COMPARISON]


def _failure_images(path: Path, artifacts: Path, expected: StoredPixels, difference: NDArray[numpy.float32], /) -> Path:
    artifacts.mkdir(parents=True, exist_ok=True)
    folder = Path(mkdtemp(prefix=f"{path.stem}-", dir=artifacts))
    copyfile(path, folder / f"actual{path.suffix}")
    match expected.dtype.type:
        case numpy.uint8:
            Image.fromarray(expected).save(folder / "expected.png")
            Image.fromarray(difference.astype(numpy.uint8)).save(folder / "difference.png")
        case _:
            header = {"compression": _OPENEXR.ZIP_COMPRESSION}

            def write(name: str, pixels: NDArray[numpy.float16 | numpy.float32], /) -> None:
                with _OPENEXR.File(header, {_RGB: numpy.ascontiguousarray(pixels)}) as image:
                    image.write(str(folder / f"{name}.exr"))

            write("expected", numpy.asarray(expected, dtype=numpy.float16))
            write("difference", difference)
    return folder


def _verify(path: Path, artifacts: Path, expected: StoredPixels, actual: StoredPixels, context: str, /) -> None:
    valid = numpy.isfinite(actual) & numpy.isfinite(expected)
    failed = ~valid | (actual != expected)
    changed = int(numpy.count_nonzero(numpy.any(failed, axis=2)))
    match changed:
        case 0:
            return
        case _:
            pass
    difference = numpy.abs(numpy.subtract(actual, expected, dtype=numpy.float32, where=valid, out=numpy.full(actual.shape, numpy.inf, dtype=numpy.float32)))
    y, x, channel = numpy.unravel_index(difference.argmax(), difference.shape)
    folder = _failure_images(path, artifacts, expected, difference)
    raise AssertionError(
        f"{path} {context}, changed pixels {changed}/{actual.shape[0] * actual.shape[1]} (allowed 0). "
        f"Worst ({x}, {y}) {_RGB[channel]}, expected {expected[y, x, channel]:.9g}, actual {actual[y, x, channel]:.9g}, "
        f"difference {difference[y, x, channel]:.9g} (allowed 0). Expected, actual and absolute difference in {folder}"
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


def _verify_frame(artifacts: Path, png: str, exr: str, reference: str, phase: str, /) -> None:
    png_path, exr_path, native_path = Path(png), Path(exr), Path(reference)
    _verify(png_path, artifacts, _stripes(float(phase)), _formed(png_path), f"RGB8 stripe at phase {phase} cycles")
    expected = _native_half(native_path)
    _verify(exr_path, artifacts, expected, _linear(exr_path), f"HALF beauty from {native_path.name}")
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
