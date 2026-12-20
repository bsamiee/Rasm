"""Modal image comparison in the Image Editor and camera view."""

from collections.abc import Callable, Hashable
from functools import cached_property, partial
from typing import ClassVar

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Body, Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.input.gestures import Travel
from rasm.addons.input.modal import Modal, Tick
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import Key
from rasm.editors.drawing.handlers import Overlay, Refresh, refreshing
from rasm.editors.resources.theme import Metrics
from rasm.editors.screens.areas import AreaQuery, AreaRef, Located
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.scene_editing.viewport.slices import DIGIT_KEYS, SliceComparison, SliceLayout, SlicePicture


class SliceView[K: Hashable](SliceLayout, frozen=True, kw_only=True, dict=True):
    """Compare and select images in the Image Editor or 3D Viewport."""

    asks: ClassVar[bool] = True
    key: Key
    read: Callable[[Identity, bpy.types.Context], Outcome[tuple[SlicePicture[K], ...]]]
    choose: Callable[[Identity, bpy.types.Context, K], Outcome[None]]
    refreshes: tuple[Refresh, ...] = ()
    release: Option[Callable[[Identity, bpy.types.Scene, AreaRef], Outcome[None]]] = NOTHING
    spaces: tuple[type[bpy.types.SpaceImageEditor] | type[bpy.types.SpaceView3D], ...] = (bpy.types.SpaceImageEditor, bpy.types.SpaceView3D)

    @cached_property
    def opening(self) -> Operator[Empty]:
        """Invokes comparison in an accepted editor's WINDOW region."""
        return Operator.of(Empty, named=Some(self.key), invoke=Some(self), icon=Some("ARROW_LEFTRIGHT"))(self.deferred)

    @staticmethod
    def deferred(_call: Call[Empty]) -> Outcome[Answer]:
        """Compare registered pictures. Hover to expand, 1-6/Enter/Click to apply, PageUp/PageDown to paginate, Esc/Right-click to close."""
        return Ok(Unchanged(reason="Open comparison interactively in an Image Editor or 3D View"))

    @property
    def prerequisites(self) -> tuple[Operator[Empty], ...]:
        """Operator acquiring the modal interaction and drawing callbacks."""
        return (self.opening,)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Registration also follows the operator when a panel references it."""
        return self.prerequisites

    def classed(self, body: Body[Empty], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Scopes session resources and connects modal tick animation and draw callbacks keyed by stable AreaRef."""
        identity = body.identity
        sessions: dict[int, SliceComparison[K]] = {}

        def active(context: bpy.types.Context) -> Option[SliceComparison[K]]:
            match context.area:
                case bpy.types.Area() as area:
                    return option.of_optional(sessions.get(area.as_pointer())).filter(lambda session: session.current(context))
                case _:
                    return NOTHING

        def refreshed() -> Outcome[None]:
            def reload(session: SliceComparison[K]) -> Outcome[None]:
                match session.live():
                    case Some(at):
                        with at.override:
                            match self.read(identity, bpy.context).bind(session.loaded) if session.current(bpy.context) else session.loaded(()):
                                case Ok() as displayed:
                                    return displayed
                                case Error(faults):
                                    return Error((*faults, *session.loaded(()).swap().default_value(())))
                    case _:
                        return session.loaded(())

            return accumulated(map(reload, tuple(sessions.values()))).map(lambda _: None)

        def began(context: bpy.types.Context, _travel: Travel) -> Outcome[SliceComparison[K]]:
            def opened(at: Located, target: AreaRef) -> Outcome[SliceComparison[K]]:
                if target.address in sessions:
                    return Error(Fault.of(HostReason.TAKEN, "Comparison", member="editor region"))
                with at.override:
                    session = SliceComparison[K](at, target, self)
                    loaded = self.read(identity, bpy.context).bind(session.loaded)
                match loaded:
                    case Ok():
                        sessions[target.address] = session
                        session.redraw()
                        return Ok(session)
                    case Error(faults):
                        return Error((*faults, *released(session).swap().default_value(())))

            return (
                Located
                .current(context)
                .filter_with(lambda at: isinstance(at.area.spaces.active, self.spaces), lambda at: Fault.of(Reason.OUTSIDE, at.area, member="comparison editor"))
                .bind(Located.within)
                .bind(lambda at: at.ref.to_result_with(lambda: Fault.of(Reason.ABSENT, "Comparison", member="window and area")).bind(partial(opened, at)))
            )

        def accepted(call: Call[Empty]) -> Outcome[Answer]:
            match active(call.context):
                case Some(SliceComparison(chosen=SlicePicture() as choice) as session):
                    with session.at.override:
                        return self.choose(identity, bpy.context, choice.key).map(lambda _: Done())
                case _:
                    return self.deferred(call)

        def released(session: SliceComparison[K]) -> Outcome[None]:
            sessions.pop(session.target.address, None)
            session.textures.clear()
            session.redraw()
            return self.release.map(lambda release: release(identity, session.scene, session.target)).default_value(Ok(None))

        def reading(_metrics: Metrics) -> Outcome[Option[tuple[SliceComparison[K], tuple[gpu.types.GPUTexture, ...]]]]:
            match active(bpy.context):
                case Some(session) if session.at.region.to_optional() == bpy.context.region:
                    return session.plates().map(lambda plates: Some((session, plates)))
                case _:
                    return Ok(NOTHING)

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
        modal = Modal[SliceComparison[K]](
            begin=began, tick=Some(tick), event=Some(lambda context, session, event: Ok((session, session.step(context, event)))), status=Some(status), release=Some(released), use_cursor_region=True
        )
        overlays = tuple(Overlay(area=AreaQuery(space=space), read=reading, drawn=lambda state, canvas: state[0].drawn(state[1], canvas), respect_overlays=False) for space in self.spaces)
        return (*modal.classed(msgspec.structs.replace(body, command=msgspec.structs.replace(body.command, run=accepted)), base), *overlays, *refreshing(identity, self.refreshes, refreshed))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["SliceView"]
