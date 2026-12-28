"""Render history: stores each render as it finishes, and finds it again from the image or render slot that shows it."""

from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
import datetime
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import ClassVar, Final, Self
from uuid import uuid4

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.icons import PreviewKey, PREVIEWS
from rasm.addons.lifecycle.callbacks import reported_listener
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.addons.screens.image_editor import image_editors, show_image, shown_image
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import read_file
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.frames import CompletedRender, picture_hash, RenderOrigin
from rasm.render.capture.results import Queued, RENDERS, ResultRead
from rasm.render.capture.slots import active_slot, holds_picture, shown_slot
from rasm.render.delivery.deliverables import FinishedPicture
from rasm.render.execution.replay import own_settings
from rasm.render.execution.slots import RENDER_HISTORY
from rasm.render.previews.feeds import PictureFeed, PreviewPriority
from rasm.review.stored_renders import RenderFiles, StoredRender, StoredRenders

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(eq=False, slots=True, kw_only=True)
class RenderHistory:
    """Finished renders of one add-on, read as `HISTORY[addon]`.

    `stored` holds them on disk, and `changed` fires when one is stored, noted or removed, in this Blender or another.
    """

    images: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="stored_render", persistence=Persistence.USED)

    addon: Addon
    stored: StoredRenders
    changed: RedrawSignal = field(default_factory=RedrawSignal, init=False)
    _session: str = field(default_factory=lambda: uuid4().hex, init=False)
    _opened: dict[ContentHash, tuple[str, StoredRender, CompletedRender]] = field(default_factory=dict, init=False)
    _keys: dict[int, ContentHash] = field(default_factory=dict, init=False)
    _items: dict[ContentHash, int] = field(default_factory=dict, init=False)
    _editors: Mapping[AreaRef, ContentHash] = field(default_factory=dict, init=False)

    # --- [READS]

    def item(self, key: ContentHash, /) -> int:
        """Returns the number of a render in every enum of this session, from 1."""
        return self._items.setdefault(key, len(self._items) + 1)

    def completed(self, render: StoredRender, /) -> Outcome[CompletedRender]:
        """Opens the frame of a stored render under the color definitions of the moment, reading its headers alone."""
        config, files = PyOpenColorIO.GetCurrentConfig(), self.stored.files(render.key)
        current = config.getCacheID(config.getCurrentContext())

        def opened(file: Multilayer) -> CompletedRender:
            frame = msgspec.structs.replace(CompletedRender.stored(file, config, space=render.space, raw=render.raw, origin=render.origin), picture=render.picture, codes=Ok(files.codes.to_optional()))
            self._opened[render.key] = current, render, frame
            return frame

        match self._opened.get(render.key):
            case (version, held, frame) if (version, held) == (current, render):
                return Ok(frame)
            case _:
                return Multilayer.read(files.frame).map(opened)

    def key(self, image: bpy.types.Image, /) -> Option[ContentHash]:
        """Returns the key of the render an image was opened from, Nothing for any other image."""
        return self.images.tag(self.addon.manifest.id, image).bind(lambda mark: option.of_optional(mark.content))

    def shown(self, context: bpy.types.Context, /) -> Option[StoredRender]:
        """Returns the stored render an Image Editor shows, opened from the history or still in a render slot."""

        def produced() -> Option[ContentHash]:
            space = context_member(context, bpy.types.SpaceImageEditor).to_option()
            return space.bind(lambda editor: option.of_optional(RENDERS[self.addon].shown(context.scene, editor))).bind(lambda number: option.of_optional(self._keys.get(number)))

        return shown_image(context.space_data).bind(self.key).or_else_with(produced).bind(self.stored.get)

    def latest(self, scene: bpy.types.Scene, /) -> Option[StoredRender]:
        """Returns the last render of a scene through its camera, made by this session or a queue."""
        origin = RenderOrigin.of(scene)
        return option.of_optional(next((render for render in self.stored.latest(self._named(scene.session_uid), origin) if render.origin.camera_name == origin.camera_name), None))

    def rendered(self, scene: bpy.types.Scene, /) -> bool:
        """Whether a render slot or the history holds a picture of a scene through its camera."""
        return _filled_slot(scene).is_some() or self.latest(scene).is_some()

    def versions(self, scene: bpy.types.Scene, /) -> tuple[tuple[str, ContentHash | int], ...]:
        """Names every render of a scene's frame through its camera: the stored ones by key, newest first, then those a slot alone holds by number."""
        session, origin, renders = self._named(scene.session_uid), RenderOrigin.of(scene), self.stored.renders
        keys = frozenset(render.key for render in renders)

        def alike(made: RenderOrigin) -> bool:
            return made.camera_name == origin.camera_name and made.sample in {None, origin.sample}

        stored = ((render.title, render.key) for render in renders if render.shares_scene(session, origin) and alike(render.origin))
        slots = ((f"Render {number}", number) for number, made in RENDERS[self.addon].held.items() if self._keys.get(number) not in keys and made.scene_name == origin.scene_name and alike(made))
        return (*stored, *slots)

    def selected(self, context: bpy.types.Context, /) -> Outcome[StoredRender]:
        """Returns the stored render an Image Editor shows, for a command that writes or measures it, refusing a render slot that holds another picture by now."""

        def confirmed(render: StoredRender) -> Outcome[StoredRender]:
            slot = context_member(context, bpy.types.SpaceImageEditor).to_option().bind(lambda space: shown_slot(context.scene, space))
            same = slot.map(lambda pair: holds_picture(*pair, render.picture)).default_value(Ok(True))
            return same.filter_with(bool, lambda _: Fault.of(Reason.UNMET, context.space_data, member="the picture its stored render holds")).map(lambda _: render)

        return present(context.space_data, "stored render", self.shown(context)).bind(confirmed)

    def finished(self, render: StoredRender, /) -> FinishedPicture:
        """Returns a stored render to deliver under the scene, camera, version and frame it was made with."""
        return FinishedPicture(opened=lambda: self.completed(render), origin=render.origin)

    def delivered(self, context: bpy.types.Context, /) -> Outcome[tuple[FinishedPicture, ...]]:
        """Returns the render an Image Editor shows to deliver, or the latest of the scene from any other editor."""
        latest = self.selected(context).or_else_with(lambda faults: context_member(context, bpy.types.Scene).bind(lambda scene: self.latest(scene).to_result_with(lambda: faults)))
        return latest.map(lambda render: (self.finished(render),))

    def picture(self, scene: bpy.types.Scene, /) -> Outcome[bpy.types.Image | None]:
        """Returns the image of the latest render of a scene, the render slot of the scene where that holds it and the stored render elsewhere, or `None` before the first one."""
        slot = _filled_slot(scene)
        held = slot.bind(lambda shown: option.of_optional(RENDERS[self.addon].number(shown))).bind(lambda number: option.of_optional(self._keys.get(number)))
        match self.latest(scene):
            case Some(render) if slot.is_none() or held.filter(lambda key: key != render.key).is_some():
                return self.opened(render)
            case _:
                return Ok(scene.render_image if slot.is_some() else None)

    def show(self, context: bpy.types.Context, render: StoredRender, /) -> Outcome[bpy.types.Image]:
        """Opens a stored render in the current Image Editor, or in the one showing renders from any other editor."""
        return self.opened(render).bind(partial(show_image, context))

    def opened(self, render: StoredRender, /) -> Outcome[bpy.types.Image]:
        """Returns the image of a stored render, loaded once."""
        settings = ImageSettings(colorspace=render.space, use_view_as_render=scene_referred(PyOpenColorIO.GetCurrentConfig(), render.space))
        return self.images.acquire(
            self.addon.manifest.id,
            lambda: load_image(self.stored.files(render.key).frame, settings, check_existing=False),
            fill=lambda image: bpy_call(image, image.rename, render.title).map(lambda _: image),
            content=render.key,
        )

    def follow(self) -> Outcome[None]:
        """Shows each editor of renders the latest one of the scene in its window. An editor is empty over a scene without one, and follows on from there."""

        def followed(at: EditorArea, space: bpy.types.SpaceImageEditor) -> Outcome[object]:
            with at.override:
                return self.picture(at.window.scene).bind(lambda image: write(space, {"image": image}))

        shows = ((at, space) for at, space in _image_spaces() if space.image is None or space.image.type == "RENDER_RESULT" or self.key(space.image).is_some())
        return accumulated(starmap(followed, shows)).map(lambda _: None)

    def note_editors(self) -> None:
        """Remembers which editors show a stored render, as an undo to before that was opened takes its image."""
        self._editors = {ref: key for at, space in _image_spaces() if space.image is not None for key in self.key(space.image).to_list() for ref in at.ref.to_list()}

    def refill_editors(self) -> Outcome[Option[str]]:
        """Shows the stored renders again in the editors an undo emptied."""

        def refilled(at: EditorArea, key: ContentHash) -> Outcome[object]:
            match at.area.spaces.active, self.stored.get(key):
                case bpy.types.SpaceImageEditor(image=None) as space, Some(render):
                    with at.override:
                        return self.opened(render).bind(lambda image: write(space, {"image": image}))
                case _:
                    return Ok(None)

        return accumulated(refilled(at, key) for ref, key in self._editors.items() for at in ref.resolve().to_list()).map(lambda _: NOTHING)

    def _named(self, scene: int, /) -> str:
        return f"{self._session}-{scene}"

    # --- [STORING]

    def store(self, settings: Snapshot, moment: datetime.datetime, completed: CompletedRender, /) -> Outcome[None]:
        """Stores a finished render with the settings of its scene, unless the preferences turn the history off."""
        file = completed.file

        def filled(files: RenderFiles) -> Outcome[object]:
            codes = completed.codes.bind(lambda path: Ok(None) if path is None else files.keep_codes(path).map(lambda _: None))
            self.addon.log.faults(combined(_write_picture(completed, files.picture), codes).outcome)
            return files.keep_frame(file.path).bind(lambda _: files.settings.write(settings))

        def stored(picture: ContentHash, space: str, capacity: int) -> Outcome[None]:
            origin, session = completed.origin, "" if completed.scene is None else self._named(completed.scene.uid)
            raw, spec = completed.raw, next(iter(file.parts.values()))
            made = origin.blend_file or session, origin.scene_name, origin.camera_name, tuple(layer.name for layer in file.layers)
            key = content_hash(StoredRender, made, settings, space, raw, *option.of_optional(origin.sample).to_list(), picture)
            render = StoredRender(key=key, picture=picture, space=space, raw=raw, size=(spec.full_width, spec.full_height), moment=moment, session=session, origin=origin)

            def linked(held: StoredRender) -> None:
                numbers = RENDERS[self.addon].held
                self._keys = {number: known for number, known in self._keys.items() if number in numbers} | ({} if completed.number is None else {completed.number: held.key})
                self.addon.log.faults(self.stored.trim(capacity, {self._named(scene.session_uid) for scene in bpy.data.scenes}, origin.blend_file))

            return self.stored.add(render, filled).map(linked)

        content = picture_hash(file, completed.finished) if completed.picture is None else Ok(completed.picture)
        space = present(file.path, "captured output encoding", completed.space)
        return RENDER_HISTORY.read(self.addon).bind(lambda held: combined(content, space, Ok(held.capacity)).bind(stored) if held.capacity else Ok(None))

    def prepare(self, scene: bpy.types.Scene, _config: PyOpenColorIO.Config, /) -> Outcome[Callable[[CompletedRender], Outcome[None]]]:
        """Reads the settings a render is stored with while its scene still has them, those the render itself works with left as someone set them."""
        moment, own = datetime.datetime.now(datetime.UTC), own_settings(scene)
        captured = Snapshot.capture(scene, owned=self.addon.owns)
        settings = captured.map(lambda held: Snapshot(struct=held.struct, values={path: own.get(path, value) for path, value in held.values.items()}))
        return settings.map(lambda held: partial(self.store, held, moment))

    # --- [SESSION]

    def pictures(self, context: bpy.types.Context, /) -> Outcome[Mapping[ContentHash, tuple[ContentHash, PreviewKey]]]:
        """Returns the renders whose gallery picture does not match the view or theme, each with the picture it needs."""
        previews, config = PREVIEWS[self.addon], PyOpenColorIO.GetCurrentConfig()

        def stale(view: DisplayView) -> Mapping[ContentHash, tuple[ContentHash, PreviewKey]]:
            shown = PreviewKey.read(content_hash(RenderHistory, view.content_key, config.getCacheID(config.getCurrentContext())))
            return {render.key: (render.key, shown) for render in self.stored.renders if previews.read(render.key.hex(), shown).is_none()}

        return context_member(context, bpy.types.Scene).map(display_view).map(stale)

    def draw_picture(self, key: ContentHash, shown: PreviewKey, /) -> Outcome[None]:
        """Draws the gallery picture of a render through the view of the scene in the window."""
        previews, config = PREVIEWS[self.addon], PyOpenColorIO.GetCurrentConfig()

        def formed(render: StoredRender, view: DisplayView) -> Outcome[None]:
            pixels = read_file(self.stored.files(key).picture, config, colorspace=render.space).bind(lambda file: view.form(config, file.rgba(), file.colorspace))
            return pixels.bind(lambda plane: previews.written(key.hex(), shown, Some(shown.checkered(plane)))).map(lambda _: None)

        return self.stored.get(key).map(lambda render: context_member(bpy.context, bpy.types.Scene).map(display_view).bind(partial(formed, render))).default_value(Ok(None))

    def release(self, gone: frozenset[ContentHash], /) -> Outcome[Option[str]]:
        """Lets go of the icon, image and frame of each render that is gone, and redraws what lists the others."""
        seq.iter(self._opened.__delitem__)(self._opened.keys() & gone)
        images = tuple(image for image, tag in self.images.blocks(self.addon.manifest.id) if tag.content in gone)
        GALLERY.refresh(self.addon)
        return combined(accumulated(PREVIEWS[self.addon].dropped(key.hex()) for key in gone), remove_ids(images), self.changed.fired()).map(lambda *_: NOTHING)

    def renewed(self) -> Self:
        """Forgets the frames and slots of the file that was open."""
        self._opened.clear()
        self._keys.clear()
        return self


# --- [OPERATIONS] -----------------------------------------------------------------------


def _filled_slot(scene: bpy.types.Scene, /) -> Option[bpy.types.RenderSlot]:
    return active_slot(scene).filter(lambda slot: slot.has_result)


def _image_spaces() -> Iterator[tuple[EditorArea, bpy.types.SpaceImageEditor]]:
    return ((at, space) for at in image_editors().areas() if isinstance(space := at.area.spaces.active, bpy.types.SpaceImageEditor))


def scene_referred(config: PyOpenColorIO.Config, space: str, /) -> bool:
    """Whether colors of a space are light of the scene, which a view still shows, and not the colors of a display or data."""
    found = option.of_optional(config.getColorSpace(space)).filter(lambda held: not held.isData())
    return found.filter(lambda held: held.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE).is_some()


def _write_picture(render: CompletedRender, path: Path, /) -> Outcome[Path]:
    """Writes a render at the size Blender draws previews, the first camera view of a stereo one."""
    side = bpy.app.render_preview_size
    return render.read().bind(lambda file: file.fitted((side, side))).bind(lambda file: file.written(path, Storage(depth=Depth.HALF), {}, render.config))


@contextmanager
def _history(addon: Addon, /) -> Generator[RenderHistory]:
    def released(gone: frozenset[ContentHash], /) -> Outcome[Option[str]]:
        return history.release(gone)

    with ExitStack() as scope:
        changed = scope.enter_context(addon.scheduler.deferred(released, captured=lambda _gone: None))
        history = RenderHistory(addon=addon, stored=StoredRenders(folder=addon.folder / "history", log=addon.log, changed=changed))
        scope.enter_context(ResultRead(capture=history.prepare, codes=True, queued=Queued.STILLS).declarations(addon))
        refill = scope.enter_context(addon.scheduler.deferred(history.refill_editors, captured=lambda: None))
        events = bpy.app.handlers
        addon.listeners.attached(scope, reported_listener(addon, history, lambda *_: history.note_editors()), events.undo_pre, events.redo_pre)
        addon.listeners.attached(scope, lambda *_: refill(), events.undo_post, events.redo_post)
        yield history


# --- [COMPOSITION] ----------------------------------------------------------------------

GALLERY: Final = PictureFeed[ContentHash, tuple[ContentHash, PreviewKey], None](
    wanted=lambda addon, context: HISTORY[addon].pictures(context), make=lambda addon, _key, request: HISTORY[addon].draw_picture(*request), rank=lambda _key: PreviewPriority.REST
)
HISTORY: Final = Resource[RenderHistory](made=_history, renewed=RenderHistory.renewed, prerequisites=(RENDER_HISTORY, RENDERS, PREVIEWS, GALLERY, RenderHistory.images))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HISTORY", "RenderHistory"]
