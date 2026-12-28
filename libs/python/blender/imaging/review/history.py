"""Render history: stores each render as it finishes, and finds it again from the image or render slot that shows it."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
import datetime
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import ClassVar, Final, Self
from uuid import uuid4

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.icons import PreviewKey, PREVIEWS
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.screens.areas import EditorArea
from rasm.addons.screens.arrangements import EditorState
from rasm.addons.screens.image_editor import image_editors, reveal_render, shown_image
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view
from rasm.image_data.images import load_image, read_image
from rasm.image_data.settings import ImageSettings
from rasm.rasters.color.viewing import converted_image, DisplayView
from rasm.rasters.files.buffers import Depth, rgba
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.capture.frames import CompletedRender, picture_hash
from rasm.render.capture.results import Queued, RENDERS, ResultRead
from rasm.render.capture.slots import holds_picture, shown_slot
from rasm.render.delivery.deliverables import FinishedPicture
from rasm.render.execution.slots import RENDER_HISTORY
from rasm.render.previews.feeds import PictureFeed, PreviewPriority
from rasm.review.stored_renders import RenderFiles, RenderOrigin, StoredRender, StoredRenders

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

    # --- [READS]

    def item(self, key: ContentHash, /) -> int:
        """Returns the number of a render in every enum of this session, from 1."""
        return self._items.setdefault(key, len(self._items) + 1)

    def origin(self, scene: bpy.types.Scene, /) -> RenderOrigin:
        """Returns the scene, camera and moment of a render finishing now, which also names the scene to `StoredRenders.latest`."""
        camera = scene.camera
        return RenderOrigin(
            moment=datetime.datetime.now(datetime.UTC),
            session=self._named(scene.session_uid),
            blend_file=bpy.data.filepath,
            scene_name=scene.name,
            camera_name="" if camera is None else camera.name,
            engine=scene.render.engine,
        )

    def completed(self, render: StoredRender, config: PyOpenColorIO.Config, /) -> Outcome[CompletedRender]:
        """Opens the frame of a stored render under the color definitions of a config, reading its headers alone."""
        current, files = config.getCacheID(config.getCurrentContext()), self.stored.files(render.key)

        def opened(file: Multilayer) -> CompletedRender:
            frame = msgspec.structs.replace(
                CompletedRender.stored(file, config, space=Some(render.space), raw=option.of_optional(render.raw), sample=render.sample),
                picture=render.picture,
                blend_file=render.origin.blend_file,
                scene_name=render.origin.scene_name,
                camera_name=render.origin.camera_name,
                engine=render.origin.engine,
                version=render.origin.version,
                codes=Ok(files.codes.to_optional()),
            )
            self._opened[render.key] = current, render, frame
            return frame

        match self._opened.get(render.key):
            case (version, held, frame) if (version, held) == (current, render):
                return Ok(frame)
            case _:
                return Multilayer.read(files.frame).map(opened)

    def opened(self, image: bpy.types.Image, config: PyOpenColorIO.Config, /) -> Outcome[Option[CompletedRender]]:
        """Returns the frame of an image opened from the history, Nothing for any other image."""
        return self._tagged(image).bind(self.stored.get).map(lambda render: self.completed(render, config).map(Some)).default_value(Ok(NOTHING))

    def shown(self, context: bpy.types.Context, /) -> Option[StoredRender]:
        """Returns the stored render an Image Editor shows, opened from the history or still in a render slot."""

        def produced() -> Option[ContentHash]:
            space = context_member(context, bpy.types.SpaceImageEditor).to_option()
            return space.bind(lambda editor: option.of_optional(RENDERS[self.addon].shown(context.scene, editor))).bind(lambda number: option.of_optional(self._keys.get(number)))

        return shown_image(context.space_data).bind(self._tagged).or_else_with(produced).bind(self.stored.get)

    def latest(self, scene: bpy.types.Scene, /) -> Option[StoredRender]:
        """Returns the last render of a scene through its camera, made by this session or a queue."""
        origin = self.origin(scene)
        return option.of_optional(next((render for render in self.stored.latest(origin) if render.origin.camera_name == origin.camera_name), None))

    def displayed(self, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
        """Returns the editor's image and its stored render for drawing over it. Commands writing or measuring the picture read `selected`."""
        missing = partial(Fault.of, Reason.ABSENT, context.space_data, member="stored render")
        frame = self.shown(context).to_result_with(missing).bind(lambda render: self.completed(render, PyOpenColorIO.GetCurrentConfig()))
        return combined(shown_image(context.space_data).to_result_with(missing), frame).outcome

    def selected(self, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.Image, CompletedRender]]:
        """Returns the editor's image and its stored render, refusing a render slot that holds another picture by now."""

        def confirmed(render: StoredRender) -> Outcome[bool]:
            slot = context_member(context, bpy.types.SpaceImageEditor).to_option().bind(lambda space: shown_slot(context.scene, space))
            return slot.map(lambda pair: holds_picture(*pair, render.picture)).default_value(Ok(True))

        missing = partial(Fault.of, Reason.ABSENT, context.space_data, member="stored render")
        same = self.shown(context).to_result_with(missing).bind(confirmed)
        return same.filter_with(bool, lambda _: Fault.of(Reason.UNMET, context.space_data, member="the picture its stored render holds")).bind(lambda _: self.displayed(context))

    def finished(self, render: StoredRender, /) -> FinishedPicture:
        """Returns a stored render to deliver under the scene, camera, version and frame it was made with."""
        origin, frame = render.origin, None if render.sample is None else render.sample.frame
        return FinishedPicture.of(lambda: self.completed(render, PyOpenColorIO.GetCurrentConfig()), scene=origin.scene_name, camera=origin.camera_name, version=origin.version, frame=frame)

    def delivered(self, context: bpy.types.Context, /) -> Outcome[tuple[FinishedPicture, ...]]:
        """Returns the render an Image Editor shows to deliver, or the latest of the scene from any other editor."""
        missing = partial(Fault.of, Reason.ABSENT, context.space_data, member="stored render")
        shown = self.selected(context).bind(lambda _: self.shown(context).to_result_with(missing))
        latest = shown.or_else_with(lambda faults: context_member(context, bpy.types.Scene).bind(lambda scene: self.latest(scene).to_result_with(lambda: faults)))
        return latest.map(lambda render: (self.finished(render),))

    def image(self, image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, raw: bool = False) -> Outcome[ImageFile]:
        """Reads scene-linear pixels of an image opened from the history or any other, `raw` for a render before its effects."""

        def ordinary() -> Outcome[ImageFile]:
            match image.type, raw:
                case (("RENDER_RESULT" | "COMPOSITING" | "MULTILAYER"), True):
                    return Error(Fault.of(Reason.UNMET, image, member="explicit captured file and pass source"))
                case _:
                    return read_image(image, config)

        pixels = self.opened(image, config).bind(lambda held: held.map(lambda frame: scene_linear(frame, raw=raw)).default_with(ordinary))
        return pixels.map(lambda file: msgspec.structs.replace(file, pixels=rgba(file.pixels)) if raw else file)

    def show(self, context: bpy.types.Context, render: StoredRender, /) -> Outcome[bpy.types.Image]:
        """Opens a stored render in the current Image Editor, or in the one showing renders from any other editor."""
        settings = ImageSettings(colorspace=render.space, use_view_as_render=scene_referred(PyOpenColorIO.GetCurrentConfig(), render.space))
        opened = self.images.acquire(
            self.addon.manifest.id,
            lambda: load_image(self.stored.files(render.key).frame, settings, check_existing=False),
            fill=lambda image: bpy_call(image, image.rename, render.title).map(lambda _: image),
            content=render.key,
        )

        def shown(image: bpy.types.Image) -> Outcome[bpy.types.Image]:
            editor = context_member(context, bpy.types.SpaceImageEditor).bind(lambda _: EditorArea.current(context)).or_else_with(lambda _: reveal_render(context))
            return combined(EditorState.of(bpy.types.SpaceImageEditor, {"image": IdName.of(image)}), editor).bind(EditorState.applied).map(lambda _: image)

        return opened.bind(shown)

    def follow(self) -> Outcome[None]:
        """Shows each editor of renders the latest one of the scene in its window, nothing while that scene has none."""

        def followed(at: EditorArea, space: bpy.types.SpaceImageEditor) -> Outcome[object]:
            with at.override:
                match self.latest(at.window.scene):
                    case Some(render) as found:
                        return Ok(None) if self.shown(bpy.context) == found else self.show(bpy.context, render)
                    case _:
                        return write(space, {"image": at.window.scene.render_image})

        held = tuple((at, space) for at in image_editors().areas() if isinstance(space := at.area.spaces.active, bpy.types.SpaceImageEditor))
        shows = ((at, space) for at, space in held if space.image is not None and (space.image.type == "RENDER_RESULT" or self._tagged(space.image).is_some()))
        return accumulated(starmap(followed, shows)).map(lambda _: None)

    def _tagged(self, image: bpy.types.Image, /) -> Option[ContentHash]:
        return self.images.tag(self.addon.manifest.id, image).bind(lambda mark: option.of_optional(mark.content))

    def _named(self, scene: int, /) -> str:
        return f"{self._session}-{scene}"

    # --- [STORING]

    def store(self, completed: CompletedRender, settings: Snapshot, moment: datetime.datetime, /) -> Outcome[Option[StoredRender]]:
        """Stores a finished render with the settings of its scene, Nothing while the preferences turn the history off."""
        file = completed.file

        def filled(files: RenderFiles) -> Outcome[object]:
            codes = completed.codes.bind(lambda path: Ok(None) if path is None else files.keep_codes(path).map(lambda _: None))
            self.addon.log.faults(combined(_write_picture(completed, files.picture), codes).outcome)
            return files.keep_frame(file.path).bind(lambda _: files.settings.write(settings))

        def stored(picture: ContentHash, space: str, capacity: int) -> Outcome[Option[StoredRender]]:
            origin = RenderOrigin(
                moment=moment,
                session=completed.scene.map(lambda scene: self._named(scene.uid)).default_value(""),
                blend_file=completed.blend_file,
                scene_name=completed.scene_name,
                camera_name=completed.camera_name,
                engine=completed.engine,
                version=completed.version,
            )
            raw, spec = completed.raw.to_optional(), next(iter(file.parts.values()))
            made = origin.blend_file or origin.session, origin.scene_name, origin.camera_name, tuple(layer.name for layer in file.layers)
            key = content_hash(StoredRender, made, settings, space, raw, *option.of_optional(completed.sample).to_list(), picture)
            render = StoredRender(key=key, picture=picture, space=space, raw=raw, sample=completed.sample, size=(spec.full_width, spec.full_height), origin=origin)

            def linked(held: StoredRender) -> StoredRender:
                numbers = RENDERS[self.addon].held
                self._keys = {number: known for number, known in self._keys.items() if number in numbers} | ({} if completed.number is None else {completed.number: held.key})
                self.addon.log.faults(self.stored.trim(capacity, origin))
                return held

            return self.stored.add(render, filled).map(linked).map(Some)

        content = picture_hash(file, completed.finished) if completed.picture is None else Ok(completed.picture)
        space = completed.space.to_result_with(partial(Fault.of, Reason.ABSENT, file.path, member="captured output encoding"))
        return RENDER_HISTORY.read(self.addon).bind(lambda held: combined(content, space, Ok(held.capacity)).bind(stored) if held.capacity else Ok(NOTHING))

    def prepare(self, scene: bpy.types.Scene, _config: PyOpenColorIO.Config, /) -> Outcome[Callable[[CompletedRender], Outcome[None]]]:
        """Reads the settings a render is stored with while its scene still has them."""
        moment = datetime.datetime.now(datetime.UTC)

        def consumed(settings: Snapshot, completed: CompletedRender) -> Outcome[None]:
            return self.store(completed, settings, moment).map(lambda _: None)

        return Snapshot.capture(scene, owned=self.addon.owns).map(lambda settings: partial(consumed, settings))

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


def scene_linear(render: CompletedRender, /, *, raw: bool = False, view: Option[str] = NOTHING) -> Outcome[ImageFile]:
    """Reads a render in the scene-linear space of its config, `raw` before its effects."""
    return combined((render.source if raw else render.read)(view=view), render.source_encoding if raw else render.encoding).bind(
        lambda pixels, encoding: converted_image(render.config, PyOpenColorIO.ROLE_SCENE_LINEAR, pixels, source=encoding)
    )


def scene_referred(config: PyOpenColorIO.Config, space: str, /) -> bool:
    """Whether colors of a space are light of the scene, which a view still shows, and not the colors of a display or data."""
    found = option.of_optional(config.getColorSpace(space)).filter(lambda held: not held.isData())
    return found.filter(lambda held: held.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE).is_some()


def _write_picture(render: CompletedRender, path: Path, /) -> Outcome[Path]:
    """Writes a render at the size Blender draws previews, the first camera view of a stereo one."""
    side = bpy.app.render_preview_size
    view = option.of_optional(next(filter(None, (spec.get_string_attribute("view") for spec in render.file.parts.values())), None))
    return render.read(view=view).bind(lambda file: file.fitted((side, side))).bind(lambda file: file.written(path, Storage(depth=Depth.HALF), {}, render.config))


@contextmanager
def _history(addon: Addon, /) -> Generator[RenderHistory]:
    def released(gone: frozenset[ContentHash], /) -> Outcome[Option[str]]:
        return history.release(gone)

    with ExitStack() as scope:
        changed = scope.enter_context(addon.scheduler.deferred(released, captured=lambda _gone: None))
        history = RenderHistory(addon=addon, stored=StoredRenders(folder=addon.folder / "history", log=addon.log, changed=changed))
        scope.enter_context(ResultRead(capture=history.prepare, codes=True, queued=Queued.STILLS).declarations(addon))
        yield history


# --- [COMPOSITION] ----------------------------------------------------------------------

GALLERY: Final = PictureFeed[ContentHash, tuple[ContentHash, PreviewKey], None](
    wanted=lambda addon, context: HISTORY[addon].pictures(context), make=lambda addon, _key, request: HISTORY[addon].draw_picture(*request), rank=lambda _key: PreviewPriority.REST
)
HISTORY: Final = Resource[RenderHistory](made=_history, renewed=RenderHistory.renewed, prerequisites=(RENDER_HISTORY, RENDERS, PREVIEWS, GALLERY, RenderHistory.images))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HISTORY", "RenderHistory", "scene_linear"]
