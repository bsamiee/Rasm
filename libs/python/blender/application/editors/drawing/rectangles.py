"""Model rectangle geometry, containment, and hit order in a pixel plane."""

from typing import Self

import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class Rect(msgspec.Struct, frozen=True, kw_only=True):
    """Axis-aligned rectangle from its lower-left corner."""

    x: float
    y: float
    width: float
    height: float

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
    def pixels(self) -> tuple[int, int, int, int]:
        """Device pixel origin and extent from rounded shared edges."""
        x, y = round(self.x), round(self.y)
        return x, y, round(self.right) - x, round(self.top) - y

    def at(self, x: float, y: float, /) -> tuple[float, float]:
        """Maps unit-square fractions into this rectangle's coordinate space."""
        return self.x + x * self.width, self.y + y * self.height

    def contains(self, x: float, y: float, /) -> bool:
        """Tests membership with shared edges owned by the region above or to the right."""
        return self.x <= x < self.right and self.y <= y < self.top

    def located(self, x: float, y: float, width: float, height: float, /) -> Self:
        """Returns a rectangle at the given origin and extent."""
        return type(self)(x=x, y=y, width=width, height=height)

    def intersection(self, other: Self, /) -> Self:
        """Returns common coverage, with zero extent along a disjoint axis."""
        x, y = max(self.x, other.x), max(self.y, other.y)
        return type(self)(x=x, y=y, width=max(0.0, min(self.right, other.right) - x), height=max(0.0, min(self.top, other.top) - y))

    def translated(self, x: float, y: float, /) -> Self:
        """Offsets the rectangle by a coordinate origin."""
        return msgspec.structs.replace(self, x=self.x + x, y=self.y + y)


class HitMap[T](msgspec.Struct, frozen=True, kw_only=True):
    """Semantic region clip and target bounds in back-to-front paint order."""

    clip: Rect
    targets: tuple[tuple[Rect, T], ...]

    def hit(self, x: float, y: float, /) -> T | None:
        """Returns the frontmost target whose bounds contain the region point."""
        return next((target for bounds, target in reversed(self.targets) if bounds.contains(x, y)), None) if self.clip.contains(x, y) else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HitMap", "Rect"]
