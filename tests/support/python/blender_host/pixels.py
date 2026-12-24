"""Scene-linear OpenImageIO EXR readback and diagnostic pixel closeness assertions with `.npz` failure dumps."""

from collections.abc import Callable
from contextlib import closing
from math import inf, isfinite
from pathlib import Path
import re

import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

# --- [VALUES] ---------------------------------------------------------------------------

_SAFE_LABEL = re.compile(r"[^A-Za-z0-9_.-]+")
_EXR_FORMAT = "openexr"

# --- [OPERATIONS] -----------------------------------------------------------------------


def safe_label(text: str, /, *, separator: str, fallback: str, limit: int | None = None) -> str:
    """Replaces characters outside `[A-Za-z0-9_.-]` with `separator`, strips edges, applies an optional length limit, and falls back to `fallback`."""
    cleaned = _SAFE_LABEL.sub(separator, text).strip(separator)
    return (cleaned[:limit] if limit is not None else cleaned) or fallback


def image_handle[T](open_image: Callable[[str], T | None], filename: str, location: str, /) -> T:
    """Opens an OpenImageIO reader or writer for `filename`.

    Returns:
        The handle `open_image` creates.

    Raises:
        OSError: When OpenImageIO provides no handle, naming `location` and its reason.
    """
    match open_image(filename):
        case None:
            raise OSError(f"{location}: {OpenImageIO.geterror()}")
        case image:
            return image


def read_exr(path: Path, /, *, subimage: int = 0) -> NDArray[numpy.float32]:
    """Reads a float32 image array from an OpenEXR file via OpenImageIO.

    Returns:
        Top-first data window of shape `(height, width, channels)` in OpenImageIO channel order.

    Raises:
        OSError: When OpenImageIO cannot read `subimage` of `path`.
    """
    location = f"{path} subimage {subimage}"
    with closing(image_handle(OpenImageIO.ImageInput.open, str(path), location)) as image:
        if (format_name := image.format_name()) != _EXR_FORMAT:
            raise OSError(f"{location}: expected OpenEXR, found {format_name}")
        if not image.seek_subimage(subimage, 0):
            raise OSError(f"{location}: {image.geterror() or 'subimage unavailable'}")
        spec = image.spec()
        if spec.deep or spec.depth != 1:
            raise OSError(f"{location}: expected a flat 2D image")
        pixels = image.read_image(subimage, 0, 0, spec.nchannels, OpenImageIO.FLOAT)
        if pixels is None:
            raise OSError(f"{location}: {image.geterror()}")
        return numpy.asarray(pixels, dtype=numpy.float32)


def write_exr(path: Path, pixels: NDArray[numpy.float32], /) -> None:
    """Writes top-first float32 pixels as an OpenEXR image."""
    match pixels.shape:
        case height, width, channels if pixels.size:
            pass
        case _:
            raise ValueError(f"Expected nonempty height x width x channels pixels, got {pixels.shape}")
    filename = str(path)
    output = image_handle(OpenImageIO.ImageOutput.create, filename, filename)
    if (format_name := output.format_name()) != _EXR_FORMAT:
        raise OSError(f"{path}: expected OpenEXR, found {format_name}")
    spec = OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT)
    if (digits := len(str(channels - 1))) > 1:
        extras = spec.alpha_channel + 1
        spec.channelnames = (*spec.channelnames[:extras], *(f"channel{index:0{digits}d}" for index in range(extras, channels)))
    if not output.open(filename, spec):
        raise OSError(f"{path}: {output.geterror()}")
    try:
        if not output.write_image(numpy.ascontiguousarray(pixels, dtype=numpy.float32)):
            raise OSError(f"{path}: {output.geterror()}")
    finally:
        closed = output.close()
    if not closed:
        raise OSError(f"{path}: {output.geterror() or 'could not finalize EXR'}")


def pixel_at(image: NDArray[numpy.float32], x: int, y: int, /) -> tuple[float, ...]:
    """Reads one pixel at bottom-left Blender coordinate `(x, y)` from a top-first image array."""
    match image.shape:
        case (height, width) | (height, width, _) if 0 <= x < width and 0 <= y < height:
            return tuple(map(float, numpy.atleast_1d(image[height - 1 - y, x])))
        case (height, width) | (height, width, _):
            raise IndexError(f"Pixel ({x}, {y}) is outside an image of size {width} x {height}")
        case _:
            raise ValueError(f"Expected a 2D image with optional channels, got {image.shape}")


def assert_pixels_close(
    actual: NDArray[numpy.float32 | numpy.float64], expected: NDArray[numpy.float32 | numpy.float64], /, *, rtol: float = 0.0, atol: float = 1e-4, artifacts: Path | None = None, label: str = "pixels"
) -> None:
    """Asserts finite agreement within the expected sample's tolerance and records failures in an optional `.npz`."""
    if actual is expected:
        pytest.fail(f"{label}: actual and expected reference the same array object", pytrace=False)
    if actual.shape != expected.shape:
        pytest.fail(f"{label}: shape mismatch: got {actual.shape}, want {expected.shape}", pytrace=False)
    if not (isfinite(rtol) and isfinite(atol) and rtol >= 0 and atol >= 0):
        pytest.fail(f"{label}: expected finite nonnegative tolerances, got rtol={rtol}, atol={atol}", pytrace=False)

    got, want = numpy.asarray(actual), numpy.asarray(expected)
    with numpy.errstate(invalid="ignore", over="ignore", under="ignore"):
        diff = numpy.asarray(numpy.subtract(got, want, dtype=numpy.float64))
        abs_diff = numpy.abs(diff)
        finite_samples = numpy.isfinite(got) & numpy.isfinite(want)
        limit = atol + rtol * numpy.abs(want.astype(numpy.float64, copy=False)) if rtol else atol
        outside = numpy.asarray(~finite_samples | (abs_diff > limit))
        if rtol and numpy.any(overflow := finite_samples & numpy.isinf(abs_diff) & numpy.isinf(limit)):
            half_got = numpy.multiply(got[overflow], 0.5, dtype=numpy.float64)
            half_want = numpy.multiply(want[overflow], 0.5, dtype=numpy.float64)
            outside[overflow] = numpy.abs(half_got - half_want) > atol * 0.5 + rtol * numpy.abs(half_want)
    bad_count = int(numpy.count_nonzero(outside))
    if not bad_count:
        return

    finite = numpy.isfinite(abs_diff)
    nonfinite_failures = outside & ~finite
    worst_flat = numpy.argmax(nonfinite_failures) if numpy.any(nonfinite_failures) else numpy.argmax(numpy.where(outside, abs_diff, -inf))
    worst = tuple(map(int, numpy.unravel_index(worst_flat, got.shape)))
    max_abs = float(numpy.max(abs_diff, where=finite, initial=0.0)) if numpy.any(finite) else float("nan")
    with numpy.errstate(under="ignore"):
        mean_abs = max_abs * float(numpy.mean(abs_diff / max_abs, where=finite)) if max_abs > 0 else max_abs

    lines = [
        f"{label}: pixel mismatch ({bad_count}/{got.size} elements outside rtol={rtol}, atol={atol})",
        f"  shape: {got.shape}",
        f"  worst index: {worst} (got={float(got[worst])!r}, want={float(want[worst])!r}, diff={float(diff[worst])!r})",
        f"  max_abs={max_abs:.6g}, mean_abs={mean_abs:.6g}",
    ]
    if artifacts is not None:
        slug = safe_label(label, separator="-", fallback="pixels")
        dump = artifacts / f"{slug}-failure.npz"
        try:
            artifacts.mkdir(parents=True, exist_ok=True)
            numpy.savez_compressed(dump, actual=got, expected=want, diff=diff, worst_index=numpy.asarray(worst, dtype=numpy.int64), outside_tolerance=outside, rtol=rtol, atol=atol)
        except OSError as error:
            lines.append(f"  could not write evidence to {dump}: {error}")
        else:
            lines.append(f"  evidence: {dump}")
    pytest.fail("\n".join(lines), pytrace=False)


def assert_non_black(pixels: NDArray[numpy.float32], /, *, min_mean: float = 1e-4, label: str = "frame") -> None:
    """Asserts that rendered linear pixels are finite and non-degenerate (rejects empty/black renders)."""
    match pixels.shape:
        case (_, _, channels) if channels >= 3 and pixels.size:
            if not numpy.all(numpy.isfinite(pixels)):
                pytest.fail(f"{label}: rendered frame contains non-finite values", pytrace=False)
            mean_rgb = float(pixels[..., :3].mean(dtype=numpy.float64))
            if mean_rgb < min_mean:
                pytest.fail(f"{label}: rendered frame is black/degenerate (mean RGB {mean_rgb:.6g} < {min_mean:.6g})", pytrace=False)
        case _:
            pytest.fail(f"{label}: expected a nonempty RGB(A) image, got {pixels.shape}", pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assert_non_black", "assert_pixels_close", "image_handle", "pixel_at", "read_exr", "write_exr"]
