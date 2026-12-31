"""Render slots of a scene and the pictures in them."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

import bpy
from expression import Error, NOTHING, Ok, Option, option
from expression.extra.result import catch

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.records.files import make_folder
from rasm.records.hashes import ContentHash
from rasm.records.transactions import remove_on_exit, unwrap
from rasm.render.cameras import render_views
from rasm.render.capture.frames import picture_hash
from rasm.render.formats import OutputFormat
from rasm.render.paths.images import path_suffix

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SLOTS]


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


def private_slot(scope: ExitStack, scene: bpy.types.Scene, /) -> Outcome[None]:
    """Gives renders inside the scope a slot that goes with it, so they replace no picture someone made.

    Blender drops the last render when another starts and the scene keeps no previous ones, so the scene keeps one for the scope.

    Returns:
        Nothing, or the fault of a slot Blender would not add.
    """
    if scene.is_runtime_data or not any(slot.has_result for slot in slots_of(scene) if not slot.is_animation):
        return Ok(None)
    return write(scene, {"render_keep_previous": max(1, scene.render_keep_previous)}, scope=scope).bind(lambda _: added_slot(scope, scene))


def slots_of(scene: bpy.types.Scene, /) -> tuple[bpy.types.RenderSlot, ...]:
    """Returns the slots of a scene's Render Result, none before anything made it."""
    return option.of_optional(scene.render_image).map(lambda image: tuple(image.render_slots)).default_value(())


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

        return remove_on_exit(scope, closed, bpy_call(slots, slots.new, name=name)).map(lambda slot: setattr(slots, "active", slot))

    return present(scene, "render_image", scene.render_image).bind(opened)


# --- [PICTURES]


def holds_picture(scene: bpy.types.Scene, slot: bpy.types.RenderSlot, picture: ContentHash, /) -> Outcome[bool]:
    """Answers whether a slot holds this picture, reading the slot's own pixels."""
    return slot_picture(scene, slot.as_pointer()).map(picture.__eq__)


def slot_picture(scene: bpy.types.Scene, address: int, /) -> Outcome[ContentHash]:
    """Hashes the finished picture in a slot, as `CompletedRender.picture` states it."""
    with ExitStack() as scope:
        return saved_slot(scope, scene, address, layered=scene.render.use_multiview).bind(picture_hash)


def saved_slot(scope: ExitStack, scene: bpy.types.Scene, address: int, /, *, layered: bool = True) -> Outcome[Multilayer]:
    """Restores the visible slot after saving and keeps the saved picture for the scope."""
    with selected(scene, address) as shown:
        saved = shown.bind(lambda _: capture_folder(scope)).bind(lambda folder: save_lossless(scene, folder / "render.exr", layered=layered))
    return saved.bind(Multilayer.read)


def save_lossless(scene: bpy.types.Scene, path: Path, /, *, layered: bool = True) -> Outcome[Path]:
    """Writes the picture in the slot a scene shows with every pixel as it is, and with the passes of its view layers where `layered`."""

    def joined(file: Path) -> Outcome[Path]:
        views = {view.name: Path(path_suffix(str(file), view.file_suffix)) for view in render_views(scene.render)}
        return Multilayer.joined_views(file, views) if any(source != file and source.is_file() for source in views.values()) else Ok(file)

    with ExitStack() as scope:
        return write(scene.render.image_settings, OutputFormat.lossless(layered=layered).values, scope=scope).bind(lambda _: save_render(scene, path)).bind(joined)


def save_render(scene: bpy.types.Scene, path: Path, /) -> Outcome[Path]:
    """Writes the picture in the slot a scene shows, in the scene's output format."""
    return present(scene, "render_image", scene.render_image).bind(lambda image: bpy_call(image, image.save_render, str(path), scene=scene)).map(lambda _: path)


def capture_folder(scope: ExitStack, parent: Path | None = None, /) -> Outcome[Path]:
    """Keeps captured files until the reader finishes, beside their destination when they will be moved."""
    root = Ok(Path(bpy.app.tempdir)) if parent is None else make_folder(parent)
    return root.bind(
        lambda folder: catch(lambda: scope.enter_context(TemporaryDirectory(dir=folder, prefix=".")), exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, folder)).map(Path)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["active_slot", "holds_picture", "private_slot", "shown_slot"]
