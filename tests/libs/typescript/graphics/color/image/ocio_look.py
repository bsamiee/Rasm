# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec", "numpy", "openimageio"]
#
# [tool.uv]
# prerelease = "allow"
# ///
"""Samples of one JSON request on stdin, passed through a look of a config by the OpenColorIO inside OpenImageIO."""

import sys

import msgspec
import numpy
from OpenImageIO import ColorConfig, ImageBuf, ImageBufAlgo

# --- [TYPES] ----------------------------------------------------------------------------


class Request(msgspec.Struct, frozen=True):
    """Config file, look with the space it works in, and the samples it takes."""

    config: str
    look: str
    space: str
    samples: tuple[tuple[float, ...], ...]


# --- [ENTRY_POINTS] ---------------------------------------------------------------------

if __name__ == "__main__":
    request = msgspec.json.decode(sys.stdin.buffer.read(), type=Request)
    graded = ImageBufAlgo.ociolook(ImageBuf(numpy.asarray([request.samples], dtype=numpy.float32)), request.look, request.space, request.space, colorconfig=request.config)
    sys.stdout.buffer.write(msgspec.json.encode({"error": graded.geterror() or ColorConfig(request.config).geterror(), "samples": numpy.asarray(graded.get_pixels())[0].tolist()}))
