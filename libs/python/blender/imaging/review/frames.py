"""Scene-linear pixels of the pictures Image Editors show, with the readings taken from them."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager
from functools import cached_property, partial
from itertools import chain
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.textures import uploaded
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import EditorArea
from rasm.addons.screens.image_editor import image_editors, shown_image
from rasm.image_data.color import image_editor_view, working_space
from rasm.image_data.images import source_file
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.analysis.scopes import Clipping, stop_contours, StopHistogram
from rasm.rasters.color.processors import basis
from rasm.rasters.color.viewing import captured_scene_source, converted_image, DisplayView
from rasm.rasters.files.buffers import rgba
from rasm.rasters.files.images import ImageFile, read_codes, read_file
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import make_folder, remove_folder
from rasm.records.hashes import ContentHash
from rasm.render.capture.frames import CompletedRender
from rasm.render.capture.results import RENDERS, ResultRead
from rasm.render.previews.feeds import PictureFeed
from rasm.review.history import HISTORY, scene_referred
from rasm.review.stored_renders import RenderFiles

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_AREA: Final = image_editors()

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

    `finished` are the display colors of a picture an effect formed, which no view changes any more.
    """

    linear: NDArray[numpy.float32]
    before: NDArray[numpy.float32] | None
    working: str
    basis: NDArray[numpy.float64]
    config: PyOpenColorIO.Config
    codes: NDArray[numpy.uint8 | numpy.uint16] | None
    finished: ImageFile | None = None

    @property
    def size(self) -> int:
        """Bytes of every array the frame holds."""
        finished = None if self.finished is None else self.finished.pixels
        return sum(held.nbytes for held in (self.linear, self.before, self.codes, finished) if held is not None)

    def shown(self, view: DisplayView, /) -> Outcome[ImageFile]:
        """Returns the picture in display colors, as an editor shows it through a view."""
        return Ok(self.finished) if self.finished is not None else view.image(self.config, rgba(self.linear), self.working)

    def without_effects(self, view: DisplayView, /) -> Outcome[ImageFile]:
        """Returns the picture as a view shows it ahead of its effects."""
        return view.image(self.config, rgba(self.linear if self.before is None else self.before), self.working)

    def clipping(self) -> Option[Clipping]:
        """Finds the pixels with a channel at the lowest or highest code of the file, Nothing for a file without integer codes."""
        return option.of_optional(self.codes).map(Clipping.of)

    def contours(self) -> NDArray[numpy.bool]:
        """Marks a line at each whole stop from middle gray."""
        return stop_contours(Samples.in_basis(self.linear, self.basis))

    def reading(self, across: float, up: float, /) -> tuple[str, ...]:
        """Returns the exposure, scene-linear color and file code of the pixel at a share of the width and height."""
        height, width = self.linear.shape[:2]
        row, column = height - 1 - int(up * height), int(across * width)
        pixel = slice(row, row + 1), slice(column, column + 1)

        def stops(plane: NDArray[numpy.float32]) -> tuple[float, NDArray[numpy.float32]]:
            sample = Samples.in_basis(plane[pixel], self.basis)
            return float(StopHistogram.stop_of(sample.luminance)[0, 0]), sample.color[0, 0]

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
    """Image file an editor shows, as it was last written."""

    path: Path
    modified: int
    size: int
    space: str


class FrameSource(msgspec.Struct, frozen=True, kw_only=True):
    """What a frame is made from: a stored render by its key, a render in a slot by its number, or a file."""

    picture: ContentHash | int | PictureFile
    working: str
    config: str


type Place = tuple[int, int, int]


class Frames(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Reads the picture each Image Editor shows, whether a slot, the history or a file holds it.

    `limit` is how many bytes of frames stay once no editor shows them, so two pictures looked at in turn are read once each.
    """

    limit: int = 2 << 30

    @cached_property
    def pictures(self) -> PictureFeed[Place, FrameSource, Frame]:
        """Frames by the picture on screen."""
        return PictureFeed(wanted=self.sources, make=lambda addon, _place, source: self.decoded(addon, source), limit=self.limit, size=lambda frame: frame.size)

    # --- [READS]

    @staticmethod
    def place(addon: Addon, context: bpy.types.Context, /) -> Option[Place]:
        """Names the picture the context's Image Editor shows, in its scene: the image and its frame, or the number of a render."""
        match context.scene, context.space_data:
            case bpy.types.Scene() as scene, bpy.types.SpaceImageEditor(is_render_viewer=False, image=bpy.types.Image(type="IMAGE") as image) as editor:
                return Some((scene.session_uid, image.session_uid, editor.image_user.frame_current))
            case bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as editor:
                return option.of_optional(RENDERS[addon].shown(scene, editor)).map(lambda number: (scene.session_uid, 0, number))
            case _:
                return NOTHING

    @staticmethod
    def view(context: bpy.types.Context, /) -> Outcome[DisplayView]:
        """Reads the view the context's Image Editor shows its picture through now."""
        image = shown_image(context.space_data).to_result_with(partial(Fault.of, Reason.ABSENT, context.space_data, member="image"))
        return image.bind(lambda held: image_editor_view(context, held, PyOpenColorIO.GetCurrentConfig()))

    def shown(self, addon: Addon, context: bpy.types.Context, /) -> Option[Frame]:
        """Returns the frame of the picture the context's editor shows, once it is read."""
        return self.place(addon, context).bind(partial(self.pictures.shown, addon)).bind(lambda made: made.to_option())

    def read(self, addon: Addon, source: FrameSource, /) -> Outcome[Frame]:
        """Returns a frame an editor shows, or reads it again."""
        return self.pictures.result(addon, source).default_with(lambda: self.decoded(addon, source))

    def each[R](self, addon: Addon, context: bpy.types.Context, asked: Callable[[bpy.types.Context, FrameSource], Outcome[Option[R]]], /) -> Outcome[Mapping[Place, R]]:
        """Asks something of each picture on screen that is read, in the context of its editor, as the `wanted` of a feed made from frames does."""

        def answered(at: EditorArea) -> Outcome[tuple[tuple[Place, R], ...]]:
            with at.override:
                place = self.place(addon, bpy.context).to_optional()
                source = None if place is None else self.pictures.asked(addon, place).to_optional()
                if place is None or source is None or self.pictures.result(addon, source).filter(lambda made: made.is_ok()).is_none():
                    return Ok(())
                return asked(bpy.context, source).map(lambda found: tuple((place, request) for request in found.to_list()))

        return accumulated(map(answered, _editors(context))).map(lambda rows: dict(chain.from_iterable(rows)))

    # --- [WORK]

    def source(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[tuple[Place, FrameSource]]]:
        """Finds what to read for the picture the context's Image Editor shows, Nothing for one no render or file holds."""
        config = PyOpenColorIO.GetCurrentConfig()

        def found(working: str) -> Option[tuple[Place, FrameSource]]:
            place, stored = self.place(addon, context).to_optional(), HISTORY[addon].shown(context).to_optional()
            match context.space_data:
                case bpy.types.SpaceImageEditor(image=bpy.types.Image() as image, image_user=user) if place is not None:
                    picture = stored.key if stored is not None else place[2] if place[1] == 0 else _picture_file(image, user, config)
                case _:
                    return NOTHING
            current = config.getCacheID(config.getCurrentContext())
            return NOTHING if place is None or picture is None else Some((place, FrameSource(picture=picture, working=working, config=current)))

        return working_space().space_name(config).map(found)

    def sources(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[Mapping[Place, FrameSource]]:
        """Finds what to read for each picture on screen."""

        def found(at: EditorArea) -> Outcome[Option[tuple[Place, FrameSource]]]:
            with at.override:
                return self.source(addon, bpy.context)

        return accumulated(map(found, _editors(context))).map(lambda rows: dict(pair for row in rows for pair in row.to_list()))

    @staticmethod
    def decoded(addon: Addon, source: FrameSource, /) -> Outcome[Frame]:
        """Decodes a picture into the working space."""
        config = PyOpenColorIO.GetCurrentConfig()

        def framed(linear: ImageFile, before: NDArray[numpy.float32] | None, finished: ImageFile | None, codes: Path | None) -> Outcome[Frame]:
            held = NOTHING if codes is None else addon.log.to_option(read_codes(codes)).bind(lambda found: found)
            changed = before is not None and not numpy.array_equal(before, linear.pixels)
            return basis(config, linear.colorspace).map(
                lambda matrix: Frame(linear=linear.pixels, before=before if changed else None, working=linear.colorspace, basis=matrix, config=config, codes=held.to_optional(), finished=finished)
            )

        def rendered(completed: CompletedRender) -> Outcome[Frame]:
            def decode(file: ImageFile, encoding: Option[PyOpenColorIO.Processor]) -> Outcome[ImageFile]:
                return converted_image(completed.config, source.working, file, source=encoding)

            def joined(finished: ImageFile, linear: ImageFile, codes: Path | None) -> Outcome[Frame]:
                before = combined(completed.source(), completed.source_encoding).bind(decode).to_option().map(lambda file: file.pixels).to_optional()
                return framed(linear, before, None if scene_referred(config, finished.colorspace) else finished, codes)

            return completed.read().bind(
                lambda finished: combined(Ok(finished), completed.encoding.bind(partial(decode, finished)), Ok(addon.log.to_option(completed.codes).to_optional())).bind(joined)
            )

        def filed(file: PictureFile) -> Outcome[Frame]:
            pixels = combined(read_file(file.path, config, colorspace=file.space), captured_scene_source(config, file.space))
            linear = pixels.bind(lambda held, encoding: converted_image(config, source.working, held, source=encoding))
            return linear.bind(lambda held: framed(held, None, None, file.path))

        match source.picture:
            case PictureFile() as file:
                return filed(file)
            case int() as number:
                with RENDERS[addon].read(number) as opened:
                    codes = Ok(_written_codes(addon, number).codes.to_optional())
                    return opened.map(lambda completed: msgspec.structs.replace(completed, codes=codes)).bind(rendered)
            case key:
                stored = HISTORY[addon].stored.get(key).to_result_with(partial(Fault.of, Reason.ABSENT, "Render history", member="that render"))
                return stored.bind(lambda render: HISTORY[addon].completed(render, config)).bind(rendered)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The renders and their history, the files a slot cannot give back, and the frames."""
        return (RENDERS, HISTORY, WRITTEN_CODES, self.pictures)

    @staticmethod
    def declarations(addon: Addon) -> Declarations:
        """Returns the reader that keeps the integer file of each finished render."""

        def kept(completed: CompletedRender) -> Outcome[None]:
            gone = tuple(folder for folder in WRITTEN_CODES[addon].iterdir() if not folder.name.isdecimal() or int(folder.name) not in RENDERS[addon].held)
            seq.iter(lambda folder: addon.log.faults(remove_folder(folder)))(gone)

            def stored(number: int, path: Path) -> Outcome[Path]:
                files = _written_codes(addon, number)
                return make_folder(files.folder).bind(lambda _: files.keep_codes(path))

            return completed.codes.bind(lambda path: Ok(None) if path is None or completed.number is None else stored(completed.number, path).map(lambda _: None))

        def read(_scene: bpy.types.Scene, _config: PyOpenColorIO.Config) -> Outcome[Callable[[CompletedRender], Outcome[None]]]:
            return Ok(kept)

        return (ResultRead(capture=read, codes=True),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _editors(context: bpy.types.Context, /) -> tuple[EditorArea, ...]:
    manager = context.window_manager
    return () if manager is None else IMAGE_AREA.areas(manager.windows)


def _picture_file(image: bpy.types.Image, user: bpy.types.ImageUser, config: PyOpenColorIO.Config, /) -> PictureFile | None:
    """Finds the color file that holds what an editor shows of an image, `None` for painted, packed and data images."""
    space = option.of_optional(config.getColorSpace(image.colorspace_settings.name)).filter(lambda held: not held.isData()).map(PyOpenColorIO.ColorSpace.getName)

    def stated(path: Path, name: str) -> PictureFile:
        status = path.stat()
        return PictureFile(path=path, modified=status.st_mtime_ns, size=status.st_size, space=name)

    return source_file(image, image_user=user).bind(lambda path: space.map(partial(stated, path))).to_optional()


def _written_codes(addon: Addon, number: int, /) -> RenderFiles:
    return RenderFiles(WRITTEN_CODES[addon] / str(number))


@contextmanager
def _codes_folder(_addon: Addon, /) -> Generator[Path]:
    with TemporaryDirectory(dir=bpy.app.tempdir or None) as folder:
        yield Path(folder)


# --- [COMPOSITION] ----------------------------------------------------------------------

WRITTEN_CODES: Final = Resource[Path](made=_codes_folder)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Frames"]
