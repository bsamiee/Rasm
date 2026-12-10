"""Compare Darkroom's installed renders at RGB8 and HALF storage precision."""

from argparse import ArgumentParser
from importlib import import_module
from os import environ
from pathlib import Path
from shutil import copyfile
from sys import stdout
from tempfile import mkdtemp

import numpy as np
from numpy.typing import NDArray
from PIL import Image

# --- [TYPES] ----------------------------------------------------------------------------

type StoredPixels = NDArray[np.uint8 | np.float16]

# --- [CONSTANTS] ------------------------------------------------------------------------

_OPENEXR = import_module("OpenEXR")
_WIDTH = 80
_HEIGHT = 64
_RGB = "RGB"
_RGB8 = np.iinfo(np.uint8)
_NATIVE_SAMPLE = np.dtype("<f4")
_PNG_IHDR_SAMPLE_OFFSET = 24
_PNG_TRUECOLOR = 2

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REFERENCES]


def _stripes(phase: float, /) -> NDArray[np.uint8]:
    """Integrate the opaque, sRGB-encoded sine over each pixel before quantizing."""
    nodes, weights = np.polynomial.legendre.leggauss(32)
    centers = _HEIGHT / 2 - (np.arange(_HEIGHT, dtype=np.float64) + 0.5)
    wavelength = min(_WIDTH, _HEIGHT) / 4
    cycles = phase + (centers[:, None] + nodes / 2) / wavelength
    light = np.square(np.sin(np.pi * cycles))
    signal = np.where(light <= 0.0031308, light * 12.92, 1.055 * np.power(light, 1 / 2.4) - 0.055)
    codes = np.rint((signal @ weights) * (_RGB8.max / 2)).astype(np.uint8)
    return np.broadcast_to(codes[:, None, None], (_HEIGHT, _WIDTH, len(_RGB)))


def _native_half(path: Path, /) -> NDArray[np.float16]:
    data = path.read_bytes()
    np.testing.assert_equal(len(data), _HEIGHT * _WIDTH * 4 * _NATIVE_SAMPLE.itemsize, err_msg=f"{path} Rhino RGBA byte count")
    rgba = np.frombuffer(data, dtype=_NATIVE_SAMPLE).reshape(_HEIGHT, _WIDTH, 4)
    rgb, alpha = rgba[..., :3], rgba[..., 3:]
    invalid = ~np.isfinite(alpha) | (alpha < 0) | (alpha > 1)
    if invalid.any():
        y, x, _ = np.argwhere(invalid)[0]
        raise AssertionError(f"{path} alpha at ({x}, {y}) expected [0, 1], actual {alpha[y, x, 0]:.9g}")
    straight = np.divide(rgb, np.where(alpha > 0, alpha, 1))
    return np.asarray(straight, dtype=np.float16)


# --- [DECODING]


def _formed(path: Path, /) -> NDArray[np.uint8]:
    with path.open("rb") as stream:
        stream.seek(_PNG_IHDR_SAMPLE_OFFSET)
        np.testing.assert_equal(tuple(stream.read(2)), (_RGB8.bits, _PNG_TRUECOLOR), err_msg=f"{path} PNG bit depth and color type")
        with Image.open(stream, formats=["PNG"]) as image:
            np.testing.assert_equal((image.size, image.mode), ((_WIDTH, _HEIGHT), _RGB), err_msg=str(path))
            np.testing.assert_equal("transparency" in image.info, desired=False, err_msg=f"{path} PNG has a transparent color")
            return np.asarray(image, dtype=np.uint8)


def _linear(path: Path, /) -> NDArray[np.float16]:
    with _OPENEXR.File(str(path), separate_channels=True) as image:
        np.testing.assert_equal(len(image.parts), 1, err_msg=f"{path} part count")
        header = image.header()
        window = ((0, 0), (_WIDTH - 1, _HEIGHT - 1))
        for name in ("dataWindow", "displayWindow"):
            np.testing.assert_array_equal(header[name], window, err_msg=f"{path} {name}")
        np.testing.assert_equal(header["compression"], _OPENEXR.ZIP_COMPRESSION, err_msg=f"{path} compression")
        np.testing.assert_equal(header.get("colorInteropID"), "lin_rec709_scene", err_msg=f"{path} color space")
        channels = image.channels()
        np.testing.assert_equal(sorted(channels), sorted(_RGB), err_msg=f"{path} channels")
        for name in _RGB:
            channel = channels[name]
            np.testing.assert_equal((channel.xSampling, channel.ySampling), (1, 1), err_msg=f"{path} {name} channel sampling")
            np.testing.assert_equal(channel.pixels.dtype, np.dtype(np.float16), err_msg=f"{path} {name} channel storage")
        pixels = tuple(np.asarray(channels[name].pixels, dtype=np.float16) for name in _RGB)
    return np.stack(pixels, axis=-1)


# --- [COMPARISON]


def _failure_images(path: Path, artifacts: Path, expected: StoredPixels, difference: NDArray[np.float32], /) -> Path:
    artifacts.mkdir(parents=True, exist_ok=True)
    folder = Path(mkdtemp(prefix=f"{path.stem}-", dir=artifacts))
    copyfile(path, folder / f"actual{path.suffix}")
    if expected.dtype == np.dtype(np.uint8):
        Image.fromarray(expected).save(folder / "expected.png")
        Image.fromarray(difference.astype(np.uint8)).save(folder / "difference.png")
    else:
        header = {"compression": _OPENEXR.ZIP_COMPRESSION}
        for name, pixels in (("expected", expected), ("difference", difference)):
            with _OPENEXR.File(header, {_RGB: np.ascontiguousarray(pixels)}) as image:
                image.write(str(folder / f"{name}.exr"))
    return folder


def _verify(path: Path, artifacts: Path, expected: StoredPixels, actual: StoredPixels, context: str, /) -> None:
    valid = np.isfinite(actual) & np.isfinite(expected)
    failed = ~valid | (actual != expected)
    changed = int(np.count_nonzero(np.any(failed, axis=2)))
    if changed:
        difference = np.abs(np.subtract(actual, expected, dtype=np.float32, where=valid, out=np.full(actual.shape, np.inf, dtype=np.float32)))
        y, x, channel = np.unravel_index(difference.argmax(), difference.shape)
        folder = _failure_images(path, artifacts, expected, difference)
        raise AssertionError(
            f"{path} {context}, changed pixels {changed}/{actual.shape[0] * actual.shape[1]} (allowed 0). "
            f"Worst ({x}, {y}) {_RGB[channel]}, expected {expected[y, x, channel]:.9g}, actual {actual[y, x, channel]:.9g}, "
            f"difference {difference[y, x, channel]:.9g} (allowed 0). Expected, actual and absolute difference in {folder}"
        )


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main() -> None:
    parser = ArgumentParser()
    parser.add_argument("--frame", action="append", nargs=4, required=True, metavar=("PNG", "EXR", "RHINO_RGBA", "PHASE"))
    parser.add_argument("--artifacts", type=Path, default=Path(environ.get("ARTIFACTS_DIR", ".artifacts")) / "rhino" / "Darkroom.Installed.Tests")
    args = parser.parse_args()
    for png, exr, reference, phase in args.frame:
        png_path, exr_path, native_path = Path(png), Path(exr), Path(reference)
        _verify(png_path, args.artifacts, _stripes(float(phase)), _formed(png_path), f"RGB8 stripe at phase {phase} cycles")
        expected = _native_half(native_path)
        _verify(exr_path, args.artifacts, expected, _linear(exr_path), f"HALF beauty from {native_path.name}")
        assert np.any(expected != expected[:, :1, :]), f"{native_path} scene-linear beauty has no horizontal contrast across the sphere"
        stdout.write(f"{png_path.name} phase {phase} cycles, exact RGB8. {exr_path.name} exact HALF RGB ZIP against {native_path.name}.\n")


if __name__ == "__main__":
    _main()
