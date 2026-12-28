"""Regular patterns a design lays, which of them a tile cuts, and the sizes and numbers that close them."""

from collections.abc import Iterable
import ctypes
from typing import Self

import msgspec

from rasm.records.faults import Outcome
from rasm.textures.materials.programs import Program, Tile

# --- [TYPES] ----------------------------------------------------------------------------


class SpacingControl(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A length in `meter` or an angle in `radian` that moves a pattern, at the `place` an edit of the design takes.

    `number` holds its `value`, the `least` and `most` it accepts, and the `rate` it moves the pattern at.
    """

    place: str
    unit: str
    number: ctypes.Structure


class Fit(msgspec.Struct, frozen=True, kw_only=True):
    """What closing a tile does to a pattern.

    - `spacing`: Share the distances between its lines change by, across and along them, below 0 for closer
    - `lean`: Radians those lines turn
    - `change`: Both as the one share a tile's `stretch` is compared with, under 0.0001 where the pattern closes as designed
    - `cuts`: Sides where the tile cuts the pattern instead, `across` or `down`
    """

    spacing: tuple[float, float]
    lean: tuple[float, float]
    change: float
    cuts: frozenset[str]


class Closing(msgspec.Struct, frozen=True):
    """Value of a control nearest the stated one that leaves a pattern the least `change`."""

    value: float
    change: float


class Sizes(msgspec.Struct, frozen=True):
    """Nearest shorter and longer side in meters that every pattern closes on, `None` where there is none within 64 times the side asked for."""

    shorter: float | None
    longer: float | None


class Spacing(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A regular pattern the record at `place` lays, `pattern` its number there and `node` its stage in the graph.

    `steps` holds the two steps `along` and `up` after which it comes round, in meters, and the `angle` it is turned by.
    """

    program: Program
    place: str
    pattern: int
    node: int
    steps: ctypes.Structure
    controls: tuple[SpacingControl, ...]

    @classmethod
    def read(cls, program: Program, /) -> Outcome[tuple[Self, ...]]:
        """Reads every pattern of a design. The first read forms each on the device and later ones take what it found."""
        native = program.library.native
        units = {code: name for name, code in native.records.listing.interface.cases["parameter_unit"].items()}
        rows, count = ctypes.POINTER(native.records.types.structure("material_spacing"))(), ctypes.c_size_t()

        def own(record: ctypes.Structure, /) -> ctypes.Structure:
            return type(record).from_buffer_copy(record)

        def pattern(row: ctypes.Structure, /) -> Self:
            controls = tuple(SpacingControl(place=held.place.decode(), unit=units[held.unit], number=own(held.number)) for held in row.controls[: row.control_count])
            return cls(program=program, place=row.place.decode(), pattern=row.pattern, node=row.node, steps=own(row.steps), controls=controls)

        found = native.call("program_spacings_read", program.name, program.handle, ctypes.byref(rows), ctypes.byref(count))
        return found.map(lambda _: tuple(map(pattern, rows[: count.value])))

    def fit(self, tile: Tile, /) -> Fit:
        """Tells what forming the design on a tile does to the pattern."""
        native = self.program.library.native
        found = native.functions["spacing_fit_read"](self.steps, _sides(self.program, tile))
        cuts = frozenset(name for name, side in native.records.listing.interface.cases["pattern_side_flags"].items() if found.cuts & side)
        return Fit(spacing=(found.spacing.x, found.spacing.y), lean=(found.lean.x, found.lean.y), change=found.change, cuts=cuts)

    def closing(self, control: SpacingControl, tile: Tile, /) -> Closing:
        """Finds the number of one of its controls that closes the pattern, which `Design.edited` takes at the place of the control."""
        found = self.program.library.native.functions["spacing_value_read"](self.steps, control.number, _sides(self.program, tile))
        return Closing(found.value, found.change)


# --- [OPERATIONS] -----------------------------------------------------------------------


def closing_sizes(program: Program, spacings: Iterable[Spacing], tile: Tile, /) -> tuple[Sizes, Sizes]:
    """Finds the widths and the heights nearest those of a tile on which every pattern given closes within the tile's stretch."""
    native, sides, steps = program.library.native, _sides(program, tile), tuple(spacing.steps for spacing in spacings)
    patterns = (native.records.types.structure("Pattern_steps") * len(steps))(*steps)
    found = (read(patterns, len(steps), sides) for read in (native.functions["spacings_across_read"], native.functions["spacings_down_read"]))
    widths, heights = (Sizes(near.shorter or None, near.longer or None) for near in found)
    return widths, heights


def _sides(program: Program, tile: Tile, /) -> ctypes.Structure:
    rows, columns = tile.shape
    texel = tile.texel(program.width)
    width, height = (count * texel if edge == "periodic" else 0.0 for count, edge in ((columns, tile.across), (rows, tile.down)))
    return program.library.native.records.types.structure("material_tile")(width=width, height=height, stretch=tile.stretch)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Closing", "Fit", "Sizes", "Spacing", "SpacingControl", "closing_sizes"]
