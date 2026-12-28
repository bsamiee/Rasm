"""Effects whose picture the native library draws on a Mac: a strip of film that burns, a picture torn along the motion of a clip, and a halftone that follows the folds it shows."""

from abc import abstractmethod
from bisect import bisect_right
from collections.abc import Callable, Mapping
from enum import auto
from functools import cache, partial
from itertools import chain, count
from math import inf, log2, radians
import os
from pathlib import Path, PurePosixPath
from typing import Annotated, ClassVar, Final, override, Self

import bpy
from expression import Error, identity, NOTHING, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.bindings.metal import Queue, Texture
from rasm.compositing.effects.declaration import CompositorEffect, EffectScale, Mix, Prepared, Stage, StagedEffect, stated, Stateful
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.effects.halftone import HalftoneInks
from rasm.compositing.operations.coordinates import dimensions, PixelGrid, uv_mapped
from rasm.compositing.operations.motion import rate
from rasm.compositing.panels.fields import FilePath
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.image_data.images import awaited_files
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import Expr, Input, math
from rasm.nodes.interfaces.controls import controls, item_key, replace_controls
from rasm.nodes.interfaces.sockets import Fixed
from rasm.nodes.settings.images import FileImage, image_texture, ImageFrames
from rasm.rasters.files.buffers import applied, located, pixels, reduced, srgb_curve
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.images import emitted, opened, read_channels, Subimage
from rasm.rasters.frames import Raster
from rasm.rasters.sampling.noise import Seed
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.render.execution.render import private_scenes
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Operation, Result, Stream

# --- [VALUES] ---------------------------------------------------------------------------

_HEADER: Final = "drawn"
_TURNS: Final = {"black": 0.0, "cyan": radians(-30.0), "magenta": radians(30.0), "yellow": radians(-45.0)}
_EVERY_FRAME: Final = ImageFrames(frame_start=0, frame_duration=Descriptor.of(bpy.types.ImageUser, "frame_duration", bpy.types.IntProperty).prop.hard_max, frame_offset=-1)
_DISPLAY_DATA: Final = ImageSettings(colorspace=PyOpenColorIO.ROLE_DATA, alpha_mode="PREMUL", source="SEQUENCE", awaited=True)

# --- [TYPES] ----------------------------------------------------------------------------

# --- [FRAMES]


class Drawing(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Operation that draws one frame, and what turns its first output into premultiplied display color."""

    operation: Operation
    finished: Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]] = identity


class _Source(msgspec.Struct, frozen=True, kw_only=True):
    """What a frame is drawn from.

    - `effect`: Scene that drew it, and the place of the effect there
    - `settings`: Hash of what every machine reads alike
    - `numbers`: Controls and edges of the frame, whose last digits another processor rounds its own way
    - `picture`, `means`: Hash of the entering picture, and that picture averaged down to a few pixels
    - `after`: Number of the frame it goes on from, with the hash of what that one was drawn from
    """

    effect: tuple[str, str]
    settings: ContentHash
    numbers: tuple[float, ...]
    picture: ContentHash
    means: bytes
    after: tuple[int, ContentHash] | None

    @property
    def remains(self) -> bool:
        """Whether the effect that drew it is still in the open file."""
        scene, place = self.effect
        held = bpy.data.scenes.get(scene)
        return held is not None and place.partition("/")[0] in held.compositor_effects

    def near(self, wanted: "_Source", /) -> bool:
        """Whether a frame drawn from this looks like the wanted one on any display, as no two GPUs render a scene to the same bits."""
        means = (numpy.frombuffer(source.means, numpy.float32) for source in (self, wanted))
        return self.settings == wanted.settings and numpy.allclose(self.numbers, wanted.numbers, rtol=1e-5, atol=1e-5) and numpy.allclose(*means, rtol=0.0, atol=0.5 / 255.0)


class _Stored(msgspec.Struct, frozen=True, kw_only=True):
    """A drawn frame in a file that states what it was drawn from."""

    path: Path
    source: _Source

    @classmethod
    def find(cls, path: Path | None, /) -> Outcome[Self | None]:
        """Reads what a frame was drawn from, nothing where there is no file, and a fault for a picture no effect drew."""
        if path is None or not path.is_file():
            return Ok(None)
        decode = catch(msgspec.json.Decoder(_Source).decode, exception=msgspec.DecodeError)
        header = opened(path, lambda image: Ok(image.spec().get_string_attribute(_HEADER)))
        return header.bind(lambda text: decode(text).map_error(lambda _: Fault.of(Reason.OUTSIDE, path.parent, path.name, member="frames of one effect alone"))).map(
            lambda source: cls(path=path, source=source)
        )

    def gap(self, known: tuple[int, ContentHash] | None, /) -> Outcome[int | None]:
        """Finds the nearest frame before this one that is gone or was drawn again since, none where each goes on from the one before it, back to the first or to a `known` one."""
        after = self.source.after
        while after is not None and after != known:
            number, mark = after
            match type(self).find(self.path.with_stem(f"{number:04}")):
                case Error() as refused:
                    return refused
                case Ok(_Stored(source=source)) if content_hash(_Source, source) == mark:
                    after = source.after
                case _:
                    return Ok(number)
        return Ok(None)

    def read(self) -> Outcome[NDArray[numpy.float32]]:
        """Reads the picture."""
        return opened(self.path, lambda image: read_channels(self.path, image, image.spec()))

    def write(self, picture: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
        """Stores the picture in place of an earlier one, and has Blender read the sequences that show it again."""
        rows, columns, lanes = picture.shape
        attributes = (("compression", OpenImageIO.TypeString, "zip"), (_HEADER, OpenImageIO.TypeString, msgspec.json.encode(self.source).decode()))
        part = Subimage(spec=OpenImageIO.ImageSpec(columns, rows, lanes, OpenImageIO.HALF), attributes=attributes, pixels=lambda: Ok(picture))

        def reloaded(_path: Path) -> NDArray[numpy.float32]:
            folders = ((image, Path(bpy.path.abspath(image.filepath, library=image.library)).parent) for image in bpy.data.images if image.source == "SEQUENCE")
            seq.iter(bpy.types.Image.reload)(image for image, folder in folders if folder == self.path.parent)
            return picture

        return emitted(self.path, (part,)).map(reloaded)


class _Kept(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Last frame of an effect that goes on from picture to picture, without a stream where a stored one was shown."""

    frame: int
    source: _Source
    picture: NDArray[numpy.float32]
    stream: Stream | None

    @property
    def mark(self) -> tuple[int, ContentHash]:
        """What the frame after it states it goes on from."""
        return self.frame, content_hash(_Source, self.source)


class DrawnEffect(StagedEffect, frozen=True, kw_only=True):
    """Effect on a finished picture that an operation of the native library draws.

    Each frame is stored in `folder` with what it was drawn from. A Mac draws a frame again once that changes. Any other
    machine shows the stored one while it still fits, and the compositor shows the stored frames as the artist works.
    An effect that `keeps` something goes on from the frame before, so its frames are drawn in order.
    """

    keeps: ClassVar[bool] = False

    folder: Annotated[str, Fixed, msgspec.Meta(description="Folder of the drawn frames, one for each effect. Without one they are drawn at each render and the compositor shows none")] = ""

    @override
    def duplicated(self) -> Self:
        """Returns the record a copy beside this effect takes, whose frames go to a folder no effect of the file shows."""
        shown = awaited_files()
        names = chain((self.folder,), (f"{self.folder}_{number}" for number in count(2)))
        free = (name for name in names if not name or not any(file.is_relative_to(os.path.abspath(bpy.path.abspath(name))) for file in shown))
        return msgspec.structs.replace(self, folder=next(free))

    @abstractmethod
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """States the operation of a frame.

        Args:
            stage: Frame to draw, with the grids of its picture and camera.
            picture: Entering picture as premultiplied display color, rows top first.
            before: Picture that entered at the frame before, for an effect that goes on from it.
            queue: Uploads the pictures the operation reads.
        """

    @abstractmethod
    def started(self, frame: Input[float], /) -> Input[float]:
        """Lies above 0 at each frame of the scene the effect draws, read in the graph and at the values of a frame."""

    @property
    def files(self) -> tuple[str, ...]:
        """Files the effect reads besides the entering picture."""
        return ()

    @property
    @override
    def has_preparation(self) -> bool:
        return self._runs(inf)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Shows the frame just prepared, else the stored one, and the entering picture where none is stored."""
        if inputs.context.image is not None or not self.folder:
            return Ok(inputs.color)
        render, frame = inputs.context.scene.render, Expr(kind=bpy.types.CompositorNodeSceneTime, socket="Frame")

        def shown(view: str) -> Expr:
            stored = image_texture(FileImage(path=str(PurePosixPath(self.folder, view, f"{1:04}.exr")), settings=_DISPLAY_DATA, frames=_EVERY_FRAME))
            there = math("MULTIPLY", math("GREATER_THAN", dimensions(stored)["X"], 0.0), math("GREATER_THAN", self.started(frame), 0.0))
            return switch(there, inputs.color, uv_mapped(stored, PixelGrid.of(inputs.color).base))

        views = tuple((view.name, shown(view.name)) for view in render.views if view.use) if render.use_multiview else ()
        return Ok(Expr(kind=bpy.types.CompositorNodeSwitchView, inputs=views, socket="Image", socket_type=bpy.types.NodeSocketColor) if views else shown(""))

    # --- [PREPARATION]

    def _runs(self, frame: float, /) -> bool:
        return stated(self.started(frame)) > 0.0

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        """Draws and stores the frame on a Mac, and loads the stored one elsewhere.

        A render that is a step of another picture, as a preview is, stores nothing.

        Returns:
            The drawn picture, nothing before the effect starts, or a fault for a frame that neither a file holds nor this machine can draw.
        """
        scene, held = stage.scene, stage.state
        number, before = scene.frame_current, scene.frame_current - scene.frame_step
        if not self._runs(number):
            return Ok(NOTHING)
        library, private = _open_library(), (scene.original or scene).session_uid in private_scenes()
        saved = bool(bpy.data.filepath) or not self.folder.startswith("//")
        view = stage.image.spec().get_string_attribute("view") if scene.render.use_multiview else ""
        path = Path(bpy.path.abspath(self.folder), view, f"{number:04}.exr") if self.folder and saved and not private else None
        starts = not self.keeps or before < 0 or not self._runs(before)
        past = held if isinstance(held, _Kept) and held.frame == before and not starts else None

        def answered(picture: NDArray[numpy.float32], source: _Source, stream: Stream | None, values: NDArray[numpy.float32]) -> Outcome[Option[Prepared]]:
            state = _Kept(frame=number, source=source, picture=picture, stream=stream)
            return located(values, stage.image).map(lambda image: Some(Stateful(image=image, state=state) if self.keeps else image))

        def missing(gap: int) -> Outcome[Option[Prepared]]:
            """Leaves a preview as it is. A final render without the effect would pass for finished."""
            unable = library.swap().map(lambda faults: (f"a Mac to draw frame {gap}, for which no stored frame fits", faults[0].message))
            member, cause = unable.default_value((f"frame {before} drawn in the same render", f"Frame {number} goes on from it, so start at the first frame of the effect"))
            return Ok(NOTHING) if private else Error(Fault.of(Reason.UNMET, stage.name, cause, member=member))

        def shown(picture: NDArray[numpy.float32], stored: _Stored) -> Outcome[Option[Prepared]]:
            gap = stored.gap(None if past is None else past.mark)
            return gap.bind(lambda found: stored.read().bind(partial(answered, picture, stored.source, None)) if found is None else missing(found))

        def drawn(effects: EffectLibrary, picture: NDArray[numpy.float32], wanted: _Source, stored: _Stored | None) -> Outcome[Option[Prepared]]:
            fitting = stored if stored is not None and msgspec.structs.replace(stored.source, effect=wanted.effect) == wanted else None
            if fitting is not None and not self.keeps:
                return fitting.read().bind(partial(answered, picture, fitting.source, None))
            if stored is not None and fitting is None and stored.source.effect != wanted.effect and stored.source.remains:
                owner = "/".join(stored.source.effect)
                return Error(Fault.of(Reason.OUTSIDE, stage.name, stored.path.parent, member=f"a folder of its own, as this one holds the frames of {owner}"))

            def kept(stream: Stream | None, values: NDArray[numpy.float32]) -> Outcome[Option[Prepared]]:
                """Answers with the stored frame where that fits, so effects after this one see the same pixels."""
                shown = fitting.read() if fitting is not None else Ok(values) if path is None else _Stored(path=path, source=wanted).write(values)
                return shown.bind(partial(answered, picture, wanted if fitting is None else fitting.source, stream))

            return self._drawn(stage, picture, past, effects).bind(lambda pair: kept(*pair))

        def chosen(picture: NDArray[numpy.float32], wanted: _Source, stored: _Stored | None) -> Outcome[Option[Prepared]]:
            match library:
                case Ok(effects) if starts or (past is not None and past.stream is not None):
                    return drawn(effects, picture, wanted, stored)
                case _ if stored is not None and stored.source.near(wanted):
                    return shown(picture, stored)
                case _:
                    return missing(number)

        after = None if past is None else past.mark
        return pixels(stage.image).bind(lambda picture: combined(self._source(stage, picture, after), _Stored.find(path)).bind(partial(chosen, picture)))

    def _source(self, stage: Stage, picture: NDArray[numpy.float32], after: tuple[int, ContentHash] | None, /) -> Outcome[_Source]:
        """States what the frame has to be drawn from now."""
        scene, (rows, columns, _) = stage.scene, picture.shape
        rounded = {key: part.value for key, part in controls(self) if isinstance(part.value, float | tuple)}
        plain = msgspec.structs.astuple(replace_controls(self, dict.fromkeys(rounded, 0.0)))
        fixed = tuple(value for value in plain if value not in {self.folder, *self.files})
        numbers = numpy.concatenate([numpy.asarray(value, numpy.float64).ravel() for value in (*rounded.values(), *(msgspec.structs.astuple(raster.bounds) for raster in stage.rasters))])

        def sourced(means: NDArray[numpy.float32], files: tuple[ContentHash, ...]) -> _Source:
            return _Source(
                effect=(scene.name, stage.name),
                settings=content_hash(type(self), fixed, scene.frame_current, tuple(raster.shape for raster in stage.rasters), rate(scene), files),
                numbers=tuple(numbers.tolist()),
                picture=content_hash(DrawnEffect, arrays=(picture,)),
                means=means.tobytes(),
                after=after,
            )

        return combined(reduced(picture, (0.0, 0.0, columns, rows), (min(columns, 32), min(rows, 18))), accumulated(map(_file_hash, self.files))).map(sourced)

    def _drawn(self, stage: Stage, picture: NDArray[numpy.float32], past: _Kept | None, effects: EffectLibrary, /) -> Outcome[tuple[Stream | None, NDArray[numpy.float32]]]:
        """Draws the frame in half floats, as a file holds it, on from the one before where the effect keeps something."""
        stream = Ok(None) if not self.keeps else effects.create_stream() if past is None or past.stream is None else Ok(past.stream)

        def ran(stream: Stream | None, drawing: Drawing) -> Outcome[tuple[Stream | None, NDArray[numpy.float32]]]:
            operation = msgspec.structs.replace(drawing.operation, stream=stream)

            def finished(textures: tuple[Mapping[str, Texture], ...]) -> tuple[Stream | None, NDArray[numpy.float32]]:
                return stream, drawing.finished(textures[0][operation.outputs[0]].read().astype(numpy.float32)).astype(numpy.float16).astype(numpy.float32)

            return effects.draw(operation).map(finished)

        return combined(stream, self.drawing(stage, picture, None if past is None else past.picture, effects.queue)).bind(ran)


# --- [FILM]


class FilmBurnLook(DescribedEnum):
    """How the film gives way."""

    STUCK_FRAME = auto(), "Blisters, browns and chars, then tears open, as a frame stuck in a projector does"
    CLEARED_EMULSION = auto(), "The emulsion melts and runs off clear film before the film opens"


class FilmBurn(DrawnEffect, frozen=True, kw_only=True):
    """Burns the picture as a frame of film stopped before the lamp, its bright parts lasting longest."""

    seconds: Annotated[Input[NonNegative], msgspec.Meta(description="Time the lamp has burned the frame, keyed up from 0, where the film still runs", extra={"usual": (0.0, 10.0)})] = 3.0
    look: Annotated[FilmBurnLook, Fixed, msgspec.Meta(description="How the film gives way")] = FilmBurnLook.STUCK_FRAME
    center: Annotated[tuple[float, float], msgspec.Meta(description="Hottest place in frame fractions")] = (0.65, 0.38)
    radius: Annotated[float, msgspec.Meta(ge=0.02, description="Reach of the lamp's heat from there, over greater frame side", extra={"usual": (0.05, 0.6)})] = 0.17
    absorption: Annotated[Unit, msgspec.Meta(description="Share of the heat that follows the picture. At 1 bright parts stay cool, so a window shows until the film around it gives way")] = 0.7
    unevenness: Annotated[float, msgspec.Meta(ge=0.0, le=4.0, description="Variation of the heat from place to place", extra={"usual": (0.0, 0.25)})] = 0.06
    film_width: Annotated[
        float, msgspec.Meta(ge=1.0, le=70.0, description="Width of the frame on the film in millimeters, which sizes blisters and grain: 5.8 in Super 8, 10.3 in 16 mm, 22 in 35 mm")
    ] = 5.79
    reveal: Annotated[bool, msgspec.Meta(description="Let what lies beneath show through the hole in place of the lamp")] = False
    seed: Seed = 0

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return self.seconds

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Lays the frame on film of its width and burns it from the start, so any frame is drawn alone."""
        data, camera = stage.rasters
        (rows, columns), (wide, high), (across, up) = data.shape, _extent(camera), map(float, data.step)
        scale = 1000.0 * self.film_width / wide
        pixel = scale * across
        right = camera.bounds.left + self.center[0] * wide - (data.bounds.left + data.bounds.right) / 2.0
        down = (data.bounds.bottom + data.bounds.top) / 2.0 - camera.bounds.bottom - self.center[1] * high
        lamp = {"center": (scale * right, pixel * down / up), "beam": scale * self.radius * max(wide, high), "absorption": self.absorption, "unevenness": self.unevenness}
        record = {
            "seconds": self.seconds,
            "burn": {"base": self.look.name.lower(), "lamp": lamp},
            "stop": {"base": None},
            "frame": {"gauge": {"base": None, "picture": (pixel * columns, pixel * rows)}, "reel": self.seed, "pixel": pixel},
        }

        def shown(light: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            """Takes the lamp out of the hole where what lies beneath shows, as the library gives white light there and the share of film as alpha."""
            film = light[..., 3:]
            color, alpha = (light[..., :3] - (1.0 - film), film) if self.reveal else (light[..., :3], numpy.ones_like(film))
            return _display(numpy.concatenate((numpy.maximum(color, 0.0), alpha), axis=-1))

        def burned(entering: Texture) -> Drawing:
            return Drawing(operation=Operation(name="imaging_film_burn", record=record, size=(columns, rows), inputs={"picture": entering}, outputs=("transmitted",)), finished=shown)

        return queue.upload(_light(picture)).map(burned)


# --- [VIDEO]


class Datamosh(DrawnEffect, frozen=True, kw_only=True):
    """Drags the picture along the motion of another clip, as video does whose whole pictures were lost."""

    keeps = True

    clip: Annotated[FilePath | None, Fixed, msgspec.Meta(description="Clip whose motion drags the picture, starting over at its end. The picture's own motion without one")] = None
    start: Annotated[int, Fixed, msgspec.Meta(ge=0, description="Frame that shows whole. The picture comes apart after it")] = 1
    speed: Annotated[float, msgspec.Meta(description="Speed of the clip against the scene, backward below 0", extra={"usual": (-2.0, 2.0)})] = 1.0
    force: Annotated[float, msgspec.Meta(ge=-7.0, le=9.0, description="Distance the picture moves for each step of the motion", extra={"usual": (0.0, 3.0)})] = 1.0
    light_loss: Annotated[Unit, msgspec.Meta(description="Share of new light that is lost. The picture heals at 0")] = 1.0
    color_loss: Annotated[Unit, msgspec.Meta(description="Share of new color that is lost. Alone it leaves old color under new light")] = 1.0
    breakthrough: Annotated[Unit, msgspec.Meta(description="Share of the new picture that comes through where it changes most")] = 1.0
    recovery: Annotated[NonNegative, msgspec.Meta(description="Rate per second at which the new picture fades back in", extra={"usual": (0.0, 10.0)})] = 0.0
    block: Annotated[NonNegative, msgspec.Meta(description="Side of a block over greater frame side, taken to 8, 16, 32 or 64 pixels", extra={"usual": (0.004, 0.03)})] = 0.0125

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return frame - (self.start - 1)

    @property
    @override
    def files(self) -> tuple[str, ...]:
        return () if self.clip is None else (self.clip,)

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Codes the frame by its own motion, and shows what a decoder makes of it that moves its last picture by the clip's."""
        rows, columns, _ = picture.shape
        since, step, fps = stage.scene.frame_current - self.start, stage.scene.frame_step, rate(stage.scene)
        side = 2 ** min(max(round(log2(max(self.block * max(stage.rasters[1].shape), 1.0))), 3), 6)

        def followed(clip: Clip) -> Outcome[tuple[Result, Mapping[str, object]]]:
            """Reads the motion of the clip at this time from the picture it shows and the one before."""
            if len(clip.times) < 2:
                return Error(Fault.of(Reason.OUTSIDE, stage.name, clip.path, member="a clip of two pictures or more"))
            number = max(bisect_right(clip.times, since / fps * self.speed % (clip.times[-1] + clip.durations[-1])) - 1, 1)
            pictures = clip.frames((number - 1, number), lambda _, codes: queue.upload(_light(numpy.divide(codes, 255.0, dtype=numpy.float32))))
            passed = clip.times[number] - clip.times[number - 1]
            return pictures.map(lambda pair: _motion(clip.size, passed, *pair, pace=self.speed, fit="covering"))

        def coded(entering: Texture, own: tuple[Result, Mapping[str, object]] | None, dragged: tuple[Result, Mapping[str, object]] | None) -> Drawing:
            motions = {role: motion for role, motion in (("motion", own), ("drag", dragged)) if motion is not None}
            stream = {
                "base": "datamosh",
                **{role: record for role, (_, record) in motions.items()},
                "partition": {"largest": side, "smallest": side},
                "damage": {"corrections": (self.light_loss, self.color_loss), "blocks": (1.0 - self.breakthrough,) * 2, "overshoot": self.force - 1.0, "recovery": self.recovery},
                "interval": step / fps,
                "time": since / fps,
                "frame": since // step,
            }
            inputs = {"picture": entering, **{role: vectors for role, (vectors, _) in motions.items()}}
            return Drawing(operation=Operation(name="imaging_codec", record={"stream": stream}, size=(columns, rows), inputs=inputs, outputs=("shown",)), finished=_display)

        entering = queue.upload(_light(picture))
        own = Ok(None) if before is None else combined(queue.upload(_light(before)), entering).map(partial(_motion, (columns, rows), step / fps))
        dragged = Ok(None) if self.clip is None else _clip(self.clip).bind(followed)
        return combined(entering, own, dragged).map(coded)


# --- [PRINT]


class HalftonePress(DescribedEnum):
    """Press and paper of a print."""

    NEWSPRINT = auto(), "Newspaper ink spreading into gray, absorbent paper"
    OFFSET = auto(), "Offset ink held sharp on coated paper"


class FormScreen(DescribedEnum):
    """Marks of a screen whose rows bend along what the picture shows."""

    DOTS_ALONG_FORM = auto(), "Dots that grow with the tone"
    LINES_ALONG_FORM = auto(), "Lines that swell with the tone"
    ENGRAVED_ALONG_FORM = auto(), "Engraved lines, crossed by a second set in the shadows"
    DOTS_SLIDING_ALONG_FORM = auto(), "Dots of one size that crowd together in the shadows"


class ContourHalftone(DrawnEffect, frozen=True, kw_only=True):
    """Prints the picture in dots or lines whose rows bend along its forms, as over the folds of a sleeve."""

    screen: Annotated[FormScreen, Fixed, msgspec.Meta(description="Marks the rows are made of")] = FormScreen.DOTS_ALONG_FORM
    press: Annotated[HalftonePress, Fixed, msgspec.Meta(description="Press and paper of the print")] = HalftonePress.NEWSPRINT
    inks: Annotated[HalftoneInks, Fixed, msgspec.Meta(description="How many inks print")] = HalftoneInks.MONO
    ruling: Annotated[float, msgspec.Meta(ge=1.0, description="Rows per inch of print: 45 to 65 in comics, 85 in newspapers, 133 and more in magazines", extra={"usual": (30.0, 175.0)})] = 45.0
    print_width: Annotated[float, msgspec.Meta(ge=1.0, description="Greater side of the print in millimeters", extra={"usual": (50.0, 500.0)})] = 100.0
    angle: Annotated[float, msgspec.Meta(description="Turn of the rows from the form they follow", extra={"unit": "rad"})] = 0.0

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return 1.0

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        """Lays the rows anew along the folds of this picture and prints each ink on them, so any frame is drawn alone."""
        data, camera = stage.rasters
        rows, columns = data.shape
        press, meters = self.press.name.lower(), self.print_width / 1000.0 / max(_extent(camera))
        sheet, turns = tuple(side * meters for side in _extent(data)), {"black": 0.0} if self.inks is HalftoneInks.MONO else _TURNS
        plates = tuple(
            {
                "base": None,
                "ink": f"{press}_{ink}",
                "press": press,
                "screen": {"base": self.screen.name.lower(), "ruling": self.ruling, "angle": self.angle + turn, "field": field},
                "neutral": 0.0 if ink != "black" else 0.6 if len(turns) > 1 else 1.0,
            }
            for field, (ink, turn) in enumerate(turns.items())
        )
        record = {"base": press, "process": {"size": sheet}, "sheet": {"paper": {"size": sheet}}, "plates": plates, "columns": columns, "rows": rows}

        def printed(entering: Texture) -> Drawing:
            operation = Operation(name="imaging_print", record=record, size=(columns, rows), inputs={"picture": entering}, outputs=("reflectance",))
            return Drawing(operation=operation, finished=lambda reflected: _display(reflected * picture[..., 3:]))

        return queue.upload(_light(picture)).map(printed)


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _open_library() -> Outcome[EffectLibrary]:
    """Opens the native library once for the session, as it compiles its pipelines on first use."""
    return Queue.shared().bind(EffectLibrary.open)


def _light(display: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), display)


def _display(light: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    return applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), light)


def _extent(raster: Raster, /) -> tuple[float, float]:
    return raster.bounds.right - raster.bounds.left, raster.bounds.top - raster.bounds.bottom


def _motion(size: tuple[int, int], seconds: float, first: Texture, second: Texture, /, *, pace: float = 1.0, fit: str = "stretched") -> tuple[Result, Mapping[str, object]]:
    """Follows every point of the later picture back into the one `seconds` before it.

    Returns:
        Vectors, and what they mean to a codec: how they lie on its picture, and the pace their clip runs at.
    """
    flow = Operation(name="imaging_flow", record={"base": "footage"}, size=size, inputs={"first": first, "second": second}, outputs=("backward",))
    return flow.result("backward"), {"field": {"across": (1.0, 0.0), "down": (0.0, 1.0), "span": -seconds, "confident": 1, "fit": fit}, "pace": pace}


def _read_once[T](read: Callable[[Path], Outcome[T]], /) -> Callable[[str], Outcome[T]]:
    """Reads a file again only once it was written again."""

    @cache
    def held(path: Path, _modified: int) -> Outcome[T]:
        return read(path)

    def current(path: str) -> Outcome[T]:
        file = Path(bpy.path.abspath(path))
        return catch(Path.stat, exception=OSError)(file).map_error(partial(Fault.of, Reason.UNREADABLE, file)).bind(lambda found: held(file, found.st_mtime_ns))

    return current


_file_hash: Final = _read_once(file_hash)
_clip: Final = _read_once(Clip.read)

# --- [COMPOSITION] ----------------------------------------------------------------------


def _beside[E: DrawnEffect](kind: type[E], /) -> Callable[[bpy.types.Scene], E]:
    """Starts a new effect with a folder of its own beside the file, which takes frames once the file is saved."""
    return lambda _scene: msgspec.structs.replace(kind(), folder=f"//{item_key(kind)}").duplicated()


film_burn: Final = CompositorEffect(
    FilmBurn, category="Creative", mix=Mix.RESULT, source=_beside(FilmBurn), synonyms=("fire", "melt", "projector", "celluloid", "stuck frame", "burn through", "emulsion", "hole")
)
datamosh: Final = CompositorEffect(
    Datamosh,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    source=lambda scene: msgspec.structs.replace(_beside(Datamosh)(scene), start=scene.frame_start),
    synonyms=("tear", "glitch", "pixel bleeding", "codec", "compression", "smear", "drag", "motion transfer", "p-frames"),
)
contour_halftone: Final = CompositorEffect(
    ContourHalftone,
    category="Creative",
    mix=Mix.RESULT,
    scale=EffectScale.FINE,
    source=_beside(ContourHalftone),
    synonyms=("engraving", "folds", "form", "dots", "lines", "hatching", "banknote", "screen", "comic", "flow"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ContourHalftone", "Datamosh", "Drawing", "DrawnEffect", "FilmBurn", "FilmBurnLook", "FormScreen", "HalftonePress", "contour_halftone", "datamosh", "film_burn"]
