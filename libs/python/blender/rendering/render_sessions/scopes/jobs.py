"""Demand and scheduling shared by native Image Editor scopes."""

from collections.abc import Callable
from functools import partial
from operator import eq

import bpy

from rasm.datablocks.rna.structs import context_member
from rasm.editors.drawing.overlays import RedrawSignal
from rasm.editors.drawing.plots import Plot
from rasm.editors.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.records.faults import accumulated, Outcome
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority

# --- [OPERATIONS] -----------------------------------------------------------------------


def visible_editors(context: bpy.types.Context, editors: AreaQuery, enabled: Callable[[bpy.types.Screen], Outcome[bool]], /) -> Outcome[tuple[EditorArea, ...]]:
    """Locates matching editors on screens with the scope enabled."""
    windows = (window for manager in context_member(context, bpy.types.WindowManager).to_option().to_list() for window in manager.windows)
    located = editors.areas(windows)
    screens = tuple(dict.fromkeys(at.window.screen for at in located))

    def selected(shown: tuple[bool, ...]) -> tuple[EditorArea, ...]:
        active = dict(zip(screens, shown, strict=True))
        return tuple(at for at in located if active[at.window.screen])

    return accumulated(map(enabled, screens)).map(selected)


def scheduled[K: int | AreaRef, R](
    latest: PreviewCache[K, R, Plot], signal: RedrawSignal, slot: K, request: R, run: Callable[[object], Outcome[None]], *, same: Callable[[R, R], bool] = eq
) -> Outcome[tuple[PreviewJob, ...]]:
    """Requests one chart and schedules the generation only while its plot is missing."""
    changed, token, value = latest.wanting(slot, request, same=same)
    return signal.fired(changed=changed).map(lambda _: () if value.is_some() else (PreviewJob(place=slot, key=token, rank=PreviewPriority.SHOWN, run=partial(run, token)),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
