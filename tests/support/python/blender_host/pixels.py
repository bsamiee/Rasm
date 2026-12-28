"""Pixels read from a rendered file and compared with those a case expects."""

from contextlib import closing
from pathlib import Path

import numpy
from numpy.typing import NDArray
import OpenImageIO

# --- [OPERATIONS] -----------------------------------------------------------------------


def read_exr(path: Path, /) -> NDArray[numpy.float32]:
    """Read the first image of a file.

    Returns:
        Pixels as `(height, width, channels)`, top row first.

    Raises:
        OSError: Where OpenImageIO reads no pixels from `path`.
    """
    image = OpenImageIO.ImageInput.open(str(path))
    if image is None:
        raise OSError(f"{path}: {OpenImageIO.geterror()}")
    with closing(image):
        pixels = image.read_image(OpenImageIO.FLOAT)
        if pixels is None:
            raise OSError(f"{path}: {image.geterror()}")
        return numpy.asarray(pixels, dtype=numpy.float32)


def assert_pixels_close(
    actual: NDArray[numpy.float32 | numpy.float64], expected: NDArray[numpy.float32 | numpy.float64], /, *, rtol: float = 0.0, atol: float = 1e-4, label: str = "pixels", artifacts: Path | None = None
) -> None:
    """Assert that finite pixels lie within `atol + rtol * abs(expected)` of others of their shape, and keep both as `<label>.npz` in `artifacts` where they do not."""
    __tracebackhide__ = True
    try:
        assert actual.shape == expected.shape, f"{label}: {actual.shape} pixels against {expected.shape}"
        assert numpy.isfinite(actual).all(), f"{label}: {numpy.count_nonzero(~numpy.isfinite(actual))} values are not finite"
        numpy.testing.assert_allclose(actual, expected, rtol=rtol, atol=atol, err_msg=label)
    except AssertionError:
        if artifacts is not None:
            numpy.savez_compressed(artifacts / f"{label}.npz", actual=actual, expected=expected)
        raise


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assert_pixels_close", "read_exr"]
