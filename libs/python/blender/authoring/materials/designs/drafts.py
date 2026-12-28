"""A weaver's draft drawn as squares: the threading over the cloth, the treadling beside it and the tie-up in the corner."""

from collections.abc import Callable, Iterable, Mapping
from functools import cache
from itertools import batched, chain, count, starmap, takewhile
from typing import Annotated, Final, Protocol, Self

import bpy
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.theme import Metrics
from rasm.datablocks.rna.structs import BpyStruct
from rasm.textures.materials.listing import Part

# --- [VALUES] ---------------------------------------------------------------------------

DRAFT: Final = "material_draft"
"""Record of the library that states a draft."""
FRAMES: Final = (4, 32)
"""Shafts or treadles one end or pick offers as squares, in rows as long as Blender holds a property."""
_COLUMNS: Final = "columns"
_LINES: Final = (("treadling", "treadle"), ("threading", "shaft"))
"""Lists that send picks and ends through the loom, in the order of the rows and columns of the squares, each with the member that names a treadle or shaft."""
_CELL: Final = 0.45
"""Least width of a square a person can hit, in units of the interface."""
_SHOWN: Final = 48
"""Squares drawn side by side at the most."""
_HELD: Final = 4096
"""Squares, picks or ends a change makes at the most, as Blender holds each as a property of its own. Lines past that go through frames."""

# --- [TYPES] ----------------------------------------------------------------------------

type Lines = NDArray[numpy.int32]


class Draft(msgspec.Struct, frozen=True, eq=False):
    """What lifts each end of a cloth at each pick, every number counted from 1 as a design counts it.

    - `raised`: Whether each letter puts the warp on top
    - `squares`: Letter of every square, 0 for none, with a row for each treadle and a column for each shaft, or for each pick and end that goes through none
    - `through`: Treadle of each pick, then shaft of each end, none where the squares hold every one themselves
    """

    raised: NDArray[numpy.bool]
    squares: numpy.ndarray[tuple[int, int], numpy.dtype[numpy.int32]]
    through: tuple[Lines, Lines]

    @classmethod
    def read(cls, held: Mapping[str, object] | BpyStruct, place: str, /) -> Self:
        """Reads the draft at a place among the controls of a stage."""

        def numbers(entries: str, member: str, /) -> Lines:
            rows = (held.get(f"{place}.{entries}[{index}].{member}") for index in count())
            return numpy.array(list(takewhile(lambda number: number is not None, rows)), numpy.float64).astype(numpy.int32)

        squares, columns = numbers("squares", "letter"), max(1, msgspec.convert(held.get(f"{place}.{_COLUMNS}", 1), int, strict=False))
        picks, ends = starmap(numbers, _LINES)
        return cls(numbers("letters", "raised") > 0, squares[: len(squares) // columns * columns].reshape(-1, columns), (picks, ends))

    def drawable(self, axis: int, /) -> bool:
        """Whether the squares have room for every pick or end themselves."""
        return self.lines(axis) * self.squares.shape[1 - axis] <= _HELD

    def lines(self, axis: int, /) -> int:
        """Picks or ends of one repeat."""
        return len(self.through[axis]) or (self.squares.shape[axis] if self.squares.size else 0)

    def letter(self, *, raised: bool) -> int:
        """Number of the first letter that puts the warp on top, or of the first that leaves the weft there, 0 for none."""
        return next((number for number, lifts in enumerate(self.raised.tolist(), 1) if lifts == raised), 0)

    def square(self, pick: int, end: int, /) -> int | None:
        """Finds the square that shows where a pick and an end cross, none where the squares lack their treadle or shaft."""
        row, column = (int(through[line]) - 1 if len(through) else line for through, line in zip(self.through, (pick, end), strict=True))
        rows, columns = self.squares.shape
        return row * columns + column if 0 <= row < rows and 0 <= column < columns else None

    # --- [CHANGES]

    def resized(self, axis: int, lines: int, /) -> Self:
        """Gives one repeat more picks or ends, which go on as it does, or fewer. A draft without squares starts with as many of both, and none takes all of it away."""
        if not lines or not self.squares.size:
            none = numpy.zeros(0, numpy.int32)
            blank = msgspec.structs.replace(self, squares=numpy.full((min(lines, 1), 1), self.letter(raised=False), numpy.int32), through=(none, none))
            return blank.resized(0, lines).resized(1, lines) if lines else blank
        order = numpy.arange(lines) % self.lines(axis)
        if len(self.through[axis]):
            return self._sent(axis, self.through[axis][order], self.squares)
        if lines * self.squares.shape[1 - axis] > _HELD:
            return self.sent(axis, through=True).resized(axis, lines)
        return msgspec.structs.replace(self, squares=self.squares.take(order, axis))

    def framed(self, axis: int, frames: int, /) -> Self:
        """Gives the loom more treadles or shafts, which lift nothing yet, as far as the squares have room, or fewer."""
        held, across = self.squares.shape[axis], 1 - axis
        if frames > held and frames * self.squares.shape[across] > _HELD and not len(self.through[across]):
            return self.sent(across, through=True).framed(axis, frames)
        kept = self.squares.take(range(min(frames, held)), axis)
        return msgspec.structs.replace(self, squares=self._opened(kept, axis, max(0, min(frames, _HELD // self.squares.shape[across]) - kept.shape[axis])))

    def sent(self, axis: int, /, *, through: bool) -> Self:
        """Sends picks through treadles or ends through shafts, those that lift alike through the same, or draws every one in the squares themselves where they have room. The cloth stays as it is."""
        if through:
            _, first, alike = numpy.unique(self.squares, return_index=True, return_inverse=True, axis=axis)
            order = numpy.argsort(first)
            return self._sent(axis, (numpy.argsort(order)[alike.ravel()] + 1).astype(numpy.int32), self.squares.take(first[order], axis))
        if not self.drawable(axis):
            return self
        frames, lines = self.squares.shape[axis], self.through[axis]
        shown = numpy.where((lines > 0) & (lines <= frames), lines - 1, frames)
        return self._sent(axis, lines[:0], self._opened(self.squares, axis, 1).take(shown, axis))

    def _sent(self, axis: int, lines: Lines, squares: Lines, /) -> Self:
        picks, ends = self.through
        return msgspec.structs.replace(self, squares=squares, through=(picks, lines) if axis else (lines, ends))

    def _opened(self, squares: Lines, axis: int, added: int, /) -> Lines:
        """Adds rows or columns that lift nothing after the last."""
        return numpy.pad(squares, [(0, added if held == axis else 0) for held in range(2)], constant_values=self.letter(raised=False))

    def document(self, *, lettered: bool) -> dict[str, object]:
        """States the squares, picks and ends as a design does, with `lettered` the two letters they are drawn in too."""
        letters = {"letters": [{"name": ".", "raised": 0}, {"name": "x", "raised": 1}]} if lettered else {}
        lines = {entries: [{member: number} for number in through.tolist()] for (entries, member), through in zip(_LINES, self.through, strict=True)}
        return {**letters, _COLUMNS: self.squares.shape[1], "squares": [{"letter": letter} for letter in self.squares.ravel().tolist()], **lines}


class Drafting(Protocol):
    """Node that holds a draft."""

    @property
    def controls(self) -> BpyStruct:
        """Values of its controls by path."""

    def redraft(self, place: str, change: Callable[[Draft], Draft], /) -> None:
        """Changes the draft at a place as one drawing."""


class DraftSlot:
    """What a list of a draft or an entry in one shows as squares and counts. All of it is read from the controls and written to them."""

    name: str
    is_raised: Annotated[
        bool,
        bpy.props.BoolProperty(
            name="Warp on Top",
            description="Whether the warp passes over the weft here, in every place that shows the same square. Drag to draw several",
            get=lambda slot: slot.lifts,
            set=lambda slot, raised: slot.lift(raised=raised),
        ),
    ]
    frame: Annotated[
        tuple[tuple[bool, ...], ...],
        bpy.props.BoolVectorProperty(
            name="Shaft or Treadle", description="What this end or pick goes through. Drag to draw several", size=FRAMES, get=lambda slot: slot.sent, set=lambda slot, chosen: slot.send(chosen)
        ),
    ]
    lines: Annotated[
        int,
        bpy.props.IntProperty(
            name="Ends or Picks",
            description="Ends or picks of one repeat. More of them go on as it does, and none takes the draft away",
            min=0,
            max=_HELD,
            soft_max=64,
            get=lambda slot: slot.drafted(Draft.lines, usual=0),
            set=lambda slot, count: slot.redraw(lambda draft, axis: draft.resized(axis, count)),
        ),
    ]
    use_frames: Annotated[
        bool,
        bpy.props.BoolProperty(
            name="Shafts or Treadles",
            description="Send ends through shafts or picks through treadles, those that lift alike through the same. The cloth stays as it is",
            get=lambda slot: slot.drafted(lambda draft, axis: len(draft.through[axis]) > 0, usual=False),
            set=lambda slot, through: slot.redraw(lambda draft, axis: draft.sent(axis, through=through)),
        ),
    ]
    frames: Annotated[
        int,
        bpy.props.IntProperty(
            name="Shafts or Treadles",
            description="Shafts or treadles of the loom. New ones lift nothing yet",
            min=1,
            max=_HELD,
            soft_max=32,
            get=lambda slot: slot.drafted(lambda draft, axis: draft.squares.shape[axis], usual=1),
            set=lambda slot, count: slot.redraw(lambda draft, axis: draft.framed(axis, count)),
        ),
    ]
    first: Annotated[
        tuple[int, int], bpy.props.IntVectorProperty(name="First Shown", description="First end, pick, shaft or treadle drawn, where the panel has no room for all", size=2, min=1, default=(1, 1))
    ]

    @property
    def drafting(self) -> Drafting | None:
        """The node the slot belongs to."""
        raise NotImplementedError

    def drafted[T](self, read: Callable[[Draft, int], T], /, *, usual: T) -> T:
        """Reads something of the draft along the axis of this list."""
        held, (place, axis, _) = self.drafting, draft_line(self.name)
        return usual if held is None else read(Draft.read(held.controls, place), axis)

    def redraw(self, change: Callable[[Draft, int], Draft], /) -> None:
        """Changes the draft along the axis of this list."""
        held, (place, axis, _) = self.drafting, draft_line(self.name)
        if held is not None:
            held.redraft(place, lambda draft: change(draft, axis))

    @property
    def lifts(self) -> bool:
        """Whether the letter of this square puts the warp on top."""
        held = self.drafting
        letter = 0 if held is None else held.controls.get(f"{self.name}.letter", 0)
        return held is not None and bool(held.controls.get(f"{draft_line(self.name)[0]}.letters[{letter - 1}].raised", 0))

    def lift(self, *, raised: bool) -> None:
        """Puts the letter in this square that has the warp on top, or the one that has the weft there."""
        held = self.drafting
        if held is not None:
            held.controls[f"{self.name}.letter"] = Draft.read(held.controls, draft_line(self.name)[0]).letter(raised=raised)

    @property
    def sent(self) -> tuple[tuple[bool, ...], ...]:
        """The shaft or treadle of this end or pick among all that are offered."""
        held, member = self.drafting, draft_line(self.name)[2]
        number = 0 if held is None else held.controls.get(f"{self.name}.{member}", 0)
        return _offered(int(number))

    def send(self, chosen: Iterable[Iterable[bool]], /) -> None:
        """Sends this end or pick through the shaft or treadle newly chosen, as it goes through one alone."""
        held, path = self.drafting, f"{self.name}.{draft_line(self.name)[2]}"
        if held is not None:
            now = held.controls.get(path, 0)
            held.controls[path] = next((float(frame) for frame, on in enumerate(chain.from_iterable(chosen), 1) if on and frame != now), now)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _offered(number: int, /) -> tuple[tuple[bool, ...], ...]:
    """Every shaft or treadle an end or pick can go through as squares, the one it does among them. A panel asks for it at each square it draws."""
    return tuple(batched((frame == number for frame in range(1, FRAMES[0] * FRAMES[1] + 1)), FRAMES[1], strict=True))


def is_drawing(part: Part, /) -> bool:
    """Whether a record is a drawing on squares, which is one value however many entries it has."""
    squares = any(slot.record is not None and [control.kind for control in slot.record.controls] == ["entry"] for slot in part.slots)
    return squares and any(control.path == _COLUMNS for control in part.controls)


def draft_line(path: str, /) -> tuple[str, int, str]:
    """Reads the path of a list of a draft or of an entry in one.

    Returns:
        The place of the draft, the axis of its squares the list runs along, 0 for picks and 1 for ends, and the member that names a treadle or shaft.
    """
    place, _, entries = (path.rpartition("[")[0] if path.endswith("]") else path).rpartition(".")
    axis = next((axis for axis, (name, _) in enumerate(_LINES) if name == entries), 0)
    return place, axis, _LINES[axis][1]


def draw_draft(layout: bpy.types.UILayout, context: bpy.types.Context, slots: Mapping[str, DraftSlot], draft: Draft, place: str, /) -> None:
    """Draws a draft as weavers do: the cloth, over it the shaft of each end with the first shaft lowest, beside it the treadle of each pick, and in the corner what each treadle lifts.

    Without treadles the lift plan stands beside the cloth, and without shafts what each treadle lifts stands over it. A square
    of the cloth is the one it shows, so a click there changes every place that one shows in.
    """
    lists, (rows, columns), sent = tuple(slots[f"{place}.{entries}"] for entries, _ in _LINES), draft.squares.shape, tuple(len(lines) > 0 for lines in draft.through)
    for axis, line, frame in ((1, "Ends", "Shafts"), (0, "Picks", "Treadles")):
        row = layout.row(align=True)
        row.use_property_split = False
        row.prop(lists[axis], "lines", text=line)
        if draft.squares.size:
            through = row.row(align=True)
            through.enabled = not sent[axis] or draft.drawable(axis)
            through.prop(lists[axis], "use_frames", text=frame)
        if sent[axis]:
            row.prop(lists[axis], "frames", text="")
    if not draft.squares.size:
        return
    wide = 1.0 if context.region is None else max(1.0, context.region.width / Metrics.read(context).unit)
    most = min(_SHOWN, max(8, int(wide / _CELL)))

    def shown(axis: int, held: int, total: int, room: int, title: str, /) -> range:
        """What fits of some lines or frames, from the one a person chose where they are more."""
        if total <= room:
            return range(total)
        layout.prop(lists[axis], "first", index=held, text=title)
        start = min(lists[axis].first[held], total - room + 1) - 1
        return range(start, start + room)

    shafts, treadles = shown(1, 1, columns if sent[1] else 0, most // 2, "From Shaft"), shown(0, 1, rows if sent[0] else 0, most // 2, "From Treadle")
    over, beside = shafts or treadles, treadles or shafts
    ends, picks = shown(1, 0, draft.lines(1), most - len(beside), "From End"), shown(0, 0, draft.lines(0), most, "From Pick")
    across = len(ends) + len(beside)
    grid = layout.split(factor=min(1.0, across / wide)).column(align=True)
    grid.use_property_split, grid.scale_y = False, min(1.0, wide / across)

    def square(row: bpy.types.UILayout, index: int | None, /) -> None:
        if index is not None and draft.raised.any():
            row.prop(slots[f"{place}.squares[{index}]"], "is_raised", text="", toggle=True)
            return
        lacking = row.row(align=True)
        lacking.enabled = False
        lacking.prop(lists[0], "is_raised", text="", toggle=True)

    def sending(row: bpy.types.UILayout, axis: int, line: int, frame: int, /) -> None:
        row.prop(slots[f"{place}.{_LINES[axis][0]}[{line}]"], "frame", index=frame, text="", toggle=True)

    def block(lines: Iterable[int], *halves: Callable[[bpy.types.UILayout, int], None]) -> None:
        split, held = grid.split(factor=len(ends) / across) if beside else grid, tuple(lines)
        for half in halves[: 2 if beside else 1]:
            column = split.column(align=True)
            seq.iter(lambda line: half(column.row(align=True), line))(held)

    def threading(row: bpy.types.UILayout, frame: int, /) -> None:
        seq.iter(lambda end: sending(row, 1, end, frame) if sent[1] else square(row, frame * columns + end))(ends)

    def corner(row: bpy.types.UILayout, shaft: int, /) -> None:
        seq.iter(lambda treadle: square(row, treadle * columns + shaft))(treadles if shafts else ())

    def cloth(row: bpy.types.UILayout, pick: int, /) -> None:
        seq.iter(lambda end: square(row, draft.square(pick, end)))(ends)

    def treadling(row: bpy.types.UILayout, pick: int, /) -> None:
        seq.iter(lambda frame: sending(row, 0, pick, frame) if sent[0] else square(row, pick * columns + frame))(beside)

    block(reversed(over), threading, corner)
    block(picks, cloth, treadling)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
