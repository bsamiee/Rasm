"""Render slots of a scene and the pictures in them."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.records.transactions import remove_on_exit, unwrap
from rasm.render.capture.frames import picture_hash
from rasm.render.formats import OutputFormat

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


def save_render(scene: bpy.types.Scene, path: Path, /) -> Outcome[Path]:
    """Writes the picture in the slot a scene shows, in the scene's output format."""
    match scene.render_image:
        case bpy.types.Image() as image:
            return catch(image.save_render, exception=RuntimeError)(str(path), scene=scene).map_error(partial(Fault.of, BlenderReason.REFUSED, image)).map(lambda _: path)
        case None:
            return Error(Fault.of(Reason.ABSENT, scene, member="render_image"))


def save_lossless(scene: bpy.types.Scene, path: Path, /, *, layered: bool = True) -> Outcome[Path]:
    """Writes the picture in the slot a scene shows with every pixel as it is, and with the passes of its view layers where `layered`."""
    with ExitStack() as scope:
        return write(scene.render.image_settings, OutputFormat.lossless(layered=layered).values, scope=scope).bind(lambda _: save_render(scene, path))


def slot_picture(scene: bpy.types.Scene, address: int, /) -> Outcome[ContentHash]:
    """Hashes the finished picture in a slot, as `CompletedRender.picture` states it."""
    try:
        with selected(scene, address) as shown, TemporaryDirectory(dir=bpy.app.tempdir) as folder:
            return shown.bind(lambda _: save_lossless(scene, Path(folder, "picture.exr"), layered=scene.render.use_multiview)).bind(Multilayer.read).bind(picture_hash)
    except OSError as error:
        return Error(Fault.of(Reason.UNWRITABLE, bpy.app.tempdir, error))


def holds_picture(scene: bpy.types.Scene, slot: bpy.types.RenderSlot, picture: ContentHash, /) -> Outcome[bool]:
    """Answers whether a slot holds this picture, reading the slot's own pixels."""
    return slot_picture(scene, slot.as_pointer()).map(picture.__eq__)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["active_slot", "holds_picture", "private_slot", "shown_slot"]
