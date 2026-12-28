"""Rectangles in a pixel plane or in shares of a frame, their containment, and the order of what they cover."""

from collections.abc import Iterable
from typing import Self

import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class Rect(msgspec.Struct, frozen=True):
    """Axis-aligned rectangle from its lower left corner."""

    x: float
    y: float
    width: float
    height: float

    @classmethod
    def bounding(cls, points: Iterable[tuple[float, float]], /) -> Self:
        """Returns the smallest rectangle holding every point."""
        across, up = zip(*points, strict=True)
        left, bottom = min(across), min(up)
        return cls(left, bottom, max(across) - left, max(up) - bottom)

    @classmethod
    def centered(cls, center: tuple[float, float], width: float, height: float, /) -> Self:
        """Returns a rectangle of a size around a point."""
        return cls(center[0] - width / 2, center[1] - height / 2, width, height)

    # --- [EDGES]

    @property
    def right(self) -> float:
        """Exclusive horizontal edge."""
        return self.x + self.width

    @property
    def top(self) -> float:
        """Exclusive vertical edge."""
        return self.y + self.height

    @property
    def center(self) -> tuple[float, float]:
        """Center in the rectangle's coordinate space."""
        return self.at(0.5, 0.5)

    @property
    def corners(self) -> tuple[tuple[float, float], tuple[float, float], tuple[float, float], tuple[float, float]]:
        """Corner points clockwise from the top left."""
        return (self.x, self.top), (self.right, self.top), (self.right, self.y), (self.x, self.y)

    @property
    def pixels(self) -> tuple[int, int, int, int]:
        """Device pixel origin and extent from rounded shared edges."""
        x, y = round(self.x), round(self.y)
        return x, y, round(self.right) - x, round(self.top) - y

    # --- [OPERATIONS]

    def at(self, x: float, y: float, /) -> tuple[float, float]:
        """Maps unit-square shares into this rectangle's coordinate space."""
        return self.x + x * self.width, self.y + y * self.height

    def contains(self, x: float, y: float, /) -> bool:
        """Tests membership with shared edges owned by the region above or to the right."""
        return self.x <= x < self.right and self.y <= y < self.top

    def intersection(self, other: Self, /) -> Self:
        """Returns common coverage, with zero extent along a disjoint axis."""
        x, y = max(self.x, other.x), max(self.y, other.y)
        return type(self)(x, y, max(0.0, min(self.right, other.right) - x), max(0.0, min(self.top, other.top) - y))

    def translated(self, x: float, y: float, /) -> Self:
        """Offsets the rectangle by a coordinate origin."""
        return msgspec.structs.replace(self, x=self.x + x, y=self.y + y)


class HitMap[T](msgspec.Struct, frozen=True, kw_only=True):
    """What each rectangle of a drawing stands for, in back-to-front paint order under one clip."""

    clip: Rect
    targets: tuple[tuple[Rect, T], ...]

    def hit(self, x: float, y: float, /) -> T | None:
        """Returns the frontmost target whose rectangle contains the point."""
        return next((target for bounds, target in reversed(self.targets) if bounds.contains(x, y)), None) if self.clip.contains(x, y) else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HitMap", "Rect"]
