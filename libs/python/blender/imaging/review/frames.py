"""Pictures Image Editors show, decoded once into the working space, and what is made of them between draws."""

from collections.abc import Callable, Generator, Hashable, Mapping
from contextlib import contextmanager
from functools import cached_property, partial
from itertools import chain
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final, Self

import bpy
from expression import identity, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.drawing.textures import uploaded
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import EditorArea
from rasm.addons.screens.image_editor import image_editors, shown_image, shows_image_type
from rasm.datablocks.ids.references import IdReference
from rasm.image_data.color import image_editor_view, working_space
from rasm.image_data.images import read_image, source_file
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.analysis.scopes import Clipping, stop_contours
from rasm.rasters.color.processors import basis
from rasm.rasters.color.viewing import captured_scene_source, converted_image, DisplayView
from rasm.rasters.files.buffers import fitted, rgba
from rasm.rasters.files.images import ImageFile, read_codes, read_file
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Outcome, present
from rasm.records.files import make_folder, read_with, remove_folder
from rasm.records.hashes import ContentHash
from rasm.render.capture.frames import CompletedRender
from rasm.render.capture.results import RENDERS, ResultRead
from rasm.render.capture.slots import shown_slot
from rasm.render.previews.feeds import PictureFeed
from rasm.review.history import HISTORY, scene_referred
from rasm.review.stored_renders import RenderFiles

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_AREA: Final = image_editors()
PICTURE: Final = shows_image_type("RENDER_RESULT", "IMAGE", "MULTILAYER")

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PIXELS]


class Plane(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Rows worked out between draws and uploaded at the first draw that shows them."""

    rows: NDArray[numpy.float32] | NDArray[numpy.bool]

    @cached_property
    def texture(self) -> Outcome[gpu.types.GPUTexture]:
        """Texture of the rows."""
        return uploaded(self.rows.astype(numpy.float32, copy=False))


class Frame(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Pixels of one picture in the working space, before its effects as well where they changed it, with the codes its file holds.

    `light` tells light of the scene, which a view still shows, from the colors of a file made for a display. `finished` are the display colors of a render an effect formed, which no view changes any more.
    """

    linear: NDArray[numpy.float32]
    working: str
    basis: NDArray[numpy.float64]
    config: PyOpenColorIO.Config
    light: bool = True
    before: NDArray[numpy.float32] | None = None
    codes: NDArray[numpy.uint8 | numpy.uint16] | None = None
    finished: ImageFile | None = None

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], working: str = PyOpenColorIO.ROLE_SCENE_LINEAR, /) -> Outcome[Self]:
        """Takes scene-linear pixels, the top row first."""
        return basis(config, working).map(lambda matrix: cls(linear=plane, working=working, basis=matrix, config=config))

    @property
    def size(self) -> tuple[int, int]:
        """Width and height in pixels."""
        height, width = self.linear.shape[:2]
        return width, height

    @property
    def memory(self) -> int:
        """Bytes of every array the frame holds."""
        finished = None if self.finished is None else self.finished.pixels
        return sum(held.nbytes for held in (self.linear, self.before, self.codes, finished) if held is not None)

    def sized(self, size: tuple[int, int], /) -> Outcome[Self]:
        """Returns the picture at a width and height, resampled in linear light and without the codes of its file."""

        def plane(held: NDArray[numpy.float32] | None) -> Outcome[NDArray[numpy.float32] | None]:
            return Ok(None) if held is None else fitted(held, size, exact=True)

        def joined(linear: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, colors: NDArray[numpy.float32] | None) -> Self:
            finished = None if self.finished is None or colors is None else msgspec.structs.replace(self.finished, pixels=colors)
            return msgspec.structs.replace(self, linear=linear, before=before, finished=finished, codes=None)

        if size == self.size:
            return Ok(self)
        return combined(fitted(self.linear, size, exact=True), plane(self.before), plane(None if self.finished is None else self.finished.pixels)).map(joined)

    def file(self, *, effects: bool = True) -> ImageFile:
        """Returns the picture in the working space, or ahead of its effects."""
        return ImageFile(pixels=rgba(self.linear if effects or self.before is None else self.before), colorspace=self.working)

    def shown(self, view: DisplayView, /, *, effects: bool = True) -> Outcome[ImageFile]:
        """Returns the picture in display colors, as an editor shows it through a view, or ahead of its effects."""
        return Ok(self.finished) if effects and self.finished is not None else view.image(self.config, self.file(effects=effects).pixels, self.working)

    def clipping(self) -> Option[Clipping]:
        """Finds the pixels with a channel at the lowest or highest code of the file, Nothing for a file without integer codes."""
        return option.of_optional(self.codes).map(Clipping.of)

    def contours(self) -> NDArray[numpy.bool]:
        """Marks a line at each whole stop from middle gray."""
        return stop_contours(Samples.in_basis(self.linear, self.basis))

    def reading(self, across: float, up: float, /) -> tuple[str, ...]:
        """Returns the exposure, scene-linear color and file code of the pixel at a share of the width and height."""
        width, height = self.size
        row, column = height - 1 - int(up * height), int(across * width)

        def stops(plane: NDArray[numpy.float32]) -> tuple[float, NDArray[numpy.float32]]:
            sample = Samples.in_basis(plane[row : row + 1, column : column + 1], self.basis)
            return float(Samples.exposures(sample.luminance)[0, 0]), sample.color[0, 0]

        exposure, color = stops(self.linear)
        before = "" if self.before is None else f", {stops(self.before)[0]:+.1f} before effects"
        codes = option.of_optional(self.codes).filter(lambda plane: plane.shape[:2] == (height, width))
        return (
            f"{exposure:+.1f} stops{before}",
            "  ".join(f"{channel} {value:.3f}" for channel, value in zip("RGB", color, strict=True)),
            *(f"File  {'  '.join(map(str, plane[row, column, :3]))}" for plane in codes.to_list()),
        )


# --- [SOURCES]


class PictureFile(msgspec.Struct, frozen=True, kw_only=True):
    """Image file as it was last written, its colors in `space`, or in the one its tags and name state."""

    path: Path
    modified: int
    size: int
    space: str | None = None

    @classmethod
    def of(cls, path: Path, space: str | None = None, /) -> Outcome[Self]:
        """Names a file with the time and size that tell one written again."""
        return read_with(Path.stat, path).map(lambda status: cls(path=path, modified=status.st_mtime_ns, size=status.st_size, space=space))


class PackedPicture(msgspec.Struct, frozen=True, kw_only=True):
    """Image packed in the blend file, as it was last packed, its colors in `space`."""

    image: IdReference[bpy.types.Image]
    size: int
    space: str


type Picture = ContentHash | int | PictureFile | PackedPicture
type Place = tuple[int, int | None, int, int]
"""Scene, image or none for a render slot, frame of the image or number of the render, and camera view."""


class FrameSource(msgspec.Struct, frozen=True, kw_only=True):
    """What a frame is made from: a stored render by its key, a render in a slot by its number, a file, or an image packed in the blend file, and the camera view of a stereo render, from 0."""

    picture: Picture
    working: str
    config: str
    view: int = 0

    @classmethod
    def of(cls, picture: Picture, view: int = 0, /) -> Outcome[Self]:
        """Names a picture under the working space and color definitions of the moment."""
        config = PyOpenColorIO.GetCurrentConfig()
        return working_space().space_name(config).map(lambda working: cls(picture=picture, working=working, config=config.getCacheID(config.getCurrentContext()), view=view))


class Frames(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Reads the picture each Image Editor shows, whether a slot, the history, a file or the blend file holds it.

    `limit` is how many bytes of frames stay once no editor shows them, so two pictures looked at in turn are read once each.
    """

    limit: int = 2 << 30

    @cached_property
    def pictures(self) -> PictureFeed[Place, FrameSource, Frame]:
        """Frames by the picture on screen."""
        return PictureFeed(
            wanted=lambda addon, context: _in_editors(context, partial(self.source, addon)),
            make=lambda addon, _place, source: self.decoded(addon, source),
            limit=self.limit,
            size=lambda frame: frame.memory,
        )

    def feed[R: Hashable, V](
        self,
        asked: Callable[[Addon, bpy.types.Context, FrameSource, Frame], Outcome[R | None]],
        make: Callable[[Addon, R], Outcome[V]],
        /,
        *,
        limit: int = 0,
        size: Callable[[V], int] = lambda _result: 1,
        follows: tuple[Callable[[Addon], RedrawSignal], ...] = (),
    ) -> PictureFeed[Place, R, V]:
        """Returns a feed made of the pictures on screen, `asked` once one is read, in the context of its editor, for the request it needs or nothing."""

        def wanted(addon: Addon, context: bpy.types.Context) -> Outcome[Mapping[Place, R]]:
            def answered(editor: bpy.types.Context) -> Outcome[Option[tuple[Place, R]]]:
                match self.shown(addon, editor):
                    case Some((place, source, frame)):
                        return asked(addon, editor, source, frame).map(lambda request: NOTHING if request is None else Some((place, request)))
                    case _:
                        return Ok(NOTHING)

            return _in_editors(context, answered)

        return PictureFeed(wanted=wanted, make=lambda addon, _place, request: make(addon, request), limit=limit, size=size, follows=(self.pictures.changed, *follows))

    def projected[R: Hashable, V](
        self, ask: Callable[[Addon, bpy.types.Context], Outcome[R | None]], make: Callable[[Frame, R], Outcome[V]], /, *, limit: int = 0
    ) -> PictureFeed[Place, tuple[FrameSource, R], V]:
        """Forms each active editor's frame with the settings requested for it."""

        def asked(addon: Addon, editor: bpy.types.Context, source: FrameSource, _frame: Frame) -> Outcome[tuple[FrameSource, R] | None]:
            return ask(addon, editor).map(lambda held: None if held is None else (source, held))

        def made(addon: Addon, request: tuple[FrameSource, R]) -> Outcome[V]:
            return self.read(addon, request[0]).bind(lambda frame: make(frame, request[1]))

        return self.feed(asked, made, limit=limit)

    # --- [READS]

    @staticmethod
    def place(addon: Addon, context: bpy.types.Context, /) -> Option[Place]:
        """Names the picture the context's Image Editor shows, in its scene: the image and its frame, or no image and the number of a render, 0 for one still being made, with the camera view. Another layer or pass than the finished one is none."""
        match context.scene, context.space_data:
            case (
                bpy.types.Scene() as scene,
                bpy.types.SpaceImageEditor(is_render_viewer=False, image=bpy.types.Image(type="IMAGE") as image, image_user=user)
                | bpy.types.SpaceImageEditor(
                    is_render_viewer=False, image=bpy.types.Image(type="MULTILAYER") as image, image_user=bpy.types.ImageUser(layer_name="" | "Composite", pass_name="" | "Combined") as user
                ),
            ):
                return Some((scene.session_uid, image.session_uid, user.frame_current, user.multilayer_view))
            case bpy.types.Scene() as scene, bpy.types.SpaceImageEditor(image_user=user) as editor:
                rendering = bpy.app.is_job_running("RENDER") and shown_slot(scene, editor).is_some()
                return option.of_optional(RENDERS[addon].shown(scene, editor) or (0 if rendering else None)).map(lambda number: (scene.session_uid, None, number, user.multilayer_view))
            case _:
                return NOTHING

    @staticmethod
    def view(context: bpy.types.Context, /) -> Outcome[DisplayView]:
        """Reads the view the context's Image Editor shows its picture through now."""
        image = present(context.space_data, "image", shown_image(context.space_data))
        return image.bind(lambda held: image_editor_view(context, held, PyOpenColorIO.GetCurrentConfig()))

    def shown(self, addon: Addon, context: bpy.types.Context, /) -> Option[tuple[Place, FrameSource, Frame]]:
        """Returns the picture the context's editor shows, with its place and source, once it is read."""

        def held(place: Place) -> Option[tuple[Place, FrameSource, Frame]]:
            return self.pictures.asked(addon, place).bind(lambda source: self.pictures.result(addon, source).bind(lambda made: made.to_option()).map(lambda frame: (place, source, frame)))

        return self.place(addon, context).bind(held)

    def made[R: Hashable, V](self, feed: PictureFeed[Place, R, V], addon: Addon, context: bpy.types.Context, /) -> Option[V]:
        """Returns what a feed made of the picture the context's editor shows, Nothing until it is ready or where it failed."""
        return self.place(addon, context).bind(partial(feed.shown, addon)).bind(lambda made: made.to_option())

    def read(self, addon: Addon, source: FrameSource, /, *, codes: bool = True) -> Outcome[Frame]:
        """Returns a frame an editor shows, or reads it again, without the integer codes of its file when told so."""
        return self.pictures.result(addon, source).default_with(lambda: self.decoded(addon, source, codes=codes))

    def source(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[tuple[Place, FrameSource]]]:
        """Finds what to read for the picture the context's Image Editor shows, Nothing for data and for pixels painted since they were saved."""

        def held(place: Place) -> Outcome[Picture | None]:
            match HISTORY[addon].shown(context), context.space_data, place:
                case Some(render), _, _:
                    return Ok(render.key)
                case _, bpy.types.SpaceImageEditor(image=bpy.types.Image() as image, image_user=user), (_, int(), _, _):
                    return _saved_picture(image, user)
                case _, _, (_, _, number, _):
                    return Ok(number)

        def sourced(place: Place) -> Outcome[Option[tuple[Place, FrameSource]]]:
            return held(place).bind(partial(_source, view=place[-1])).map(lambda found: found.map(lambda source: (place, source)))

        return self.place(addon, context).map(sourced).default_value(Ok(NOTHING))

    @staticmethod
    def sourced(addon: Addon, image: bpy.types.Image, /) -> Outcome[Option[FrameSource]]:
        """Finds what to read for an image no editor has to show, a render result standing for the render in its active slot."""
        slot = image.render_slots.active
        rendered = HISTORY[addon].key(image).to_optional() or (None if slot is None else RENDERS[addon].number(slot))
        return (_saved_picture(image) if rendered is None else Ok(rendered)).bind(_source)

    # --- [WORK]

    @staticmethod
    def decoded(addon: Addon, source: FrameSource, /, *, codes: bool = True) -> Outcome[Frame]:
        """Decodes a picture into the working space, with the integer codes of its file or without."""
        config = PyOpenColorIO.GetCurrentConfig()

        def framed(linear: ImageFile, coded: Path | None, *, before: ImageFile | None = None, finished: ImageFile | None = None, light: bool = True) -> Outcome[Frame]:
            levels = NOTHING if coded is None or not codes else addon.log.to_option(read_codes(coded)).bind(identity)
            changed = None if before is None or numpy.array_equal(before.pixels, linear.pixels) else before.pixels
            return Frame.of(config, linear.pixels, linear.colorspace).map(lambda frame: msgspec.structs.replace(frame, light=light, before=changed, codes=levels.to_optional(), finished=finished))

        def linear(file: ImageFile, encoding: Option[PyOpenColorIO.Processor]) -> Outcome[ImageFile]:
            return converted_image(config, source.working, file, source=encoding)

        def rendered(completed: CompletedRender) -> Outcome[Frame]:
            def joined(finished: ImageFile, light: ImageFile) -> Outcome[Frame]:
                before = combined(completed.source(view=source.view), completed.source_encoding).bind(linear).to_option().to_optional()
                return framed(light, addon.log.to_option(completed.codes).to_optional(), before=before, finished=None if scene_referred(config, finished.colorspace) else finished)

            return completed.read(view=source.view).bind(lambda finished: completed.encoding.bind(partial(linear, finished)).bind(partial(joined, finished)))

        def filed(file: PictureFile) -> Outcome[Frame]:
            def read(held: Multilayer) -> Outcome[ImageFile]:
                if any(layer.name for layer in held.layers):
                    return CompletedRender.stored(held, config, space=file.space or PyOpenColorIO.ROLE_SCENE_LINEAR).read(view=source.view)
                return read_file(file.path, config, colorspace=file.space)

            def opened(held: ImageFile) -> Outcome[Frame]:
                return captured_scene_source(config, held.colorspace).bind(partial(linear, held)).bind(lambda plane: framed(plane, file.path, light=scene_referred(config, held.colorspace)))

            return Multilayer.read(file.path).bind(read).bind(opened)

        match source.picture:
            case PictureFile() as file:
                return filed(file)
            case PackedPicture(image=image, space=space):
                pixels = image.resolve().bind(lambda held: read_image(held, config, working=source.working))
                return pixels.bind(lambda plane: framed(plane, None, light=scene_referred(config, space)))
            case int(number):
                with RENDERS[addon].read(number) as slot:
                    written = Ok(_written_codes(addon, number).codes.to_optional())
                    return slot.map(lambda completed: msgspec.structs.replace(completed, codes=written)).bind(rendered)
            case key:
                return present("Render history", "that render", HISTORY[addon].stored.get(key)).bind(HISTORY[addon].completed).bind(rendered)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The history with the renders in it, the files a slot cannot give back, and the frames."""
        return (HISTORY, WRITTEN_CODES, self.pictures)

    @staticmethod
    def declarations(addon: Addon) -> Declarations:
        """Returns the reader that keeps the integer file of each finished render for as long as a slot holds it."""

        def kept(completed: CompletedRender) -> Outcome[None]:
            held = frozenset(map(str, RENDERS[addon].held))
            seq.iter(lambda folder: addon.log.faults(remove_folder(folder)))(tuple(folder for folder in WRITTEN_CODES[addon].iterdir() if folder.name not in held))

            def stored(number: int, path: Path) -> Outcome[Path]:
                files = _written_codes(addon, number)
                return make_folder(files.folder).bind(lambda _: files.keep(path, codes=True))

            return completed.codes.bind(lambda path: Ok(None) if path is None or completed.number is None else stored(completed.number, path).map(lambda _: None))

        return (ResultRead(capture=lambda _scene, _config: Ok(kept), codes=True),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _in_editors[R](context: bpy.types.Context, ask: Callable[[bpy.types.Context], Outcome[Option[tuple[Place, R]]]], /) -> Outcome[Mapping[Place, R]]:
    """Asks for the picture of every open Image Editor in the editor's own context."""

    def answered(at: EditorArea) -> Outcome[Option[tuple[Place, R]]]:
        with at.override:
            return ask(bpy.context)

    editors = () if context.window_manager is None else IMAGE_AREA.areas(context.window_manager.windows)
    return accumulated(map(answered, editors)).map(lambda rows: dict(chain.from_iterable(row.to_list() for row in rows)))


def _source(picture: Picture | None, /, view: int = 0) -> Outcome[Option[FrameSource]]:
    return Ok(NOTHING) if picture is None else FrameSource.of(picture, view).map(Some)


def _saved_picture(image: bpy.types.Image, user: bpy.types.ImageUser | None = None, /) -> Outcome[PictureFile | PackedPicture | None]:
    """Finds the file, or the pack in the blend file, that holds the colors an editor shows of an image, `None` for data and for pixels painted since."""
    settings = image.colorspace_settings
    match image:
        case bpy.types.Image(type="MULTILAYER"):
            path = Path(image.filepath_from_user(image_user=user))
            return PictureFile.of(path) if path.is_file() and not image.packed_files else Ok(None)
        case _ if settings.is_data:
            return Ok(None)
        case bpy.types.Image(source="FILE", is_dirty=False, is_multiview=False, packed_file=bpy.types.PackedFile(size=size)):
            return Ok(PackedPicture(image=IdReference.of(image), size=size, space=settings.name))
        case _:
            return source_file(image, image_user=user).map(lambda held: PictureFile.of(held, settings.name)).default_value(Ok(None))


def _written_codes(addon: Addon, number: int, /) -> RenderFiles:
    return RenderFiles(WRITTEN_CODES[addon] / str(number))


@contextmanager
def _codes_folder(_addon: Addon, /) -> Generator[Path]:
    with TemporaryDirectory(dir=bpy.app.tempdir or None) as folder:
        yield Path(folder)


# --- [COMPOSITION] ----------------------------------------------------------------------

WRITTEN_CODES: Final = Resource[Path](made=_codes_folder)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PICTURE", "Frame", "FrameSource", "Frames", "PackedPicture", "PictureFile"]
