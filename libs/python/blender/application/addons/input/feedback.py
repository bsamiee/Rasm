"""Status bar and modal cursor ownership for each add-on registration."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from typing import Final, TYPE_CHECKING

from bl_ui.space_statusbar import STATUSBAR_HT_header
import bpy
from expression.collections import seq

from rasm.addons.registration.acquisitions import hook_draw
from rasm.addons.registration.resources import Resource

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class Feedback:
    """Window presentation shared by the active operators of one registration."""

    scope: ExitStack
    active: dict[bpy.types.Operator, tuple[bpy.types.Window, "rna_enums.WindowCursorItems | None", Callable[[bpy.types.Header, bpy.types.Context], None]]] = field(default_factory=dict, init=False)

    def draw(self, header: object, context: bpy.types.Context, /) -> None:
        """Draw the most recently attached operator's status for this window."""
        match header, next((draw for window, _, draw in reversed(self.active.values()) if window == context.window), None):
            case bpy.types.Header() as held, draw if draw is not None:
                draw(held, context)
            case _:
                return

    def attach(self, operator: bpy.types.Operator, window: bpy.types.Window, cursor: "rna_enums.WindowCursorItems | None", draw: Callable[[bpy.types.Header, bpy.types.Context], None], /) -> None:
        """Show the operator's status and optional modal cursor."""
        if not self.active:
            self.scope.callback(hook_draw(STATUSBAR_HT_header, self.draw, prepend=True))
        self.active[operator] = window, cursor, draw
        if cursor is not None:
            window.cursor_modal_set(cursor)

    def release(self, operator: bpy.types.Operator, /) -> None:
        """Restore the preceding modal cursor and remove the last status hook when idle."""
        held = self.active.get(operator)
        if held is None:
            return
        window, _, _ = held
        cursors = ((active, cursor) for active, (owner, cursor, _) in reversed(self.active.items()) if owner == window and cursor is not None)
        newest = next(cursors, None)
        owns_cursor = newest is not None and newest[0] == operator
        previous = next(cursors, None) if owns_cursor else None
        del self.active[operator]
        try:
            if owns_cursor:
                match previous:
                    case None:
                        window.cursor_modal_restore()
                    case _, cursor:
                        window.cursor_modal_set(cursor)
        finally:
            if not self.active:
                self.scope.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def redraw_status(window: bpy.types.Window, /) -> None:
    """Request a redraw of each status bar in the window."""
    seq.iter(lambda area: area.tag_redraw())(area for area in window.global_areas if area.type == "STATUSBAR")


@contextmanager
def feedback(_identity: object, /) -> Generator[Feedback]:
    with ExitStack() as stack:
        yield Feedback(scope=stack)


# --- [COMPOSITION] ----------------------------------------------------------------------

FEEDBACK: Final = Resource(made=feedback)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Feedback"]
