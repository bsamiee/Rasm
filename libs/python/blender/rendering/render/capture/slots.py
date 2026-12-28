"""Render slots of a scene, and the finished render each one holds."""

from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from functools import partial
from itertools import count
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.screens.areas import AreaQuery
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.records.transactions import remove_on_exit, unwrap
from rasm.render.capture.files import exr_format, save_canonical, save_render
from rasm.render.capture.frames import CompletedRender, FrameCapture, picture_hash

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class _SlotRenders:
    """Captured renders by number, and the number each slot holds, `None` for a picture nobody captured.

    A slot is known by its address, as every render moves the names Blender gives. An address leaves with its slot.
    """

    identify: Callable[[IdReference[bpy.types.Scene], int], None]
    numbers: dict[int, int | None] = field(default_factory=dict)
    captures: dict[int, FrameCapture] = field(default_factory=dict)
    pictures: dict[int, ContentHash] = field(default_factory=dict)
    fresh: Iterator[int] = field(default_factory=partial(count, 1))

    def numbered(self, address: int, /) -> int:
        """Numbers the render that just filled a slot."""
        self.numbers[address] = number = next(self.fresh)
        return number

    def captured(self, capture: FrameCapture, /) -> FrameCapture:
        """Keeps what made a numbered render for as long as a slot holds it."""
        self.captures[capture.number] = capture
        return capture

    def cleared(self) -> "_SlotRenders":
        self.numbers.clear()
        self.captures.clear()
        self.pictures.clear()
        return self

    def live(self) -> Mapping[int, int | None]:
        """Returns the number at each slot address, after forgetting slots Blender removed or emptied and the renders only they held."""
        held = {slot.as_pointer() for scene in bpy.data.scenes for slot in slots_of(scene) if not slot.is_animation and slot.has_result}
        self.numbers = {address: number for address, number in self.numbers.items() if address in held}
        kept = frozenset(self.numbers.values())
        self.captures = {number: capture for number, capture in self.captures.items() if number in kept}
        self.pictures = {number: picture for number, picture in self.pictures.items() if number in kept}
        return self.numbers


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SLOTS]


def slots_of(scene: bpy.types.Scene, /) -> tuple[bpy.types.RenderSlot, ...]:
    """Returns the slots of a scene's Render Result, none before anything made it."""
    return option.of_optional(scene.render_image).map(lambda image: tuple(image.render_slots)).default_value(())


def active_slot(scene: bpy.types.Scene, /) -> Option[bpy.types.RenderSlot]:
    """Returns the slot a scene's Render Result shows, which a render that starts makes its own."""
    return option.of_optional(scene.render_image).bind(lambda image: option.of_optional(image.render_slots.active))


def shown_slot(scene: bpy.types.Scene | None, space: bpy.types.SpaceImageEditor, /) -> Option[tuple[bpy.types.Scene, bpy.types.RenderSlot]]:
    """Returns the scene and slot of the Render Result an Image Editor or Render Viewer shows."""
    match space.render_scene if space.is_render_viewer else scene:
        case bpy.types.Scene(render_image=bpy.types.Image(type="RENDER_RESULT") as image) as owner if space.image == image:
            slot = option.of_optional(next((held for held in image.render_slots if held.name == space.render_slot), None)) if space.is_render_viewer else active_slot(owner)
            return slot.map(lambda held: (owner, held))
        case _:
            return NOTHING


@contextmanager
def selected(scene: bpy.types.Scene, address: int, /) -> Generator[Outcome[None]]:
    """Shows a slot for the scope, as Blender saves only the one shown, or an `ABSENT` fault once the scene has none at that address."""
    with ExitStack() as scope:
        match scene.render_image, next((index for index, slot in enumerate(slots_of(scene)) if slot.as_pointer() == address), None):
            case bpy.types.Image(render_slots=slots), int(index):
                yield write(slots, {"active_index": index}, scope=scope).map(lambda _: None)
            case _:
                yield Error(Fault.of(Reason.ABSENT, scene, member="render slot"))


def added_slot(scope: ExitStack, scene: bpy.types.Scene, name: str = "", /) -> Outcome[None]:
    """Shows a new snapshot slot, which the next render fills and Blender then keeps. The scope removes it and shows the one before again."""

    def opened(image: bpy.types.Image) -> Outcome[None]:
        slots = image.render_slots
        scope.callback(setattr, slots, "active_index", slots.active_index)

        def closed(slot: bpy.types.RenderSlot) -> None:
            slots.active = slot
            unwrap(call_operator(bpy.ops.image.remove_render_slot, {}, override=bpy.context.temp_override(area=None, edit_image=image)))

        made = catch(slots.new, exception=RuntimeError)(name=name).map_error(partial(Fault.of, BlenderReason.REFUSED, slots, member=slots.new.__name__))
        return remove_on_exit(scope, closed, made).map(lambda slot: setattr(slots, "active", slot))

    return option.of_optional(scene.render_image).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="render_image")).bind(opened)


def private_slot(scope: ExitStack, scene: bpy.types.Scene, /) -> Outcome[None]:
    """Gives renders inside the scope a slot that goes with it, so they replace no picture someone made.

    Blender drops the last render when another starts and the scene keeps no previous ones, so the scene keeps one for the scope.

    Returns:
        Nothing, or the fault of a slot Blender would not add.
    """
    if scene.is_runtime_data or not any(slot.has_result for slot in slots_of(scene) if not slot.is_animation):
        return Ok(None)
    return write(scene, {"render_keep_previous": max(1, scene.render_keep_previous)}, scope=scope).bind(lambda _: added_slot(scope, scene))


# --- [PICTURES]


def slot_picture(scene: bpy.types.Scene, address: int, /) -> Outcome[ContentHash]:
    """Hashes the finished picture in a slot, as `CompletedRender.picture` states it."""
    settings = scene.render.image_settings
    try:
        with selected(scene, address) as shown, TemporaryDirectory(dir=bpy.app.tempdir) as folder, exr_format(layered=scene.render.use_multiview).held(settings) as formatted:
            return shown.bind(lambda _: formatted).bind(lambda _: save_render(scene, Path(folder, "picture.exr"))).bind(Multilayer.read).bind(picture_hash)
    except OSError as error:
        return Error(Fault.of(Reason.UNWRITABLE, bpy.app.tempdir, error))


def holds_picture(scene: bpy.types.Scene, slot: bpy.types.RenderSlot, picture: ContentHash, /) -> Outcome[bool]:
    """Answers whether a slot holds this picture, reading the slot's own pixels."""
    return slot_picture(scene, slot.as_pointer()).map(picture.__eq__)


# --- [RENDERS]


@contextmanager
def _slot_renders(addon: Addon) -> Generator[_SlotRenders]:
    def identified(handle: IdReference[bpy.types.Scene], address: int) -> Outcome[Option[str]]:
        held = RENDER_SLOTS[addon]

        def named(picture: ContentHash) -> Option[str]:
            held.numbers[address] = max((number for number, known in held.pictures.items() if known == picture), default=None)
            AreaQuery(space=bpy.types.SpaceImageEditor).redraw()
            return NOTHING

        return handle.resolve().bind(lambda scene: slot_picture(scene, address)).map(named)

    with addon.scheduler.deferred(identified, captured=lambda _handle, _address: None) as identify:
        yield _SlotRenders(identify=identify)


def shown_render(addon: Addon, scene: bpy.types.Scene | None, space: bpy.types.SpaceImageEditor, /) -> int | None:
    """Returns the number of the captured render an Image Editor or Render Viewer shows, `None` for a picture nobody captured.

    A snapshot of the last render is a copy in a slot of its own. Its pixels are read once, after this draw, and the editors draw again once it has its number.
    """
    held = RENDER_SLOTS[addon]
    match shown_slot(scene, space).filter(lambda shown: not shown[1].is_animation and shown[1].has_result):
        case Some((owner, slot)):
            numbers, address = held.live(), slot.as_pointer()
            if slot.is_snapshot and address not in numbers:
                held.numbers[address] = None
                held.identify(IdReference.of(owner), address)
            return numbers.get(address)
        case _:
            return None


def held_renders(addon: Addon, /) -> frozenset[int]:
    """Returns the numbers of the captured renders some slot still holds."""
    return frozenset(number for number in RENDER_SLOTS[addon].live().values() if number is not None)


@contextmanager
def read_slot(addon: Addon, number: int, /) -> Generator[Outcome[CompletedRender]]:
    """Opens a captured render again from its slot, with the facts it was captured with. Its file goes with the scope, and no reader is called."""
    held = RENDER_SLOTS[addon]
    address = next((place for place, known in held.live().items() if known == number), None)

    def saved(capture: FrameCapture, place: int, folder: Path) -> Outcome[CompletedRender]:
        def opened(scene: bpy.types.Scene) -> Outcome[Multilayer]:
            with selected(scene, place) as shown:
                return shown.bind(lambda _: save_canonical(scene.render.image_settings, partial(save_render, scene), folder / "render.exr", ())).bind(Multilayer.read)

        def completed(file: Multilayer) -> Outcome[CompletedRender]:
            return option.of_optional(held.pictures.get(number)).map(Ok).default_with(lambda: picture_hash(file, capture.finished_layer(file))).map(partial(capture.completed, file))

        return capture.scene.resolve().bind(opened).bind(completed)

    match held.captures.get(number), address:
        case FrameCapture() as capture, int(place):
            with ExitStack() as scope:
                folder = catch(lambda: scope.enter_context(TemporaryDirectory(dir=bpy.app.tempdir)), exception=OSError)()
                yield folder.map_error(partial(Fault.of, Reason.UNWRITABLE, bpy.app.tempdir)).map(Path).bind(partial(saved, capture, place))
        case _:
            yield Error(Fault.of(Reason.ABSENT, addon, number, member="a render slot holding that render"))


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDER_SLOTS: Final = Resource[_SlotRenders](made=_slot_renders, renewed=_SlotRenders.cleared)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_SLOTS", "active_slot", "held_renders", "holds_picture", "read_slot", "shown_render", "shown_slot"]
