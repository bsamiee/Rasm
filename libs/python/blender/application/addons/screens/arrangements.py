"""Change which editors a screen shows, and put them back where that is refused or stopped."""

from collections.abc import Callable, Generator, Mapping
from functools import partial
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.screens.areas import AreaRef, Edge, EditorArea, open_windows, window_screen
from rasm.addons.theme import Metrics
from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_FINISHED: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED"})

# --- [TYPES] ----------------------------------------------------------------------------


class EditorState(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of an area's editor, or of its region of one type, in the order they depend on each other."""

    region: "rna_enums.RegionTypeItems | None" = None
    values: tuple[tuple[Descriptor[bpy.types.Property], Value | bytes | BpyStruct], ...] = ()

    @classmethod
    def of(cls, root: type[BpyStruct], values: Mapping[str, Value | bytes | BpyStruct], region: "rna_enums.RegionTypeItems | None" = None) -> Outcome[Self]:
        """Resolves each setting of a space or region class."""
        return accumulated(Descriptor.resolve(root, path, bpy.types.Property).map(lambda setting: (setting, value)) for path, value in values.items()).map(
            lambda pairs: cls(region=region, values=pairs)
        )

    def applied(self, at: EditorArea) -> Outcome[Option[Self]]:
        """Writes the settings and returns the state they replaced, Nothing where the area has no such editor or region. A refusal undoes the earlier writes."""
        match self.region:
            case None:
                return self._written(at, option.of_optional(at.area.spaces.active))
            case kind:
                return at.within(kind).to_option().map(lambda target: self._written(target, target.region)).default_value(Ok(NOTHING))

    def _written(self, at: EditorArea, base: Option[RnaOwner]) -> Outcome[Option[Self]]:
        changes = list[tuple[RnaOwner, Descriptor[bpy.types.Property], Value | BpyStruct]]()
        with at.override:
            for setting, value in self.values:
                owner = base.filter(lambda held: isinstance(held, setting.root)).bind(lambda held: struct_at(held, setting.owner))
                match change := owner.map(lambda held: (held, setting.write(held, value))):
                    case Some((held, Ok(prior))):
                        changes.extend((held, setting, previous) for previous in prior.to_list())
                    case _:
                        failed = change.map(lambda pair: pair[1].map(lambda _: None)).default_value(Ok(None))
                        return accumulated((failed, *(descriptor.write(held, previous) for held, descriptor, previous in reversed(changes)))).map(lambda _: NOTHING)
        return Ok(Some(msgspec.structs.replace(self, values=tuple((setting, previous) for _, setting, previous in reversed(changes)))))


class EditorPlacement(msgspec.Struct, frozen=True, kw_only=True):
    """An editor type shown in the area itself, in a share split off one edge, or in a new window, and what is then changed in it."""

    ui_type: str
    where: tuple[Edge, float] | Literal["WINDOW"] | None = None
    changes: "tuple[EditorChange, ...]" = ()


type EditorChange = EditorPlacement | EditorState | Literal["MAXIMIZED", "FULLSCREEN"]


# --- [OPERATIONS] -----------------------------------------------------------------------


def arrange(at: EditorArea, /, *changes: EditorChange) -> Generator[float, None, Outcome[None]]:
    """Changes an area in order, one change on each pass of the main loop, as Blender lays out a new editor between them.

    `addon.scheduler.run` takes the steps. A refused change puts the screen back as it was, and so does closing the generator.

    Returns:
        The fault of the refused change, with those of putting the screen back.

    Yields:
        Share of the changes made.
    """
    undo = list[Callable[[], Outcome[None]]]()
    left = [(at.ref, change) for change in changes]

    def reverted() -> Outcome[None]:
        return accumulated(step() for step in reversed(undo)).map(lambda _: None)

    try:
        while left:
            (ref, change), *left = left
            live = ref.bind(AreaRef.resolve).to_result_with(partial(Fault.of, Reason.ABSENT, bpy.types.Area, member=ref.default_value("arranged editor")))
            match live.bind(partial(_changed, ref, change)):
                case Ok((revert, inside)):
                    undo.append(revert)
                    left = [*inside, *left]
                case Error(faults):
                    return Error((*faults, *reverted().swap().default_value(())))
            if left:
                yield len(undo) / (len(undo) + len(left))
    except BaseException:
        unwrap(reverted())
        raise
    return Ok(None)


def _changed(ref: Option[AreaRef], change: EditorChange, at: EditorArea) -> Outcome[tuple[Callable[[], Outcome[None]], tuple[tuple[Option[AreaRef], EditorChange], ...]]]:
    """Makes one change, and returns what takes it back with the changes it leaves to make in an editor it opened."""
    match change:
        case EditorState(region=region):
            prior = change.applied(at).bind(lambda held: held.to_result_with(partial(Fault.of, Reason.ABSENT, at.area, member=region or "active space")))
            return prior.map(lambda held: (partial(_undone, ref, held.applied), ()))
        case EditorPlacement(where=None, ui_type=ui_type, changes=changes):
            replaced = at.area.ui_type
            return at.retyped(ui_type).map(lambda _: (partial(_undone, ref, lambda live: live.retyped(replaced)), tuple((ref, change) for change in changes)))
        case EditorPlacement(where="WINDOW"):
            inside = msgspec.structs.replace(change, where=None)
            return _opened(at).map(lambda added: (partial(_run_in_window, window_screen(added.window), bpy.ops.wm.window_close, {}), ((added.ref, inside),)))
        case EditorPlacement(where=(side, share)):
            inside = msgspec.structs.replace(change, where=None)
            return _split(at, side, share).map(lambda added: (partial(_undone, ref, partial(_joined, added.ref)), ((added.ref, inside),)))
        case _ if at.window.screen.show_fullscreen:
            return Error(Fault.of(Reason.UNMET, at.area, member="tiled screen"))
        case fill:
            operator, properties = bpy.ops.screen.screen_full_area, {"use_hide_panels": fill == "FULLSCREEN"}
            return at.run(operator, properties, accept=_FINISHED).map(lambda _: (partial(_run_in_window, window_screen(at.window), operator, properties), ()))


def _undone[T](ref: Option[AreaRef], revert: Callable[[EditorArea], Outcome[T]]) -> Outcome[None]:
    return ref.bind(AreaRef.resolve).map(lambda at: revert(at).map(lambda _: None)).default_value(Ok(None))


def _run_in_window(owner: tuple[int, int], operator: OperatorFunction, properties: Mapping[str, OperatorValue]) -> Outcome[None]:
    held = next((EditorArea(window=window, area=area) for window in open_windows() if window_screen(window) == owner for area in window.screen.areas[:1]), None)
    return Ok(None) if held is None else held.run(operator, properties, accept=_FINISHED)


def _split(at: EditorArea, side: Edge, share: float) -> Outcome[EditorArea]:
    screen = at.window.screen
    before = frozenset(area.as_pointer() for area in screen.areas)
    if not (0.0 < share < 0.5 and at.area.as_pointer() in before):
        return Error(Fault.of(Reason.OUTSIDE, at.area, share, member="tiled area split share"))
    direction = "HORIZONTAL" if side in {"TOP", "BOTTOM"} else "VERTICAL"
    factor = 1.0 - share if side in {"TOP", "RIGHT"} else share

    def added(_: None) -> Outcome[EditorArea]:
        return next((Ok(EditorArea(window=at.window, area=area)) for area in screen.areas if area.as_pointer() not in before), Error(Fault.of(Reason.ABSENT, screen, member="screen.area_split")))

    return at.run(bpy.ops.screen.area_split, {"direction": direction, "factor": factor}, accept=_FINISHED).bind(added)


def _joined(added: Option[AreaRef], source: EditorArea) -> Outcome[None]:
    """Joins a split back while it still shares a whole edge with its source."""

    def join(other: EditorArea) -> Outcome[None]:
        a, b = source.area, other.area
        metrics = Metrics.read()
        gap = 2 * int(max(metrics.preferences.view.border_width, 1) * metrics.scale) - 1
        adjacent = source.window == other.window and any(
            at == other_at and size == other_size and max(across, other_across) - min(across + span, other_across + other_span) == gap
            for at, other_at, size, other_size, across, other_across, span, other_span in (
                (a.x, b.x, a.width, b.width, a.y, b.y, a.height, b.height),
                (a.y, b.y, a.height, b.height, a.x, b.x, a.width, b.width),
            )
        )
        return (
            Ok(adjacent)
            .filter(bool, Fault.of(Reason.UNMET, a, b, member="shared split edge"))
            .bind(lambda _: source.run(bpy.ops.screen.area_join, {"source_xy": (a.x + a.width // 2, a.y + a.height // 2), "target_xy": (b.x + b.width // 2, b.y + b.height // 2)}, accept=_FINISHED))
        )

    return _undone(added, join)


def _opened(at: EditorArea) -> Outcome[EditorArea]:
    before = frozenset(window.as_pointer() for window in open_windows())

    def found(_: None) -> Outcome[EditorArea]:
        match tuple(window for window in open_windows() if window.as_pointer() not in before):
            case (window,) if len(window.screen.areas) == 1:
                return Ok(EditorArea(window=window, area=window.screen.areas[0]))
            case _:
                return Error(Fault.of(Reason.ABSENT, bpy.types.Window, member="duplicated editor"))

    return at.run(bpy.ops.screen.area_dupli, context="INVOKE_DEFAULT", accept=_FINISHED).bind(found)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EditorPlacement", "EditorState", "arrange"]
