"""Scene-linear OpenImageIO EXR readback and diagnostic pixel closeness assertions with `.npz` failure dumps."""

from contextlib import closing
from pathlib import Path
import re

import numpy as np
import OpenImageIO
import pytest

# --- [CONSTANTS] ------------------------------------------------------------------------

_SAFE_LABEL = re.compile(r"[^A-Za-z0-9_.-]+")

# --- [OPERATIONS] -----------------------------------------------------------------------


def read_exr(path: Path, /, *, subimage: int = 0) -> np.ndarray:
    """Reads a float32 image array from an OpenEXR file via OpenImageIO.

    Returns:
        Array of shape `(height, width, channels)` in top-first row order.

    Raises:
        FileNotFoundError: When `path` does not exist on disk.
        IndexError: When `subimage` is not present in the EXR file.
        OSError: When OpenImageIO cannot open or read float pixels from `path`.
    """
    if not path.is_file():
        raise FileNotFoundError(path)
    opened = OpenImageIO.ImageInput.open(str(path))
    if opened is None:
        raise OSError(f"OpenImageIO failed to open {path}: {OpenImageIO.geterror()}")
    with closing(opened) as image:
        if subimage != 0 and not image.seek_subimage(subimage, 0):
            raise IndexError(f"{path} has no subimage {subimage}")
        pixels = image.read_image(format=OpenImageIO.FLOAT)
    if not isinstance(pixels, np.ndarray):
        raise OSError(f"OpenImageIO returned no pixel array for {path}")
    return pixels


def pixel_at(image: np.ndarray, x: int, y: int, /) -> tuple[float, ...]:
    """Reads one pixel at bottom-left Blender coordinate `(x, y)` from a top-first image array."""
    height = int(image.shape[0])
    row = height - 1 - y
    return tuple(map(float, np.atleast_1d(image[row, x])))


def assert_pixels_close(
    actual: np.ndarray,
    expected: np.ndarray,
    /,
    *,
    rtol: float = 0.0,
    atol: float = 1e-4,
    artifacts: Path | None = None,
    label: str = "pixels",
) -> None:
    """Asserts that `actual` matches `expected` within `(rtol, atol)`, writing a `.npz` evidence dump on mismatch."""
    if actual is expected:
        pytest.fail(f"{label}: actual and expected reference the same array object", pytrace=False)

    got = np.asarray(actual, dtype=np.float64)
    want = np.asarray(expected, dtype=np.float64)
    if got.shape != want.shape:
        pytest.fail(f"{label}: shape mismatch: got {got.shape}, want {want.shape}", pytrace=False)

    close = np.isclose(got, want, rtol=rtol, atol=atol, equal_nan=False)
    if bool(np.all(close)):
        return

    diff = got - want
    abs_diff = np.abs(diff)
    bad_count = int(np.count_nonzero(~close))
    worst_flat = int(np.flatnonzero(~np.isfinite(diff))[0]) if bool(np.any(~np.isfinite(diff))) else int(np.argmax(abs_diff))
    worst = tuple(int(axis) for axis in np.unravel_index(worst_flat, got.shape))
    max_abs = float(np.nanmax(abs_diff)) if bool(np.any(np.isfinite(abs_diff))) else float("nan")
    mean_abs = float(np.nanmean(abs_diff)) if bool(np.any(np.isfinite(abs_diff))) else float("nan")

    lines = [
        f"{label}: pixel mismatch ({bad_count}/{got.size} elements outside rtol={rtol}, atol={atol})",
        f"  shape: {got.shape}",
        f"  worst index: {worst} (got={got[worst]!r}, want={want[worst]!r}, diff={diff[worst]!r})",
        f"  max_abs={max_abs:.6g}, mean_abs={mean_abs:.6g}",
    ]
    if artifacts is not None:
        artifacts.mkdir(parents=True, exist_ok=True)
        slug = _SAFE_LABEL.sub("-", label).strip("-") or "pixels"
        dump = artifacts / f"{slug}-failure.npz"
        np.savez_compressed(dump, actual=got, expected=want, diff=diff, worst_index=np.asarray(worst, dtype=np.int64))
        lines.append(f"  evidence: {dump}")
    pytest.fail("\n".join(lines), pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assert_pixels_close", "pixel_at", "read_exr"]
