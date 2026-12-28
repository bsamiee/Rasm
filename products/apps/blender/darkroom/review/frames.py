"""Scene-linear pixels of the pictures Image Editors show, with the readings taken from them."""

from collections.abc import Callable
from contextlib import nullcontext
from functools import cached_property, partial
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import working_space

from rasm.addons.lifecycle.callbacks import SceneHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.datablocks.ids.references import IdReference
from rasm.editors.drawing.overlays import RedrawSignal
from rasm.editors.drawing.textures import uploaded
from rasm.editors.image_editor.viewers import image_editors, mask_texture
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.analysis.scopes import Clipping, StopHistogram
from rasm.rasters.color.processors import basis
from rasm.rasters.color.viewing import converted_image, DisplayView
from rasm.rasters.files.buffers import rgba
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Outcome
from rasm.render_sessions.capture.frames import CompletedRender, Consume
from rasm.render_sessions.capture.results import active_render_slot, displayed_slot, INTERMEDIATES, ResultRead
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue
from rasm.render_sessions.review.history import RenderHistory

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_AREA: Final = image_editors()

# --- [TYPES] ----------------------------------------------------------------------------


class Frame(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Pixels of one picture, before and after its effects, with the codes its file holds."""

    linear: NDArray[numpy.float32]
    ungraded: Option[NDArray[numpy.float32]]
    working: str
    basis: NDArray[numpy.float64]
    view: DisplayView
    config: PyOpenColorIO.Config
    codes: Outcome[Option[NDArray[numpy.uint8 | numpy.uint16]]]

    @classmethod
    def of(cls, completed: CompletedRender, view: DisplayView, working: str) -> Outcome["Frame"]:
        """Decodes a finished render into the working space."""
        config = completed.config

        def decoded(file: ImageFile, encoding: Option[PyOpenColorIO.Processor]) -> Outcome[ImageFile]:
            return converted_image(config, working, file, source=encoding)

        ungraded = combined(completed.source(), completed.source_encoding).bind(decoded).to_option().map(lambda file: file.pixels) if completed.raw.is_some() else NOTHING
        linear = combined(completed.read(), completed.encoding).bind(decoded)
        return linear.bind(
            lambda file: basis(config, file.colorspace).map(
                lambda matrix: cls(linear=file.pixels, ungraded=ungraded, working=file.colorspace, basis=matrix, view=view, config=config, codes=completed.codes)
            )
        )

    # --- [CLIPPING]

    @cached_property
    def clipped(self) -> Outcome[Option[tuple[NDArray[numpy.bool], NDArray[numpy.bool]]]]:
        """Pixels with a channel at the lowest and at the highest code of the written file, absent for a file without integer codes."""

        def ends(codes: NDArray[numpy.uint8 | numpy.uint16]) -> tuple[NDArray[numpy.bool], NDArray[numpy.bool]]:
            found = Clipping.of(codes)
            return found.low_channels.any(axis=-1), found.high_channels.any(axis=-1)

        return self.codes.map(lambda held: held.map(ends))

    @cached_property
    def clipped_share(self) -> Option[tuple[float, float]]:
        """Shares of covered pixels at the lowest and highest code, in percent."""
        covered = max(1, int(numpy.count_nonzero(self.linear[..., 3])))
        return self.clipped.to_option().bind(lambda held: held).map(lambda ends: (100.0 * numpy.count_nonzero(ends[0]) / covered, 100.0 * numpy.count_nonzero(ends[1]) / covered))

    # --- [TEXTURES]

    @cached_property
    def clipping_textures(self) -> Outcome[Option[tuple[gpu.types.GPUTexture, gpu.types.GPUTexture]]]:
        """Uploads both clipping masks at the first draw that asks for one."""

        def uploads(ends: tuple[NDArray[numpy.bool], NDArray[numpy.bool]]) -> Outcome[Option[tuple[gpu.types.GPUTexture, gpu.types.GPUTexture]]]:
            low, high = (mask_texture(mask.astype(numpy.float32)) for mask in ends)
            return combined(low, high).outcome.map(Some)

        return self.clipped.bind(lambda held: held.map(uploads).default_value(Ok(NOTHING)))

    @cached_property
    def contour_texture(self) -> Outcome[gpu.types.GPUTexture]:
        """Uploads a line at each whole stop from middle gray."""
        samples = Samples.in_basis(self.linear, self.basis)
        return mask_texture(stop_contours(samples.luminance, samples.finite))

    @cached_property
    def display_texture(self) -> Outcome[gpu.types.GPUTexture]:
        """Uploads the picture in its display encoding."""
        return self.view.form(self.config, rgba(self.linear), self.working).bind(uploaded)

    # --- [READINGS]

    def reading(self, across: float, up: float, /) -> tuple[str, ...]:
        """Returns the exposure, scene-linear color and file code of the pixel at a share of the width and height."""
        height, width = self.linear.shape[:2]
        row, column = height - 1 - int(up * height), int(across * width)
        pixel = slice(row, row + 1), slice(column, column + 1)

        def stops(plane: NDArray[numpy.float32]) -> tuple[float, NDArray[numpy.float32]]:
            sample = Samples.in_basis(plane[pixel], self.basis)
            return float(StopHistogram.stop_of(sample.luminance)[0, 0]), sample.color[0, 0]

        exposure, color = stops(self.linear)
        before = self.ungraded.map(lambda plane: f", {stops(plane)[0]:+.1f} before effects").default_value("")
        codes = self.codes.to_option().bind(lambda held: held).filter(lambda plane: plane.shape[:2] == (height, width))
        return (
            f"{exposure:+.1f} stops{before}",
            "  ".join(f"{channel} {value:.3f}" for channel, value in zip("RGB", color, strict=True)),
            *(f"File  {'  '.join(map(str, plane[row, column, :3]))}" for plane in codes.to_list()),
        )


FRAMES: Final = Resource[dict[tuple[int, int], Frame]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _frames: {}))
READ: Final = Resource[RedrawSignal](made=lambda _identity: nullcontext(RedrawSignal()))


class Frames(msgspec.Struct, frozen=True, kw_only=True):
    """Reads each finished render, and each stored render an Image Editor opens, as the picture `view` forms."""

    view: Callable[[Identity, bpy.types.Scene], Outcome[DisplayView]]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the held frames, their signal and the render history."""
        return (FRAMES, READ, INTERMEDIATES, RenderHistory(), PreviewQueue())

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the read of each finished render, the feed of opened ones, and the release of a slot another render replaces."""

        def replaced(scene: bpy.types.Scene) -> Outcome[None]:
            if scene.session_uid in INTERMEDIATES[identity]:
                return Ok(None)
            seq.iter(lambda key: FRAMES[identity].pop(key, None))(active_render_slot(scene).bind(lambda slot: slot_key(scene, slot[0])).to_list())
            return Ok(None)

        return (ResultRead(capture=partial(self.finished, identity), codes=True), PreviewFeed(feed=self.opened), SceneHandler(handlers=bpy.app.handlers.render_pre, body=replaced))

    def finished(self, identity: Identity, scene: bpy.types.Scene, _config: PyOpenColorIO.Config) -> Outcome[Consume]:
        """Prepares the frame of the slot a render fills."""
        source = IdReference.of(scene)

        def kept(view: DisplayView, working: str, completed: CompletedRender) -> Outcome[Option[str]]:
            def stored(live: bpy.types.Scene, key: tuple[int, int]) -> Outcome[Option[str]]:
                return Frame.of(completed, view, working).bind(partial(hold, identity, live, key)).map(lambda _: NOTHING)

            return source.resolve().bind(lambda live: option.of_optional(completed.slot).bind(partial(slot_key, live)).map(partial(stored, live)).default_value(Ok(NOTHING)))

        return combined(self.view(identity, scene), working_space().space_name(PyOpenColorIO.GetCurrentConfig())).map(lambda view, working: partial(kept, view, working))

    def opened(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Queues the read of each stored render on screen and drops the ones no editor shows."""
        frames = FRAMES[identity]
        shown = {
            key: (IdReference.of(scene), IdReference.of(image))
            for scene, space in shown_editors()
            for key in picture_key(scene, space).filter(lambda held: not held[1]).to_list()
            if (image := space.image) is not None and RenderHistory.stored.tag(identity.manifest.id, image).is_some()
        }
        seq.iter(frames.__delitem__)(tuple(key for key in frames if not key[1] and key not in shown))

        def read(source: IdReference[bpy.types.Scene], picture: IdReference[bpy.types.Image], key: tuple[int, int]) -> Outcome[None]:
            config = PyOpenColorIO.GetCurrentConfig()

            def held(scene: bpy.types.Scene, image: bpy.types.Image) -> Outcome[None]:
                def framed(completed: CompletedRender) -> Outcome[None]:
                    return combined(self.view(identity, scene), working_space().space_name(config)).bind(partial(Frame.of, completed)).bind(partial(hold, identity, scene, key))

                return RenderHistory.opened(identity, image, config).bind(lambda found: found.map(framed).default_value(Ok(None)))

            return combined(source.resolve(), picture.resolve()).bind(held)

        return Ok(tuple(PreviewJob(place=key, key=key, rank=PreviewPriority.SHOWN, run=partial(read, *source, key)) for key, source in shown.items() if key not in frames))


# --- [OPERATIONS] -----------------------------------------------------------------------


def hold(identity: Identity, scene: bpy.types.Scene, key: tuple[int, int], frame: Frame, /) -> Outcome[None]:
    """Keeps a frame while its slot or image lives and refreshes what is drawn from it."""
    frames = FRAMES[identity]
    images = {(image.session_uid, 0) for image in bpy.data.images}
    slots = {(image.session_uid, slot.as_pointer()) for held in bpy.data.scenes if (image := held.render_image) is not None for slot in image.render_slots}
    seq.iter(frames.__delitem__)(frames.keys() - images - slots)
    frames[key] = frame
    PreviewQueue.invalidate(identity, scene=scene)
    return READ[identity].fired()


def slot_key(scene: bpy.types.Scene, index: int, /) -> Option[tuple[int, int]]:
    """Identifies a render slot for as long as it exists, through a rename or a move."""
    return option.of_optional(scene.render_image).filter(lambda image: 0 <= index < len(image.render_slots)).map(lambda image: (image.session_uid, image.render_slots[index].as_pointer()))


def picture_key(scene: bpy.types.Scene, space: bpy.types.Space | None, /) -> Option[tuple[int, int]]:
    """Identifies the picture an Image Editor shows, or the scene's active render slot outside one."""
    match space:
        case bpy.types.SpaceImageEditor(is_render_viewer=False, image=bpy.types.Image(type="IMAGE") as image):
            return Some((image.session_uid, 0))
        case bpy.types.SpaceImageEditor(image=bpy.types.Image() as image) as editor:
            return displayed_slot(scene, editor).map(lambda held: (image.session_uid, held[1].as_pointer()))
        case bpy.types.SpaceImageEditor():
            return NOTHING
        case _:
            return active_render_slot(scene).bind(lambda slot: slot_key(scene, slot[0]))


def shown_frame(identity: Identity, context: bpy.types.Context, /) -> Option[Frame]:
    """Returns the frame of the picture the context's editor shows."""
    return option.of_optional(context.scene).bind(lambda scene: picture_key(scene, context.space_data)).bind(lambda key: option.of_optional(FRAMES[identity].get(key)))


def shown_editors() -> tuple[tuple[bpy.types.Scene, bpy.types.SpaceImageEditor], ...]:
    """Returns every Image Editor and Render Viewer on screen with the scene of its window."""
    return tuple((at.window.scene, space) for at in IMAGE_AREA.areas() if isinstance(space := at.area.spaces.active, bpy.types.SpaceImageEditor))


def stop_contours(luminance: NDArray[numpy.float64], covered: NDArray[numpy.bool], /) -> NDArray[numpy.float32]:
    """Marks pixels whose right or lower neighbor lies in another whole stop from middle gray."""
    stops = numpy.floor(StopHistogram.stop_of(luminance))
    rows = numpy.pad(covered[:-1, :] & covered[1:, :] & (stops[1:, :] != stops[:-1, :]), ((0, 1), (0, 0)))
    columns = numpy.pad(covered[:, :-1] & covered[:, 1:] & (stops[:, 1:] != stops[:, :-1]), ((0, 0), (0, 1)))
    return numpy.asarray(rows | columns, dtype=numpy.float32)
