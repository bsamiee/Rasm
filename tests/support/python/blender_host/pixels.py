"""Pixels read from a rendered file and compared with those a case expects."""

from contextlib import closing
from pathlib import Path
import re

import numpy
from numpy.typing import NDArray
import OpenImageIO

# --- [OPERATIONS] -----------------------------------------------------------------------


def solid_frame(shape: int | tuple[int, int], /, *color: float) -> NDArray[numpy.float32]:
    """Fill a square or a (height, width) frame with gray, RGB or RGBA, opaque when alpha is omitted."""
    size = (shape, shape) if isinstance(shape, int) else shape
    frame = numpy.empty((*size, 4), dtype=numpy.float32)
    frame[..., :3], frame[..., 3:] = color[:3], color[3:] or (1.0,)
    return frame


def read_exr(path: Path, /, *, part: int = 0) -> NDArray[numpy.float32]:
    """Read one part of an OpenEXR file, which holds scene-linear values as they are.

    Returns:
        Pixels of its data window as `(height, width, channels)`, top row first.

    Raises:
        OSError: Where `path` is no OpenEXR file or holds no such part.
    """
    image = OpenImageIO.ImageInput.open(str(path))
    if image is None:
        raise OSError(f"{path}: {OpenImageIO.geterror()}")
    with closing(image):
        if image.format_name() != "openexr":
            raise OSError(f"{path}: {image.format_name()} in place of OpenEXR")
        pixels = image.read_image(OpenImageIO.FLOAT) if image.seek_subimage(part, 0) else None
        if pixels is None:
            raise OSError(f"{path} part {part}: {image.geterror()}")
        return numpy.asarray(pixels, dtype=numpy.float32)


def assert_pixels_close(
    actual: NDArray[numpy.float32 | numpy.float64], expected: NDArray[numpy.float32 | numpy.float64], /, *, rtol: float = 0.0, atol: float = 1e-4, label: str = "pixels", artifacts: Path | None = None
) -> None:
    """Assert that finite pixels lie within `atol + rtol * abs(expected)` of others of their shape, and keep both in `artifacts` under the label where they do not."""
    __tracebackhide__ = True
    assert actual is not expected, f"{label}: an image was compared with itself"
    try:
        assert actual.shape == expected.shape, f"{label}: {actual.shape} pixels against {expected.shape}"
        finite = numpy.count_nonzero(numpy.isfinite(actual))
        assert finite == actual.size, f"{label}: {actual.size - finite} values are not finite"
        numpy.testing.assert_allclose(actual, expected, rtol=rtol, atol=atol, err_msg=label)
    except AssertionError as difference:
        if artifacts is not None:
            kept = artifacts / f"{re.sub(r'[^\w.-]+', '-', label)}.npz"
            numpy.savez_compressed(kept, actual=actual, expected=expected)
            difference.add_note(f"Both images: {kept}")
        raise


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assert_pixels_close", "read_exr", "solid_frame"]
