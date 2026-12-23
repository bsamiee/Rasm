"""Tint, position and intensity distributions for reference lighting."""

from collections.abc import Callable
from enum import Enum, IntEnum
from functools import partial
from typing import Self

import msgspec
import numpy

from rasm.rasters.color.calibration import Colors
from rasm.rasters.color.colorimetry import Rgb

# --- [TYPES] ----------------------------------------------------------------------------


class Gel(Enum):
    """Lighting gel, valued by its scene-linear RGB tint."""

    WARM = (1.0, 0.78, 0.5)
    DEEP_WARM = (1.0, 0.58, 0.28)
    NEUTRAL = (1.0, 1.0, 1.0)
    COOL = (0.6, 0.72, 1.0)
    SKY = (0.5, 0.68, 1.0)
    MAGENTA = (1.0, 0.3, 0.85)
    CYAN = (0.2, 0.85, 0.95)
    PINK = (1.0, 0.45, 0.7)
    BLUE = (0.3, 0.5, 1.0)
    GREEN = (0.45, 0.95, 0.5)
    FIRE = (1.0, 0.5, 0.2)
    TEAL = (0.2, 0.72, 0.72)


class Draw(msgspec.Struct, frozen=True, kw_only=True):
    """Ranges one reference distribution draws its fields from."""

    colors: Colors
    placement: Callable[[numpy.random.Generator, Colors], tuple[tuple[tuple[float, float], Rgb], ...]]
    sharpness: tuple[float, float]
    intensity: tuple[float, float]
    level: tuple[float, float]
    gradient: tuple[float, float]
    tints: Colors | None = None
    rim_chance: float
    rim_amount: float
    vignette_chance: float
    vignette: tuple[float, float]
    cycles: tuple[float, ...] = (0.0,)
    dapples: tuple[int, ...] = (0,)


def scattered(
    generator: numpy.random.Generator, colors: Colors, /, *, count: tuple[int, int], horizontal: tuple[float, float], vertical: tuple[float, float]
) -> tuple[tuple[tuple[float, float], Rgb], ...]:
    """Draws a number of frame positions and their colors independently."""
    return tuple(
        (((float(generator.uniform(*horizontal)) + 1.0) / 2.0, (float(generator.uniform(*vertical)) + 1.0) / 2.0), colors[int(generator.integers(len(colors)))])
        for _ in range(int(generator.integers(count[0], count[1] + 1)))
    )


def slotted(
    generator: numpy.random.Generator, colors: Colors, /, *, positions: tuple[tuple[float, float], ...], spreads: tuple[tuple[tuple[int, ...], ...], ...], jitter: float
) -> tuple[tuple[tuple[float, float], Rgb], ...]:
    """Draws and jitters a group of positions with a color assigned to each position."""
    spread = spreads[int(generator.integers(len(spreads)))]
    return tuple(
        (((x + float(generator.uniform(-jitter, jitter)) + 1.0) / 2.0, (y + float(generator.uniform(-jitter, jitter)) + 1.0) / 2.0), colors[index])
        for index in spread[int(generator.integers(len(spread)))]
        for x, y in (positions[index],)
    )


class ReferenceDistribution(IntEnum):
    """Built-in distributions with stable seed identifiers."""

    draw: Draw

    def __new__(cls, code: int, draw: Draw) -> Self:
        """Bind the draw to its stable integer value."""
        member = int.__new__(cls, code)
        member._value_ = code
        member.draw = draw
        return member

    BALANCED = (
        1,
        Draw(
            colors=tuple(gel.value for gel in Gel),
            placement=partial(scattered, count=(1, 3), horizontal=(-0.8, 0.8), vertical=(-0.7, 0.85)),
            sharpness=(0.7, 2.4),
            intensity=(0.5, 1.1),
            level=(0.03, 0.5),
            gradient=(0.0, 0.6),
            rim_chance=0.4,
            rim_amount=1.2,
            vignette_chance=0.5,
            vignette=(0.0, 0.5),
            cycles=(0.0, 0.0, 0.0, 5.0, 7.0),
            dapples=(0, 0, 0, 12),
        ),
    )
    VIVID = (
        2,
        Draw(
            colors=((1.4, 0.12, 0.85), (0.15, 0.75, 1.35), (1.35, 0.55, 0.05), (0.25, 1.05, 0.35), (0.75, 0.25, 1.35)),
            placement=partial(
                slotted,
                positions=((-0.62, 0.18), (0.62, 0.18), (0.0, 0.58), (-0.38, -0.42), (0.38, -0.42)),
                spreads=(((0, 1, 3), (0, 1, 4), (0, 2, 4), (1, 2, 4)), ((0, 1, 2, 3), (0, 1, 3, 4), (0, 2, 3, 4)), ((0, 1, 2, 3, 4),)),
                jitter=0.08,
            ),
            sharpness=(1.3, 2.1),
            intensity=(0.85, 1.45),
            level=(0.03, 0.1),
            gradient=(0.0, 0.15),
            tints=((0.42, 0.46, 0.52),),
            rim_chance=0.25,
            rim_amount=0.5,
            vignette_chance=1.0,
            vignette=(0.15, 0.45),
        ),
    )
    SOFT = (
        3,
        Draw(
            colors=((1.0, 0.96, 0.92), (0.94, 0.96, 1.0), (0.98, 0.95, 0.9)),
            placement=partial(scattered, count=(1, 2), horizontal=(-0.45, 0.45), vertical=(-0.35, 0.55)),
            sharpness=(0.55, 1.0),
            intensity=(0.35, 0.65),
            level=(0.32, 0.55),
            gradient=(0.0, 0.25),
            tints=((0.97, 0.95, 0.92), (0.93, 0.95, 0.98)),
            rim_chance=0.0,
            rim_amount=0.0,
            vignette_chance=0.3,
            vignette=(0.0, 0.2),
        ),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Draw", "Gel", "ReferenceDistribution", "scattered", "slotted"]
