"""Scope GPU matrices, blend modes, depth tests, and batch uniforms."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import contextmanager, nullcontext
from functools import partial
from math import prod
from types import MappingProxyType
from typing import Final, get_args, Literal

import gpu
import numpy
from numpy.typing import NDArray

from rasm.editors.drawing.rectangles import Rect

# --- [VALUES] ---------------------------------------------------------------------------

UNCLIPPED: Final = partial(gpu.state.clip_distances_set, 0)
_MOST_FILLS: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------

type Blend = Literal["NONE", "ALPHA", "ALPHA_PREMULT", "ADDITIVE", "ADDITIVE_PREMULT", "MULTIPLY", "SUBTRACT", "INVERT"]

BLENDS: Final[Mapping[str, Blend]] = MappingProxyType({mode: mode for mode in get_args(Blend.__value__)})

type DepthTest = Literal["NONE", "ALWAYS", "LESS", "LESS_EQUAL", "EQUAL", "GREATER", "GREATER_EQUAL"]

DEPTH_TESTS: Final[Mapping[str, DepthTest]] = MappingProxyType({mode: mode for mode in get_args(DepthTest.__value__)})

type Polyline = Literal["POLYLINE_UNIFORM_COLOR", "POLYLINE_FLAT_COLOR", "POLYLINE_SMOOTH_COLOR"]
type Program = tuple[gpu.types.GPUShader, Callable[[], None]]

# --- [OPERATIONS] -----------------------------------------------------------------------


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
def blended(mode: Blend) -> Generator[None]:
    """Scopes blend mode, restoring the mode it found."""
    with _restored(BLENDS[gpu.state.blend_get()], gpu.state.blend_set, mode):
        yield


@contextmanager
def depth_tested(mode: DepthTest = "LESS_EQUAL", *, write: bool | None = None) -> Generator[None]:
    """Scopes the depth test and optionally the write mask."""
    masking = nullcontext() if write is None else _restored(gpu.state.depth_mask_get(), gpu.state.depth_mask_set, write)
    with _restored(DEPTH_TESTS[gpu.state.depth_test_get()], gpu.state.depth_test_set, mode), masking:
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
def mapped(rect: Rect) -> Generator[None]:
    """Scopes a model matrix mapping the unit square onto a rectangle."""
    with balanced(gpu.matrix.push, gpu.matrix.pop):
        gpu.matrix.translate((rect.x, rect.y))
        gpu.matrix.scale((rect.width, rect.height))
        yield


def limited_fill(areas: NDArray[numpy.float32 | numpy.float64], /, *, copies: int = 1) -> None:
    """Judges shapes by their areas in device pixels, each drawn `copies` times and none larger than the viewport.

    Raises:
        ValueError: Shapes that together fill the viewport more often than one GPU command can blend in time.
    """
    filled = copies * float(numpy.minimum(1.0, areas / max(1, prod(gpu.state.viewport_get()[2:]))).sum())
    if not filled <= _MOST_FILLS:
        raise ValueError(f"shapes fill the viewport {filled:g} times, and one draw may fill it {_MOST_FILLS} times")


def draw_batch(
    batch: gpu.types.GPUBatch, program: Program | gpu.types.GPUShader, /, *, rect: Rect | None = None, blend: Blend | None = None, **uniforms: float | Sequence[float] | gpu.types.GPUTexture
) -> None:
    """Binds a native program and its typed uniforms under optional rectangle and blend scopes."""
    shader, setup = (program, UNCLIPPED) if isinstance(program, gpu.types.GPUShader) else program

    with mapped(rect) if rect is not None else nullcontext(), blended(blend) if blend is not None else nullcontext():
        for name, value in uniforms.items():
            match value:
                case gpu.types.GPUTexture():
                    shader.uniform_sampler(name, value)
                case bool():
                    shader.uniform_bool(name, value)
                case int():
                    shader.uniform_int(name, value)
                case _:
                    shader.uniform_float(name, value)
        setup()
        batch.draw(shader)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Blend", "DepthTest", "Polyline", "Program", "blended", "depth_tested", "draw_batch", "limited_fill", "mapped", "matrices"]
