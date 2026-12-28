"""Scopes that set GPU blending, depth tests and matrices and put back what they found."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from functools import partial
from math import prod
from types import MappingProxyType
from typing import Final, get_args, Literal

import gpu
import numpy
from numpy.typing import NDArray

from rasm.editors.rectangles import Rect

# --- [VALUES] ---------------------------------------------------------------------------

UNCLIPPED: Final = partial(gpu.state.clip_distances_set, 0)
_MOST_FILLS: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------

type Blend = Literal["NONE", "ALPHA", "ALPHA_PREMULT", "ADDITIVE", "ADDITIVE_PREMULT", "MULTIPLY", "SUBTRACT", "INVERT"]

_BLENDS: Final[Mapping[str, Blend]] = MappingProxyType({mode: mode for mode in get_args(Blend.__value__)})

type DepthTest = Literal["NONE", "ALWAYS", "LESS", "LESS_EQUAL", "EQUAL", "GREATER", "GREATER_EQUAL"]

_DEPTH_TESTS: Final[Mapping[str, DepthTest]] = MappingProxyType({mode: mode for mode in get_args(DepthTest.__value__)})

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def blended(mode: Blend) -> Generator[None]:
    """Sets how drawings mix with what is under them."""
    with _restored(_BLENDS[gpu.state.blend_get()], gpu.state.blend_set, mode):
        yield


@contextmanager
def depth_tested(mode: DepthTest = "LESS_EQUAL", *, write: bool | None = None) -> Generator[None]:
    """Hides drawings behind the depth already in the view, and with `write` sets whether they add their own."""
    masking = nullcontext() if write is None else _restored(gpu.state.depth_mask_get(), gpu.state.depth_mask_set, write)
    with _restored(_DEPTH_TESTS[gpu.state.depth_test_get()], gpu.state.depth_test_set, mode), masking:
        yield


@contextmanager
def _restored[T](prior: T, write: Callable[[T], None], value: T) -> Generator[None]:
    if prior != value:
        write(value)
    try:
        yield
    finally:
        write(prior)


@contextmanager
def balanced(enter: Callable[[], object], leave: Callable[[], None], /) -> Generator[None]:
    """Enters native drawing state and leaves it at scope exit."""
    enter()
    try:
        yield
    finally:
        leave()


@contextmanager
def matrices() -> Generator[None]:
    """Scopes the native model-view and projection stacks."""
    with balanced(gpu.matrix.push, gpu.matrix.pop), balanced(gpu.matrix.push_projection, gpu.matrix.pop_projection):
        yield


@contextmanager
def mapped(rect: Rect, x: tuple[float, float] = (0.0, 1.0), y: tuple[float, float] = (0.0, 1.0)) -> Generator[None]:
    """Scopes a model matrix that fits a horizontal and a vertical range to a rectangle."""
    across, up = rect.width / (x[1] - x[0]), rect.height / (y[1] - y[0])
    with balanced(gpu.matrix.push, gpu.matrix.pop):
        gpu.matrix.translate((rect.x - x[0] * across, rect.y - y[0] * up))
        gpu.matrix.scale((across, up))
        yield


def limited_fill(areas: NDArray[numpy.float32 | numpy.float64], /, *, copies: int = 1) -> None:
    """Judges shapes by their areas in device pixels, each drawn `copies` times and none larger than the viewport.

    Raises:
        ValueError: Shapes that together fill the viewport more often than one GPU command can blend in time.
    """
    filled = copies * float(numpy.minimum(1.0, areas / max(1, prod(gpu.state.viewport_get()[2:]))).sum())
    if not filled <= _MOST_FILLS:
        raise ValueError(f"shapes fill the viewport {filled:g} times, and one draw may fill it {_MOST_FILLS} times")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["blended", "depth_tested"]
