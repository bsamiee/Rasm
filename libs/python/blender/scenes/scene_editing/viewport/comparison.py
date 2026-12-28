"""Modal image comparison in the Image Editor and camera view."""

from collections.abc import Callable, Hashable
from contextlib import nullcontext
from functools import cached_property, partial

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.gestures import Travel
from rasm.addons.operators.modal import Modal, Tick
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.errors import BlenderReason
from rasm.editors.drawing.overlays import Overlay, RedrawTrigger, triggered
from rasm.editors.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.editors.theme import Metrics
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.scene_editing.viewport.slices import DIGIT_KEYS, SliceComparison, SliceLayout, SlicePicture

# --- [TYPES] ----------------------------------------------------------------------------


class SliceView[K: Hashable](SliceLayout, frozen=True, kw_only=True, dict=True):
    """Compare and select images in the Image Editor or 3D Viewport."""

    key: Identifier
    read: Callable[[Addon, bpy.types.Context], Outcome[tuple[SlicePicture[K], ...]]]
    choose: Callable[[Addon, bpy.types.Context, K], Outcome[None]]
    refreshes: tuple[RedrawTrigger, ...] = ()
    release: Option[Callable[[Addon, bpy.types.Scene, AreaRef], Outcome[None]]] = NOTHING
    spaces: tuple[type[bpy.types.SpaceImageEditor] | type[bpy.types.SpaceView3D], ...] = (bpy.types.SpaceImageEditor, bpy.types.SpaceView3D)

    @cached_property
    def opening(self) -> Operator:
        """Invokes comparison in an accepted editor's WINDOW region."""
        return Operator.of(key=self.key, invoke=self._modal, icon="ARROW_LEFTRIGHT")(self.compare)

    @cached_property
    def sessions(self) -> Resource[dict[int, SliceComparison[K]]]:
        """Open comparisons of an extension by the address of their editor."""
        return Resource(made=lambda _addon: nullcontext({}))

    @property
    def prerequisites(self) -> Declarations:
        """Sessions the operator, its drawing and its refreshes share."""
        return (self.sessions,)

    def compare(self, call: Call, /) -> Outcome[OperatorResult]:
        """Compare candidate images in the active editor."""
        match self._active(call.addon, call.context):
            case Some(SliceComparison(chosen=SlicePicture() as choice) as session):
                with session.at.override:
                    return self.choose(call.addon, bpy.context, choice.key).map(lambda _: Finished())
            case _:
                return Ok(Cancelled(reason="Open comparison interactively in an Image Editor or 3D View"))

    def _active(self, addon: Addon, context: bpy.types.Context, /) -> Option[SliceComparison[K]]:
        match context.area:
            case bpy.types.Area() as area:
                return option.of_optional(self.sessions[addon].get(area.as_pointer())).filter(lambda session: session.current(context))
            case _:
                return NOTHING

    def declarations(self, addon: Addon) -> Declarations:
        """Registers the operator, with the drawing and refreshes of its open comparisons."""

        def refreshed() -> Outcome[None]:
            def reload(session: SliceComparison[K]) -> Outcome[None]:
                if isinstance(at := session.live(), Some):
                    with at.value.override:
                        if session.current(bpy.context):
                            match self.read(addon, bpy.context).bind(session.loaded):
                                case Error(faults):
                                    return Error((*faults, *session.loaded(()).swap().default_value(())))
                                case held:
                                    return held
                return session.loaded(())

            return accumulated(map(reload, tuple(self.sessions[addon].values()))).map(lambda _: None)

        def reading(_metrics: Metrics) -> Outcome[Option[tuple[SliceComparison[K], tuple[gpu.types.GPUTexture, ...]]]]:
            match self._active(addon, bpy.context):
                case Some(session) if session.at.region.to_optional() == bpy.context.region:
                    return session.plates().map(lambda plates: Some((session, plates)))
                case _:
                    return Ok(NOTHING)

        overlays = tuple(Overlay(area=AreaQuery(space=space), read=reading, draw=lambda state, canvas: state[0].drawn(state[1], canvas), respect_overlays=False) for space in self.spaces)
        return (self.opening, *overlays, *triggered(addon, self.refreshes, refreshed))

    def _modal(self, addon: Addon, /) -> Modal[SliceComparison[K]]:
        sessions = self.sessions[addon]

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[SliceComparison[K]]:
            def opened(at: EditorArea, target: AreaRef) -> Outcome[SliceComparison[K]]:
                if target.address in sessions:
                    return Error(Fault.of(BlenderReason.TAKEN, "Comparison", member="editor region"))
                with at.override:
                    session = SliceComparison[K](at, target, self)
                    loaded = self.read(addon, bpy.context).bind(session.loaded)
                match loaded:
                    case Ok():
                        sessions[target.address] = session
                        session.redraw()
                        return Ok(session)
                    case Error(faults):
                        return Error((*faults, *released(session).swap().default_value(())))

            return (
                EditorArea
                .current(context)
                .filter_with(lambda at: isinstance(at.area.spaces.active, self.spaces), lambda at: Fault.of(Reason.OUTSIDE, at.area, member="comparison editor"))
                .bind(EditorArea.within)
                .bind(lambda at: at.ref.to_result_with(lambda: Fault.of(Reason.ABSENT, "Comparison", member="window and area")).bind(partial(opened, at)))
            )

        def released(session: SliceComparison[K]) -> Outcome[None]:
            sessions.pop(session.target.address, None)
            session.textures.clear()
            session.redraw()
            return self.release.map(lambda release: release(addon, session.scene, session.target)).default_value(Ok(None))

        def status(layout: bpy.types.UILayout, session: SliceComparison[K]) -> None:
            visible = session.visible
            index = session.highlighted
            if index is not None and 0 <= index < len(visible):
                layout.label(text=visible[index].label, translate=False)
            digits = min(len(visible), max(DIGIT_KEYS.values()) + 1)
            keys = f"1-{digits} / " if digits > 1 else "1 / " if digits else ""
            pages = "PageUp/PageDown · " if len(session.pages) > 1 else ""
            layout.label(text=bpy.app.translations.pgettext_iface("Hover to expand · Tab or arrows to focus"))
            layout.label(text=bpy.app.translations.pgettext_iface("{keys}Enter / Click to apply · {pages}Esc / RMB to close").format(keys=keys, pages=pages), translate=False)

        tick = Tick[SliceComparison[K]](interval=1.0 / 60.0, body=lambda _ctx, session, _elapsed: Ok(Some(session)))
        return Modal[SliceComparison[K]](
            begin=began, tick=tick, event=lambda context, session, event: Ok((session, session.step(context, event))), status=status, release=released, use_cursor_region=True, asks=True
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SliceView"]
