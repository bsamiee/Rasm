"""Scope GPU matrices, blend modes, depth tests, and batch uniforms."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from functools import partial
from types import MappingProxyType
from typing import Final, get_args, Literal

import gpu

from rasm.editors.drawing.rectangles import Rect

type Blend = Literal["NONE", "ALPHA", "ALPHA_PREMULT", "ADDITIVE", "ADDITIVE_PREMULT", "MULTIPLY", "SUBTRACT", "INVERT"]

type DepthTest = Literal["NONE", "ALWAYS", "LESS", "LESS_EQUAL", "EQUAL", "GREATER", "GREATER_EQUAL"]

type Polyline = Literal["POLYLINE_UNIFORM_COLOR", "POLYLINE_FLAT_COLOR", "POLYLINE_SMOOTH_COLOR"]

type Program = tuple[gpu.types.GPUShader, Callable[[], None]]

BLENDS: Final[Mapping[str, Blend]] = MappingProxyType({mode: mode for mode in get_args(Blend.__value__)})

DEPTH_TESTS: Final[Mapping[str, DepthTest]] = MappingProxyType({mode: mode for mode in get_args(DepthTest.__value__)})

UNCLIPPED: Final = partial(gpu.state.clip_distances_set, 0)


@contextmanager
def matrices() -> Generator[None]:
    """Scopes the native model-view and projection stacks."""
    with ExitStack() as stack:
        gpu.matrix.push()
        stack.callback(gpu.matrix.pop)
        gpu.matrix.push_projection()
        stack.callback(gpu.matrix.pop_projection)
        yield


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


@contextmanager
def restored[T](read: Callable[[], str], write: Callable[[T], None], table: Mapping[str, T], value: T) -> Generator[None]:
    """Scopes one GPU state value using a static lookup table, skipping redundant writes and avoiding runtime schema conversion."""
    prior = table[read()]
    if prior == value:
        yield
        return
    write(value)
    try:
        yield
    finally:
        write(prior)


def blended(mode: Blend) -> AbstractContextManager[None]:
    """Scopes blend mode, restoring the mode it found."""
    return restored(gpu.state.blend_get, gpu.state.blend_set, BLENDS, mode)


def depth_tested(mode: DepthTest = "LESS_EQUAL") -> AbstractContextManager[None]:
    """Scopes the depth test, restoring the test it found."""
    return restored(gpu.state.depth_test_get, gpu.state.depth_test_set, DEPTH_TESTS, mode)


@contextmanager
def mapped(rect: Rect) -> Generator[None]:
    """Scopes a model matrix mapping the unit square onto a rectangle."""
    gpu.matrix.push()
    try:
        gpu.matrix.translate((rect.x, rect.y))
        gpu.matrix.scale((rect.width, rect.height))
        yield
    finally:
        gpu.matrix.pop()


__all__ = ["UNCLIPPED", "Blend", "DepthTest", "Polyline", "Program", "blended", "depth_tested", "draw_batch", "mapped", "matrices"]
