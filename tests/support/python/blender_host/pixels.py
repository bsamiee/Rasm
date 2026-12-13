"""Scene-linear OpenImageIO EXR readback and diagnostic pixel closeness assertions with `.npz` failure dumps."""

from contextlib import closing
from pathlib import Path
import re

from expression import option, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

# --- [CONSTANTS] ------------------------------------------------------------------------

_SAFE_LABEL = re.compile(r"[^A-Za-z0-9_.-]+")

# --- [OPERATIONS] -----------------------------------------------------------------------


def read_exr(path: Path, /, *, subimage: int = 0) -> NDArray[numpy.float32]:
    """Reads a float32 image array from an OpenEXR file via OpenImageIO.

    Returns:
        Array of shape `(height, width, channels)` in top-first row order.

    Raises:
        OSError: When OpenImageIO cannot read `subimage` of `path`.
    """
    image = OpenImageIO.ImageBuf(str(path))
    match image.read(subimage, 0, force=True, convert=OpenImageIO.FLOAT):
        case True:
            return numpy.asarray(image.get_pixels(OpenImageIO.FLOAT), dtype=numpy.float32)
        case False:
            raise OSError(image.geterror())


def write_exr(path: Path, pixels: NDArray[numpy.float32], /) -> None:
    """Writes top-first float32 pixels as an OpenEXR image."""
    match pixels.shape:
        case height, width, channels if pixels.size:
            pass
        case _:
            raise ValueError(f"Expected nonempty height x width x channels pixels, got {pixels.shape}")
    match option.of_optional(OpenImageIO.ImageOutput.create(str(path))):
        case Some(output):
            with closing(output):
                match output.open(str(path), OpenImageIO.ImageSpec(width, height, channels, OpenImageIO.FLOAT)) and output.write_image(numpy.ascontiguousarray(pixels)):
                    case True:
                        return
                    case False:
                        raise OSError(output.geterror())
        case _:
            raise OSError(OpenImageIO.geterror())


def pixel_at(image: NDArray[numpy.float32], x: int, y: int, /) -> tuple[float, ...]:
    """Reads one pixel at bottom-left Blender coordinate `(x, y)` from a top-first image array."""
    height = int(image.shape[0])
    row = height - 1 - y
    return tuple(map(float, numpy.atleast_1d(image[row, x])))


def assert_pixels_close(
    actual: NDArray[numpy.float32 | numpy.float64], expected: NDArray[numpy.float32 | numpy.float64], /, *, rtol: float = 0.0, atol: float = 1e-4, artifacts: Path | None = None, label: str = "pixels"
) -> None:
    """Asserts that `actual` matches `expected` within `(rtol, atol)`, writing a `.npz` evidence dump on mismatch."""
    match actual is expected:
        case True:
            pytest.fail(f"{label}: actual and expected reference the same array object", pytrace=False)
        case False:
            pass

    got = numpy.asarray(actual, dtype=numpy.float64)
    want = numpy.asarray(expected, dtype=numpy.float64)
    match got.shape, want.shape:
        case left, right if left == right:
            close = numpy.isfinite(got) & numpy.isfinite(want) & numpy.isclose(got, want, rtol=rtol, atol=atol, equal_nan=False)
        case left, right:
            pytest.fail(f"{label}: shape mismatch: got {left}, want {right}", pytrace=False)

    match bool(numpy.all(close)):
        case True:
            return
        case False:
            pass

    diff = got - want
    abs_diff = numpy.abs(diff)
    bad_count = int(numpy.count_nonzero(~close))
    worst_flat = int(numpy.flatnonzero(~numpy.isfinite(diff))[0]) if bool(numpy.any(~numpy.isfinite(diff))) else int(numpy.argmax(abs_diff))
    worst = tuple(int(axis) for axis in numpy.unravel_index(worst_flat, got.shape))
    max_abs = float(numpy.nanmax(abs_diff)) if bool(numpy.any(numpy.isfinite(abs_diff))) else float("nan")
    mean_abs = float(numpy.nanmean(abs_diff)) if bool(numpy.any(numpy.isfinite(abs_diff))) else float("nan")

    lines = [
        f"{label}: pixel mismatch ({bad_count}/{got.size} elements outside rtol={rtol}, atol={atol})",
        f"  shape: {got.shape}",
        f"  worst index: {worst} (got={got[worst]!r}, want={want[worst]!r}, diff={diff[worst]!r})",
        f"  max_abs={max_abs:.6g}, mean_abs={mean_abs:.6g}",
    ]
    match artifacts:
        case None:
            pass
        case folder:
            folder.mkdir(parents=True, exist_ok=True)
            slug = _SAFE_LABEL.sub("-", label).strip("-") or "pixels"
            dump = folder / f"{slug}-failure.npz"
            numpy.savez_compressed(dump, actual=got, expected=want, diff=diff, worst_index=numpy.asarray(worst, dtype=numpy.int64))
            lines.append(f"  evidence: {dump}")
    pytest.fail("\n".join(lines), pytrace=False)


def assert_non_black(pixels: NDArray[numpy.float32], /, *, min_mean: float = 1e-4, label: str = "frame") -> None:
    """Asserts that rendered linear pixels are finite and non-degenerate (rejects empty/black renders)."""
    match pixels.shape:
        case (_, _, channels) if channels >= 3 and pixels.size:
            match bool(numpy.all(numpy.isfinite(pixels))):
                case True:
                    match float(pixels[..., :3].mean()):
                        case mean_rgb if mean_rgb < min_mean:
                            pytest.fail(f"{label}: rendered frame is black/degenerate (mean RGB {mean_rgb:.6g} < {min_mean:.6g})", pytrace=False)
                        case _:
                            return
                case False:
                    pytest.fail(f"{label}: rendered frame contains non-finite values", pytrace=False)
        case _:
            pytest.fail(f"{label}: expected a nonempty RGB(A) image, got {pixels.shape}", pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assert_non_black", "assert_pixels_close", "pixel_at", "read_exr", "write_exr"]
